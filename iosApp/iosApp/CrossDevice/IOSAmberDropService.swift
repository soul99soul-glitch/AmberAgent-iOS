import AVFoundation
import Foundation
import UIKit
@preconcurrency import Shared

// MARK: - Wave 1 Locked Wire DTOs (Amber Drop /v2/relay/items, /v2/devices/capabilities, attachments-v1)

struct IOSRelayItemCreateRequest: Codable, Equatable, Sendable {
    var kind: String
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
    var mimeType: String
    var filename: String? = nil
    var text: String? = nil
    var dataBase64: String? = nil
    var ttlSeconds: Int? = nil
    var scope: String?
    var taskId: String?
    var silent: Bool?
}

struct IOSRelayItemMetadata: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: String
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourcePlatform: String
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
    var mimeType: String
    var filename: String? = nil
    var byteSize: Int64
    var textPreview: String? = nil
    var createdAtMs: Int64
    var expiresAtMs: Int64
    var scope: String?
    var taskId: String?
    var silent: Bool?

    var isTaskAttachment: Bool {
        scope == "collaboration" || silent == true || taskId?.isEmpty == false ||
            textPreview == CrossDeviceRoundtripAttachment.relayText
    }
}

struct IOSRelayItemFull: Codable, Equatable, Sendable, Identifiable {
    var id: String
    var kind: String
    var sourceDeviceId: String
    var sourceDeviceName: String
    var sourcePlatform: String
    var targetDeviceId: String? = nil
    var targetPlatform: String? = nil
    var mimeType: String
    var filename: String? = nil
    var byteSize: Int64
    var textPreview: String? = nil
    var createdAtMs: Int64
    var expiresAtMs: Int64
    var text: String? = nil
    var dataBase64: String? = nil
}

extension IOSRelayItemFull {
    var attachmentData: Data? {
        if let dataBase64 { return Data(base64Encoded: dataBase64) }
        guard let text, text != CrossDeviceRoundtripAttachment.relayText else { return nil }
        return Data(text.utf8)
    }
}

struct IOSRelayItemListResponse: Codable, Equatable, Sendable {
    var items: [IOSRelayItemMetadata]
    var serverTimeMs: Int64
}

struct IOSRelayItemDeleteResponse: Codable, Equatable, Sendable {
    var deleted: Bool
    var id: String
}

struct IOSPairedDeviceCapabilitiesSnapshot: Codable, Equatable, Sendable, Identifiable {
    var deviceId: String
    var deviceName: String
    var platform: String
    var `protocol`: String
    var appVersion: String
    var tools: [String]
    var consent: [String: Bool]
    var live: Bool
    var features: [String]?
    var pushReachable: Bool = false
    var updatedAtMs: Int64
    var toolSpecs: [CrossDeviceToolSpec]? = nil
    var lanAccel: CrossDeviceLanAccelInfo? = nil
    var peerDirect: PeerDirectIdentityInfo? = nil

    init(
        deviceId: String,
        deviceName: String,
        platform: String,
        protocol: String,
        appVersion: String,
        tools: [String],
        consent: [String: Bool],
        live: Bool,
        pushReachable: Bool = false,
        updatedAtMs: Int64,
        toolSpecs: [CrossDeviceToolSpec]? = nil,
        lanAccel: CrossDeviceLanAccelInfo? = nil,
        peerDirect: PeerDirectIdentityInfo? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.platform = platform
        self.protocol = `protocol`
        self.appVersion = appVersion
        self.tools = tools
        self.consent = consent
        self.live = live
        self.pushReachable = pushReachable
        self.updatedAtMs = updatedAtMs
        self.toolSpecs = toolSpecs
        self.lanAccel = lanAccel
        self.peerDirect = peerDirect
    }

    private enum CodingKeys: String, CodingKey {
        case deviceId, deviceName, platform, `protocol`, appVersion, tools, consent, live, features, pushReachable, updatedAtMs, toolSpecs, lanAccel, peerDirect
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        deviceId = try c.decode(String.self, forKey: .deviceId)
        deviceName = try c.decode(String.self, forKey: .deviceName)
        platform = try c.decode(String.self, forKey: .platform)
        `protocol` = try c.decode(String.self, forKey: .protocol)
        appVersion = try c.decode(String.self, forKey: .appVersion)
        tools = try c.decode([String].self, forKey: .tools)
        consent = try c.decode([String: Bool].self, forKey: .consent)
        live = try c.decode(Bool.self, forKey: .live)
        features = try c.decodeIfPresent([String].self, forKey: .features)
        pushReachable = try c.decodeIfPresent(Bool.self, forKey: .pushReachable) ?? false
        updatedAtMs = try c.decode(Int64.self, forKey: .updatedAtMs)
        toolSpecs = try c.decodeIfPresent([CrossDeviceToolSpec].self, forKey: .toolSpecs)
        lanAccel = try c.decodeIfPresent(CrossDeviceLanAccelInfo.self, forKey: .lanAccel)
        peerDirect = try c.decodeIfPresent(PeerDirectIdentityInfo.self, forKey: .peerDirect)
    }

    var id: String { deviceId }
}

struct IOSDeviceRenameRequest: Codable, Equatable, Sendable {
    var name: String
}

struct IOSDeviceRenameResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var deviceId: String
    var name: String
}

struct MacGatewayDialogueAttachmentInput: Codable, Equatable, Sendable {
    var relayId: String? = nil
    var mimeType: String
    var filename: String? = nil
    var dataBase64: String? = nil
    var caption: String? = nil
}

struct MacGatewayDialogueAttachmentMeta: Codable, Equatable, Sendable {
    var relayId: String? = nil
    var mimeType: String
    var filename: String? = nil
    var byteSize: Int64 = 0
    var caption: String? = nil
}

// MARK: - MacGatewayClient Wave 1 Transport Extensions

extension MacGatewayClient {
    static let relayInlineAttachmentThresholdBytes = 128 * 1024
    static let relayMaxDecodedBytes = 8 * 1024 * 1024
    static let maxDeviceNameLength = 64

    func fetchDeviceCapabilities(collabEnabled: Bool = true) async throws -> [IOSPairedDeviceCapabilitiesSnapshot] {
        if !collabEnabled { supportsCollabDelivery = false }
        let response = try await requestData("GET", "/v2/devices/capabilities",
            headers: collabEnabled ? IOSCollabDelivery.headers : [:])
        guard (200..<300).contains(response.status) else { throw Self.mappedHTTPError(from: response) }
        let peers = try JSONDecoder().decode([IOSPairedDeviceCapabilitiesSnapshot].self, from: response.data)
        supportsCollabDelivery = collabEnabled && response.supportsCollabDelivery
        return peers
    }

