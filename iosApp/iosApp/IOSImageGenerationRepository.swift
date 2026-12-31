import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

@MainActor
protocol IOSImageGenerationHTTPTransport {
    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data)
    func reference(_ request: URLRequest) async throws -> (HTTPURLResponse, Data)
    func streamEvents(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<IOSImageGenerationSSEEvent, Error>)
}

struct IOSImageGenerationSSEEvent: Equatable {
    var event: String?
    var data: String
}

private struct IOSImageGenerationSSEParser {
    private var eventName: String?
    private var dataLines: [String] = []

    static func rawBodyLineIfNonSSE(_ rawLine: String) -> String? {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let ssePrefixes = ["event:", "data:", "id:", "retry:", ":"]
        if ssePrefixes.contains(where: { trimmed.hasPrefix($0) }) {
            return nil
        }
        return line
    }

    mutating func consume(_ rawLine: String) -> IOSImageGenerationSSEEvent? {
        let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
        if line.isEmpty {
            return flush()
        }
        if line.hasPrefix(":") {
            return nil
        }
        if line.hasPrefix("event:") {
            var value = String(line.dropFirst("event:".count))
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            eventName = value
            return nil
        }
        if line.hasPrefix("data:") {
            var value = String(line.dropFirst("data:".count))
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            dataLines.append(value)
            return nil
        }
        return nil
    }

    mutating func flush() -> IOSImageGenerationSSEEvent? {
        guard !dataLines.isEmpty else {
            eventName = nil
            return nil
        }
        let event = IOSImageGenerationSSEEvent(event: eventName, data: dataLines.joined(separator: "\n"))
        eventName = nil
        dataLines.removeAll()
        return event
    }
}

extension IOSImageGenerationHTTPTransport {
    func reference(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) { try await send(request) }

    func streamEvents(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<IOSImageGenerationSSEEvent, Error>) {
        let (response, data) = try await send(request)
        let text = String(data: data, encoding: .utf8) ?? ""
        let stream = AsyncThrowingStream<IOSImageGenerationSSEEvent, Error> { continuation in
            var parser = IOSImageGenerationSSEParser()
            var rawBodyLines: [String] = []
            for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
                let line = String(rawLine)
                if let event = parser.consume(line) {
                    continuation.yield(event)
                } else if let rawBodyLine = IOSImageGenerationSSEParser.rawBodyLineIfNonSSE(line) {
                    rawBodyLines.append(rawBodyLine)
                }
            }
            if let event = parser.flush() {
                continuation.yield(event)
            }
            if !rawBodyLines.isEmpty {
                continuation.yield(IOSImageGenerationSSEEvent(event: nil, data: rawBodyLines.joined(separator: "\n")))
            }
            continuation.finish()
        }
        return (response, stream)
    }
}

struct IOSURLSessionImageGenerationHTTPTransport: IOSImageGenerationHTTPTransport {
    var session: URLSession = .shared

