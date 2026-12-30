import XCTest
@testable import iosApp

// 生图重构后:独立的 IOSImageGenerationSettingsStore 已移除,apiKey/baseURL 由调用方
// (从「辅助任务 → 生图模型」所属 provider 解析后)直接传入 generate(...)。本测试对齐
// 当前 API:generate(request:apiKey:baseURL:transport:) 与 toolRequest(from:modelId:)。
@MainActor
final class IOSImageGenerationRepositoryTests: XCTestCase {
    private var generatedPaths: [String] = []

    override func tearDown() async throws {
        for path in generatedPaths {
            try? FileManager.default.removeItem(atPath: path)
        }
        generatedPaths = []
    }

    func testMultiReferenceRoutingAndReceipts() async throws {
        let repo = IOSImageGenerationRepository(historyStore: isolatedHistory())
        let input = #"{"prompt":"compose","reference_images":[{"url":"https://example.org/a.jpg","role":"主角"},{"source":"data:image/jpeg;base64,QUJD","description":"背景"}],"aspect_ratio":"16:9","resolution":"4K"}"#
        let request = try repo.toolRequest(from: input, modelId: "qwen-image-3.5")
        let transport = MockImageTransport(responses: [.json(#"{"data":[{"b64_json":"QUJD"}]}"#)])
        let record = try await repo.generate(request: request, apiKey: "test", baseURL: "https://example.org/v1", transport: transport)
        generatedPaths += record.files.map(\.path)
        let body = try jsonObject(XCTUnwrap(transport.requests.first?.httpBody))
        XCTAssertEqual(body["image"] as? [String], request.references.map(\.source))
        XCTAssertEqual(body["size"] as? String, "2048x1152")
        XCTAssertTrue((body["prompt"] as? String)?.contains("[参考图2: 背景]") == true)
        let receipt = try jsonObject(Data(repo.toolResultJSON(record: record).utf8))
        XCTAssertEqual(receipt["actual_resolution"] as? String, "2K")
        XCTAssertEqual(receipt["actual_size"] as? String, "2048x1152")
        XCTAssertEqual(receipt["actual_aspect_ratio"] as? String, "16:9")
        XCTAssertEqual(receipt["actual_model"] as? String, request.model)
        let codex = IOSImageGenerationRepository.codexResponsesRequestBody(for: request, routingModel: "route")
        let content = (codex["input"] as? [[String:Any]])?.first?["content"] as? [[String:Any]]
        XCTAssertEqual(content?.compactMap { $0["image_url"] as? String }, request.references.map(\.source))
        var extra = request
        extra.model = "qwen-image-3.0-pro"
        extra.referenceImages += request.referenceImages
        do { _ = try await repo.generate(request: extra, apiKey: "test", baseURL: "https://example.org/v1", transport: transport); XCTFail() }
        catch IOSImageGenerationError.invalidOptions {}
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testNanoBananaNativeConfigAndLabeledReferences() async throws {
        let repo = IOSImageGenerationRepository(historyStore: isolatedHistory())
        let input = #"{"prompt":"compose","reference_images":[{"source":"data:image/jpeg;base64,QUJD","label":"主角"},"https://example.org/a.png"],"aspect_ratio":"4:3","resolution":"2K"}"#
        let request = try repo.toolRequest(from: input, modelId: "gemini-nano-banana-3")
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        let transport = MockImageTransport(responses: [
            .init(status: 200, headers: [:], body: try XCTUnwrap(Data(base64Encoded: png))),
            .json(#"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"QUJD"}}]}}]}"#)
        ])
        let record = try await repo.generate(request: request, apiKey: "test", baseURL: "https://generativelanguage.googleapis.com/v1beta", transport: transport)
        generatedPaths += record.files.map(\.path)
        XCTAssertNil(transport.requests.first?.value(forHTTPHeaderField: "x-goog-api-key"))
        let body = try jsonObject(XCTUnwrap(transport.requests.last?.httpBody))
        let config = try XCTUnwrap(body["generationConfig"] as? [String:Any])
        XCTAssertEqual(config["imageConfig"] as? [String:String], ["aspectRatio":"4:3", "imageSize":"2K"])
        let parts = try XCTUnwrap((body["contents"] as? [[String:Any]])?.first?["parts"] as? [[String:Any]])
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts[1]["text"] as? String, "[Reference 1: 主角]")
        XCTAssertEqual(parts.compactMap { ($0["inlineData"] as? [String:String])?["data"] }, ["QUJD",png])
        var many = request
        many.referenceImages = Array(repeating: request.referenceImages[0], count: 15)
        do { _ = try await repo.generate(request: many, apiKey: "test", baseURL: "https://generativelanguage.googleapis.com/v1beta", transport: transport); XCTFail() }
        catch IOSImageGenerationError.invalidOptions {}
        XCTAssertEqual(transport.requests.count, 2)
    }

    func testNewModelIDsAndExactSelection() throws {
        for id in ["google/gemini-nano-banana-2.1", "gemini-nano-banana-3", "gemini-3-pro-image-preview"] {
            XCTAssertTrue(providerModelIDLooksLikeImage(id))
        }
        let model = ImageModelChoice(id: "google/gemini-nano-banana-3", name: "Nano Banana 3", baseURL: "https://example.org", key: "fixture")
        XCTAssertEqual(try ImageModelChoice.select("Nano Banana 3", from: [model]).id, model.id)
        XCTAssertThrowsError(try ImageModelChoice.select("other/gemini-nano-banana-3", from: [model]))
        XCTAssertThrowsError(try ImageModelChoice.select("missing", from: [model])) { error in
            XCTAssertTrue(error.localizedDescription.contains(model.id))
            XCTAssertFalse(error.localizedDescription.contains(model.key))
        }
        XCTAssertThrowsError(try ImageModelChoice.select(model.id, from: [model,model]))
    }

    func testQwenLegacyHostsExplainWorkspaceBeforeSending() async throws {
        let repository = IOSImageGenerationRepository(historyStore: isolatedHistory())
        let transport = MockImageTransport(responses: [])
        for host in ["dashscope.aliyuncs.com", "DASHSCOPE-INTL.aliyuncs.com"] {
            let request = IOSImageGenerationRequest(prompt: "lamp", model: "dashscope/qwen-image-3.5",
                aspectRatio: .square, count: 1, style: "", source: "test")
            do {
                _ = try await repository.generate(request: request, apiKey: "fixture",
                    baseURL: "https://\(host)/compatible-mode/v1", transport: transport)
                XCTFail("Expected workspace guidance")
            } catch IOSImageGenerationError.bailianWorkspaceRequired {}
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testQwenReferenceFieldAndTextOnlyCompatibility() async throws {
        let repository = IOSImageGenerationRepository(historyStore: isolatedHistory())
        let https = "https://example.test/source.png?sig=abc"
        let data = "data:image/png;base64,QUJD"
        let bailian = "https://ws.cn-beijing.maas.aliyuncs.com/compatible-mode/v1"
        let proxy = "https://proxy.example.test/v1"
        for (model, base, source, expected) in [
            ("qwen-image-3.5", bailian, nil, nil),
            ("qwen-image-3.0-pro", bailian, "", nil),
            ("qwen-image-2.1-pro", bailian, "  ", nil),
            ("qwen-image-2.1-turbo", proxy, https, https),
            ("moonshot/qwen-image-3.5", proxy, https, https),
            ("dashscope/qwen-image-3.0", proxy, data, data),
            ("alias", bailian, data, data),
            ("gpt-image-2", proxy, data, nil),
            ("alias", "https://aliyuncs.com.example.test/v1", https, nil)
        ] as [(String, String, String?, String?)] {
            let transport = MockImageTransport(responses: [.json(#"{"data":[{"b64_json":"QUJD"}]}"#)])
            let request = IOSImageGenerationRequest(prompt: "edit", model: model, aspectRatio: .portrait,
                count: 1, style: "", source: "test", sourceImageURL: source)
            let record = try await repository.generate(request: request, apiKey: "fixture", baseURL: base, transport: transport)
            generatedPaths += record.files.map(\.path)
            let sent = try XCTUnwrap(transport.requests.first)
            let body = try jsonObject(try XCTUnwrap(sent.httpBody))
            let edit = model == "gpt-image-2" || (model == "alias" && base != bailian)
            XCTAssertEqual(sent.url?.absoluteString, base + (edit ? "/images/edits" : "/images/generations"))
            if edit { XCTAssertEqual((body["images"] as? [[String:String]])?.first?["image_url"], source) }
            XCTAssertEqual(body["model"] as? String, model)
            XCTAssertEqual(body["size"] as? String, "1024x1536")
            XCTAssertEqual(body["image"] as? String, expected)
            if expected == nil { XCTAssertNil(body["image"]) }
        }
    }

    func testPrivateHTTPSReferencesFailBeforeProviderOrCodexLogin() async throws {
        let repo = IOSImageGenerationRepository(historyStore: isolatedHistory())
        let transport = MockImageTransport(responses: [])
        for host in ["127.0.0.1", "10.1.2.3", "192.168.1.1", "172.16.1.2", "169.254.1.1", "printer.local",
                     "[::1]", "[fd00::1]", "[fe80::1]", "[::ffff:127.0.0.1]"] {
            let input = #"{"prompt":"edit","reference_images":["https://example.org/a","https://\#(host)/b"]}"#
            for route in ["gpt-image-2", "qwen-image-3.5", "codex"] {
                let request = try repo.toolRequest(from: input, modelId: route == "codex" ? "gpt-image-2" : route)
                do {
                    if route == "codex" {
                        _ = try await repo.generateViaCodex(request: request, providerId: UUID().uuidString, transport: transport)
                    } else {
                        _ = try await repo.generate(request: request, apiKey: "fixture", baseURL: "https://proxy.test/v1", transport: transport)
                    }
                    XCTFail("Expected rejection for \(route) \(host)")
                } catch IOSImageGenerationError.invalidImageData {}
            }
        }
        XCTAssertTrue(transport.requests.isEmpty)
    }

    func testQwenLocalReferenceAndInvalidSourcesStopBeforeUpload() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appendingPathComponent("source.png")
        let png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
        try XCTUnwrap(Data(base64Encoded: png)).write(to: file)
        let repo = IOSImageGenerationRepository(historyStore: isolatedHistory(), outputDirectory: root)
        let transport = MockImageTransport(responses: [.json(#"{"data":[{"b64_json":"QUJD"}]}"#)])
        let base = "https://proxy.example.test/v1"
        func edit(_ source: String) async throws {
            let input = try JSONSerialization.data(withJSONObject: ["prompt":"edit", "source_image_url":source])
            let request = try repo.toolRequest(from: String(decoding: input, as: UTF8.self), modelId: "qwen-image-3.5", baseURL: base)
            _ = try await repo.generate(request: request, apiKey: "fixture", baseURL: base, transport: transport)
        }
        try await edit(file.absoluteString)
        let body = try jsonObject(try XCTUnwrap(transport.requests.first?.httpBody))
        XCTAssertEqual(body["image"] as? String, "data:image/png;base64," + png)
        XCTAssertEqual(body["size"] as? String, "1024x1024")
        let link = root.appendingPathComponent("link.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let large = root.appendingPathComponent("large.png")
        try Data(count: 10 * 1024 * 1024 + 1).write(to: large)
        for source in ["http://example.test/a.png", "data:text/plain;base64,QUJD", "data:image/jpeg;base64,!",
                       link.absoluteString, large.absoluteString, "file:///etc/hosts"] {
            do { try await edit(source); XCTFail("Expected rejection") }
            catch IOSImageGenerationError.invalidImageData {}
        }
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testGenerateSavesBase64ImagesAndHistory() async throws {
        let history = isolatedHistory()
        let repository = IOSImageGenerationRepository(historyStore: history)
        let transport = MockImageTransport(responses: [
            .json(#"{"data":[{"b64_json":"aGVsbG8taW1hZ2U=","mime_type":"image/png"}]}"#)
        ])

        let record = try await repository.generate(
            request: IOSImageGenerationRequest(
                prompt: "A small amber lamp",
                model: "gpt-image-test",
                aspectRatio: .landscape,
                count: 2,
                style: "watercolor",
                source: "test"
            ),
            apiKey: "image-key",
            baseURL: "https://api.example.com/v1",
            transport: transport
        )
        generatedPaths = record.files.map(\.path)

        let request = try XCTUnwrap(transport.requests.first)
        let body = try jsonObject(try XCTUnwrap(request.httpBody))

        XCTAssertEqual(request.url?.absoluteString, "https://api.example.com/v1/images/generations")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer image-key")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        XCTAssertEqual(body["model"] as? String, "gpt-image-test")
        XCTAssertEqual(body["n"] as? Int, 2)
        XCTAssertEqual(body["size"] as? String, "1536x1024")
        XCTAssertTrue((body["prompt"] as? String)?.contains("Style: watercolor") == true)
        XCTAssertEqual(record.files.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(record.files.first?.path)))
        XCTAssertEqual(history.records.first?.id, record.id)
    }

    func testGenerateRemovesEarlierFilesWhenALaterImageFails() async throws {
        let history = isolatedHistory()
        let repository = IOSImageGenerationRepository(historyStore: history)
        let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("image-generation", isDirectory: true)
        let before = Set((try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? [])
        let transport = MockImageTransport(responses: [
            .json(#"{"data":[{"b64_json":"aGVsbG8taW1hZ2U="},{"b64_json":"%%%bad%%%"}]}"#)
        ])

        do {
            _ = try await repository.generate(
                request: IOSImageGenerationRequest(
                    prompt: "Two images",
                    model: "gpt-image-test",
                    aspectRatio: .square,
                    count: 2,
                    style: "",
                    source: "test"
                ),
                apiKey: "image-key",
                baseURL: "https://api.example.com/v1",
                transport: transport
            )
            XCTFail("Expected invalid image data")
        } catch {
            XCTAssertEqual(error as? IOSImageGenerationError, .invalidImageData)
        }

        let after = Set((try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        )) ?? [])
        XCTAssertEqual(after, before, "A failed multi-image generation must not orphan earlier files.")
        XCTAssertTrue(history.records.isEmpty)
    }

    func testMissingAPIKeyFailsBeforeNetwork() async {
        let repository = IOSImageGenerationRepository(historyStore: isolatedHistory())
        let transport = MockImageTransport(responses: [])

        do {
            _ = try await repository.generate(
                request: IOSImageGenerationRequest(
                    prompt: "A cat",
                    model: "gpt-image-test",
                    aspectRatio: .square,
                    count: 1,
                    style: "",
                    source: "test"
                ),
                apiKey: "",
                baseURL: "https://api.example.com/v1",
                transport: transport
            )
            XCTFail("Expected missing API key")
        } catch {
            XCTAssertEqual(error as? IOSImageGenerationError, .missingAPIKey)
            XCTAssertTrue(transport.requests.isEmpty)
        }
    }

    func testToolRequestParsesAspectCountAndStyle() throws {
        let request = try IOSImageGenerationRepository(historyStore: isolatedHistory()).toolRequest(
            from: #"{"prompt":"City at night","aspect_ratio":"9:16","count":12,"style":"cinematic"}"#,
            modelId: "gpt-image-test"
        )

        XCTAssertEqual(request.prompt, "City at night")
        XCTAssertEqual(request.model, "gpt-image-test")
        XCTAssertEqual(request.aspectRatio, .portrait)
        XCTAssertEqual(request.count, 4)
        XCTAssertEqual(request.style, "cinematic")
        XCTAssertEqual(request.source, "chat")
    }

    func testToolRequestParsesSourceImageURL() throws {
        let request = try IOSImageGenerationRepository(historyStore: isolatedHistory()).toolRequest(
            from: #"{"prompt":"Make it snowy","source_image_url":"data:image/png;base64,QUJD"}"#,
            modelId: "gpt-image-test"
        )

        XCTAssertEqual(request.prompt, "Make it snowy")
        XCTAssertEqual(request.sourceImageURL, "data:image/png;base64,QUJD")
    }

    func testCodexResponsesRequestBodyUsesCodexImageToolShape() throws {
        let body = IOSImageGenerationRepository.codexResponsesRequestBody(for: IOSImageGenerationRequest(
            prompt: "A cat",
            model: IOSCodexOAuthConstants.imageModelId,
            aspectRatio: .portrait,
            count: 4,
            style: "ink",
            source: "test"
        ), routingModel: "gpt-6-astra")

        XCTAssertEqual(body["model"] as? String, "gpt-6-astra")
        let instructions = try XCTUnwrap(body["instructions"] as? String)
        XCTAssertTrue(instructions.contains("image_generation"))
        XCTAssertTrue(instructions.contains("fan art"))
        XCTAssertEqual(body["store"] as? Bool, false)
        XCTAssertEqual(body["stream"] as? Bool, true)
        XCTAssertEqual(body["tool_choice"] as? String, "required")

        let tools = try XCTUnwrap(body["tools"] as? [[String: Any]])
        let tool = try XCTUnwrap(tools.first)
        XCTAssertEqual(tool["type"] as? String, "image_generation")
        XCTAssertEqual(tool["size"] as? String, "1024x1536")
        XCTAssertEqual(tool["quality"] as? String, "high")
        XCTAssertEqual(tool["moderation"] as? String, "low")
        XCTAssertNil(tool["model"])

        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        let firstInput = try XCTUnwrap(input.first)
        XCTAssertEqual(firstInput["role"] as? String, "user")
        let content = try XCTUnwrap(firstInput["content"] as? [[String: Any]])
        XCTAssertEqual(content.first?["type"] as? String, "input_text")
        XCTAssertEqual(content.first?["text"] as? String, "A cat\nStyle: ink")
    }

    func testCodexResponsesRequestBodyIncludesSourceImageForEdits() throws {
        let body = IOSImageGenerationRepository.codexResponsesRequestBody(for: IOSImageGenerationRequest(
            prompt: "Make the sky orange",
            model: IOSCodexOAuthConstants.imageModelId,
            aspectRatio: .square,
            count: 1,
            style: "",
            source: "test",
            sourceImageURL: "data:image/png;base64,QUJD"
        ), routingModel: "gpt-6-astra")

        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        let firstInput = try XCTUnwrap(input.first)
        let content = try XCTUnwrap(firstInput["content"] as? [[String: Any]])

        XCTAssertEqual(content.count, 2)
        XCTAssertEqual(content[0]["type"] as? String, "input_text")
        XCTAssertEqual(content[0]["text"] as? String, "Make the sky orange")
        XCTAssertEqual(content[1]["type"] as? String, "input_image")
        XCTAssertEqual(content[1]["image_url"] as? String, "data:image/png;base64,QUJD")
    }

    func testCodexResponsesRequestBodyRewritesZeldaMarkersForOriginalImage() throws {
        let body = IOSImageGenerationRepository.codexResponsesRequestBody(for: IOSImageGenerationRequest(
            prompt: "A heroic young Hylian adventurer like Link from The Legend of Zelda in Breath of the Wild style",
            model: IOSCodexOAuthConstants.imageModelId,
            aspectRatio: .landscape,
            count: 1,
            style: "",
            source: "test"
        ), routingModel: "gpt-6-astra")

        let input = try XCTUnwrap(body["input"] as? [[String: Any]])
        let firstInput = try XCTUnwrap(input.first)
        let content = try XCTUnwrap(firstInput["content"] as? [[String: Any]])
        let text = try XCTUnwrap(content.first?["text"] as? String)
        XCTAssertTrue(text.contains("original"))
        XCTAssertFalse(text.contains("Hylian"))
        XCTAssertFalse(text.contains("Link"))
        XCTAssertFalse(text.contains("The Legend of Zelda"))
        XCTAssertFalse(text.contains("Breath of the Wild"))
    }

    func testCodexRequestPreservesExplicitGPTImageChoice() throws {
        for model in ["gpt-image-2.5-sunburst", "gpt-image-2.5-flare", "gpt-image-2"] {
            let request = IOSImageGenerationRequest(prompt: "A blue circle", model: model,
                aspectRatio: .square, count: 1, style: "", source: "test")
            let body = IOSImageGenerationRepository.codexResponsesRequestBody(for: request, routingModel: "gpt-5.6-sol")
            XCTAssertEqual(body["model"] as? String, "gpt-5.6-sol")
            let tool = try XCTUnwrap((body["tools"] as? [[String: Any]])?.first)
            XCTAssertEqual(tool["model"] as? String, model)
            XCTAssertEqual(tool["type"] as? String, "image_generation")
        }
    }

    func testCodexImageExtractionParsesSSEOutputItemDone() {
        let sse = """
        event: response.output_item.done
        data: {"type":"response.output_item.done","item":{"type":"image_generation_call","id":"ig_1","status":"completed","result":"data:image/png;base64,QUJD"}}

        data: [DONE]

        """

        let extraction = IOSImageGenerationRepository.codexImageExtraction(from: Data(sse.utf8))

        XCTAssertEqual(extraction.images, ["data:image/png;base64,QUJD"])
        XCTAssertNil(extraction.failureReason)
    }

    func testCodexImageExtractionKeepsFailureReasonWhenNoImageResult() {
        let sse = """
        event: response.completed
        data: {"type":"response.completed","response":{"status":"failed","error":{"message":"Image generation refused by backend"}}}

        data: [DONE]

        """

        let extraction = IOSImageGenerationRepository.codexImageExtraction(from: Data(sse.utf8))

        XCTAssertTrue(extraction.images.isEmpty)
        XCTAssertEqual(extraction.failureReason, "Image generation refused by backend")
    }

    func testCodexImageResultResolvesStreamingOutputItemDone() async throws {
        let stream = AsyncThrowingStream<IOSImageGenerationSSEEvent, Error> { continuation in
            continuation.yield(IOSImageGenerationSSEEvent(
                event: "response.output_item.done",
                data: #"{"type":"response.output_item.done","item":{"type":"image_generation_call","id":"ig_1","status":"completed","result":"data:image/png;base64,QUJD"}}"#
            ))
            continuation.yield(IOSImageGenerationSSEEvent(event: nil, data: "[DONE]"))
            continuation.finish()
        }
        let repository = IOSImageGenerationRepository(historyStore: isolatedHistory())

        let image = try await repository.resolveCodexImageResult(fromEvents: stream)

        XCTAssertEqual(image, "data:image/png;base64,QUJD")
    }

    func testStreamEventsPreservesNonSSERawBody() async throws {
        let transport = MockImageTransport(responses: [
            .json(#"{"detail":"Not Found"}"#, status: 404)
        ])
        let request = URLRequest(url: URL(string: "https://example.com/responses")!)

        let (response, stream) = try await transport.streamEvents(request)
        var payloads: [String] = []
        for try await event in stream {
            payloads.append(event.data)
        }

        XCTAssertEqual(response.statusCode, 404)
        XCTAssertEqual(payloads, [#"{"detail":"Not Found"}"#])
    }

    func testCodexImageResultPollsInProgressResponse() async throws {
        let initial = """
        event: response.completed
        data: {"type":"response.completed","response":{"id":"resp_123","status":"in_progress"}}

        data: [DONE]

        """
        let transport = MockImageTransport(responses: [
            .json(#"{"id":"resp_123","status":"completed","output":[{"type":"image_generation_call","result":"data:image/png;base64,QUJD"}]}"#)
        ])
        let repository = IOSImageGenerationRepository(historyStore: isolatedHistory())

        let image = try await repository.resolveCodexImageResult(
            from: Data(initial.utf8),
            token: "codex-token",
            accountId: "account-1",
            transport: transport,
            maxPollAttempts: 1,
            pollDelayNanoseconds: 0
        )

        XCTAssertEqual(image, "data:image/png;base64,QUJD")
        XCTAssertEqual(transport.requests.count, 1)
        XCTAssertEqual(transport.requests.first?.url?.absoluteString, "https://chatgpt.com/backend-api/codex/responses/resp_123")
        XCTAssertEqual(transport.requests.first?.value(forHTTPHeaderField: "Authorization"), "Bearer codex-token")
    }

    func testToolResultJSONIncludesChatImageURLs() throws {
        let record = IOSImageGenerationRecord(
            id: "record-1",
            prompt: "Prompt",
            model: "gpt-image-test",
            aspectRatio: .square,
            count: 1,
            style: "",
            source: "chat",
            files: [IOSGeneratedImageFile(id: "file-1", path: "/tmp/image.png", mimeType: "image/png")],
            createdAt: 1
        )

        let text = IOSImageGenerationRepository(historyStore: isolatedHistory()).toolResultJSON(record: record)
        let payload = try XCTUnwrap(jsonObject(text.data(using: .utf8)!))

        XCTAssertEqual(payload["status"] as? String, "ok")
        XCTAssertEqual(payload["source"] as? String, "generate_image")
        let files = try XCTUnwrap(payload["files"] as? [[String: Any]])
        let file = try XCTUnwrap(files.first)
        XCTAssertEqual(file["url"] as? String, "amber-image-generation://image-generation/image.png")
        XCTAssertEqual(file["mime_type"] as? String, "image/png")
    }

    func testGenerateRoutesGoogleGeminiAndImagenToNativeEndpoints() async throws {
        let history = isolatedHistory()
        let repository = IOSImageGenerationRepository(historyStore: history)

        let geminiTransport = MockImageTransport(responses: [
            .json(#"{"candidates":[{"content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"aGVsbG8tZ2VtaW5p"}}]}}]}"#)
        ])
        let geminiRecord = try await repository.generate(
            request: IOSImageGenerationRequest(
                prompt: "Warm amber fox portrait",
                model: "gemini-3.1-flash-image-preview",
                aspectRatio: .square,
                count: 1,
                style: "illustration",
                source: "persona_studio",
                sourceImageURL: "data:image/jpeg;base64,QUJD"
            ),
            apiKey: "gemini-key",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            transport: geminiTransport
        )
        generatedPaths.append(contentsOf: geminiRecord.files.map(\.path))

        let geminiRequest = try XCTUnwrap(geminiTransport.requests.first)
        XCTAssertEqual(
            geminiRequest.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-3.1-flash-image-preview:generateContent"
        )
        XCTAssertEqual(geminiRequest.value(forHTTPHeaderField: "x-goog-api-key"), "gemini-key")
        XCTAssertNil(geminiRequest.value(forHTTPHeaderField: "Authorization"))
        let geminiBody = try jsonObject(try XCTUnwrap(geminiRequest.httpBody))
        let genConfig = try XCTUnwrap(geminiBody["generationConfig"] as? [String: Any])
        XCTAssertEqual(genConfig["responseModalities"] as? [String], ["TEXT", "IMAGE"])
        let contents = try XCTUnwrap(geminiBody["contents"] as? [[String: Any]])
        let parts = try XCTUnwrap(contents.first?["parts"] as? [[String: Any]])
        XCTAssertEqual(parts.count, 2)
        let inlineData = try XCTUnwrap(parts.last?["inlineData"] as? [String: String])
        XCTAssertEqual(inlineData["mimeType"], "image/jpeg")
        XCTAssertEqual(inlineData["data"], "QUJD")
        XCTAssertEqual(geminiRecord.files.count, 1)

        let imagenTransport = MockImageTransport(responses: [
            .json(#"{"predictions":[{"bytesBase64Encoded":"aGVsbG8taW1hZ2Vu","mimeType":"image/png"}]}"#)
        ])
        let imagenRecord = try await repository.generate(
            request: IOSImageGenerationRequest(
                prompt: "Editorial lantern",
                model: "imagen-3.0-generate-002",
                aspectRatio: .landscape,
                count: 1,
                style: "",
                source: "persona_studio"
            ),
            apiKey: "gemini-key",
            baseURL: "https://generativelanguage.googleapis.com/v1beta",
            transport: imagenTransport
        )
        generatedPaths.append(contentsOf: imagenRecord.files.map(\.path))

        let imagenRequest = try XCTUnwrap(imagenTransport.requests.first)
        XCTAssertEqual(
            imagenRequest.url?.absoluteString,
            "https://generativelanguage.googleapis.com/v1beta/models/imagen-3.0-generate-002:predict"
        )
        XCTAssertEqual(imagenRequest.value(forHTTPHeaderField: "x-goog-api-key"), "gemini-key")
        XCTAssertEqual(imagenRecord.files.count, 1)
    }

    private func isolatedHistory() -> IOSImageGenerationHistoryStore {
        let suiteName = "ImageHistory-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return IOSImageGenerationHistoryStore(userDefaults: defaults, key: "history")
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

@MainActor
private final class MockImageTransport: IOSImageGenerationHTTPTransport {
    struct Response {
        let status: Int
        let headers: [String: String]
        let body: Data

        static func json(_ body: String, status: Int = 200) -> Response {
            Response(status: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        }
    }

    private var responses: [Response]
    private(set) var requests: [URLRequest] = []

    init(responses: [Response]) {
        self.responses = responses
    }

    func send(_ request: URLRequest) async throws -> (HTTPURLResponse, Data) {
        requests.append(request)
        let response = responses.isEmpty ? .json("{}") : responses.removeFirst()
        let http = HTTPURLResponse(
            url: request.url ?? URL(string: "https://example.com")!,
            statusCode: response.status,
            httpVersion: "HTTP/1.1",
            headerFields: response.headers
        )!
        return (http, response.body)
    }
}