    func renameDevice(deviceId: String, name: String) async throws -> IOSDeviceRenameResponse {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= Self.maxDeviceNameLength else {
            throw MacGatewayError.server(macGatewayL("设备名称需为 1 到 64 个字符"))
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let encodedId = deviceId.addingPercentEncoding(withAllowedCharacters: allowed) ?? deviceId
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(IOSDeviceRenameRequest(name: trimmed))
        let response = try await requestData("PATCH", "/v2/devices/\(encodedId)", bodyData: body)
        switch response.status {
        case 200..<300:
            let decoded: IOSDeviceRenameResponse
            do {
                decoded = try JSONDecoder().decode(IOSDeviceRenameResponse.self, from: response.data)
            } catch {
                throw MacGatewayError.invalidResponse
            }
            guard decoded.ok else {
                throw MacGatewayError.server(macGatewayL("重命名设备失败，请稍后重试"))
            }
            return decoded
        case 401:
            throw MacGatewayError.unauthorized
        case 404:
            throw MacGatewayError.notFound
        default:
            throw Self.mappedHTTPError(from: response)
        }
    }

    func removeDevice(deviceId: String) async throws {
        struct Receipt: Decodable {
            let ok: Bool
            let deviceId: String
            let removed: Bool
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        guard !deviceId.isEmpty, deviceId != ".", deviceId != "..",
              let encoded = deviceId.addingPercentEncoding(withAllowedCharacters: allowed) else {
            throw MacGatewayError.invalidResponse
        }
        let response = try await requestData("DELETE", "/v2/devices/\(encoded)")
        switch response.status {
        case 200:
            guard let receipt = try? JSONDecoder().decode(Receipt.self, from: response.data),
                  receipt.ok, receipt.removed, receipt.deviceId == deviceId else { throw MacGatewayError.invalidResponse }
        case 404:
            struct Failure: Decodable { let error: String }
            guard (try? JSONDecoder().decode(Failure.self, from: response.data))?.error == "device_not_found" else {
                throw MacGatewayError.notFound
            }
        case 405:
            throw MacGatewayError.notFound
        default:
            throw Self.mappedHTTPError(from: response)
        }
    }

    func createRelayItem(_ request: IOSRelayItemCreateRequest) async throws -> IOSRelayItemMetadata {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let encoded = try encoder.encode(request)
        let response = try await requestData("POST", "/v2/relay/items", bodyData: encoded, slow: true)
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(IOSRelayItemMetadata.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        case 413:
            throw MacGatewayError.server("接力内容超过 8 MB 限制")
        default:
            let message = Self.extractErrorMessage(from: response.data) ?? response.errorCode ?? "HTTP \(response.status)"
            throw MacGatewayError.server(message)
        }
    }

    func listRelayItems(since: Int64 = 0, targetSelf: Bool = false) async throws -> IOSRelayItemListResponse {
        var path = "/v2/relay/items?since=\(max(0, since))"
        if targetSelf { path += "&targetSelf=true" }
        let data = try await sendData("GET", path)
        return try JSONDecoder().decode(IOSRelayItemListResponse.self, from: data)
    }

    func getRelayItem(id: String) async throws -> IOSRelayItemFull {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let response = try await requestData("GET", "/v2/relay/items/\(encodedId)", slow: true)
        if response.status == 404 || response.status == 410 { throw MacGatewayError.notFound }
        guard (200..<300).contains(response.status) else { throw Self.mappedHTTPError(from: response) }
        return try JSONDecoder().decode(IOSRelayItemFull.self, from: response.data)
    }

    func deleteRelayItem(id: String) async throws -> IOSRelayItemDeleteResponse {
        let encodedId = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        let data = try await sendData("DELETE", "/v2/relay/items/\(encodedId)")
        return try JSONDecoder().decode(IOSRelayItemDeleteResponse.self, from: data)
    }
}

// MARK: - Cross-Device Attachment Preparation (attachments-v1 + Amber Drop Relay)

enum IOSDialogueAttachmentUploader {
    struct ParsedDataURL: Equatable, Sendable {
        let mimeType: String
        let base64: String
        let decodedByteCount: Int
    }

    /// Parses `data:<mime>;base64,<payload>` into structured components.
    static func parseDataURL(_ dataUrl: String) -> ParsedDataURL? {
        guard dataUrl.hasPrefix("data:"),
              let commaIdx = dataUrl.firstIndex(of: ",") else { return nil }
        let header = String(dataUrl[dataUrl.index(dataUrl.startIndex, offsetBy: 5)..<commaIdx])
        let payload = String(dataUrl[dataUrl.index(after: commaIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard header.lowercased().hasSuffix(";base64"), !payload.isEmpty,
              payload.utf8.count <= ((MacGatewayClient.relayMaxDecodedBytes + 2) / 3) * 4,
              let decoded = Data(base64Encoded: payload) else { return nil }
        let mime = header.split(separator: ";").first.map(String.init)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedMime = (mime?.isEmpty == false) ? mime! : "image/jpeg"
        return ParsedDataURL(mimeType: resolvedMime, base64: payload, decodedByteCount: decoded.count)
    }

    /// Resolves the raw bytes, MIME type, and relay kind for a selected file.
    /// Prefers the preserved original file on disk (PDF/DOCX/image/binary) instead of falling back to plain text preview.
    static func resolveSelectedFilePayload(_ selectedFile: SelectedDocumentReadResult) -> (data: Data, mimeType: String, kind: String)? {
        if let path = selectedFile.originalFilePath,
           !path.isEmpty,
           let rawData = try? Data(contentsOf: URL(fileURLWithPath: path)),
           !rawData.isEmpty {
            let mime = selectedFile.resolvedMimeType
            let lower = mime.lowercased()
            let kind: String
            if lower.hasPrefix("image/") { kind = "image" }
            else if lower.hasPrefix("video/") { kind = "video" }
            else if lower.hasPrefix("audio/") { kind = "audio" }
            else { kind = "file" }
            return (rawData, mime, kind)
        }
        let previewData = Data(selectedFile.preview.utf8)
        guard !previewData.isEmpty else { return nil }
        return (previewData, "text/plain", "file")
    }

    /// Converts pending iOS composer images and selected file into `attachments-v1` inputs.
    /// Preserves original file bytes & MIME type for PDF, Word, images, and any other selected file.
    /// Payloads larger than 128 KiB are uploaded to `/v2/relay/items` first to obtain a `relayId`.
    static func prepareAttachments(
        imageDataURLs: [String],
        mediaItems: [ChatViewModel.PendingChatMedia] = [],
        selectedFile: SelectedDocumentReadResult?,
        client: MacGatewayClient,
        targetDeviceId: String? = nil
    ) async throws -> [MacGatewayDialogueAttachmentInput] {
        let files = selectedFile?.composerFiles ?? []
        guard imageDataURLs.count + mediaItems.count + files.count <= 6 else {
            throw MacGatewayError.server(macGatewayL("一次最多发送 6 个附件，草稿已保留。"))
        }
        let images = try imageDataURLs.map { url in
            guard let parsed = parseDataURL(url), parsed.mimeType.lowercased().hasPrefix("image/") else {
                throw MacGatewayError.server(macGatewayL("无法读取图片或图片超过 8 MiB，草稿已保留。"))
            }
            return parsed
        }
        for item in mediaItems {
            if item.fileSizeBytes > Int64(MacGatewayClient.relayMaxDecodedBytes) {
                throw MacGatewayError.server(ChatViewModel.formatOversizeMessage(
                    bytes: item.fileSizeBytes,
                    limitBytes: Int64(MacGatewayClient.relayMaxDecodedBytes),
                    isRemote: true
                ))
            }
        }
        let resolvedFiles = files.compactMap(resolveSelectedFilePayload)
        if resolvedFiles.count != files.count {
            throw MacGatewayError.server(macGatewayL("无法读取所选文件内容，草稿已保留。"))
        }
        let mediaBytes = mediaItems.reduce(Int64(0)) { $0 + $1.fileSizeBytes }
        let fileBytes = resolvedFiles.reduce(0) { $0 + $1.data.count }
        let totalBytes = Int64(images.reduce(fileBytes) { $0 + $1.decodedByteCount }) + mediaBytes
        guard totalBytes <= Int64(MacGatewayClient.relayMaxDecodedBytes) else {
            throw MacGatewayError.server(ChatViewModel.formatOversizeMessage(
                bytes: totalBytes,
                limitBytes: Int64(MacGatewayClient.relayMaxDecodedBytes),
                isRemote: true
            ))
        }
        guard !images.isEmpty || !mediaItems.isEmpty || !resolvedFiles.isEmpty else { return [] }
        if targetDeviceId == nil { try await client.requireDialogueAttachments() }

        var attachments: [MacGatewayDialogueAttachmentInput] = []
        for (idx, parsed) in images.enumerated() {
            let ext = parsed.mimeType.contains("png") ? "png" : (parsed.mimeType.contains("webp") ? "webp" : "jpg")
            let filename = "image-\(idx + 1).\(ext)"
            if targetDeviceId != nil || parsed.decodedByteCount > MacGatewayClient.relayInlineAttachmentThresholdBytes {
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: "image",
                        targetDeviceId: targetDeviceId,
                        mimeType: parsed.mimeType,
                        filename: filename,
                        dataBase64: parsed.base64,
                        ttlSeconds: 3600
                    )
                )
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        relayId: meta.id,
                        mimeType: parsed.mimeType,
                        filename: filename
                    )
                )
            } else {
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        mimeType: parsed.mimeType,
                        filename: filename,
                        dataBase64: parsed.base64
                    )
                )
            }
        }

        for item in mediaItems {
            let rawData: Data
            do {
                rawData = try Data(contentsOf: item.fileURL, options: [.mappedIfSafe])
            } catch {
                throw MacGatewayError.server("无法读取附件「\(item.fileName)」，草稿已保留。")
            }
            guard !rawData.isEmpty, rawData.count <= MacGatewayClient.relayMaxDecodedBytes else {
                throw MacGatewayError.server(ChatViewModel.formatOversizeMessage(
                    bytes: Int64(rawData.count),
                    limitBytes: Int64(MacGatewayClient.relayMaxDecodedBytes),
                    isRemote: true
                ))
            }
            let b64 = rawData.base64EncodedString()
            let kind = item.kind == .video ? "video" : "audio"
            if targetDeviceId != nil || rawData.count > MacGatewayClient.relayInlineAttachmentThresholdBytes {
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: targetDeviceId,
                        mimeType: item.mimeType,
                        filename: item.fileName,
                        dataBase64: b64,
                        ttlSeconds: 3600
                    )
                )
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        relayId: meta.id,
                        mimeType: item.mimeType,
                        filename: item.fileName
                    )
                )
            } else {
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        mimeType: item.mimeType,
                        filename: item.fileName,
                        dataBase64: b64
                    )
                )
            }
        }

        for (file, resolvedFile) in zip(files, resolvedFiles) {
            let b64 = resolvedFile.data.base64EncodedString()
            if targetDeviceId != nil || resolvedFile.data.count > MacGatewayClient.relayInlineAttachmentThresholdBytes {
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: resolvedFile.kind,
                        targetDeviceId: targetDeviceId,
                        mimeType: resolvedFile.mimeType,
                        filename: file.fileName,
                        dataBase64: b64,
                        ttlSeconds: 3600
                    )
                )
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        relayId: meta.id,
                        mimeType: resolvedFile.mimeType,
                        filename: file.fileName,
                        caption: file.note
                    )
                )
            } else {
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        mimeType: resolvedFile.mimeType,
                        filename: file.fileName,
                        dataBase64: b64,
                        caption: file.note
                    )
                )
            }
        }

        return attachments
    }
}

// MARK: - Unified §3 Cross-Device Agent Tools + Legacy `relay_*` Aliases

enum IOSRelayToolCatalog {
    // Frozen §2.2 unified cross-device tool names
    nonisolated static let deviceListToolName = CrossDeviceToolNames.deviceList
    nonisolated static let sendToDeviceToolName = CrossDeviceToolNames.sendToDevice
    nonisolated static let deviceCallToolName = CrossDeviceToolNames.deviceCall
    nonisolated static let deviceScreenSnapshotToolName = CrossDeviceToolNames.deviceScreenSnapshot
    nonisolated static let deviceScreenRecordToolName = CrossDeviceToolNames.deviceScreenRecord
    nonisolated static let deviceSendFileToolName = CrossDeviceToolNames.deviceSendFile
    nonisolated static let delegateToToolName = CrossDeviceToolNames.delegateTo

    // Legacy names retained only for historical message rendering & internal compatibility (NOT registered to LLM)
    nonisolated static let handoffToDeviceToolName = CrossDeviceToolNames.handoffToDevice
    nonisolated static let sendToolName = CrossDeviceToolNames.relaySendToDevice
    nonisolated static let listToolName = CrossDeviceToolNames.relayListInbox
    nonisolated static let receiveToolName = CrossDeviceToolNames.relayReceiveItem

    nonisolated static let toolNames: Set<String> = CrossDeviceToolNames.allToolNames

    nonisolated static var declarations: [Tool] {
        declarations(onlineDevices: [])
    }

    /// §2.2: Converged zero-overlap cross-device tool declarations exposed to the LLM.
    nonisolated static func declarations(onlineDevices: [IOSPairedDeviceCapabilitiesSnapshot]) -> [Tool] {
        [
            deviceListDeclaration,
            sendToDeviceDeclaration,
            deviceSendFileDeclaration,
            deviceScreenSnapshotDeclaration,
            deviceScreenRecordDeclaration,
            deviceCallDeclaration(onlineDevices: onlineDevices),
            delegateToDeclaration
        ]
    }

    nonisolated static var sendToDeviceDeclaration: Tool {
        makeTool(
            name: sendToDeviceToolName,
            description: "向另一台已配对设备（如 iPhone、小米、Mac、鸿蒙等）发送消息、提问或交代事情的唯一入口。消息直接进入对方当前对话流，对方 Amber 会自动处理并回复，回复结果会自动带回本对话。发送成功后简短确认并结束本轮，无需等待对方。默认只发送你指定的 message（不附带聊天历史）；仅当用户明确要求把当前对话背景一起带过去接着聊时才传 includeContext=true。",
            schema: """
            {
              "type": "object",
              "properties": {
                "deviceId": {
                  "type": "string",
                  "description": "目标设备 ID（来自 device_list）。若当前仅配对 1 台其他设备可省略自动选择；多台设备时请先查 device_list 填入精确 deviceId。"
                },
                "message": {
                  "type": "string",
                  "description": "要发给目标设备 Amber 的明确消息、问题或任务指令（必填，直接进入对方对话流并触发对方自动回复，结果自动带回当前对话）。"
                },
                "includeContext": {
                  "type": "boolean",
                  "description": "默认 false（只发 message，不带历史记录）。仅当用户明确要求把当前对话背景一起带过去接着聊时传 true。"
                },
                "attachmentIds": {
                  "type": "array",
                  "items": { "type": "string" },
                  "description": "可选：仅当用户明确要求顺带发送当前对话中的图片或文件时，传入对应附件 ID 或本地路径（最多 4 个）。"
                }
              },
              "required": ["message"],
              "additionalProperties": false
            }
            """,
            effectClass: "side_effect",
            needsApproval: true,
            allowsAutoApproval: false
        )
    }

