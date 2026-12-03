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
    var updatedAtMs: Int64

    var id: String { deviceId }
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

    func fetchDeviceCapabilities() async throws -> [IOSPairedDeviceCapabilitiesSnapshot] {
        let data = try await sendData("GET", "/v2/devices/capabilities")
        return try JSONDecoder().decode([IOSPairedDeviceCapabilitiesSnapshot].self, from: data)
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
        let data = try await sendData("GET", "/v2/relay/items/\(encodedId)", slow: true)
        return try JSONDecoder().decode(IOSRelayItemFull.self, from: data)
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

    /// Converts pending iOS composer images and selected file preview into `attachments-v1` inputs.
    /// Payloads larger than 128 KiB are uploaded to `/v2/relay/items` first to obtain a `relayId`.
    static func prepareAttachments(
        imageDataURLs: [String],
        selectedFile: SelectedDocumentReadResult?,
        client: MacGatewayClient
    ) async throws -> [MacGatewayDialogueAttachmentInput] {
        guard imageDataURLs.count + (selectedFile == nil ? 0 : 1) <= 6 else {
            throw MacGatewayError.server(macGatewayL("一次最多发送 6 个附件，草稿已保留。"))
        }
        let images = try imageDataURLs.map { url in
            guard let parsed = parseDataURL(url), parsed.mimeType.lowercased().hasPrefix("image/") else {
                throw MacGatewayError.server(macGatewayL("无法读取图片或图片超过 8 MiB，草稿已保留。"))
            }
            return parsed
        }
        let fileData = selectedFile.map { Data($0.preview.utf8) }
        guard fileData?.isEmpty != true else {
            throw MacGatewayError.server(macGatewayL("文件没有可发送的文本，草稿已保留。"))
        }
        let totalBytes = images.reduce(fileData?.count ?? 0) { $0 + $1.decodedByteCount }
        guard totalBytes <= MacGatewayClient.relayMaxDecodedBytes else {
            throw MacGatewayError.server(macGatewayL("附件总大小超过 8 MiB，草稿已保留。"))
        }
        guard !images.isEmpty || fileData != nil else { return [] }
        try await client.requireDialogueAttachments()

        var attachments: [MacGatewayDialogueAttachmentInput] = []
        for (idx, parsed) in images.enumerated() {
            let ext = parsed.mimeType.contains("png") ? "png" : (parsed.mimeType.contains("webp") ? "webp" : "jpg")
            let filename = "image-\(idx + 1).\(ext)"
            if parsed.decodedByteCount > MacGatewayClient.relayInlineAttachmentThresholdBytes {
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: "image",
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

        if let file = selectedFile, let fileData {
            let b64 = fileData.base64EncodedString()
            if fileData.count > MacGatewayClient.relayInlineAttachmentThresholdBytes {
                let meta = try await client.createRelayItem(
                    IOSRelayItemCreateRequest(
                        kind: "file",
                        mimeType: "text/plain",
                        filename: file.fileName,
                        dataBase64: b64,
                        ttlSeconds: 3600
                    )
                )
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        relayId: meta.id,
                        mimeType: "text/plain",
                        filename: file.fileName,
                        caption: file.note
                    )
                )
            } else {
                attachments.append(
                    MacGatewayDialogueAttachmentInput(
                        mimeType: "text/plain",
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

// MARK: - Local Agent Tools (relay_send_to_device / relay_list_inbox / relay_receive_item)

enum IOSRelayToolCatalog {
    nonisolated static let sendToolName = "relay_send_to_device"
    nonisolated static let listToolName = "relay_list_inbox"
    nonisolated static let receiveToolName = "relay_receive_item"
    nonisolated static let toolNames: Set<String> = [sendToolName, listToolName, receiveToolName]

    nonisolated static var declarations: [Tool] {
        [sendDeclaration, listDeclaration, receiveDeclaration]
    }

    nonisolated static var sendDeclaration: Tool {
        makeTool(
            name: sendToolName,
            description: "通过跨端接力（Amber Drop）将剪贴板文本、图片或文件短时加密发送到已配对的其他设备（Mac/Android/鸿蒙/iOS）。",
            schema: """
            {
              "type": "object",
              "properties": {
                "kind": { "type": "string", "enum": ["clipboard", "image", "file"], "description": "接力内容类型" },
                "targetDeviceId": { "type": "string", "description": "可选：目标设备 ID" },
                "targetPlatform": { "type": "string", "enum": ["ios", "macos", "android", "harmony"], "description": "可选：目标平台" },
                "mimeType": { "type": "string", "description": "MIME 类型，默认 text/plain" },
                "filename": { "type": "string", "description": "可选文件名" },
                "text": { "type": "string", "description": "文本内容" },
                "dataBase64": { "type": "string", "description": "可选 Base64 二进制内容（解码后 ≤ 8 MB）" },
                "ttlSeconds": { "type": "integer", "description": "有效期秒数，默认 900，最大 3600" }
              },
              "required": ["kind"],
              "additionalProperties": false
            }
            """,
            effectClass: "idempotent"
        )
    }

    nonisolated static var listDeclaration: Tool {
        makeTool(
            name: listToolName,
            description: "查看跨端接力（Amber Drop）收件箱中发给本机或全部已配对设备的短时接力条目列表（只读）。",
            schema: """
            {
              "type": "object",
              "properties": {
                "since": { "type": "integer", "description": "可选起始毫秒时间戳" },
                "targetSelf": { "type": "boolean", "description": "是否仅返回发给本机的条目，默认 true" }
              },
              "additionalProperties": false
            }
            """,
            effectClass: "pure"
        )
    }

    nonisolated static var receiveDeclaration: Tool {
        makeTool(
            name: receiveToolName,
            description: "按 id 拉取一条跨端接力（Amber Drop）完整内容，可选自动写入本机剪贴板。",
            schema: """
            {
              "type": "object",
              "properties": {
                "id": { "type": "string", "description": "接力条目 ID" },
                "copyToClipboard": { "type": "boolean", "description": "若为文本是否自动写入本机剪贴板" }
              },
              "required": ["id"],
              "additionalProperties": false
            }
            """,
            effectClass: "idempotent"
        )
    }

    nonisolated private static func makeTool(name: String, description: String, schema: String, effectClass: String) -> Tool {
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
            needsApproval: false,
            allowsAutoApproval: true,
            mandatoryApproval: false,
            execute: base.execute
        )
    }
}

@MainActor
enum IOSRelayToolService {
    static func execute(
        name: String,
        arguments: String,
        clientProvider: (() -> MacGatewayClient?)? = nil,
        clipboardWriter: ((String) -> Void)? = nil
    ) async -> String {
        let client = clientProvider?() ?? MacGatewayStore.shared.client ?? MacGatewayStore.shared.mac.client
        guard let client else {
            return encodeJSON(["ok": false, "error": "not_paired", "message": "当前尚未配对云端或 Mac，无法使用跨端接力。"])
        }
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any]) ?? [:]
        let encoder = JSONEncoder()
        do {
            switch name {
            case IOSRelayToolCatalog.sendToolName:
                let kind = ((args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "clipboard"
                let mimeType = ((args["mimeType"] as? String) ?? (args["mime_type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "text/plain"
                let request = IOSRelayItemCreateRequest(
                    kind: kind,
                    targetDeviceId: (args["targetDeviceId"] as? String) ?? (args["target_device_id"] as? String),
                    targetPlatform: (args["targetPlatform"] as? String) ?? (args["target_platform"] as? String),
                    mimeType: mimeType,
                    filename: args["filename"] as? String,
                    text: args["text"] as? String,
                    dataBase64: (args["dataBase64"] as? String) ?? (args["data_base64"] as? String),
                    ttlSeconds: (args["ttlSeconds"] as? Int) ?? (args["ttl_seconds"] as? Int)
                )
                let meta = try await client.createRelayItem(request)
                let obj = (try? JSONSerialization.jsonObject(with: encoder.encode(meta))) ?? [:]
                return encodeJSON(["ok": true, "item": obj])

            case IOSRelayToolCatalog.listToolName:
                let since = (args["since"] as? NSNumber)?.int64Value ?? 0
                let targetSelf = (args["targetSelf"] as? Bool) ?? (args["target_self"] as? Bool) ?? true
                let list = try await client.listRelayItems(since: since, targetSelf: targetSelf)
                let obj = (try? JSONSerialization.jsonObject(with: encoder.encode(list))) ?? [:]
                return encodeJSON(["ok": true, "inbox": obj])

            case IOSRelayToolCatalog.receiveToolName:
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
                let obj = (try? JSONSerialization.jsonObject(with: encoder.encode(full))) ?? [:]
                return encodeJSON(["ok": true, "item": obj])

            default:
                return encodeJSON(["ok": false, "error": "unsupported_tool"])
            }
        } catch {
            return encodeJSON(["ok": false, "error": "relay_failed", "message": error.localizedDescription])
        }
    }

    private static func encodeJSON(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"error":"encode_failed"}"#
        }
        return text
    }
}