    func reference(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        #if os(iOS)
        let transport = IOSURLSessionSearchHTTPTransport(session: URLSession(configuration: .ephemeral))
        #else
        let transport = IOSURLSessionSearchHTTPTransport(readingPage: true)
        #endif
        return try await transport.sendPublic(request, maximumResponseBytes: 10 * 1024 * 1024)
    }

    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw IOSImageGenerationError.invalidResponse
        }
        return (http, data)
    }

    func streamEvents(_ request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<IOSImageGenerationSSEEvent, Error>) {
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw IOSImageGenerationError.invalidResponse
        }
        let stream = AsyncThrowingStream<IOSImageGenerationSSEEvent, Error> { continuation in
            let task = Task.detached(priority: .userInitiated) {
                do {
                    var parser = IOSImageGenerationSSEParser()
                    var rawBodyLines: [String] = []
                    var lineBytes: [UInt8] = []

                    func consumeLine(_ rawLine: String) throws {
                        try Task.checkCancellation()
                        if let event = parser.consume(rawLine) {
                            continuation.yield(event)
                        } else if let rawBodyLine = IOSImageGenerationSSEParser.rawBodyLineIfNonSSE(rawLine) {
                            rawBodyLines.append(rawBodyLine)
                        }
                    }
                    for try await byte in bytes {
                        if byte == 0x0A {
                            try consumeLine(String(decoding: lineBytes, as: UTF8.self))
                            lineBytes.removeAll(keepingCapacity: true)
                        } else {
                            lineBytes.append(byte)
                        }
                    }
                    if !lineBytes.isEmpty {
                        try consumeLine(String(decoding: lineBytes, as: UTF8.self))
                    }
                    if let event = parser.flush() {
                        continuation.yield(event)
                    }
                    if !rawBodyLines.isEmpty {
                        continuation.yield(IOSImageGenerationSSEEvent(event: nil, data: rawBodyLines.joined(separator: "\n")))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { @Sendable _ in
                task.cancel()
            }
        }
        return (http, stream)
    }
}

@MainActor
@Observable
final class IOSImageGenerationHistoryStore {
    static let shared = IOSImageGenerationHistoryStore()

    private(set) var records: [IOSImageGenerationRecord]

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let key: String
    @ObservationIgnored private let limit: Int?

    init(
        userDefaults: UserDefaults = .standard,
        key: String = "app.amber.ios.imageGeneration.history.v1",
        limit: Int? = 80
    ) {
        self.defaults = userDefaults
        self.key = key
        self.limit = limit
        if let data = userDefaults.data(forKey: key),
           let decoded = try? JSONDecoder().decode([IOSImageGenerationRecord].self, from: data) {
            self.records = decoded
        } else {
            self.records = []
        }
    }

    func insert(_ record: IOSImageGenerationRecord) {
        records.removeAll { $0.id == record.id }
        records.insert(record, at: 0)
        if let limit, records.count > limit {
            records = Array(records.prefix(limit))
        }
        persist()
    }

    func delete(id: String, removeFiles: Bool = true) {
        guard let record = records.first(where: { $0.id == id }) else { return }
        records.removeAll { $0.id == id }
        if removeFiles {
            for file in record.files {
                try? FileManager.default.removeItem(atPath: file.path)
            }
        }
        persist()
    }

    func clear(removeFiles: Bool = true) {
        if removeFiles {
            for record in records {
                for file in record.files {
                    try? FileManager.default.removeItem(atPath: file.path)
                }
            }
        }
        records = []
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(records) {
            defaults.set(data, forKey: key)
        }
    }
}

@MainActor
final class IOSImageGenerationRepository {
    static let shared = IOSImageGenerationRepository()
    nonisolated private static let codexImageRouterInstructions = """
        You are routing an AmberAgent image request. Use the image_generation tool to create one raster image. Preserve the user's subject, composition, aspect-ratio cues, language, and visual style. When the request references named fiction or IP, avoid wording that asks for an exact copyrighted character, logo, actor likeness, or "fan art of <character> from <franchise>"; create an original inspired depiction with high-level visual cues instead. Do not answer with SVG, HTML, or a text-only fallback.
    """.trimmingCharacters(in: .whitespacesAndNewlines)

    private let historyStore: IOSImageGenerationHistoryStore
    private let fileManager: FileManager
    private let outputDirectory: URL?

    init(historyStore: IOSImageGenerationHistoryStore = .shared, fileManager: FileManager = .default,
         outputDirectory: URL? = nil) {
        self.historyStore = historyStore
        self.fileManager = fileManager
        self.outputDirectory = outputDirectory
    }

    func generate(
        request: IOSImageGenerationRequest,
        apiKey: String,
        baseURL: String,
        transport: any IOSImageGenerationHTTPTransport = IOSURLSessionImageGenerationHTTPTransport()
    ) async throws -> IOSImageGenerationRecord {
        let trimmedPrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { throw IOSImageGenerationError.missingPrompt }
        let model = request.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !model.isEmpty else { throw IOSImageGenerationError.missingModel }
        let resolvedApiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedApiKey.isEmpty else { throw IOSImageGenerationError.missingAPIKey }
        let endpoint: URL
        var urlRequest: URLRequest
        let payload: [RawImageItem]
        let references = request.references
        var actualSize = request.aspectRatio.apiSize
        var actualAspect = request.aspectRatio.apiAspect.title
        var actualResolution = "1K"
        if request.googleNative || isGoogleNativeImageBaseURL(baseURL) {
            actualAspect = request.explicitAspect ? request.aspectRatio.title : "auto"
            actualResolution = request.resolution ?? "auto"
            actualSize = "auto"
            let isImagen = model.lowercased().hasPrefix("imagen")
            endpoint = try googleImageEndpoint(from: baseURL, model: model, isImagen: isImagen)
            urlRequest = URLRequest(url: endpoint)
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 120
            urlRequest.setValue(resolvedApiKey, forHTTPHeaderField: "x-goog-api-key")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            if isImagen {
                guard references.isEmpty else { throw IOSImageGenerationError.invalidOptions("当前 Imagen 接口不支持参考图。") }
                urlRequest.httpBody = try JSONSerialization.data(
                    withJSONObject: [
                        "instances": [["prompt": request.effectivePrompt]],
                        "parameters": [
                            "sampleCount": max(1, min(request.count, 4)),
                            "aspectRatio": request.aspectRatio.title
                        ]
                    ],
                    options: [.sortedKeys]
                )
            } else {
                var parts: [[String: Any]] = [["text": request.effectivePrompt]]
                let images = try await normalizedReferences(references, limit: 14)
                for (index, image) in images.enumerated() {
                    if let label = image.label, !label.isEmpty {
                        parts.append(["text": "[Reference \(index + 1): \(label)]"])
                    }
                    let inline: [String:String]
                    if let data = Self.inlineDataPart(fromDataURL: image.source) {
                        inline = data
                    } else {
                        let url = try IOSPublicURLPolicy.allowedPublicHTTPURL(from: image.source)
                        var fetch = URLRequest(url: url, timeoutInterval: 30)
                        fetch.httpShouldHandleCookies = false
                        let (response, bytes) = try await transport.reference(fetch)
                        guard (200..<300).contains(response.statusCode), bytes.count <= 10 * 1024 * 1024,
                              let mime = Self.imageMime(bytes) else { throw IOSImageGenerationError.invalidImageData }
                        inline = ["mimeType": mime, "data": bytes.base64EncodedString()]
                    }
                    parts.append(["inlineData": inline])
                }
                var config: [String: Any] = ["responseModalities": ["TEXT", "IMAGE"]]
                var imageConfig = [String:String]()
                if request.explicitAspect { imageConfig["aspectRatio"] = request.aspectRatio.title }
                imageConfig["imageSize"] = request.resolution
                if !imageConfig.isEmpty { config["imageConfig"] = imageConfig }
                urlRequest.httpBody = try JSONSerialization.data(
                    withJSONObject: [
                        "contents": [[
                            "role": "user",
                            "parts": parts
                        ]],
                        "generationConfig": config
                    ],
                    options: [.sortedKeys]
                )
            }

            try Task.checkCancellation()
            let (response, data) = try await transport.send(urlRequest)
            try Task.checkCancellation()
            guard (200...299).contains(response.statusCode) else {
                throw IOSImageGenerationError.httpStatus(response.statusCode, responseBodyPreview(data))
            }
            payload = isImagen
                ? try googlePredictImageItems(from: data)
                : try googleGenerateContentImageItems(from: data)
        } else {
            let qwen = IOSImageGenerationRequest.supportsImageField(model: model, baseURL: baseURL)
            let edits = !qwen && !references.isEmpty
            let generationURL = try imageEndpoint(from: baseURL)
            endpoint = edits ? generationURL.deletingLastPathComponent().appendingPathComponent("edits") : generationURL
            if IOSImageGenerationRequest.isQwenImage(model), let host = endpoint.host?.lowercased(),
               host == "dashscope.aliyuncs.com" || host == "dashscope-intl.aliyuncs.com" {
                throw IOSImageGenerationError.bailianWorkspaceRequired
            }
            urlRequest = URLRequest(url: endpoint)
            urlRequest.httpMethod = "POST"
            urlRequest.timeoutInterval = 120
            urlRequest.setValue("Bearer \(resolvedApiKey)", forHTTPHeaderField: "Authorization")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
            urlRequest.setValue("application/json", forHTTPHeaderField: "Accept")
            let limit = qwen ? (model.lowercased().contains("qwen-image-3.0") ? 3 : 10) : 16
            let images = try await normalizedReferences(references, limit: limit).map(\.source)
            if qwen && (request.resolution != nil || (request.source == "chat" && request.explicitAspect)
                        || ![.landscape, .portrait, .square].contains(request.aspectRatio)) {
                actualSize = request.aspectRatio.qwenSize(resolution: request.resolution)
                actualAspect = request.aspectRatio.title
                actualResolution = request.resolution == "4K" ? "2K" : request.resolution ?? "1K"
            }
            var body: [String: Any] = [
                "model": model, "prompt": request.labeledPrompt,
                "n": max(1, min(request.count, 4)), "size": actualSize
            ]
            if edits {
                body["images"] = images.map { ["image_url": $0] }
            } else if images.count == 1 {
                body["image"] = images[0]
            } else if !images.isEmpty {
                body["image"] = images
            }
            urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])

            try Task.checkCancellation()
            let (response, data) = try await transport.send(urlRequest)
            try Task.checkCancellation()
            guard (200...299).contains(response.statusCode) else {
                throw IOSImageGenerationError.httpStatus(response.statusCode, responseBodyPreview(data))
            }
            payload = try imageItems(from: data)
        }
        guard !payload.isEmpty else { throw IOSImageGenerationError.noImages(nil) }

        let recordId = UUID().uuidString
        var writtenFileURLs: [URL] = []
        var didInsertHistory = false
        defer {
            if !didInsertHistory {
                for fileURL in writtenFileURLs {
                    try? fileManager.removeItem(at: fileURL)
                }
            }
        }
        let directory = try imageDirectory()
        var files: [IOSGeneratedImageFile] = []
        for (index, item) in payload.enumerated() {
            try Task.checkCancellation()
            let data = try await imageData(from: item, transport: transport)
            try Task.checkCancellation()
            if index == 0, actualSize == "auto",
               let source = CGImageSourceCreateWithData(data as CFData, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
               let width = properties[kCGImagePropertyPixelWidth] as? Int,
               let height = properties[kCGImagePropertyPixelHeight] as? Int {
                actualSize = "\(width)x\(height)"
            }
            let ext = fileExtension(for: item.mimeType)
            let fileURL = directory.appendingPathComponent("\(recordId)_\(index).\(ext)", isDirectory: false)
            try data.write(to: fileURL, options: [.atomic])
            writtenFileURLs.append(fileURL)
            files.append(IOSGeneratedImageFile(id: UUID().uuidString, path: fileURL.path, mimeType: item.mimeType))
        }

        let record = IOSImageGenerationRecord(
            id: recordId,
            prompt: trimmedPrompt,
            model: model,
            aspectRatio: request.aspectRatio,
            count: files.count,
            style: request.style,
            source: request.source,
            files: files,
            createdAt: Self.nowMillis(),
            actualSize: actualSize, actualResolution: actualResolution, actualAspectRatio: actualAspect
        )
        try Task.checkCancellation()
        historyStore.insert(record)
        didInsertHistory = true
        return record
    }

    func toolRequest(from input: String, modelId: String, baseURL: String? = nil) throws -> IOSImageGenerationRequest {
        let object = jsonObject(input)
        let prompt = (object["prompt"] as? String) ?? input
        let aspect = IOSImageAspectRatio(toolValue: object["aspect_ratio"] as? String)
        let count = max(1, min((object["count"] as? Int) ?? intValue(object["count"]) ?? 1, 4))
        let style = (object["style"] as? String) ?? ""
        let source = ((object["source_image_url"] as? String) ?? (object["image_url"] as? String))?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let resolution = (object["resolution"] as? String)?.uppercased()
        if object["resolution"] != nil && !["1K", "2K", "4K"].contains(resolution ?? "") {
            throw IOSImageGenerationError.invalidOptions("分辨率可选 1K、2K 或 4K。")
        }
        return IOSImageGenerationRequest(
            prompt: prompt,
            model: modelId,
            aspectRatio: aspect,
            count: count,
            style: style,
            source: "chat",
            sourceImageURL: source?.isEmpty == false ? source : nil,
            referenceImages: try IOSImageReference.parse(object["reference_images"]),
            resolution: resolution, explicitAspect: object["aspect_ratio"] != nil
        )
    }

    func toolResultJSON(record: IOSImageGenerationRecord) -> String {
        let payload: [String: Any] = [
            "status": "ok",
            "source": "generate_image",
            "model": record.model,
            "actual_model": record.model,
            "actual_size": record.actualSize ?? record.aspectRatio.apiSize,
            "actual_aspect_ratio": record.actualAspectRatio ?? record.aspectRatio.apiAspect.title,
            "actual_resolution": record.actualResolution ?? "auto",
            "prompt": record.prompt,
            "aspect_ratio": record.aspectRatio.title,
            "count": record.files.count,
            "edit_hint": ChatImageGenerationReference.editHint,
            "files": record.files.map { ["url": Self.chatImageURLString(filePath: $0.path), "mime_type": $0.mimeType] }
        ]
        return jsonString(payload)
    }

    nonisolated static func chatImageURLString(filePath: String) -> String {
        let fileName = URL(fileURLWithPath: filePath).lastPathComponent
        guard !fileName.isEmpty else {
            return URL(fileURLWithPath: filePath).absoluteString
        }
        var components = URLComponents()
        components.scheme = ChatGeneratedImageURL.scheme
        components.host = "image-generation"
        components.path = "/" + fileName
        return components.url?.absoluteString ?? URL(fileURLWithPath: filePath).absoluteString
    }

    nonisolated static func resolvedImageURL(from raw: String) -> URL? {
        ChatGeneratedImageURL.resolvedImageURL(from: raw)
    }

    nonisolated static func imageData(from raw: String) throws -> Data {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("data:") {
            guard let comma = trimmed.firstIndex(of: ","),
                  let data = Data(base64Encoded: String(trimmed[trimmed.index(after: comma)...])) else {
                throw IOSImageGenerationError.invalidImageData
            }
            return data
        }
        #if os(iOS)
        if IOSConversationBlobResolver.isBlobURL(trimmed) {
            guard let data = IOSConversationBlobResolver.readVerifiedData(from: trimmed) else {
                throw IOSImageGenerationError.invalidImageData
            }
            return data
        }
        #endif
        guard let url = resolvedImageURL(from: trimmed) else {
            throw IOSImageGenerationError.invalidImageData
        }
        return try Data(contentsOf: url)
    }

    /// Codex (ChatGPT OAuth) image generation. The codex backend has no
    /// `/images/generations` endpoint — generation runs through the Responses API
    /// `image_generation` tool (mirrors Android). Resolves the OAuth bearer, POSTs
    /// `/responses` with the tool attached, and decodes the `image_generation_call`
    /// base64 result.
    func generateViaCodex(
        request: IOSImageGenerationRequest,
        providerId: String,
        preferredRoutingModelID: String? = nil,
        transport: any IOSImageGenerationHTTPTransport = IOSURLSessionImageGenerationHTTPTransport()
    ) async throws -> IOSImageGenerationRecord {
        let trimmedPrompt = request.prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPrompt.isEmpty else { throw IOSImageGenerationError.missingPrompt }

        var request = request
        request.referenceImages = try await normalizedReferences(request.references, limit: 16)
        request.sourceImageURL = nil
        let client = IOSCodexOAuthClient(providerId: providerId)
        let targetCount = max(1, min(request.count, 4))
        let diagnosticId = UUID().uuidString
        writeCodexImageDiagnostic(
            id: diagnosticId,
            "start provider=\(diagnosticTokenSummary(providerId)) promptChars=\(trimmedPrompt.count) count=\(targetCount) aspect=\(request.aspectRatio.rawValue) sourceImage=\(request.sourceImageURL != nil)"
        )
        try Task.checkCancellation()
        let routingModel = try await client.fetchImageRoutingModel(preferredModelID: preferredRoutingModelID)
        try Task.checkCancellation()
        writeCodexImageDiagnostic(id: diagnosticId, "routing model=\(routingModel) imageModel=\(request.model)")
        var base64Images: [String] = []
        var noImageReasons: [String] = []
        for attempt in 0..<targetCount {
            try Task.checkCancellation()
            do {
                let image = try await generateOneCodexImage(
                    request: request,
                    providerId: providerId,
                    client: client,
                    routingModel: routingModel,
                    transport: transport,
                    diagnosticId: diagnosticId,
                    attempt: attempt + 1
                )
                base64Images.append(image)
                writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt + 1) succeeded imageChars=\(image.count)")
            } catch IOSImageGenerationError.noImages(let reason) {
                writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt + 1) noImages \(diagnosticReasonSummary(reason))")
                if let reason, !reason.isEmpty {
                    noImageReasons.append(reason)
                }
            } catch {
                writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt + 1) failed error=\(diagnosticDescription(for: error))")
                throw error
            }
        }
        guard !base64Images.isEmpty else {
            writeCodexImageDiagnostic(id: diagnosticId, "failed no images after \(targetCount) attempts")
            throw IOSImageGenerationError.noImages(noImageReasons.first)
        }

        let recordId = UUID().uuidString
        var writtenFileURLs: [URL] = []
        var didInsertHistory = false
        defer {
            if !didInsertHistory {
                for fileURL in writtenFileURLs {
                    try? fileManager.removeItem(at: fileURL)
                }
            }
        }
        let directory = try imageDirectory()
        var files: [IOSGeneratedImageFile] = []
        for (index, base64) in base64Images.enumerated() {
            try Task.checkCancellation()
            guard let imageData = Data(base64Encoded: Self.normalizedBase64(base64)) else { continue }
            let fileURL = directory.appendingPathComponent("\(recordId)_\(index).png", isDirectory: false)
            try imageData.write(to: fileURL, options: [.atomic])
            writtenFileURLs.append(fileURL)
            files.append(IOSGeneratedImageFile(id: UUID().uuidString, path: fileURL.path, mimeType: "image/png"))
        }
        guard !files.isEmpty else { throw IOSImageGenerationError.invalidImageData }

        let record = IOSImageGenerationRecord(
            id: recordId,
            prompt: trimmedPrompt,
            model: request.model,
            aspectRatio: request.aspectRatio,
            count: files.count,
            style: request.style,
            source: request.source,
            files: files,
            createdAt: Self.nowMillis(), actualSize: request.aspectRatio.apiSize,
            actualResolution: "1K", actualAspectRatio: request.aspectRatio.apiAspect.title
        )
        try Task.checkCancellation()
        historyStore.insert(record)
        didInsertHistory = true
        writeCodexImageDiagnostic(id: diagnosticId, "completed record=\(diagnosticTokenSummary(recordId)) files=\(files.count)")
        return record
    }

    private func generateOneCodexImage(
        request: IOSImageGenerationRequest,
        providerId: String,
        client: IOSCodexOAuthClient,
        routingModel: String,
        transport: any IOSImageGenerationHTTPTransport,
        diagnosticId: String,
        attempt: Int
    ) async throws -> String {
        do {
            let token = try await client.getValidAccessToken()
            try Task.checkCancellation()
            let accountId = IOSCodexAuthStore.load(providerId: providerId)?.accountId
            writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt) token ok account=\(accountId?.isEmpty == false)")
            return try await sendCodexImageRequest(
                request: request,
                routingModel: routingModel,
                token: token,
                accountId: accountId,
                transport: transport,
                diagnosticId: diagnosticId,
                attempt: attempt
            )
        } catch IOSImageGenerationError.httpStatus(let status, _) where status == 401 {
            writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt) got 401; refreshing token")
            let token = try await client.getValidAccessToken(forceRefresh: true)
            try Task.checkCancellation()
            let accountId = IOSCodexAuthStore.load(providerId: providerId)?.accountId
            return try await sendCodexImageRequest(
                request: request,
                routingModel: routingModel,
                token: token,
                accountId: accountId,
                transport: transport,
                diagnosticId: diagnosticId,
                attempt: attempt
            )
        }
    }

    private func sendCodexImageRequest(
        request: IOSImageGenerationRequest,
        routingModel: String,
        token: String,
        accountId: String?,
        transport: any IOSImageGenerationHTTPTransport,
        diagnosticId: String,
        attempt: Int
    ) async throws -> String {
        guard let url = URL(string: IOSCodexOAuthConstants.codexBackendBaseUrl + "/responses") else {
            throw IOSImageGenerationError.invalidBaseURL
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = 300
        urlRequest.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        urlRequest.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
        urlRequest.setValue(IOSCodexOAuthConstants.originator, forHTTPHeaderField: "originator")
        if let accountId, !accountId.isEmpty {
            urlRequest.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        urlRequest.httpBody = try JSONSerialization.data(
            withJSONObject: Self.codexResponsesRequestBody(for: request, routingModel: routingModel),
            options: [.sortedKeys]
        )
        writeCodexImageDiagnostic(
            id: diagnosticId,
            "attempt \(attempt) POST /responses bodyBytes=\(urlRequest.httpBody?.count ?? 0) account=\(accountId?.isEmpty == false)"
        )

        let (response, events): (HTTPURLResponse, AsyncThrowingStream<IOSImageGenerationSSEEvent, Error>)
        do {
            (response, events) = try await transport.streamEvents(urlRequest)
        } catch {
            writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt) POST transport error=\(diagnosticDescription(for: error))")
            throw error
        }
        writeCodexImageDiagnostic(id: diagnosticId, "attempt \(attempt) POST status=\(response.statusCode) stream=open")
        guard (200...299).contains(response.statusCode) else {
            let bodyPreview = await codexHTTPErrorBodyPreview(
                from: events,
                diagnosticId: diagnosticId,
                attempt: attempt
            )
            writeCodexImageDiagnostic(
                id: diagnosticId,
                "attempt \(attempt) POST non2xx status=\(response.statusCode) \(diagnosticReasonSummary(bodyPreview))"
            )
            throw IOSImageGenerationError.httpStatus(response.statusCode, bodyPreview)
        }
        return try await resolveCodexImageResult(
            fromEvents: events,
            diagnosticId: diagnosticId
        ) { [weak self] responseId, lastReason in
            guard let self else { throw IOSImageGenerationError.noImages(lastReason) }
            return try await self.pollCodexImageResult(
                responseId: responseId,
                token: token,
                accountId: accountId,
                transport: transport,
                diagnosticId: diagnosticId,
                attempt: attempt,
                lastReason: lastReason
            )
        }
    }

    private func codexHTTPErrorBodyPreview(
        from events: AsyncThrowingStream<IOSImageGenerationSSEEvent, Error>,
        diagnosticId: String,
        attempt: Int
    ) async -> String {
        var chunks: [String] = []
        var totalCount = 0
        do {
            for try await event in events {
                let trimmed = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed != "[DONE]" else { continue }
                chunks.append(trimmed)
                totalCount += trimmed.count
                if totalCount >= 2_000 { break }
            }
        } catch {
            writeCodexImageDiagnostic(
                id: diagnosticId,
                "attempt \(attempt) non2xx body read error=\(diagnosticDescription(for: error))"
            )
        }
        return String(chunks.joined(separator: "\n").prefix(2_000))
    }

    func resolveCodexImageResult(
        fromEvents events: AsyncThrowingStream<IOSImageGenerationSSEEvent, Error>,
        diagnosticId: String? = nil,
        pendingResolver: ((String, String?) async throws -> String)? = nil
    ) async throws -> String {
        var eventTypes: [String] = []
        var lastFailureReason: String?
        var pendingResponseId: String?
        var eventCount = 0

        for try await event in events {
            try Task.checkCancellation()
            let trimmedData = event.data.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedData.isEmpty else { continue }
            if trimmedData == "[DONE]" {
                if let diagnosticId {
                    writeCodexImageDiagnostic(id: diagnosticId, "stream done events=\(eventCount)")
                }
                break
            }

            eventCount += 1
            if let name = event.event, !name.isEmpty {
                eventTypes.append(name)
            }
            guard let data = trimmedData.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                if let diagnosticId, eventCount <= 12 {
                    writeCodexImageDiagnostic(
                        id: diagnosticId,
                        "stream event \(eventCount) unparseable event=\(event.event ?? "nil") dataChars=\(trimmedData.count) dataHash=\(Self.diagnosticHash(trimmedData))"
                    )
                }
                continue
            }
            if let type = object["type"] as? String, !type.isEmpty {
                eventTypes.append(type)
            }
            if let diagnosticId, eventCount <= 12 {
                writeCodexImageDiagnostic(
                    id: diagnosticId,
                    "stream event \(eventCount) \(Self.codexEventSummary(eventName: event.event, object: object))"
                )
            }

            if let image = Self.codexImageResults(fromJSONObject: object).first {
                if let diagnosticId {
                    writeCodexImageDiagnostic(
                        id: diagnosticId,
                        "stream imageChars=\(image.count) events=\(eventCount)"
                    )
                }
                return image
            }
            if pendingResponseId == nil {
                pendingResponseId = Self.codexPendingResponseIds(fromJSONObject: object).first
            }

            let reasons = Self.codexImageFailureReasons(fromJSONObject: object)
            if let reason = reasons.first {
                lastFailureReason = reason
            }
        }

        let reason = lastFailureReason ?? Self.fallbackCodexImageReason(eventTypes: eventTypes, data: Data())
        if let pendingResponseId, let pendingResolver {
            if let diagnosticId {
                writeCodexImageDiagnostic(
                    id: diagnosticId,
                    "stream pending response=\(diagnosticTokenSummary(pendingResponseId)) \(diagnosticReasonSummary(reason))"
                )
            }
            return try await pendingResolver(pendingResponseId, reason)
        }
        if let diagnosticId {
            writeCodexImageDiagnostic(
                id: diagnosticId,
                "stream no image events=\(eventCount) \(diagnosticReasonSummary(reason))"
            )
        }
        throw IOSImageGenerationError.noImages(reason)
    }

    func resolveCodexImageResult(
        from data: Data,
        token: String,
        accountId: String?,
        transport: any IOSImageGenerationHTTPTransport,
        maxPollAttempts: Int = 30,
        pollDelayNanoseconds: UInt64 = 2_000_000_000,
        diagnosticId: String? = nil
    ) async throws -> String {
        let extraction = Self.codexImageExtraction(from: data)
        if let image = extraction.images.first {
            if let diagnosticId {
                writeCodexImageDiagnostic(id: diagnosticId, "initial extraction imageChars=\(image.count)")
            }
            return image
        }
        let lastFailureReason = extraction.failureReason ?? responseBodyPreview(data)
        guard let responseId = extraction.pendingResponseId else {
            if let diagnosticId {
                writeCodexImageDiagnostic(
                    id: diagnosticId,
                    "initial extraction no image responseId=nil \(diagnosticReasonSummary(lastFailureReason))"
                )
            }
            throw IOSImageGenerationError.noImages(lastFailureReason)
        }
        if let diagnosticId {
            writeCodexImageDiagnostic(
                id: diagnosticId,
                "initial extraction pending response=\(diagnosticTokenSummary(responseId)) \(diagnosticReasonSummary(lastFailureReason))"
            )
        }
        guard maxPollAttempts > 0 else {
            throw IOSImageGenerationError.noImages(lastFailureReason)
        }
        return try await pollCodexImageResult(
            responseId: responseId,
            token: token,
            accountId: accountId,
            transport: transport,
            diagnosticId: diagnosticId,
            attempt: 0,
            maxPollAttempts: maxPollAttempts,
            pollDelayNanoseconds: pollDelayNanoseconds,
            lastReason: lastFailureReason
        )
    }

    private func pollCodexImageResult(
        responseId: String,
        token: String,
        accountId: String?,
        transport: any IOSImageGenerationHTTPTransport,
        diagnosticId: String?,
        attempt: Int,
        maxPollAttempts: Int = 6,
        pollDelayNanoseconds: UInt64 = 2_000_000_000,
        lastReason: String?
    ) async throws -> String {
        var latestReason = lastReason
        for pollAttempt in 1...maxPollAttempts {
            try Task.checkCancellation()
            if pollAttempt > 1 {
                try await Task.sleep(nanoseconds: pollDelayNanoseconds)
            }
            guard let url = URL(string: IOSCodexOAuthConstants.codexBackendBaseUrl + "/responses/" + responseId) else {
                throw IOSImageGenerationError.invalidBaseURL
            }
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 60
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("responses=experimental", forHTTPHeaderField: "OpenAI-Beta")
            request.setValue(IOSCodexOAuthConstants.originator, forHTTPHeaderField: "originator")
            if let accountId, !accountId.isEmpty {
                request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
            }
            let (response, data) = try await transport.send(request)
            guard (200...299).contains(response.statusCode) else {
                throw IOSImageGenerationError.httpStatus(response.statusCode, responseBodyPreview(data))
            }
            let extraction = Self.codexImageExtraction(from: data)
            if let image = extraction.images.first {
                if let diagnosticId {
                    writeCodexImageDiagnostic(
                        id: diagnosticId,
                        "attempt \(attempt) poll \(pollAttempt) imageChars=\(image.count)"
                    )
                }
                return image
            }
            latestReason = extraction.failureReason ?? latestReason
            if let diagnosticId {
                writeCodexImageDiagnostic(
                    id: diagnosticId,
                    "attempt \(attempt) poll \(pollAttempt) pending=\(extraction.pendingResponseId != nil) \(diagnosticReasonSummary(latestReason))"
                )
            }
            if extraction.pendingResponseId == nil {
                break
            }
        }
        throw IOSImageGenerationError.noImages(latestReason ?? "response status=in_progress")
    }

    static func codexResponsesRequestBody(for request: IOSImageGenerationRequest, routingModel: String) -> [String: Any] {
        var imageTool: [String: Any] = [
            "type": "image_generation", "size": request.aspectRatio.apiSize,
            "quality": "high", "moderation": "low"
        ]
        // The legacy automatic entry delegates image-model choice to Codex.
        // Explicit GPT Image choices must survive all the way to the wire.
        if request.model != IOSCodexOAuthConstants.imageModelId {
            imageTool["model"] = request.model
        }
        return [
            "model": routingModel,
            "instructions": codexImageRouterInstructions,
            "store": false,
            "stream": true,
            "tool_choice": "required",
            "tools": [imageTool],
            "input": [[
                "role": "user",
                "content": codexInputContent(for: request),
            ]],
        ]
    }

    private static func codexInputContent(for request: IOSImageGenerationRequest) -> [[String: Any]] {
        var content: [[String: Any]] = [[
            "type": "input_text",
            "text": codexPromptText(for: request),
        ]]
        for image in request.references {
            content.append(["type": "input_image", "image_url": image.source])
        }
        return content
    }

    private static func codexPromptText(for request: IOSImageGenerationRequest) -> String {
        let prompt = request.labeledPrompt
        var rewritten = prompt
        let replacements: [(String, String)] = [
            ("The Legend of Zelda", "an original open-world fantasy adventure"),
            ("Legend of Zelda", "an original open-world fantasy adventure"),
            ("Breath of the Wild", "a bright cel-shaded open-world fantasy adventure"),
            ("BOTW", "a bright cel-shaded open-world fantasy adventure"),
            ("Hylian Shield", "a heraldic shield"),
            ("Master Sword", "an ancient longsword"),
            ("Hylian", "elf-eared fantasy"),
            ("Hyrule", "an ancient fantasy kingdom"),
            ("Link", "a young blond adventurer"),
            ("Zelda", "a fantasy kingdom"),
            ("塞尔达传说", "原创开放世界奇幻冒险"),
            ("塞尔达", "奇幻王国"),
            ("旷野之息", "明亮赛璐璐渲染的开放世界奇幻冒险"),
            ("林克", "金发尖耳的年轻冒险者"),
            ("海拉鲁", "古代奇幻王国"),
            ("海利亚盾", "纹章盾牌"),
            ("海利亚", "古代奇幻"),
            ("英杰服", "蓝色冒险服"),
            ("大师剑", "古代长剑"),
        ]
        for (needle, replacement) in replacements where rewritten.localizedStandardContains(needle) {
            rewritten = rewritten.replacingOccurrences(of: needle, with: replacement, options: [.caseInsensitive])
        }
        guard rewritten != prompt else { return prompt }
        return """
        Create an original, non-infringing raster image from this visual brief. Preserve the requested mood, composition, palette, camera angle, and broad fantasy-adventure cues, but do not reproduce exact copyrighted characters, logos, names, costume designs, weapons, shields, or game-specific identifiers.

        Visual brief:
        \(rewritten)
        """
    }

    struct CodexImageExtraction: Equatable {
        var images: [String]
        var failureReason: String?
        var pendingResponseId: String?
    }

    static func codexImageExtraction(from data: Data) -> CodexImageExtraction {
        var results: [String] = []
        var reasons: [String] = []
        var pendingResponseIds: [String] = []
        var eventTypes: [String] = []

        if let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            results.append(contentsOf: codexImageResults(fromJSONObject: root))
            reasons.append(contentsOf: codexImageFailureReasons(fromJSONObject: root))
            pendingResponseIds.append(contentsOf: codexPendingResponseIds(fromJSONObject: root))
            if let type = root["type"] as? String, !type.isEmpty {
                eventTypes.append(type)
            }
        } else if let text = String(data: data, encoding: .utf8) {
            for object in sseJSONObjects(from: text) {
                results.append(contentsOf: codexImageResults(fromJSONObject: object))
                reasons.append(contentsOf: codexImageFailureReasons(fromJSONObject: object))
                pendingResponseIds.append(contentsOf: codexPendingResponseIds(fromJSONObject: object))
                if let type = object["type"] as? String, !type.isEmpty {
                    eventTypes.append(type)
                }
            }
        }

        var seen = Set<String>()
        let images = results.filter { result in
            guard !seen.contains(result) else { return false }
            seen.insert(result)
            return true
        }
        let reason = images.isEmpty ? (reasons.first ?? fallbackCodexImageReason(eventTypes: eventTypes, data: data)) : nil
        return CodexImageExtraction(
            images: images,
            failureReason: reason,
            pendingResponseId: images.isEmpty ? dedupedNonEmpty(pendingResponseIds).first : nil
        )
    }

    private static func codexImageResults(fromJSONObject root: [String: Any]) -> [String] {
        var results: [String] = []

        if let type = root["type"] as? String,
           type.contains("image_generation"),
           let result = root["result"] as? String,
           !result.isEmpty {
            results.append(result)
        }

        if let item = root["item"] as? [String: Any],
           (item["type"] as? String) == "image_generation_call",
           let result = item["result"] as? String,
           !result.isEmpty {
            results.append(result)
        }

        if let response = root["response"] as? [String: Any] {
            results.append(contentsOf: codexImageResults(fromJSONObject: response))
        }

        if let output = root["output"] as? [[String: Any]] {
            results.append(contentsOf: output.compactMap { item -> String? in
                guard (item["type"] as? String) == "image_generation_call",
                      let result = item["result"] as? String,
                      !result.isEmpty else {
                    return nil
                }
                return result
            })
        }

        return results
    }

    private static func codexPendingResponseIds(fromJSONObject root: [String: Any]) -> [String] {
        var ids: [String] = []

        if let status = root["status"] as? String,
           status == "in_progress",
           let id = root["id"] as? String,
           !id.isEmpty {
            ids.append(id)
        }

        if let response = root["response"] as? [String: Any] {
            ids.append(contentsOf: codexPendingResponseIds(fromJSONObject: response))
        }

        return dedupedNonEmpty(ids)
    }

    private static func codexImageFailureReasons(fromJSONObject root: [String: Any]) -> [String] {
        var reasons: [String] = []

        if let error = root["error"] {
            reasons.append(contentsOf: textValues(from: error))
        }
        if let details = root["incomplete_details"] {
            reasons.append(contentsOf: textValues(from: details))
        }

        if let item = root["item"] as? [String: Any] {
            reasons.append(contentsOf: codexImageFailureReasons(fromJSONObject: item))
            if (item["type"] as? String) == "image_generation_call",
               item["result"] == nil,
               let status = item["status"] as? String,
               !status.isEmpty,
               status != "completed" {
                reasons.append("image_generation_call status=\(status)")
            }
        }

        if let response = root["response"] as? [String: Any] {
            reasons.append(contentsOf: codexImageFailureReasons(fromJSONObject: response))
            if let status = response["status"] as? String,
               status != "completed",
               !status.isEmpty {
                reasons.append("response status=\(status)")
            }
        }

        if let output = root["output"] as? [[String: Any]] {
            for item in output {
                reasons.append(contentsOf: codexImageFailureReasons(fromJSONObject: item))
            }
        }

        if let content = root["content"] as? [[String: Any]] {
            for item in content {
                if let refusal = item["refusal"] as? String, !refusal.isEmpty {
                    reasons.append(refusal)
                }
                if let text = item["text"] as? String,
                   (item["type"] as? String) == "output_text",
                   !text.isEmpty {
                    reasons.append(text)
                }
            }
        }

        return dedupedNonEmpty(reasons)
    }

    private static func textValues(from value: Any) -> [String] {
        if let text = value as? String {
            return [text]
        }
        if let object = value as? [String: Any] {
            let keys = ["message", "reason", "detail", "code", "type"]
            return keys.compactMap { key in
                (object[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return []
    }

    private static func fallbackCodexImageReason(eventTypes: [String], data: Data) -> String? {
        let uniqueTypes = dedupedNonEmpty(eventTypes)
        if !uniqueTypes.isEmpty {
            return "Codex SSE 未包含 image_generation_call.result；events=\(uniqueTypes.prefix(8).joined(separator: ","))"
        }
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return text.isEmpty ? nil : String(text.prefix(500))
    }

    private static func dedupedNonEmpty(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { value in
                guard !seen.contains(value) else { return false }
                seen.insert(value)
                return true
            }
    }

    private static func sseJSONObjects(from text: String) -> [[String: Any]] {
        var objects: [[String: Any]] = []
        var dataLines: [String] = []

        func flush() {
            guard !dataLines.isEmpty else { return }
            let payload = dataLines.joined(separator: "\n")
            dataLines.removeAll()
            guard payload != "[DONE]",
                  let data = payload.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return
            }
            objects.append(object)
        }

        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            if line.isEmpty {
                flush()
                continue
            }
            if line.hasPrefix(":") { continue }
            guard line.hasPrefix("data:") else { continue }
            var value = String(line.dropFirst("data:".count))
            if value.hasPrefix(" ") {
                value.removeFirst()
            }
            dataLines.append(value)
        }
        flush()
        return objects
    }

    private static func normalizedBase64(_ value: String) -> String {
        if let comma = value.lastIndex(of: ",") {
            return String(value[value.index(after: comma)...])
        }
        return value
    }

    private struct RawImageItem {
        var base64: String?
        var url: String?
        var mimeType: String
    }

    private func isGoogleNativeImageBaseURL(_ baseURL: String) -> Bool {
        guard let components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = components.host?.lowercased(),
              host == "generativelanguage.googleapis.com" else {
            return false
        }
        let normalizedPath = components.path.lowercased()
        return !normalizedPath.contains("/openai")
    }

    private func googleImageEndpoint(from baseURL: String, model: String, isImagen: Bool) throws -> URL {
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            throw IOSImageGenerationError.invalidBaseURL
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if path.isEmpty {
            path = "/v1beta"
        }
        let normalizedModel = model.hasPrefix("models/") ? String(model.dropFirst("models/".count)) : model
        let action = isImagen ? "predict" : "generateContent"
        components.path = "\(path)/models/\(normalizedModel):\(action)"
        guard let url = components.url else { throw IOSImageGenerationError.invalidBaseURL }
        return url
    }

    private static func inlineDataPart(fromDataURL sourceImageURL: String?) -> [String: String]? {
        guard let raw = sourceImageURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              raw.lowercased().hasPrefix("data:"),
              let commaIndex = raw.firstIndex(of: ",") else {
            return nil
        }
        let header = String(raw[raw.index(raw.startIndex, offsetBy: 5)..<commaIndex])
        let dataPart = String(raw[raw.index(after: commaIndex)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dataPart.isEmpty else { return nil }
        let mimeType = header.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return [
            "mimeType": (mimeType?.isEmpty == false ? mimeType! : "image/png"),
            "data": dataPart
        ]
    }

    private func googleGenerateContentImageItems(from data: Data) throws -> [RawImageItem] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let candidates = object["candidates"] as? [[String: Any]] else {
            throw IOSImageGenerationError.invalidResponse
        }
        var items: [RawImageItem] = []
        for candidate in candidates {
            guard let content = candidate["content"] as? [String: Any],
                  let parts = content["parts"] as? [[String: Any]] else { continue }
            for part in parts {
                let inline = (part["inlineData"] as? [String: Any]) ?? (part["inline_data"] as? [String: Any])
                guard let inline,
                      let base64 = inline["data"] as? String,
                      !base64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                let mime = (inline["mimeType"] as? String) ?? (inline["mime_type"] as? String) ?? "image/png"
                items.append(RawImageItem(base64: base64, url: nil, mimeType: mime))
            }
        }
        return items
    }

    private func googlePredictImageItems(from data: Data) throws -> [RawImageItem] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let predictions = object["predictions"] as? [[String: Any]] else {
            throw IOSImageGenerationError.invalidResponse
        }
        return predictions.compactMap { prediction in
            guard let base64 = prediction["bytesBase64Encoded"] as? String,
                  !base64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let mime = (prediction["mimeType"] as? String) ?? "image/png"
            return RawImageItem(base64: base64, url: nil, mimeType: mime)
        }
    }

    private func imageEndpoint(from baseURL: String) throws -> URL {
        guard var components = URLComponents(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.host != nil else {
            throw IOSImageGenerationError.invalidBaseURL
        }
        var path = components.path
        while path.hasSuffix("/") {
            path.removeLast()
        }
        if !path.hasSuffix("/images/generations") {
            path += "/images/generations"
        }
        components.path = path
        guard let url = components.url else { throw IOSImageGenerationError.invalidBaseURL }
        return url
    }

    private func imageItems(from data: Data) throws -> [RawImageItem] {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawItems = object["data"] as? [[String: Any]] else {
            throw IOSImageGenerationError.invalidResponse
        }
        return rawItems.compactMap { item in
            let base64 = (item["b64_json"] as? String) ?? (item["data"] as? String)
            let url = item["url"] as? String
            let mime = (item["mime_type"] as? String) ?? (item["mimeType"] as? String) ?? "image/png"
            guard base64 != nil || url != nil else { return nil }
            return RawImageItem(base64: base64, url: url, mimeType: mime)
        }
    }

    private func imageData(
        from item: RawImageItem,
        transport: any IOSImageGenerationHTTPTransport
    ) async throws -> Data {
        if let base64 = item.base64 {
            let payload: String
            if let comma = base64.lastIndex(of: ",") {
                payload = String(base64[base64.index(after: comma)...])
            } else {
                payload = base64
            }
            guard let data = Data(base64Encoded: payload) else {
                throw IOSImageGenerationError.invalidImageData
            }
            return data
        }
        if let rawURL = item.url, let url = URL(string: rawURL) {
            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.timeoutInterval = 60
            let (response, data) = try await transport.send(request)
            guard (200...299).contains(response.statusCode) else {
                throw IOSImageGenerationError.httpStatus(response.statusCode, responseBodyPreview(data))
            }
            return data
        }
        throw IOSImageGenerationError.invalidImageData
    }

    private func imageDirectory() throws -> URL {
        let directory = outputDirectory ?? ChatGeneratedImageURL.generatedImageDirectory
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func responseBodyPreview(_ data: Data) -> String {
        let text = String(data: data, encoding: .utf8) ?? ""
        return String(text.prefix(500))
    }

    private static func codexEventSummary(eventName: String?, object: [String: Any]) -> String {
        var parts: [String] = []
        if let eventName, !eventName.isEmpty {
            parts.append("event=\(eventName)")
        }
        if let type = object["type"] as? String, !type.isEmpty {
            parts.append("type=\(type)")
        }
        if let status = object["status"] as? String, !status.isEmpty {
            parts.append("status=\(status)")
        }
        if let item = object["item"] as? [String: Any] {
            parts.append("item=\(codexOutputItemSummary(item))")
        }
        if let response = object["response"] as? [String: Any] {
            parts.append("response=\(codexResponseSummary(response))")
        }
        if let output = object["output"] as? [[String: Any]] {
            parts.append("output=\(codexOutputSummary(output))")
        }
        if let error = object["error"] {
            parts.append("error=\(codexValueShape(error))")
        }
        return parts.isEmpty ? "shape=unknown" : parts.joined(separator: " ")
    }

    private static func codexResponseSummary(_ response: [String: Any]) -> String {
        var parts: [String] = []
        if let status = response["status"] as? String, !status.isEmpty {
            parts.append("status:\(status)")
        }
        if let output = response["output"] as? [[String: Any]] {
            parts.append("output:\(codexOutputSummary(output))")
        }
        if let error = response["error"] {
            parts.append("error:\(codexValueShape(error))")
        }
        return parts.isEmpty ? "{}" : "{\(parts.joined(separator: ","))}"
    }

    private static func codexOutputSummary(_ output: [[String: Any]]) -> String {
        guard !output.isEmpty else { return "[]" }
        let items = output.prefix(8).map(codexOutputItemSummary).joined(separator: ";")
        let suffix = output.count > 8 ? ";+\(output.count - 8)" : ""
        return "[\(items)\(suffix)]"
    }

    private static func codexOutputItemSummary(_ item: [String: Any]) -> String {
        var parts: [String] = []
        if let type = item["type"] as? String, !type.isEmpty {
            parts.append(type)
        }
        if let status = item["status"] as? String, !status.isEmpty {
            parts.append("status:\(status)")
        }
        if let result = item["result"] as? String {
            parts.append("resultChars:\(result.count)")
        }
        if let content = item["content"] as? [[String: Any]] {
            let contentTypes = content.compactMap { $0["type"] as? String }.joined(separator: "|")
            parts.append("content:\(contentTypes.isEmpty ? "\(content.count)" : contentTypes)")
        }
        if let error = item["error"] {
            parts.append("error:\(codexValueShape(error))")
        }
        return parts.isEmpty ? "{}" : parts.joined(separator: ",")
    }

    private static func codexValueShape(_ value: Any) -> String {
        if let text = value as? String {
            return "stringChars:\(text.count)"
        }
        if let object = value as? [String: Any] {
            let keys = object.keys.sorted().prefix(8).joined(separator: "|")
            return "objectKeys:\(keys)"
        }
        if let array = value as? [Any] {
            return "arrayCount:\(array.count)"
        }
        return String(describing: type(of: value))
    }

    private func writeCodexImageDiagnostic(id: String, _ message: String) {
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "\(timestamp) [\(id)] \(message)\n"
        guard let data = line.data(using: .utf8),
              let cacheDirectory = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return
        }
        let url = cacheDirectory.appendingPathComponent("codex-image-debug.log", isDirectory: false)
        rotateCodexImageDiagnosticIfNeeded(at: url)
        if fileManager.fileExists(atPath: url.path),
           let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url, options: [.atomic])
        }
    }

    private func diagnosticDescription(for error: Error) -> String {
        if let imageError = error as? IOSImageGenerationError {
            switch imageError {
            case .httpStatus(let status, let body):
                return "IOSImageGenerationError.httpStatus status=\(status) \(diagnosticReasonSummary(body))"
            case .noImages(let reason):
                return "IOSImageGenerationError.noImages \(diagnosticReasonSummary(reason))"
            case .missingPrompt:
                return "IOSImageGenerationError.missingPrompt"
            case .missingAPIKey:
                return "IOSImageGenerationError.missingAPIKey"
            case .missingModel:
                return "IOSImageGenerationError.missingModel"
            case .invalidOptions: return "IOSImageGenerationError.invalidOptions"
            case .invalidBaseURL:
                return "IOSImageGenerationError.invalidBaseURL"
            case .bailianWorkspaceRequired:
                return "IOSImageGenerationError.bailianWorkspaceRequired"
            case .invalidResponse:
                return "IOSImageGenerationError.invalidResponse"
            case .invalidImageData:
                return "IOSImageGenerationError.invalidImageData"
            }
        }
        let nsError = error as NSError
        return "\(nsError.domain)#\(nsError.code)"
    }

    private func diagnosticReasonSummary(_ raw: String?) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return "reason=nil"
        }
        let hash = Self.diagnosticHash(trimmed)
        let hint = Self.safeDiagnosticHint(in: trimmed).map { " hint=\($0)" } ?? ""
        return "reasonChars=\(trimmed.count) reasonHash=\(hash)\(hint)"
    }

    private func diagnosticTokenSummary(_ raw: String) -> String {
        "chars=\(raw.count) hash=\(Self.diagnosticHash(raw))"
    }

    private func rotateCodexImageDiagnosticIfNeeded(at url: URL) {
        let maxBytes: UInt64 = 256 * 1024
        guard let attributes = try? fileManager.attributesOfItem(atPath: url.path),
              let size = attributes[.size] as? NSNumber,
              size.uint64Value > maxBytes else {
            return
        }
        try? fileManager.removeItem(at: url)
    }

    private static func diagnosticHash(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    private static func safeDiagnosticHint(in raw: String) -> String? {
        let lower = raw.lowercased()
        let hints = [
            "unsupported_country_region_territory",
            "rate_limit",
            "invalid_api_key",
            "unauthorized",
            "timeout",
            "timed out",
            "policy",
            "refused",
            "in_progress",
            "failed",
        ]
        return hints.first { lower.contains($0) }
    }

    private nonisolated static func referenceImage(_ raw: String, directory: URL?) async throws -> String {
        let limit = 10 * 1024 * 1024
        let invalid = IOSImageGenerationError.invalidImageData
        if raw.hasPrefix("data:") {
            guard let comma = raw.firstIndex(of: ","),
                  raw[..<comma].range(of: #"^data:image/[a-zA-Z0-9.+-]+;base64$"#, options: .regularExpression) != nil
            else { throw invalid }
            let payload = raw[raw.index(after: comma)...]
            guard payload.utf8.count <= ((limit + 2) / 3) * 4,
                  let bytes = Data(base64Encoded: String(payload)), !bytes.isEmpty, bytes.count <= limit
            else { throw invalid }
            return raw
        }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased() else { throw invalid }
        if scheme == "https" {
            do { return try IOSPublicURLPolicy.allowedPublicHTTPURL(from: raw).absoluteString }
            catch { throw invalid }
        }
        #if os(iOS)
        if IOSConversationBlobResolver.isBlobURL(raw) {
            guard let file = IOSConversationBlobResolver.resolvedFileURL(from: raw),
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
                  IOSConversationBlobResolver.mimeType(for: raw)?.hasPrefix("image/") == true,
                  let dataURL = IOSConversationBlobResolver.hydrateBlobURLToDataURL(raw) else { throw invalid }
            return dataURL
        }
        #elseif os(macOS)
        if scheme == "amber-blob" {
            guard let file = DesktopConversationBlobResolver.resolvedFileURL(from: raw),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= limit,
                  let bytes = try? Data(contentsOf: file), bytes.count <= limit,
                  SHA256.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() == file.deletingPathExtension().lastPathComponent,
                  let mime = imageMime(bytes) else { throw invalid }
            return "data:\(mime);base64,\(bytes.base64EncodedString())"
        }
        #endif
        guard scheme == ChatGeneratedImageURL.scheme || (url.isFileURL && url.host?.isEmpty != false),
              url.query == nil, url.fragment == nil,
              let file = resolvedImageURL(from: raw), file.isFileURL else { throw invalid }
        let root = directory ?? ChatGeneratedImageURL.generatedImageDirectory
        guard file.resolvingSymlinksInPath().deletingLastPathComponent().path == root.resolvingSymlinksInPath().path,
              let info = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
              info.isRegularFile == true, info.isSymbolicLink != true, let size = info.fileSize, size <= limit,
              let bytes = try? Data(contentsOf: file, options: .mappedIfSafe), bytes.count <= limit,
              let mime = imageMime(bytes) else { throw invalid }
        return "data:\(mime);base64,\(bytes.base64EncodedString())"
    }

    private func normalizedReferences(_ references: [IOSImageReference], limit: Int) async throws -> [IOSImageReference] {
        guard references.count <= limit else {
            throw IOSImageGenerationError.invalidOptions("当前模型最多支持 \(limit) 张参考图，请减少后重试。")
        }
        var result = [IOSImageReference]()
        for ref in references {
            try Task.checkCancellation()
            let url = try await Self.referenceImage(ref.source, directory: outputDirectory)
            result.append(.init(source: url, label: ref.label))
        }
        return result
    }

    private nonisolated static func imageMime(_ bytes: Data) -> String? {
        guard let image = CGImageSourceCreateWithData(bytes as CFData, nil), CGImageSourceGetCount(image) > 0,
              let type = CGImageSourceGetType(image), let mime = UTType(type as String)?.preferredMIMEType,
              mime.hasPrefix("image/") else { return nil }
        return mime
    }

    private func fileExtension(for mimeType: String) -> String {
        let lower = mimeType.lowercased()
        if lower.contains("jpeg") || lower.contains("jpg") { return "jpg" }
        if lower.contains("webp") { return "webp" }
        return "png"
    }

    private func jsonObject(_ string: String) -> [String: Any] {
        guard let data = string.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return [:]
        }
        return object
    }

    private func jsonString(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]),
              let string = String(data: data, encoding: .utf8) else {
            return "{}"
        }
        return string
    }

    private func intValue(_ value: Any?) -> Int? {
        if let value = value as? Int { return value }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String { return Int(value) }
        return nil
    }

    private static func nowMillis() -> Int64 {
        Int64(Date().timeIntervalSince1970 * 1_000)
    }
}