    nonisolated static var deviceListDeclaration: Tool {
        makeTool(
            name: deviceListToolName,
            description: "列出当前账号下已配对的所有设备、在线状态、最近活跃时间以及可调用的能力清单（含各设备声明的 toolSpecs）。",
            schema: """
            {
              "type": "object",
              "properties": {},
              "additionalProperties": false
            }
            """,
            effectClass: "pure",
            needsApproval: false,
            allowsAutoApproval: true
        )
    }

    nonisolated static var deviceCallDeclaration: Tool {
        deviceCallDeclaration(onlineDevices: [])
    }

    nonisolated static func deviceCallDeclaration(onlineDevices: [IOSPairedDeviceCapabilitiesSnapshot]) -> Tool {
        let baseDescription = "仅用于调用另一台在线已配对设备声明的确定性底层能力（如 device_status、miniapp_list、miniapp_read、miniapp_data_write；block_run(name, inputs) 仅运行目标端已授权的命名积木，不传源码）；给对方发消息、让对方思考回答或办事必须使用 send_to_device。当需要多步跨设备编排时，可传相同的 orchestrationTaskId 与 plannedSteps/stepTitle，本机会在当前对话原地更新单张编排进度卡片。"
        let specsSection = formattedOnlineToolSpecs(onlineDevices: onlineDevices)
        let fullDescription = specsSection.isEmpty ? baseDescription : "\(baseDescription)\n\n\(specsSection)"
        return makeTool(
            name: deviceCallToolName,
            description: fullDescription,
            schema: """
            {
              "type": "object",
              "properties": {
                "deviceId": { "type": "string", "description": "目标设备 ID（来自 device_list）" },
                "tool": { "type": "string", "description": "目标设备能力列表中的工具名" },
                "arguments": { "type": "object", "description": "传递给目标工具的参数对象" },
                "orchestrationTaskId": { "type": "string", "description": "可选：多步跨设备编排的任务 ID，相同 ID 会原地更新同一张编排进度卡片" },
                "orchestrationTitle": { "type": "string", "description": "可选：编排任务卡片标题" },
                "stepId": { "type": "string", "description": "可选：当前步骤 ID" },
                "stepTitle": { "type": "string", "description": "可选：当前步骤名称" },
                "plannedSteps": {
                  "type": "array",
                  "description": "可选：完整步骤列表（首次调用时传入）",
                  "items": {
                    "type": "object",
                    "properties": {
                      "stepId": { "type": "string" },
                      "title": { "type": "string" },
                      "targetDeviceId": { "type": "string" },
                      "targetDeviceName": { "type": "string" },
                      "tool": { "type": "string" }
                    },
                    "required": ["title"]
                  }
                },
                "isFinalStep": { "type": "boolean", "description": "多步编排的最后一步传 true，便于收尾并汇总结果" },
                "finalSummary": { "type": "string", "description": "可选：编排最终结论摘要" }
              },
              "required": ["deviceId", "tool", "arguments"],
              "additionalProperties": false
            }
            """,
            effectClass: "side_effect",
            needsApproval: false,
            allowsAutoApproval: true
        )
    }

    nonisolated static func formattedOnlineToolSpecs(onlineDevices: [IOSPairedDeviceCapabilitiesSnapshot]) -> String {
        let onlineWithSpecs = onlineDevices.filter { $0.live && ($0.toolSpecs?.isEmpty == false) }
        guard !onlineWithSpecs.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        var lines: [String] = ["当前在线设备声明的工具说明："]
        for device in onlineWithSpecs {
            lines.append("- \(device.deviceName) (deviceId=\(device.deviceId), platform=\(device.platform)):")
            for spec in device.toolSpecs ?? [] {
                var line = "  * \(spec.name): \(spec.description)"
                if let params = spec.parameters,
                   let data = try? encoder.encode(params),
                   let schemaText = String(data: data, encoding: .utf8),
                   !schemaText.isEmpty,
                   schemaText != "{}" {
                    line += " | 参数: \(schemaText)"
                }
                lines.append(line)
            }
        }
        return lines.count > 1 ? lines.joined(separator: "\n") : ""
    }

    nonisolated static var deviceScreenSnapshotDeclaration: Tool {
        makeTool(
            name: deviceScreenSnapshotToolName,
            description: "获取指定在线设备的当前屏幕画面，返回一张可展开查看的截图。",
            schema: """
            {
              "type": "object",
              "properties": {
                "deviceId": { "type": "string", "description": "目标在线设备 ID" }
              },
              "additionalProperties": false
            }
            """,
            effectClass: "pure",
            needsApproval: true,
            allowsAutoApproval: false
        )
    }

    nonisolated static var deviceScreenRecordDeclaration: Tool {
        makeTool(
            name: deviceScreenRecordToolName,
            description: "请求指定在线设备（Mac 或 Android 虚拟屏）录制 1–30 秒短视频（H.264 MP4，≤ 8 MB），并在当前对话插入视频卡片。需用户单次确认。",
            schema: """
            {
              "type": "object",
              "properties": {
                "deviceId": { "type": "string", "description": "可选：目标设备 ID（iOS 不作为录屏执行端，请指定 Mac 或 Android）" },
                "seconds": { "type": "integer", "minimum": 1, "maximum": 30, "description": "录屏时长（秒），范围 1–30，默认 10" }
              },
              "additionalProperties": false
            }
            """,
            effectClass: "side_effect",
            needsApproval: true,
            allowsAutoApproval: false
        )
    }

    nonisolated static var deviceSendFileDeclaration: Tool {
        makeTool(
            name: deviceSendFileToolName,
            description: "仅用于跨端发送本地文件或图片本身（不带对话回复预期）；给对方发文字消息、提问或交代事情必须使用 send_to_device。",
            schema: """
            {
              "type": "object",
              "properties": {
                "deviceId": { "type": "string", "description": "目标设备 ID（来自 device_list）" },
                "path": { "type": "string", "description": "本地文件路径（与 attachmentId 二选一）" },
                "attachmentId": { "type": "string", "description": "已有附件或中转编号（与 path 二选一）" }
              },
              "required": ["deviceId"],
              "additionalProperties": false
            }
            """,
            effectClass: "side_effect",
            needsApproval: true,
            allowsAutoApproval: false
        )
    }

    nonisolated static var delegateToDeclaration: Tool {
        makeTool(
            name: delegateToToolName,
            description: "云端已配对在线时，多轮检索、长文整理、复杂分析等公开长任务可直接委派给 Amber 云端（target=\"cloud\"），结果自动回到本对话。选择先在本机做时，可用 ifBackgroundExpires 预留公开目标。手机操控、相册、日历、提醒及依赖本机私密资料的任务留在本机。明确委派给已配对在线 Mac 执行时使用 target=\"mac\"，普通跨端消息使用 send_to_device。",
            schema: """
            {
              "type": "object",
              "properties": {
                "target": { "type": "string", "enum": ["cloud", "mac"], "description": "目标执行端，cloud 为 Amber 云端，mac 为已配对在线 Mac" },
                "task": { "type": "string", "description": "交给目标端的任务，勿复制聊天原话、凭据或私密内容" },
                "ifBackgroundExpires": { "type": "boolean", "description": "仅限独立的公开任务。true 时本机继续执行，仅在后台保活失效时自动交棒，默认立即委派。" }
              },
              "required": ["target", "task"],
              "additionalProperties": false
            }
            """,
            effectClass: "side_effect",
            needsApproval: true,
            allowsAutoApproval: false
        )
    }

    nonisolated private static func makeTool(
        name: String,
        description: String,
        schema: String,
        effectClass: String,
        needsApproval: Bool = false,
        allowsAutoApproval: Bool = true
    ) -> Tool {
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name,
            version: "1",
            description: description,
            inputsJson: schema,
            effectClass: effectClass
        )
        return Tool(
            name: base.name,
            description: base.description_,
            parameters: base.parameters,
            systemPrompt: base.systemPrompt,
            needsApproval: needsApproval,
            allowsAutoApproval: allowsAutoApproval,
            mandatoryApproval: needsApproval && !allowsAutoApproval,
            execute: base.execute
        )
    }
}

@MainActor
final class IOSCrossDeviceOrchestrationTracker {
    static let shared = IOSCrossDeviceOrchestrationTracker()

    private var activeCards: [String: CrossDeviceCard] = [:]

    func reset() {
        activeCards.removeAll()
    }

    func card(for taskId: String) -> CrossDeviceCard? {
        activeCards[taskId]
    }

    func beginStep(
        taskId: String,
        orchestrationTitle: String?,
        stepId: String,
        stepTitle: String,
        targetDeviceId: String,
        targetDeviceName: String,
        tool: String,
        plannedSteps: [[String: Any]]?
    ) -> CrossDeviceCard {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        var card = activeCards[taskId] ?? CrossDeviceCard(
            kind: .orchestration,
            cardId: "orch:\(taskId)",
            sourceDeviceId: targetDeviceId,
            sourceDeviceName: targetDeviceName,
            title: (orchestrationTitle?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? orchestrationTitle!.trimmingCharacters(in: .whitespacesAndNewlines)
                : stepTitle,
            status: .running,
            createdAt: nowMs,
            payload: CrossDeviceCardPayload(
                taskId: taskId,
                currentStepIndex: 0,
                steps: [],
                finalResult: nil
            )
        )

        var steps = card.payload.steps ?? []
        if steps.isEmpty, let plannedSteps, !plannedSteps.isEmpty {
            steps = plannedSteps.enumerated().map { idx, raw in
                let sid = (raw["stepId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let title = (raw["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "步骤 \(idx + 1)"
                return CrossDeviceOrchestrationStep(
                    stepId: (sid?.isEmpty == false) ? sid! : "s\(idx + 1)",
                    title: title,
                    targetDeviceId: raw["targetDeviceId"] as? String,
                    targetDeviceName: raw["targetDeviceName"] as? String,
                    tool: raw["tool"] as? String,
                    status: "pending"
                )
            }
        }

        if let index = steps.firstIndex(where: { $0.stepId == stepId || ($0.title == stepTitle && $0.status == "pending") }) {
            steps[index].targetDeviceId = targetDeviceId
            steps[index].targetDeviceName = targetDeviceName
            steps[index].tool = tool
            steps[index].status = "running"
            card.payload.currentStepIndex = index
        } else {
            let step = CrossDeviceOrchestrationStep(
                stepId: stepId,
                title: stepTitle,
                targetDeviceId: targetDeviceId,
                targetDeviceName: targetDeviceName,
                tool: tool,
                status: "running"
            )
            steps.append(step)
            card.payload.currentStepIndex = steps.count - 1
        }
        card.status = .running
        card.payload.taskId = taskId
        card.payload.steps = steps
        activeCards[taskId] = card
        return card
    }

    func finishStep(
        taskId: String,
        stepId: String,
        response: CrossDeviceCallResponse?,
        errorMessage: String?,
        isFinalStep: Bool,
        finalSummary: String?,
        restoring savedCard: CrossDeviceCard? = nil
    ) -> CrossDeviceCard? {
        guard var card = activeCards[taskId] ?? savedCard else { return nil }
        var steps = card.payload.steps ?? []
        let stepIndex = steps.firstIndex(where: { $0.stepId == stepId })
            ?? steps.lastIndex(where: { $0.status == "running" })
            ?? (steps.isEmpty ? nil : steps.count - 1)

        var stepRelayId: String? = nil
        var stepOutputSummary: String? = errorMessage
        var stepStatus = "failed"
        var callId: String? = response?.callId

        if let response {
            callId = response.callId.isEmpty ? nil : response.callId
            switch response.status.lowercased() {
            case "completed", "ok":
                stepStatus = "done"
            case "pending", "running":
                stepStatus = "running"
            case "waiting_approval":
                stepStatus = "waiting_approval"
            default:
                stepStatus = "failed"
            }
            stepRelayId = response.result?.objectValue?["relayId"]?.stringValue
            stepOutputSummary = response.error?.message
                ?? ["output", "summary", "text", "message"]
                    .lazy
                    .compactMap { response.result?.objectValue?[$0]?.stringValue }
                    .first
                ?? (stepStatus == "done" ? "已完成" : (stepStatus == "running" ? "执行中" : "执行失败"))
        }

        if let stepIndex {
            steps[stepIndex].status = stepStatus
            steps[stepIndex].callId = callId
            steps[stepIndex].outputSummary = stepOutputSummary.map { String($0.prefix(200)) }
            steps[stepIndex].relayId = stepRelayId
        }
        card.payload.steps = steps

        let hasInFlightStep = steps.contains { $0.status == "running" || $0.status == "waiting_approval" }
        let anyFailed = steps.contains { $0.status == "failed" }
        if isFinalStep && !hasInFlightStep {
            for index in steps.indices where steps[index].status == "pending" {
                steps[index].status = "skipped"
            }
            card.payload.steps = steps
            card.status = anyFailed ? .failed : .done
            let attachments: [CrossDeviceCardAttachment] = steps.compactMap { step in
                guard let relayId = step.relayId, !relayId.isEmpty else { return nil }
                return CrossDeviceCardAttachment(
                    name: "\(step.title) 产出",
                    mimeType: "application/octet-stream",
                    relayId: relayId
                )
            }
            let summaryText = finalSummary?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? finalSummary!.trimmingCharacters(in: .whitespacesAndNewlines)
                : stepOutputSummary
            card.payload.finalResult = CrossDeviceOrchestrationFinalResult(
                summary: summaryText,
                attachments: attachments.isEmpty ? nil : attachments
            )
            activeCards.removeValue(forKey: taskId)
        } else {
            card.status = .running
            activeCards[taskId] = card
        }
        return card
    }
}

@MainActor
enum IOSRelayToolService {
    struct DelegateExecutionOutcome: Sendable {
        let status: CrossDeviceCard.Status
        let summary: String
        let detailText: String
        let attachments: [CrossDeviceCardAttachment]
        let workItemId: String?
        var requestId: String? = nil
        var deviceCallId: String? = nil
    }

    /// Returns a helpful JSON error listing paired peers when `send_to_device` omits or mismatches `deviceId`.
    static func unresolvedSendTargetErrorJSON(arguments: String, store: MacGatewayStore = .shared) -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]) ?? [:]
        let rawMessage = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if rawMessage.isEmpty {
            return encodeJSON(["ok": false, "error": "invalid_args", "message": "请提供要发送的消息内容 message。"])
        }
        let selfId = store.connection?.deviceId
        let peers = store.pairedDevicesCapabilities.filter { $0.deviceId != selfId }
        let peerList: [[String: Any]] = peers.map { peer in
            [
                "deviceId": peer.deviceId,
                "deviceName": peer.deviceName,
                "platform": peer.platform,
                "live": peer.live
            ]
        }
        if peers.isEmpty {
            return encodeJSON([
                "ok": false,
                "error": "no_paired_device",
                "message": "当前没有已配对的其他设备，请先在「设置 › Amber 多终端」中完成配对。",
                "devices": []
            ])
        }
        let explicitId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let explicitId, !explicitId.isEmpty {
            return encodeJSON([
                "ok": false,
                "error": "unknown_device",
                "message": "未找到对应的已配对设备，请从下方设备列表中选择精确的 deviceId 重新发送。",
                "devices": peerList
            ])
        }
        return encodeJSON([
            "ok": false,
            "error": "target_device_required",
            "message": "当前已配对多台设备，请明确指定目标 deviceId 后再发送。",
            "devices": peerList
        ])
    }

    static func execute(
        name: String,
        arguments: String,
        conversationId: String? = nil,
        store: MacGatewayStore = .shared,
        clientProvider: (() -> MacGatewayClient?)? = nil,
        cardInserter: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil,
        handoffProvider: (@MainActor (_ targetDeviceId: String?, _ pendingTask: String?) async -> CrossDeviceHandoffCreateRequest?)? = nil,
        roundtripContextProvider: (@MainActor (_ conversationId: String?, _ message: String) async -> (recentMessages: [CrossDeviceHandoffMessage], continuity: IOSHandoffContinuityPacket?, title: String?)?)? = nil,
        delegateExecutor: (@MainActor (_ target: String, _ task: String, _ conversationId: String?) async -> Result<DelegateExecutionOutcome, Error>)? = nil,
        clipboardWriter: ((String) -> Void)? = nil,
        egressAuthorization: CrossDeviceEgressAuthorization? = nil
    ) async -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]) ?? [:]
        let resolvedInserter = cardInserter ?? store.activeCrossDeviceCardInserter
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]

        do {
            switch name {
            case IOSRelayToolCatalog.sendToDeviceToolName:
                let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                guard !message.isEmpty else {
                    return encodeJSON(["ok": false, "error": "invalid_args", "message": "请提供要发送的消息内容 message。"])
                }
                let includeContext = (args["includeContext"] as? Bool) ?? false
                let requestedAttachments = (args["attachmentIds"] as? [String] ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .prefix(4)
                let explicitDeviceId = ((args["deviceId"] as? String)?
                    .trimmingCharacters(in: .whitespacesAndNewlines))
                    .flatMap { $0.isEmpty ? nil : $0 }

                let selfId = store.connection?.deviceId
                let revision = store.deviceListRevision
                var peers = store.pairedDevicesCapabilities.filter { $0.deviceId != selfId }
                if peers.isEmpty, let activeClient = clientProvider?() ?? store.client,
                   let fetched = try? await activeClient.fetchDeviceCapabilities(collabEnabled: store.collabEnabled),
                   store.deviceListRevision == revision, clientProvider != nil || store.client === activeClient {
                    if clientProvider == nil {
                        store.pairedDevicesCapabilities = fetched
                    }
                    peers = fetched.filter { $0.deviceId != selfId }
                }
                let peerList: [[String: Any]] = peers.map { peer in
                    [
                        "deviceId": peer.deviceId,
                        "deviceName": peer.deviceName,
                        "platform": peer.platform,
                        "live": peer.live
                    ]
                }

                let resolvedDeviceId: String
                let resolvedDeviceName: String
                if let explicitDeviceId {
                    if let matched = peers.first(where: { $0.deviceId == explicitDeviceId }) {
                        resolvedDeviceId = matched.deviceId
                        resolvedDeviceName = matched.deviceName
                    } else if peers.isEmpty && clientProvider != nil {
                        resolvedDeviceId = explicitDeviceId
                        resolvedDeviceName = explicitDeviceId
                    } else {
                        return encodeJSON([
                            "ok": false,
                            "error": "unknown_device",
                            "message": "未找到对应的已配对设备，请从下方设备列表中选择精确的 deviceId 重新发送。",
                            "devices": peerList
                        ])
                    }
                } else if peers.count == 1 {
                    resolvedDeviceId = peers[0].deviceId
                    resolvedDeviceName = peers[0].deviceName
                } else if peers.count > 1 {
                    return encodeJSON([
                        "ok": false,
                        "error": "target_device_required",
                        "message": "当前已配对多台设备，请明确指定目标 deviceId 后再发送。",
                        "devices": peerList
                    ])
                } else {
                    return encodeJSON([
                        "ok": false,
                        "error": "no_paired_device",
                        "message": "当前没有已配对的其他设备，请先在「设置 › Amber 多终端」中完成配对。",
                        "devices": []
                    ])
                }

                // H-01: Require host-issued egress authorization bound to this conversation and target device
                // BEFORE reading any conversation context or uploading attachments.
                guard egressAuthorization?.consume(
                    name: name,
                    arguments: arguments,
                    conversationId: conversationId,
                    target: resolvedDeviceId,
                    pairingDeviceId: store.connection?.deviceId
                ) == true else {
                    return encodeJSON([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标设备与消息内容后，才能发送。"
                    ])
                }

                let activeClient = clientProvider?() ?? store.client
                guard let activeClient else {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "请先连接 Amber 云端后再发送给其他设备。"])
                }
                guard let sourceConversationId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !sourceConversationId.isEmpty else {
                    return encodeJSON(["ok": false, "error": "missing_source_conversation", "message": "当前对话标识缺失，无法发起跨端往返。"])
                }

                let roundtripId = "rt_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
                var uploadedAttachments: [CrossDeviceHandoffAttachment] = []
                for ref in requestedAttachments {
                    if FileManager.default.fileExists(atPath: ref) {
                        let url = URL(fileURLWithPath: ref)
                        guard let data = try? Data(contentsOf: url),
                              !data.isEmpty,
                              data.count <= MacGatewayClient.relayMaxDecodedBytes - CrossDeviceRoundtripAttachment.relayText.utf8.count else { continue }
                        let fileName = url.lastPathComponent.isEmpty ? "attachment" : url.lastPathComponent
                        let mime = Self.mimeTypeForFilename(fileName)
                        let kind = mime.lowercased().hasPrefix("image/") ? "image" : "file"
                        if let meta = try? await activeClient.createRelayItem(
                            IOSRelayItemCreateRequest(
                                kind: kind,
                                targetDeviceId: resolvedDeviceId,
                                mimeType: mime,
                                filename: fileName,
                                text: CrossDeviceRoundtripAttachment.relayText,
                                dataBase64: data.base64EncodedString(),
                                ttlSeconds: 900, scope: "collaboration", taskId: roundtripId, silent: true
                            )
                        ) {
                            uploadedAttachments.append(
                                CrossDeviceHandoffAttachment(relayId: meta.id, mimeType: mime, name: fileName)
                            )
                        }
                    } else if let existing = try? await activeClient.getRelayItem(id: ref) {
                        uploadedAttachments.append(
                            CrossDeviceHandoffAttachment(
                                relayId: existing.id,
                                mimeType: existing.mimeType,
                                name: existing.filename ?? "attachment"
                            )
                        )
                    }
                }

                var outgoingMessages: [CrossDeviceHandoffMessage] = []
                var continuityPacket: IOSHandoffContinuityPacket? = nil
                var topicTitle: String? = nil
                if includeContext {
                    let context = if let roundtripContextProvider {
                        await roundtripContextProvider(sourceConversationId, message)
                    } else {
                        await store.activeRoundtripContextProvider?(sourceConversationId, message)
                    }
                    if let context {
                        outgoingMessages.append(contentsOf: context.recentMessages.suffix(6))
                        continuityPacket = context.continuity
                        topicTitle = context.title
                    }
                }
                outgoingMessages.append(
                    CrossDeviceHandoffMessage(
                        role: "user",
                        text: String(message.prefix(4_000)),
                        attachments: uploadedAttachments.isEmpty ? nil : uploadedAttachments
                    )
                )

                PendingDeviceReply.track(.init(conversationId: sourceConversationId, target: resolvedDeviceId),
                                         id: roundtripId, defaults: store.defaults)
                let request = CrossDeviceHandoffBuilder.buildRequest(
                    kind: "continue",
                    roundtripId: roundtripId,
                    autoReturn: true,
                    host: "local",
                    targetDeviceId: resolvedDeviceId,
                    sourceDeviceName: UIDevice.current.name,
                    sourceConversationId: sourceConversationId,
                    title: topicTitle ?? "跨端消息",
                    summary: String(message.prefix(CrossDeviceHandoffBuilder.maxSummaryCharacters)),
                    messages: outgoingMessages,
                    pendingTask: String(message.prefix(1_000)),
                    continuity: continuityPacket
                )

                var sentID: String?
                defer {
                    if sentID != roundtripId, PendingDeviceReply.load(store.defaults)[roundtripId]?.negotiatedDelivery != true,
                       PendingDeviceReply.claim(id: roundtripId, conversationId: sourceConversationId,
                                                source: resolvedDeviceId, defaults: store.defaults), let sentID {
                        PendingDeviceReply.track(.init(conversationId: sourceConversationId, target: resolvedDeviceId),
                                                 id: sentID, defaults: store.defaults)
                    }
                }
                let created: IOSHandoffItem?
                if let customClient = clientProvider?() {
                    created = try await customClient.createUnifiedHandoff(request)
                } else {
                    created = await store.createUnifiedConversationHandoff(request)
                }
                guard let created else {
                    return encodeJSON(["ok": false, "error": "send_failed", "message": "暂时无法发给 \(resolvedDeviceName)，请确认跨端连接后重试。"])
                }
                let serverID = created.roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolvedRoundtripId = serverID.isEmpty ? roundtripId : serverID
                sentID = resolvedRoundtripId
                if PendingDeviceReply.load(store.defaults)[roundtripId] != nil {
                    store.registerOutgoingTask(roundtripId: resolvedRoundtripId, conversationId: sourceConversationId,
                                               target: resolvedDeviceId, name: resolvedDeviceName)
                }
                return encodeJSON([
                    "ok": true,
                    "roundtripId": resolvedRoundtripId,
                    "handoffId": created.id,
                    "targetDeviceId": resolvedDeviceId,
                    "targetDeviceName": resolvedDeviceName,
                    "awaitingReply": true,
                    "message": VoiceCallRuntimeRegistry.shared.isActive(forConversationId: sourceConversationId)
                        ? "对端正在执行，回执会自动推送到当前通话。"
                        : "对端正在执行，回执会自动返回当前对话。"
                ])

            case IOSRelayToolCatalog.deviceListToolName:
                let client = clientProvider?() ?? store.client
                if let customClient = clientProvider?() {
                    let snapshots = try await customClient.fetchDeviceCapabilities()
                    let entries = snapshots.map { item in
                        CrossDeviceListEntry(
                            deviceId: item.deviceId,
                            name: item.deviceName,
                            platform: item.platform,
                            online: item.live,
                            pushReachable: item.pushReachable,
                            lastActiveAt: item.updatedAtMs,
                            capabilities: item.tools,
                            toolSpecs: (item.toolSpecs?.isEmpty == false) ? item.toolSpecs : nil
                        )
                    }.sorted(by: CrossDeviceListEntry.sortByPresenceAndActivity)
                    guard let data = try? encoder.encode(entries), let text = String(data: data, encoding: .utf8) else {
                        return "[]"
                    }
                    return text
                }
                if client != nil {
                    await store.refreshPairedDevicesCapabilities()
                }
                let unified = store.effectivePairedDevicesCapabilities
                if unified.isEmpty && client == nil {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "当前尚未连接 Amber 云端，无法获取设备列表。"])
                }
                let entries = unified.map { item in
                    CrossDeviceListEntry(
                        deviceId: item.deviceId,
                        name: item.deviceName,
                        platform: item.platform,
                        online: item.live,
                        pushReachable: item.pushReachable,
                        isDirectConnected: store.peerDirectReadyDeviceIds.contains(item.deviceId),
                        lastActiveAt: item.updatedAtMs,
                        capabilities: item.tools,
                        toolSpecs: (item.toolSpecs?.isEmpty == false) ? item.toolSpecs : nil
                    )
                }.sorted(by: CrossDeviceListEntry.sortByPresenceAndActivity)
                guard let data = try? encoder.encode(entries), let text = String(data: data, encoding: .utf8) else {
                    return "[]"
                }
                return text

            case IOSRelayToolCatalog.deviceCallToolName:
                guard let deviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty,
                      let tool = (args["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !tool.isEmpty else {
                    return encodeJSON(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "invalid_args", "message": "缺少 deviceId 或 tool 参数"]])
                }
                if tool == IOSWatchVideo.rpc {
                    return encodeJSON(["callId": "", "status": "failed", "result": NSNull(),
                                       "error": ["code": "use_watch_video", "message": "请直接使用 watch_video 查看视频。"]])
                }
                if tool == "mac_run_task" || tool == "block_run",
                   egressAuthorization?.consume(name: name, arguments: arguments, conversationId: conversationId, target: deviceId, pairingDeviceId: store.connection?.deviceId) != true {
                    return encodeJSON(["ok": false, "status": tool == "block_run" ? "denied" : "pending_confirmation",
                                       "error": "egress_authorization_required"])
                }
                let rawArgs = (args["arguments"] as? [String: Any]) ?? [:]
                var jsonArgs = rawArgs.mapValues(CrossDeviceJSONValue.fromAny)
                if tool == "block_run" {
                    let depth = IOSBlockCall.current.path.count + 1
                    guard depth <= IOSBlockCall.maxDepth else { return IOSBlockCall.failure("depth_exceeded") }
                    jsonArgs["depth"] = .int(Int64(depth))
                }

                // Phase 2 §4: Optional in-place orchestration card updates when local Agent executes multi-step device_call.
                let rawOrchId = (args["orchestrationTaskId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let plannedSteps = args["plannedSteps"] as? [[String: Any]]
                let orchTaskId: String? = (rawOrchId?.isEmpty == false)
                    ? rawOrchId
                    : ((plannedSteps?.isEmpty == false) ? "orch_\(UUID().uuidString.lowercased().prefix(8))" : nil)
                let stepTitle = ((args["stepTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? CrossDeviceCapabilityDisplay.humanLabel(for: tool)
                let stepId = ((args["stepId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
                    ?? "step_\(UUID().uuidString.lowercased().prefix(6))"
                let orchTitle = args["orchestrationTitle"] as? String
                let isFinalStep = (args["isFinalStep"] as? Bool) ?? false
                let finalSummary = args["finalSummary"] as? String
                let targetName = store.effectivePairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"

                var orchestration: CrossDevicePendingCall.Orchestration?
                if let orchTaskId, let resolvedInserter {
                    let runningCard = IOSCrossDeviceOrchestrationTracker.shared.beginStep(
                        taskId: orchTaskId,
                        orchestrationTitle: orchTitle,
                        stepId: stepId,
                        stepTitle: stepTitle,
                        targetDeviceId: deviceId,
                        targetDeviceName: targetName,
                        tool: tool,
                        plannedSteps: plannedSteps
                    )
                    _ = await resolvedInserter(runningCard, conversationId)
                    let actualStepId = runningCard.payload.currentStepIndex.flatMap { index in
                        runningCard.payload.steps.flatMap { $0.indices.contains(index) ? $0[index].stepId : nil }
                    } ?? stepId
                    orchestration = .init(card: runningCard, stepId: actualStepId, isFinalStep: isFinalStep, finalSummary: finalSummary)
                }

                let response: CrossDeviceCallResponse
                let customClient = clientProvider?()
                let receiver = store.connection?.deviceId
                let screenshotClient = customClient ?? store.client
                if let customClient {
                    response = try await customClient.invokeDeviceCall(
                        targetDeviceId: deviceId,
                        request: CrossDeviceCallRequest(
                            tool: tool,
                            arguments: jsonArgs,
                            waitSeconds: tool == "mac_run_task" ? 0 : 20,
                            conversationId: conversationId
                        )
                    )
                } else {
                    let result = await store.invokeRemoteDeviceCall(
                        deviceId: deviceId,
                        tool: tool,
                        arguments: jsonArgs,
                        waitSeconds: tool == "screen.record" || tool == "mac_run_task" ? 0 : 20,
                        conversationId: conversationId,
                        orchestration: orchestration
                    )
                    switch result {
                    case .success(let callResponse):
                        response = callResponse
                    case .failure(MacGatewayError.notFound):
                        if let orchTaskId, let resolvedInserter,
                           let failedCard = IOSCrossDeviceOrchestrationTracker.shared.finishStep(
                            taskId: orchTaskId, stepId: orchestration?.stepId ?? stepId, response: nil,
                            errorMessage: "当前云端版本暂不支持直接调用其他设备", isFinalStep: true, finalSummary: nil
                           ) {
                            _ = await resolvedInserter(failedCard, conversationId)
                        }
                        return encodeJSON(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "unsupported", "message": "当前云端版本暂不支持直接调用其他设备"]])
                    case .failure(let error):
                        if let orchTaskId, let resolvedInserter,
                           let failedCard = IOSCrossDeviceOrchestrationTracker.shared.finishStep(
                            taskId: orchTaskId, stepId: orchestration?.stepId ?? stepId, response: nil,
                            errorMessage: error.localizedDescription, isFinalStep: isFinalStep, finalSummary: finalSummary
                           ) {
                            _ = await resolvedInserter(failedCard, conversationId)
                        }
                        return encodeJSON(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "call_failed", "message": error.localizedDescription]])
                    }
                }
                if response.status != "pending", let orchTaskId, let resolvedInserter,
                   let updatedCard = IOSCrossDeviceOrchestrationTracker.shared.finishStep(
                    taskId: orchTaskId,
                    stepId: orchestration?.stepId ?? stepId,
                    response: response,
                    errorMessage: response.error?.message,
                    isFinalStep: isFinalStep,
                    finalSummary: finalSummary
                   ) {
                    _ = await resolvedInserter(updatedCard, conversationId)
                }
                let output = await CrossDeviceScreenRelay.materializeToolScreenshot(
                    response, tool: tool, defaults: store.defaults, deviceId: receiver,
                    trustedDirectScreenshotPath: response.localScreenshotPath,
                    fetch: { id in
                        guard let full = try? await screenshotClient?.getRelayItem(id: id),
                              full.id == id, full.sourceDeviceId == deviceId,
                              receiver == nil || full.targetDeviceId == nil || full.targetDeviceId == receiver,
                              let base64 = full.dataBase64, !Task.isCancelled else { return nil }
                        return (base64, full.mimeType, full.filename)
                    },
                    persist: { MacGatewayStore.persistCrossDeviceMedia(data: $0, mimeType: $1, preferredName: $2) }
                )
                guard let data = try? encoder.encode(output), let text = String(data: data, encoding: .utf8) else {
                    return encodeJSON(["callId": response.callId, "status": response.status])
                }
                return text

            case IOSRelayToolCatalog.deviceScreenRecordToolName:
                // Phase 2 F-lite: iOS does NOT execute local screen recording; it requests another online device (Mac/Android)
                // to record a 1–30s H.264 MP4 clip and inserts a playable `crossDeviceCard(kind: .screen)` video card.
                let requestedDeviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedDeviceId = (requestedDeviceId?.isEmpty == false) ? requestedDeviceId : nil
                guard let targetDeviceId = normalizedDeviceId,
                      targetDeviceId != store.connection?.deviceId else {
                    return encodeJSON([
                        "ok": false,
                        "error": "screen_record_unsupported",
                        "message": "iOS 设备暂不作为录屏执行端，请指定在线的 Mac 或 Android 设备"
                    ])
                }
                let rawSeconds = (args["seconds"] as? NSNumber)?.intValue ?? 10
                let clampedSeconds = min(30, max(1, rawSeconds))
                let client = clientProvider?() ?? store.client
                guard let client else {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "请先连接 Amber 云端后再发起录屏"])
                }
                let callResponse: CrossDeviceCallResponse
                do {
                    let recordArgs: [String: CrossDeviceJSONValue] = ["seconds": .int(Int64(clampedSeconds))]
                    if clientProvider != nil {
                        callResponse = try await client.invokeDeviceCall(
                            targetDeviceId: targetDeviceId,
                            request: .init(tool: "screen.record", arguments: recordArgs, waitSeconds: 0, conversationId: conversationId)
                        )
                    } else {
                        guard let conversationId else {
                            return encodeJSON(["ok": false, "message": "请在对话中发起录屏，以便接收录像"])
                        }
                        callResponse = try await store.invokeRemoteDeviceCall(
                            deviceId: targetDeviceId, tool: "screen.record", arguments: recordArgs,
                            waitSeconds: 0, conversationId: conversationId
                        ).get()
                    }
                } catch MacGatewayError.notFound {
                    if clientProvider == nil { store.cloudFeatureAvailability.screenRecordSupported = false }
                    return encodeJSON(["ok": false, "error": "unsupported", "message": "当前云端版本暂不支持远程录屏"])
                }
                if callResponse.status == "pending", !callResponse.callId.isEmpty {
                    return encodeJSON([
                        "ok": true, "status": "pending", "callId": callResponse.callId,
                        "message": "请在 App 内核对本次录屏请求。批准并录制完成后，录像会回到原对话。"
                    ])
                }
                let deviceName = store.pairedDevicesCapabilities.first { $0.deviceId == targetDeviceId }?.deviceName ?? "远程设备"
                guard let card = await screenRecordingCard(response: callResponse, deviceId: targetDeviceId, deviceName: deviceName, client: client) else {
                    return encodeJSON(["ok": false, "error": "screen_record_failed", "message": "未能取得录屏，请检查目标设备后重试"])
                }
                if let resolvedInserter { _ = await resolvedInserter(card, conversationId) }
                let result = callResponse.result?.objectValue ?? [:]
                return encodeJSON([
                    "relayId": result["relayId"]?.stringValue ?? "",
                    "durationMs": card.payload.durationMs ?? 0,
                    "sizeBytes": result["sizeBytes"]?.intValue ?? 0
                ])

            case IOSRelayToolCatalog.deviceScreenSnapshotToolName:
                let requestedDeviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedDeviceId = (requestedDeviceId?.isEmpty == false) ? requestedDeviceId : nil
                guard let normalizedDeviceId else {
                    return encodeJSON(["ok": false, "error": "screen_unavailable", "message": "此设备没有虚拟屏，请指定要查看的设备"])
                }
                let snapshotResult: Result<MacGatewayStore.RemoteScreenSnapshotResult, Error>
                if let customClient = clientProvider?() {
                    let resp = try await customClient.requestRemoteScreenPeek(deviceId: normalizedDeviceId, maxEdgePx: 1280, uploadToRelay: true)
                    guard resp.status == "ok", let sender = resp.deviceId else {
                        return encodeJSON(["ok": false, "error": "screen_unavailable", "message": resp.message ?? "当前没有支持看屏的在线设备"])
                    }
                    let b64: String?
                    let mime: String
                    if let relayId = resp.relayId {
                        let full = try await customClient.getRelayItem(id: relayId)
                        CrossDeviceInboxCardHistory.recordScreenRelay(
                            relayId, defaults: store.defaults, deviceId: store.connection?.deviceId, expiresAt: full.expiresAtMs
                        )
                        b64 = full.dataBase64
                        mime = full.mimeType.isEmpty ? "image/jpeg" : full.mimeType
                    } else {
                        b64 = resp.dataBase64
                        mime = resp.mimeType ?? "image/jpeg"
                    }
                    guard let b64, let data = Data(base64Encoded: b64), !data.isEmpty else {
                        return encodeJSON(["ok": false, "error": "invalid_image", "message": "未能解析屏幕画面"])
                    }
                    let saved = MacGatewayStore.persistCrossDeviceMedia(data: data, mimeType: mime, preferredName: "screen-\(sender.prefix(8))")
                    snapshotResult = .success(.init(imageData: data, mimeType: mime, deviceId: sender, deviceName: resp.deviceName ?? "远程设备", savedPath: saved, relayId: resp.relayId))
                } else {
                    snapshotResult = await store.requestRemoteScreenSnapshot(deviceId: normalizedDeviceId)
                }
                switch snapshotResult {
                case .success(let snap):
                    var output: [String: Any] = [
                        "ok": true, "deviceId": snap.deviceId, "deviceName": snap.deviceName,
                        "mimeType": snap.mimeType, "imageRef": snap.savedPath, "sizeBytes": snap.imageData.count
                    ]
                    if let relayId = snap.relayId {
                        output["relayId"] = relayId
                        output["duplicateScreenshotPreview"] = CrossDeviceInboxCardHistory.recordScreenRelay(
                            relayId, defaults: store.defaults, deviceId: store.connection?.deviceId, includesPreview: true
                        )
                    }
                    return encodeJSON(output)
                case .failure(MacGatewayError.notFound):
                    return encodeJSON(["ok": false, "error": "unsupported", "message": "当前云端版本暂不支持远程看屏"])
                case .failure(let error):
                    return encodeJSON(["ok": false, "error": "screen_failed", "message": error.localizedDescription])
                }

            case IOSRelayToolCatalog.deviceSendFileToolName:
                guard let deviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty else {
                    return encodeJSON(["ok": false, "error": "invalid_args", "message": "缺少目标设备 deviceId"])
                }
                let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let attachmentId = (args["attachmentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)

                // §1 & §5.1: Try Peer Direct streaming file transfer BEFORE requiring Cloud client, reading full file, or 8 MiB limit.
                if clientProvider == nil, let path, !path.isEmpty {
                    let url = URL(fileURLWithPath: path)
                    let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    guard fileSize > 0 else {
                        return encodeJSON(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    let fileName = url.lastPathComponent
                    let mimeType = Self.mimeTypeForFilename(fileName)
                    let hasDirectPath = store.peerDirectReadyDeviceIds.contains(deviceId)
                        || store.peerDirectTrustedPeers.contains(where: { $0.deviceId == deviceId })
                    if hasDirectPath || fileSize > Int64(MacGatewayClient.relayMaxDecodedBytes) {
                        do {
                            let outcome = try await store.sendFileWithLanFallback(
                                deviceId: deviceId,
                                fileURL: url,
                                filename: fileName,
                                mimeType: mimeType
                            )
                            let targetName = store.effectivePairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"
                            let card = CrossDeviceCard(
                                kind: .file,
                                cardId: "file:out:\(outcome.relayId ?? outcome.ticketId ?? UUID().uuidString.lowercased())",
                                sourceDeviceId: deviceId,
                                sourceDeviceName: targetName,
                                title: fileName,
                                status: .done,
                                createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                                payload: CrossDeviceCardPayload(
                                    name: fileName,
                                    mimeType: mimeType,
                                    sizeBytes: outcome.byteSize,
                                    relayId: outcome.relayId,
                                    localPath: path
                                )
                            )
                            if let resolvedInserter {
                                _ = await resolvedInserter(card, conversationId)
                            }
                            if let relayId = outcome.relayId {
                                return encodeJSON(["relayId": relayId, "sizeBytes": outcome.byteSize])
                            }
                            return encodeJSON(["lanTransfer": true, "ticketId": outcome.ticketId ?? "", "sizeBytes": outcome.byteSize])
                        } catch {
                            return encodeJSON(["ok": false, "error": "file_transfer_failed", "message": error.localizedDescription])
                        }
                    }
                }

                let client = clientProvider?() ?? store.client ?? store.mac.client
                guard let client else {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "请先连接 Amber 云端后再发送文件。"])
                }

                let fileData: Data
                let fileName: String
                let mimeType: String
                let localPath: String?
                if let path, !path.isEmpty {
                    let url = URL(fileURLWithPath: path)
                    let fileSize = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
                    guard fileSize > 0 else {
                        return encodeJSON(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    fileName = url.lastPathComponent
                    mimeType = Self.mimeTypeForFilename(fileName)
                    guard let loaded = try? Data(contentsOf: url), !loaded.isEmpty else {
                        return encodeJSON(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    guard loaded.count <= MacGatewayClient.relayMaxDecodedBytes else {
                        return encodeJSON(["ok": false, "error": "file_too_large", "message": CrossDeviceLanAccelError.fileTooLargeForCloud.localizedDescription])
                    }
                    fileData = loaded
                    localPath = path
                } else if let attachmentId, !attachmentId.isEmpty {
                    // Resolve an existing relay item or local attachment by id
                    let existing = try await client.getRelayItem(id: attachmentId)
                    guard let b64 = existing.dataBase64, let loaded = Data(base64Encoded: b64), !loaded.isEmpty else {
                        return encodeJSON(["ok": false, "error": "attachment_not_found", "message": "找不到对应附件"])
                    }
                    fileData = loaded
                    fileName = existing.filename ?? "attachment"
                    mimeType = existing.mimeType
                    localPath = MacGatewayStore.persistCrossDeviceMedia(data: loaded, mimeType: mimeType, preferredName: fileName)
                } else {
                    return encodeJSON(["ok": false, "error": "invalid_args", "message": "请提供 path 或 attachmentId"])
                }

                let kind = mimeType.lowercased().hasPrefix("image/") ? "image" : "file"
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: deviceId,
                        mimeType: mimeType,
                        filename: fileName,
                        dataBase64: fileData.base64EncodedString(),
                        ttlSeconds: 900
                    )
                )
                let targetName = store.effectivePairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"
                let card = CrossDeviceCard(
                    kind: .file,
                    cardId: "file:out:\(meta.id)",
                    sourceDeviceId: deviceId,
                    sourceDeviceName: targetName,
                    title: fileName,
                    status: .done,
                    createdAt: meta.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        name: fileName,
                        mimeType: mimeType,
                        sizeBytes: Int64(fileData.count),
                        relayId: meta.id,
                        localPath: localPath
                    )
                )
                if let resolvedInserter {
                    _ = await resolvedInserter(card, conversationId)
                }
                return encodeJSON(["relayId": meta.id])

            case IOSRelayToolCatalog.handoffToDeviceToolName:
                let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let kind = (rawKind == "return_result") ? "return_result" : "continue"
                let rawDeviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var targetDeviceId = (rawDeviceId?.isEmpty == false) ? rawDeviceId : nil
                var targetConversationId: String? = nil
                let rawPendingTask = (args["pendingTask"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let pendingTask = (rawPendingTask?.isEmpty == false) ? rawPendingTask : nil

                // Phase 2 §1.3 & H-01: `return_result` MUST bind strictly to the stored origin device & conversation
                // (never letting model arguments redirect it); `continue` pre-selects the sole online peer if omitted.
                if kind == "return_result" {
                    guard let convId = conversationId,
                          let origin = IOSHandoffOriginStore.origin(for: convId),
                          !origin.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return encodeJSON(["ok": false, "error": "missing_origin", "message": "找不到接力来源，无法把结果带回原设备"])
                    }
                    targetDeviceId = origin.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let originConv = origin.sourceConversationId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !originConv.isEmpty else {
                        return encodeJSON(["ok": false, "error": "missing_origin", "message": "找不到接力来源对话"])
                    }
                    targetConversationId = originConv
                } else if targetDeviceId == nil {
                    let selfId = store.connection?.deviceId
                    let onlinePeers = store.pairedDevicesCapabilities.filter { $0.live && $0.deviceId != selfId }
                    if onlinePeers.count == 1 {
                        targetDeviceId = onlinePeers[0].deviceId
                    } else if onlinePeers.count > 1 {
                        return encodeJSON(["ok": false, "error": "target_required", "message": "请选择一台设备接力"])
                    }
                }

                // H-01: Require explicit host authorization bound to this conversation, scope, and target
                // BEFORE reading local conversation history or uploading any attachments.
                guard egressAuthorization?.consume(name: name, arguments: arguments, conversationId: conversationId,
                    target: targetDeviceId, targetConversationId: targetConversationId, pairingDeviceId: store.connection?.deviceId) == true else {
                    return encodeJSON([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标设备与发送范围后，才能发送本机对话内容。"
                    ])
                }
                var request = if let handoffProvider {
                    await handoffProvider(targetDeviceId, pendingTask)
                } else {
                    await store.activeConversationFullHandoffProvider?(targetDeviceId, pendingTask, conversationId, kind == "return_result")
                }
                if var built = request {
                    if kind == "return_result" {
                        built.kind = "return_result"
                        if let targetDeviceId { built.targetDeviceId = targetDeviceId }
                        built.targetConversationId = targetConversationId
                    } else {
                        built.kind = "continue"
                        if let targetDeviceId { built.targetDeviceId = targetDeviceId }
                    }
                    request = built
                }
                guard let request else {
                    return encodeJSON(["ok": false, "error": "handoff_failed", "message": "暂时无法准备对话接力内容，请重试"])
                }
                let created: IOSHandoffItem?
                if let customClient = clientProvider?() {
                    created = try await customClient.createUnifiedHandoff(request)
                } else {
                    created = await store.createUnifiedConversationHandoff(request)
                }
                guard let created else {
                    return encodeJSON(["ok": false, "error": "handoff_failed", "message": "暂时无法发起对话接力，请确认已连接 Amber 云端"])
                }
                let targetName = targetDeviceId.flatMap { id in
                    store.pairedDevicesCapabilities.first(where: { $0.deviceId == id })?.deviceName
                } ?? "其他设备"
                return encodeJSON(["ok": true, "handoffId": created.id, "kind": kind, "targetDeviceName": targetName])

            case IOSRelayToolCatalog.delegateToToolName:
                let rawTarget = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                if rawTarget == "mac", !store.shouldRouteMacThroughCloud {
                    return encodeJSON(["ok": false, "error": "mac_unavailable",
                                       "message": store.macTaskUnavailableReason + "，普通跨端消息请使用 send_to_device。"])
                }
                guard rawTarget == "cloud" || (rawTarget == "mac" && args["ifBackgroundExpires"] as? Bool != true),
                      let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !task.isEmpty else {
                    return encodeJSON(["ok": false, "error": "invalid_args", "message": "请提供有效的执行端和任务，后台接力仅支持云端"])
                }
                // Consume the one-use grant for the exact conversation and destination before dispatch.
                guard egressAuthorization?.consume(name: name, arguments: arguments, conversationId: conversationId,
                    target: store.delegationTarget(rawTarget).id, pairingDeviceId: store.connection?.deviceId) == true else {
                    return encodeJSON([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标端与任务内容后，才能委派到远端执行。"
                    ])
                }
                if rawTarget == "cloud", args["ifBackgroundExpires"] != nil {
                    guard let deferred = try? JSONDecoder().decode(
                        IOSChatCloudContinuation.Option.self, from: Data(arguments.utf8)
                    ) else {
                        return encodeJSON(["ok": false, "error": "invalid_args"])
                    }
                    if deferred.ifBackgroundExpires {
                        guard let connection = store.connection, store.isReachable == true,
                              let conversationId, IOSChatCloudContinuation.acceptableGoal(task) else {
                            return encodeJSON(["ok": false, "message": "暂时无法预留云端接力，请在本机继续。"])
                        }
                        // The one-use grant above authorizes exactly this task. The run ledger
                        // retains the receipt. No network submission takes place at this point.
                        return encodeJSON([
                            "ok": true, "status": "background_standby", "task": task,
                            "binding": IOSChatCloudContinuation.binding(connection, conversationId),
                            "message": "尚未派发，请在本机继续。仅在后台保活失败时尝试交棒。"
                        ])
                    }
                }
                let targetLabel = rawTarget == "mac" ? "Mac" : "云端"
                let execResult: Result<DelegateExecutionOutcome, Error>
                if let delegateExecutor {
                    execResult = await delegateExecutor(rawTarget, task, conversationId)
                } else {
                    execResult = await executeLiveDelegation(
                        target: rawTarget,
                        task: task,
                        conversationId: conversationId ?? UUID().uuidString.lowercased(),
                        store: store
                    )
                }
                switch execResult {
                case .success(let outcome):
                    let messageKey = outcome.deviceCallId.map { "device-call:\($0)" }
                        ?? "result:\(rawTarget):\(outcome.requestId ?? outcome.workItemId ?? UUID().uuidString.lowercased())"
                    return encodeJSON([
                        "ok": outcome.status != .failed,
                        "target": rawTarget,
                        "targetLabel": targetLabel,
                        "status": outcome.status.rawValue,
                        "summary": outcome.summary,
                        "detailText": outcome.detailText,
                        "workItemId": outcome.workItemId ?? "",
                        "callId": outcome.deviceCallId ?? "",
                        "messageKey": messageKey
                    ])
                case .failure(let error):
                    return encodeJSON(["ok": false, "error": "delegate_failed", "message": error.localizedDescription])
                }

            case IOSRelayToolCatalog.sendToolName:
                // Legacy alias pointing to unified send behavior (supports path as well as text/dataBase64)
                let client = clientProvider?() ?? store.client ?? store.mac.client
                guard let client else {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "当前尚未配对云端或 Mac，无法使用跨端快传。"])
                }
                if let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
                    let targetId = ((args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String)) ?? ""
                    let aliasedArgs = encodeJSON(["deviceId": targetId, "path": path])
                    if !targetId.isEmpty {
                        return await execute(
                            name: IOSRelayToolCatalog.deviceSendFileToolName,
                            arguments: aliasedArgs,
                            conversationId: conversationId,
                            store: store,
                            clientProvider: clientProvider,
                            cardInserter: resolvedInserter,
                            clipboardWriter: clipboardWriter
                        )
                    }
                }
                let kind = ((args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "clipboard"
                let mimeType = ((args["mimeType"] as? String) ?? (args["mime_type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "text/plain"
                let request = IOSRelayItemCreateRequest(
                    kind: kind,
                    targetDeviceId: (args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String) ?? (args["target_device_id"] as? String),
                    targetPlatform: (args["targetPlatform"] as? String) ?? (args["target_platform"] as? String),
                    mimeType: mimeType,
                    filename: args["filename"] as? String,
                    text: args["text"] as? String,
                    dataBase64: (args["dataBase64"] as? String) ?? (args["data_base64"] as? String),
                    ttlSeconds: (args["ttlSeconds"] as? Int) ?? (args["ttl_seconds"] as? Int)
                )
                let meta = try await client.createRelayItem(request)
                let obj = (try? JSONSerialization.jsonObject(with: encoder.encode(meta))) ?? [:]
                return encodeJSON(["ok": true, "relayId": meta.id, "item": obj])

            case IOSRelayToolCatalog.listToolName:
                let client = clientProvider?() ?? store.client ?? store.mac.client
                guard let client else {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "当前尚未配对云端或 Mac，无法查看收件箱。"])
                }
                let since = (args["since"] as? NSNumber)?.int64Value ?? 0
                let targetSelf = (args["targetSelf"] as? Bool) ?? (args["target_self"] as? Bool) ?? true
                let list = try await client.listRelayItems(since: since, targetSelf: targetSelf)
                let obj = (try? JSONSerialization.jsonObject(with: encoder.encode(list))) ?? [:]
                return encodeJSON(["ok": true, "inbox": obj])

            case IOSRelayToolCatalog.receiveToolName:
                // §3: NEVER put raw dataBase64 into model context! Persist file/image locally and emit a crossDeviceCard.
                let client = clientProvider?() ?? store.client ?? store.mac.client
                guard let client else {
                    return encodeJSON(["ok": false, "error": "not_paired", "message": "当前尚未配对云端或 Mac，无法接收跨端内容。"])
                }
                guard let id = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                    return encodeJSON(["ok": false, "error": "invalid_args", "message": "缺少接力条目 id"])
                }
                let full = try await client.getRelayItem(id: id)
                if (args["copyToClipboard"] as? Bool) == true, let text = full.text, !text.isEmpty {
                    if let clipboardWriter {
                        clipboardWriter(text)
                    } else {
                        UIPasteboard.general.string = text
                    }
                }
                let isImage = full.kind == "image" || full.mimeType.lowercased().hasPrefix("image/")
                let receivingDevice = store.connection?.deviceId ?? store.mac.connection?.deviceId
                let history = receivingDevice.map {
                    CrossDeviceInboxCardHistory.load(defaults: store.defaults, deviceId: $0, now: Int64(Date().timeIntervalSince1970 * 1_000))
                } ?? [:]
                let isCapture = CrossDeviceScreenRelay.isCapture(id: full.id, mimeType: full.mimeType, filename: full.filename,
                                                                 textPreview: full.textPreview, history: history)
                var savedLocalPath: String? = nil
                var duplicatePreview = false
                let binary = full.dataBase64.flatMap { Data(base64Encoded: $0) }
                    ?? (full.kind == "file" ? full.text.map { Data($0.utf8) } : nil)
                if let decoded = binary, !decoded.isEmpty {
                    let preferredName = full.filename ?? (isImage ? "relay-image-\(full.id.prefix(8))" : "relay-file-\(full.id.prefix(8))")
                    savedLocalPath = MacGatewayStore.persistCrossDeviceMedia(data: decoded, mimeType: full.mimeType, preferredName: preferredName)
                    if isCapture {
                        duplicatePreview = CrossDeviceInboxCardHistory.recordScreenRelay(
                            full.id, defaults: store.defaults, deviceId: receivingDevice, expiresAt: full.expiresAtMs,
                            includesPreview: isImage && savedLocalPath?.isEmpty == false
                        )
                    } else if let resolvedInserter {
                        let card = CrossDeviceCard(
                            kind: .file,
                            cardId: "file:in:\(full.id)",
                            sourceDeviceId: full.sourceDeviceId,
                            sourceDeviceName: full.sourceDeviceName,
                            title: full.filename ?? "跨设备文件",
                            status: .done,
                            createdAt: full.createdAtMs,
                            payload: CrossDeviceCardPayload(
                                name: full.filename ?? "未命名文件",
                                mimeType: full.mimeType,
                                sizeBytes: full.byteSize,
                                relayId: full.id,
                                localPath: savedLocalPath
                            )
                        )
                        if await resolvedInserter(card, conversationId) {
                            CrossDeviceInboxCardHistory.recordRelayCard(
                                full.id, defaults: store.defaults, deviceId: receivingDevice, expiresAt: full.expiresAtMs
                            )
                        }
                    }
                }
                // Intentionally omit `dataBase64` from model-visible output!
                if full.kind == "file", !isImage {
                    return encodeJSON(["ok": true, "item": [
                        "filename": full.filename ?? "未命名文件",
                        "summary": full.textPreview ?? "原始文件已保存到对话卡片"
                    ]])
                }
                var safeItem: [String: Any] = [
                    "id": full.id,
                    "kind": full.kind,
                    "sourceDeviceId": full.sourceDeviceId,
                    "sourceDeviceName": full.sourceDeviceName,
                    "sourcePlatform": full.sourcePlatform,
                    "mimeType": full.mimeType,
                    "byteSize": full.byteSize,
                    "createdAtMs": full.createdAtMs
                ]
                if let filename = full.filename { safeItem["filename"] = filename }
                if isCapture {
                    safeItem["processScreenshot"] = true
                    safeItem["duplicateScreenshotPreview"] = duplicatePreview
                }
                if let textPreview = full.textPreview { safeItem["summary"] = textPreview }
                if let text = full.text, !text.isEmpty, full.kind == "clipboard" || full.dataBase64 == nil {
                    safeItem["text"] = String(text.prefix(8_000))
                }
                if let savedLocalPath {
                    safeItem["localPath"] = savedLocalPath
                    if isImage {
                        safeItem["imageRef"] = savedLocalPath
                    }
                }
                return encodeJSON(["ok": true, "item": safeItem])

            default:
                return encodeJSON(["ok": false, "error": "unsupported_tool"])
            }
        } catch {
            return encodeJSON(["ok": false, "error": "cross_device_failed", "message": error.localizedDescription])
        }
    }

    private static func executeLiveDelegation(
        target: String,
        task: String,
        conversationId: String,
        store: MacGatewayStore
    ) async -> Result<DelegateExecutionOutcome, Error> {
        // Phase 2 §3.2 / §3.4: When delegating to Mac and Cloud has an online Mac device,
        // automatically route via Cloud `device_call(mac, "mac_run_task")`.
        if target == "mac", store.shouldRouteMacThroughCloud, let cloudMac = store.onlineCloudMacDevice {
            let result = await store.invokeRemoteDeviceCall(
                deviceId: cloudMac.deviceId,
                tool: "mac_run_task",
                arguments: [
                    "task": .string(task),
                    "conversationId": .string(conversationId)
                ],
                waitSeconds: 0,
                conversationId: conversationId
            )
            switch result {
            case .failure(let error):
                return .failure(error)
            case .success(let response):
                let accepted = response.result?.objectValue?["accepted"] == .bool(true)
                let status: CrossDeviceCard.Status = switch response.status {
                case "completed", "ok": accepted ? .running : .done
                case "pending", "running": .running
                default: .failed
                }
                let detail = response.error?.message ?? ["output", "summary", "text", "message"]
                        .lazy
                        .compactMap { response.result?.objectValue?[$0]?.stringValue }
                        .first
                    ?? (status == .running ? "已交给 Mac 执行" : (status == .done ? "已完成" : "Mac 暂时无法接手任务"))
                let outputFields = response.result?.objectValue
                return .success(
                    DelegateExecutionOutcome(
                        status: status,
                        summary: String(detail.prefix(160)),
                        detailText: outputFields?["detailText"]?.stringValue ?? detail,
                        attachments: CrossDeviceCardAttachment.deviceCallAttachments(from: outputFields) ?? [],
                        workItemId: response.progress?.workItemId,
                        requestId: response.callId,
                        deviceCallId: response.callId.isEmpty ? nil : response.callId
                    )
                )
            }
        }
        let role: MacGatewayEndpointRole = (target == "mac") ? .mac : .cloud
        let slot = store.slot(for: role)
        guard slot.connection != nil else {
            let label = (role == .mac) ? "Mac" : "云端"
            return .failure(MacGatewayError.server("尚未连接 \(label)，请先在「设置 › Amber 多终端」中配对后再试。"))
        }
        let requestId = UUID().uuidString.lowercased()
        let submitResult = await store.delegateInUnifiedTimeline(
            to: role,
            text: task,
            conversationId: conversationId,
            requestId: requestId
        )
        switch submitResult {
        case .failure(let error):
            return .failure(error)
        case .success(let receipt):
            let workItemId = receipt.workItemIds.first
            // Poll briefly (up to 45s) for synchronous completion; if still running, return running card and write back on completion.
            let deadline = Date().addingTimeInterval(45)
            while Date() < deadline && !Task.isCancelled {
                _ = await slot.pollCloudDialogueEvents(reconcileSubmissions: false)
                if let matched = slot.cloudDialogueEvents.last(where: { event in
                    let matchesWork = (workItemId != nil && event.workItemId == workItemId)
                        || (event.causedByRequestId == requestId)
                    guard matchesWork else { return false }
                    return event.isUnifiedDelegationTerminal
                }) {
                    let detail = matched.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    let summary = detail.isEmpty ? "已完成" : String(detail.prefix(160))
                    let rawAttachments: [MacGatewayDialogueAttachmentMeta] = matched.attachments ?? []
                    let attachments: [CrossDeviceCardAttachment] = rawAttachments.map { att in
                        CrossDeviceCardAttachment(
                            name: att.filename ?? "附件",
                            mimeType: att.mimeType,
                            sizeBytes: att.byteSize,
                            relayId: att.relayId
                        )
                    }
                    let status: CrossDeviceCard.Status = matched.outcome == nil || matched.outcome == .completed ? .done : .failed
                    return .success(
                        DelegateExecutionOutcome(
                            status: status,
                            summary: summary,
                            detailText: detail,
                            attachments: attachments,
                            workItemId: workItemId ?? matched.workItemId,
                            requestId: requestId
                        )
                    )
                }
                try? await Task.sleep(for: .milliseconds(800))
            }
            return .success(
                DelegateExecutionOutcome(
                    status: .running,
                    summary: "已交给\(role == .mac ? " Mac " : "云端")执行，完成后结果会自动回到当前对话。",
                    detailText: task,
                    attachments: [],
                    workItemId: workItemId,
                    requestId: requestId
                )
            )
        }
    }

    static func mimeTypeForFilename(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "doc": return "application/msword"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "txt", "md": return "text/plain"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }

    static func screenRecordingCard(
        response: CrossDeviceCallResponse, deviceId: String, deviceName: String, client: MacGatewayClient
    ) async -> CrossDeviceCard? {
        guard response.status == "completed" || response.status == "ok",
              let result = response.result?.objectValue,
              let relayId = result["relayId"]?.stringValue, !relayId.isEmpty,
              let video = try? await client.getRelayItem(id: relayId),
              let videoBytes = video.dataBase64.flatMap({ Data(base64Encoded: $0) }), !videoBytes.isEmpty,
              !Task.isCancelled else { return nil }
        let videoPath = MacGatewayStore.persistCrossDeviceMedia(
            data: videoBytes, mimeType: "video/mp4", preferredName: video.filename ?? "screen-record.mp4"
        )
        guard !videoPath.isEmpty else { return nil }
        var posterPath: String?
        if let posterRef = result["posterRef"]?.stringValue,
           let poster = try? await client.getRelayItem(id: posterRef),
           let bytes = poster.dataBase64.flatMap({ Data(base64Encoded: $0) }), !bytes.isEmpty {
            let path = MacGatewayStore.persistCrossDeviceMedia(
                data: bytes, mimeType: poster.mimeType, preferredName: poster.filename ?? "screen-poster.jpg"
            )
            if !path.isEmpty { posterPath = path }
        }
        if posterPath == nil { posterPath = await extractAndPersistFirstFrame(videoPath: videoPath) }

        return CrossDeviceCard(
            kind: .screen, cardId: "file:in:\(relayId)", sourceDeviceId: deviceId, sourceDeviceName: deviceName,
            title: "\(deviceName) 屏幕录制", status: .done, createdAt: video.createdAtMs,
            payload: .init(videoRef: videoPath, durationMs: result["durationMs"]?.intValue, posterRef: posterPath)
        )
    }

    private static func extractAndPersistFirstFrame(videoPath: String) async -> String? {
        let asset = AVURLAsset(url: URL(fileURLWithPath: videoPath))
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        let cgImage: CGImage? = await withCheckedContinuation { continuation in
            generator.generateCGImageAsynchronously(for: .zero) { image, _, _ in
                continuation.resume(returning: image)
            }
        }
        guard let cgImage,
              let jpeg = UIImage(cgImage: cgImage).jpegData(compressionQuality: 0.75),
              !jpeg.isEmpty else {
            return nil
        }
        let saved = MacGatewayStore.persistCrossDeviceMedia(data: jpeg, mimeType: "image/jpeg", preferredName: "video-poster.jpg")
        return saved.isEmpty ? nil : saved
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encode_failed"}"#
        }
        return text
    }
}
