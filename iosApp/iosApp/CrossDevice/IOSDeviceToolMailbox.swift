import EventKit
import Foundation
import Network
import Observation
import Photos
import UIKit
@preconcurrency import Shared

// MARK: - Wire DTOs for iOS DeviceToolMailbox (device-tool/1)

struct IOSDeviceCapabilitiesPayload: Codable, Equatable, Sendable {
    var protocolVersion: String = "device-tool/1"
    var appVersion: String
    var platform: String = "ios"
    var tools: [String]
    var consent: [String: Bool]
    var toolSpecs: [CrossDeviceToolSpec]? = nil
    var peerDirect: PeerDirectIdentityInfo? = nil

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case appVersion, platform, tools, consent, toolSpecs, peerDirect
    }
}

enum IOSDeviceToolJSONValue: Equatable, Sendable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case object([String: IOSDeviceToolJSONValue])
    case array([IOSDeviceToolJSONValue])
    case null

    static func from(jsonObject value: Any) -> IOSDeviceToolJSONValue {
        switch value {
        case let s as String: return .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return .bool(n.boolValue) }
            if n.doubleValue.rounded() == n.doubleValue && abs(n.doubleValue) < Double(Int64.max) {
                return .int(n.int64Value)
            }
            return .double(n.doubleValue)
        case let dict as [String: Any]:
            return .object(dict.mapValues(Self.from(jsonObject:)))
        case let arr as [Any]:
            return .array(arr.map(Self.from(jsonObject:)))
        default:
            return .null
        }
    }

    var jsonAny: Any {
        switch self {
        case .string(let s): s
        case .int(let i): i
        case .double(let d): d
        case .bool(let b): b
        case .object(let o): o.mapValues(\.jsonAny)
        case .array(let a): a.map(\.jsonAny)
        case .null: NSNull()
        }
    }

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var int64Value: Int64? {
        switch self {
        case .int(let i): return i
        case .double(let d): return Int64(exactly: d)
        default: return nil
        }
    }
    var intValue: Int? { int64Value.map(Int.init) }
    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
}

struct IOSDeviceCallItem: Equatable, Sendable {
    let callId: String
    let tool: String
    let args: [String: IOSDeviceToolJSONValue]
    let deadlineAt: Int64
    let invocationId: String?
    let requesterDeviceId: String?

    init(
        callId: String,
        tool: String,
        args: [String: IOSDeviceToolJSONValue],
        deadlineAt: Int64,
        invocationId: String? = nil,
        requesterDeviceId: String? = nil
    ) {
        self.callId = callId
        self.tool = tool
        self.args = args
        self.deadlineAt = deadlineAt
        self.invocationId = invocationId
        self.requesterDeviceId = requesterDeviceId
    }
}

struct IOSDeviceCallResultPayload: Equatable, Sendable {
    let status: String
    let result: IOSDeviceToolJSONValue
    let durationMs: Int64
    var screenshotJPEG: Data? = nil // Local only. Never serialize image bytes into a tool result.

    func encodeJSONData() throws -> Data {
        let obj: [String: Any] = [
            "status": status,
            "result": result.jsonAny,
            "durationMs": durationMs,
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

protocol IOSDeviceToolTransport: Sendable {
    func putDeviceCapabilities(_ payload: IOSDeviceCapabilitiesPayload) async throws
    func pollDeviceCalls(waitSeconds: Int) async throws -> [IOSDeviceCallItem]
    func submitDeviceCallResult(callId: String, payload: IOSDeviceCallResultPayload) async throws -> Int
    func createRelayItem(_ request: IOSRelayItemCreateRequest) async throws -> IOSRelayItemMetadata
}

extension MacGatewayClient: IOSDeviceToolTransport {
    func putDeviceCapabilities(_ payload: IOSDeviceCapabilitiesPayload) async throws {
        let encoded = try JSONEncoder().encode(payload)
        _ = try await sendData("PUT", "/v2/devices/self/capabilities", bodyData: encoded, headers: IOSCollabDelivery.headers)
    }

    func pollDeviceCalls(waitSeconds: Int = 25) async throws -> [IOSDeviceCallItem] {
        let clamped = min(max(0, waitSeconds), 25)
        let data = try await sendData("GET", "/v2/devices/self/calls?wait=\(clamped)", slow: true)
        guard let rawArray = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw MacGatewayError.invalidResponse
        }
        return rawArray.compactMap { entry in
            guard (entry["scope"] == nil && entry["messageKind"] == nil) ||
                    (entry["scope"] as? String == "collaboration" && entry["messageKind"] as? String == "execute"),
                  let callId = entry["callId"] as? String,
                  let tool = entry["tool"] as? String else { return nil }
            let rawArgs = (entry["args"] as? [String: Any]) ?? [:]
            let deadlineAt = (entry["deadlineAt"] as? NSNumber)?.int64Value ?? 0
            let invocationId = (entry["invocationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let requesterDeviceId = (entry["requesterDeviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return IOSDeviceCallItem(
                callId: callId,
                tool: tool,
                args: rawArgs.mapValues(IOSDeviceToolJSONValue.from(jsonObject:)),
                deadlineAt: deadlineAt,
                invocationId: invocationId?.isEmpty == false ? invocationId : nil,
                requesterDeviceId: requesterDeviceId?.isEmpty == false ? requesterDeviceId : nil
            )
        }
    }

    func submitDeviceCallResult(callId: String, payload: IOSDeviceCallResultPayload) async throws -> Int {
        let body = try payload.encodeJSONData()
        let encodedId = callId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? callId
        let response = try await requestData("POST", "/v2/devices/self/calls/\(encodedId)/result", bodyData: body)
        if response.status == 401 { throw MacGatewayError.unauthorized }
        return response.status
    }
}

// MARK: - Opt-in Consent Store (All switches default to OFF)

@MainActor
@Observable
final class IOSDeviceToolConsentStore {
    struct State: Codable, Equatable, Sendable {
        var deviceStatus: Bool = false
        var clipboard: Bool = false
        var mediaBridge: Bool = false
        var calendar: Bool = false
        var reminders: Bool = false
        var health: Bool = false
        var miniApps: Bool = false
        var blocks: Bool = false
        var screenSnapshot: Bool = false

        init() {}

        private enum CodingKeys: String, CodingKey {
            case deviceStatus, miniApps, blocks, clipboard, mediaBridge, calendar, reminders, health, screenSnapshot
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            deviceStatus = try c.decodeIfPresent(Bool.self, forKey: .deviceStatus) ?? false
            clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard) ?? false
            mediaBridge = try c.decodeIfPresent(Bool.self, forKey: .mediaBridge) ?? false
            calendar = try c.decodeIfPresent(Bool.self, forKey: .calendar) ?? false
            reminders = try c.decodeIfPresent(Bool.self, forKey: .reminders) ?? false
            health = try c.decodeIfPresent(Bool.self, forKey: .health) ?? false
            miniApps = try c.decodeIfPresent(Bool.self, forKey: .miniApps) ?? false
            blocks = try c.decodeIfPresent(Bool.self, forKey: .blocks) ?? false
            screenSnapshot = try c.decodeIfPresent(Bool.self, forKey: .screenSnapshot) ?? false
        }
    }

    private static let storageKey = "ios.cloud.deviceToolMailbox.consent.v1"
    @ObservationIgnored private let defaults: UserDefaults
    private(set) var state: State
    var onChanged: (@MainActor () -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode(State.self, from: data) {
            self.state = decoded
        } else {
            self.state = State()
        }
    }

    var deviceStatus: Bool {
        get { state.deviceStatus }
        set { update { $0.deviceStatus = newValue } }
    }
    var clipboard: Bool {
        get { state.clipboard }
        set { update { $0.clipboard = newValue } }
    }
    var mediaBridge: Bool {
        get { state.mediaBridge }
        set { update { $0.mediaBridge = newValue } }
    }
    var calendar: Bool {
        get { state.calendar }
        set { update { $0.calendar = newValue } }
    }
    var reminders: Bool {
        get { state.reminders }
        set { update { $0.reminders = newValue } }
    }
    var health: Bool {
        get { state.health }
        set { update { $0.health = newValue } }
    }
    var miniApps: Bool {
        get { state.miniApps }
        set { update { $0.miniApps = newValue } }
    }
    var blocks: Bool {
        get { state.blocks }
        set { update { $0.blocks = newValue } }
    }
    var screenSnapshot: Bool {
        get { state.screenSnapshot }
        set { update { $0.screenSnapshot = newValue } }
    }

    var anyEnabled: Bool {
        state.deviceStatus || state.clipboard || state.mediaBridge || state.calendar || state.reminders || state.health || state.miniApps || state.blocks || state.screenSnapshot
    }

    var consentMap: [String: Bool] {
        [
            "deviceStatus": state.deviceStatus,
            "clipboard": state.clipboard,
            "mediaBridge": state.mediaBridge,
            "calendar": state.calendar,
            "reminders": state.reminders,
            "health": state.health,
            "miniApps": state.miniApps,
            "block_run": state.blocks,
            "screen.snapshot": state.screenSnapshot,
        ]
    }

    private func update(_ mutate: (inout State) -> Void) {
        let old = state
        mutate(&state)
        guard state != old else { return }
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.storageKey)
        }
        onChanged?()
    }
}

// MARK: - Local Executor for iOS DeviceToolMailbox

@MainActor
final class IOSDeviceToolExecutor {
    static let maxPayloadBytes = 65_536
    static let maxCalendarSpanMs: Int64 = 31 * 86_400_000

    static let supportedTools: Set<String> = [
        "block_run", "miniapp_list", "miniapp_read", "miniapp_data_write",
        "device_status",
        "device_clipboard_read",
        "device_clipboard_write",
        "device_media_latest",
        "device_media_search",
        "device_media_read",
        "local_calendar_list",
        "local_reminders_list",
        IOSHealthAgentToolCatalog.toolName,
        IOSHealthAgentToolCatalog.detailToolName,
    ]

    struct MediaAssetSummary: Sendable, Equatable {
        let id: String
        let mediaType: String
        let width: Int
        let height: Int
        let createdAtMs: Int64
        let thumbnailData: Data?
    }

    struct DenialError: Error, Equatable, Sendable {
        let reason: String
    }

    let consentStore: IOSDeviceToolConsentStore
    private let clipboardReader: @MainActor () -> String?
    private let clipboardWriter: @MainActor (String) -> Void
    private let statusProvider: @MainActor () -> [String: Any]
    private let mediaLatestProvider: (@MainActor (_ limit: Int, _ includeThumbnail: Bool) async -> Result<[MediaAssetSummary], DenialError>)?
    private let calendarProvider: (@MainActor (_ fromMs: Int64, _ toMs: Int64) async -> Result<[[String: Any]], DenialError>)?
    private let remindersProvider: (@MainActor (_ includeCompleted: Bool, _ limit: Int) async -> Result<[[String: Any]], DenialError>)?
    private let nowProvider: @Sendable () -> Date

    init(
        consentStore: IOSDeviceToolConsentStore,
        clipboardReader: (@MainActor () -> String?)? = nil,
        clipboardWriter: (@MainActor (String) -> Void)? = nil,
        statusProvider: (@MainActor () -> [String: Any])? = nil,
        mediaLatestProvider: (@MainActor (_ limit: Int, _ includeThumbnail: Bool) async -> Result<[MediaAssetSummary], DenialError>)? = nil,
        calendarProvider: (@MainActor (_ fromMs: Int64, _ toMs: Int64) async -> Result<[[String: Any]], DenialError>)? = nil,
        remindersProvider: (@MainActor (_ includeCompleted: Bool, _ limit: Int) async -> Result<[[String: Any]], DenialError>)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.consentStore = consentStore
        self.clipboardReader = clipboardReader ?? { UIPasteboard.general.string }
        self.clipboardWriter = clipboardWriter ?? { UIPasteboard.general.string = $0 }
        self.statusProvider = statusProvider ?? Self.defaultDeviceStatus
        self.mediaLatestProvider = mediaLatestProvider
        self.calendarProvider = calendarProvider
        self.remindersProvider = remindersProvider
        self.nowProvider = nowProvider
    }

    static func consentKey(for tool: String) -> String? {
        switch tool {
        case "block_run": "block_run"
        case "miniapp_list", "miniapp_read", "miniapp_data_write": "miniApps"
        case "device_status": "deviceStatus"
        case "device_clipboard_read", "device_clipboard_write": "clipboard"
        case "device_media_latest", "device_media_search", "device_media_read": "mediaBridge"
        case "local_calendar_list": "calendar"
        case "local_reminders_list": "reminders"
        case IOSHealthAgentToolCatalog.toolName, IOSHealthAgentToolCatalog.detailToolName: "health"
        case "screen.snapshot": "screen.snapshot"
        default: nil
        }
    }

    func buildCapabilitiesPayload(
        appVersion: String,
        peerDirect: PeerDirectIdentityInfo? = nil
    ) -> IOSDeviceCapabilitiesPayload {
        var tools = Self.supportedTools
        if consentStore.screenSnapshot {
            tools.insert("screen.snapshot")
        }
        let sortedTools = tools.sorted()
        return IOSDeviceCapabilitiesPayload(
            protocolVersion: "device-tool/1",
            appVersion: appVersion,
            platform: "ios",
            tools: sortedTools,
            consent: consentStore.consentMap,
            toolSpecs: Self.toolSpecs(for: sortedTools),
            peerDirect: peerDirect
        )
    }

    static func toolSpecs(for tools: [String]) -> [CrossDeviceToolSpec] {
        var all: [String: CrossDeviceToolSpec] = [
            "block_run": CrossDeviceToolSpec(name: "block_run", description: "运行已在本机授权跨端的 recipe__ 或 script__，仅传名称和输入",
                parameters: .object(["type": .string("object"), "properties": .object([
                    "name": .object(["type": .string("string")]), "inputs": .object(["type": .string("object")]),
                    "depth": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(Int64(IOSBlockCall.maxDepth))])
                ]), "required": .array([.string("name"), .string("inputs")]), "additionalProperties": .bool(false)])),
            "device_status": CrossDeviceToolSpec(
                name: "device_status",
                description: "读取 iPhone 电量、充电状态、系统版本与前台活跃状态",
                parameters: .object(["type": .string("object"), "properties": .object([:])])
            ),
            "device_clipboard_read": CrossDeviceToolSpec(
                name: "device_clipboard_read",
                description: "读取 iPhone 当前剪贴板文本",
                parameters: .object(["type": .string("object"), "properties": .object(["maxChars": .object(["type": .string("integer")])])])
            ),
            "device_clipboard_write": CrossDeviceToolSpec(
                name: "device_clipboard_write",
                description: "向 iPhone 剪贴板写入文本",
                parameters: .object(["type": .string("object"), "properties": .object(["text": .object(["type": .string("string")])]), "required": .array([.string("text")])])
            ),
            "device_media_latest": CrossDeviceToolSpec(
                name: "device_media_latest",
                description: "列出 iPhone 相册最近的照片或视频",
                parameters: .object(["type": .string("object"), "properties": .object(["limit": .object(["type": .string("integer")]), "mediaType": .object(["type": .string("string")]), "uploadToRelay": .object(["type": .string("boolean")])])])
            ),
            "device_media_search": CrossDeviceToolSpec(
                name: "device_media_search",
                description: "按文件名关键词查找 iPhone 相册资源",
                parameters: .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")]), "limit": .object(["type": .string("integer")])])])
            ),
            "device_media_read": CrossDeviceToolSpec(
                name: "device_media_read",
                description: "读取指定 mediaId 的照片预览并上传中转",
                parameters: .object(["type": .string("object"), "properties": .object(["mediaId": .object(["type": .string("string")]), "maxEdgePx": .object(["type": .string("integer")])]), "required": .array([.string("mediaId")])])
            ),
            "local_calendar_list": CrossDeviceToolSpec(
                name: "local_calendar_list",
                description: "读取指定时间范围内的 iPhone 日历日程",
                parameters: .object(["type": .string("object"), "properties": .object(["fromMs": .object(["type": .string("integer")]), "toMs": .object(["type": .string("integer")])]), "required": .array([.string("fromMs"), .string("toMs")])])
            ),
            "local_reminders_list": CrossDeviceToolSpec(
                name: "local_reminders_list",
                description: "读取 iPhone 提醒事项列表",
                parameters: .object(["type": .string("object"), "properties": .object(["includeCompleted": .object(["type": .string("boolean")]), "limit": .object(["type": .string("integer")])])])
            ),
            "screen.snapshot": CrossDeviceToolSpec(
                name: "screen.snapshot",
                description: "截取当前前台 Amber 界面画面",
                parameters: .object(["type": .string("object"), "properties": .object(["maxEdgePx": .object(["type": .string("integer")])])])
            ),
        ]
        for tool in IOSMiniAppTools.declarations where supportedTools.contains(tool.name) {
            guard let raw = tool.parametersJsonSchema(), var schema = ChatToolCallParsing.jsonObject(raw) else { continue }
            if tool.name == "miniapp_read", var properties = schema["properties"] as? [String: Any] {
                properties["view"] = ["type": "string", "enum": ["data", "keys"]]
                schema["properties"] = properties
            }
            all[tool.name] = .init(name: tool.name, description: tool.name == "miniapp_read" ? "按 appId 查询原键或数据" : tool.description_,
                                   parameters: .fromAny(schema))
        }
        return tools.compactMap { all[$0] }
    }

    func execute(_ call: IOSDeviceCallItem, relayTransport: (any IOSDeviceToolTransport)? = nil) async -> IOSDeviceCallResultPayload {
        let startedMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)
        func finish(_ status: String, _ result: [String: Any]) -> IOSDeviceCallResultPayload {
            let elapsed = max(0, Int64(nowProvider().timeIntervalSince1970 * 1_000) - startedMs)
            return Self.boundedPayload(status: status, result: result, durationMs: elapsed)
        }

        guard Self.supportedTools.contains(call.tool) || call.tool == "screen.snapshot" else {
            return finish("unsupported", ["reason": "unsupported_tool"])
        }
        guard let key = Self.consentKey(for: call.tool),
              consentStore.consentMap[key] == true else {
            return finish("denied", ["reason": "consent_disabled"])
        }
        func canContinue() -> Bool {
            !Task.isCancelled && (call.deadlineAt <= 0 || Int64(nowProvider().timeIntervalSince1970 * 1_000) < call.deadlineAt)
        }
        guard canContinue() else { return finish("error", ["reason": "call_expired"]) }

        switch call.tool {
        case "block_run", "miniapp_list", "miniapp_read", "miniapp_data_write":
            guard let requester = call.requesterDeviceId, !requester.isEmpty else { return finish("denied", ["reason": "missing_requester"]) }
            let text: String
            if call.tool == "block_run" {
                text = await runDeviceBlock(call, registry: .shared)
            } else {
                let repository = IOSMiniAppRepository.shared
                await repository.hydrateAsyncIfNeeded()
                guard canContinue(), consentStore.miniApps,
                      let settings = MacGatewayStore.shared.boundSharedSettings?.agentRuntime.miniApp else {
                    return finish("denied", ["reason": "unavailable"])
                }
                text = executeMiniApp(call, repository: repository, requester: requester,
                    policy: .init(miniAppEnabled: settings.enabled, sharedStoreEnabled: settings.sharedStoreEnabled),
                    global: IOSLocalToolExecutor.isGlobalAutoApproveEnabled, highRisk: IOSLocalToolExecutor.isHighRiskAutoApproveEnabled)
            }
            guard let result = ChatToolCallParsing.jsonObject(text) else { return finish("error", ["reason": "invalid_result"]) }
            let denied = result["status"] as? String == "denied" || result["error"] as? String == "denied"
            return finish(denied ? "denied" : result["ok"] as? Bool == true ? "ok" : "error", result)
        case "screen.snapshot":
            guard UIApplication.shared.applicationState == .active,
                  let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                    .first(where: { $0.activationState == .foregroundActive })?.windows.first(where: \.isKeyWindow),
                  !window.bounds.isEmpty else {
                return finish("denied", ["message": "请在目标设备前台打开 Amber"])
            }
            let edge = min(1280, max(256, call.args["maxEdgePx"]?.intValue ?? 1280))
            let format = UIGraphicsImageRendererFormat()
            format.scale = min(1, CGFloat(edge) / max(window.bounds.width, window.bounds.height))
            let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { _ in
                window.drawHierarchy(in: window.bounds, afterScreenUpdates: false)
            }
            guard let data = image.jpegData(compressionQuality: 0.72) else {
                return finish("error", ["message": "暂时无法获取 Amber 画面"])
            }
            if call.invocationId != nil {
                var payload = finish("ok", ["mimeType": "image/jpeg"])
                payload.screenshotJPEG = data
                return payload
            }
            if let target = call.args["targetDeviceId"]?.stringValue, !target.isEmpty, let relayTransport {
                guard canContinue(), consentStore.screenSnapshot,
                      let item = try? await relayTransport.createRelayItem(.init(
                        kind: "image", targetDeviceId: target, targetPlatform: nil, mimeType: "image/jpeg",
                        filename: "amber-screen.jpg", text: CrossDeviceRoundtripAttachment.relayText,
                        dataBase64: data.base64EncodedString(), ttlSeconds: 900, scope: "collaboration",
                        taskId: call.callId, silent: true
                      )) else { return finish("error", ["message": "暂时无法返回 Amber 画面"]) }
                return finish("ok", ["relayId": item.id, "mimeType": item.mimeType])
            }
            let encoded = data.base64EncodedString()
            guard encoded.utf8.count <= 60_000 else {
                return finish("error", ["message": "请通过跨设备中转查看这张画面"])
            }
            return finish("ok", ["dataBase64": encoded, "mimeType": "image/jpeg"])

        case "device_status":
            var payload = statusProvider()
            payload["platform"] = "ios"
            payload["capturedAtMs"] = startedMs
            return finish("ok", payload)

        case "device_clipboard_read":
            let maxChars = min(max(1, call.args["maxChars"]?.intValue ?? 4_000), 16_000)
            let raw = clipboardReader() ?? ""
            let truncated = raw.count > maxChars
            let text = truncated ? String(raw.prefix(maxChars)) : raw
            return finish("ok", [
                "text": text,
                "hasText": !raw.isEmpty,
                "truncated": truncated,
                "capturedAtMs": startedMs,
            ])

        case "device_clipboard_write":
            guard let text = call.args["text"]?.stringValue, !text.isEmpty, text.count <= 16_000 else {
                return finish("error", ["reason": "invalid_args", "message": "缺少剪贴板写入文本"])
            }
            clipboardWriter(text)
            return finish("ok", [
                "written": true,
                "charCount": text.count,
                "capturedAtMs": startedMs,
            ])

        case "device_media_latest", "device_media_search", "device_media_read":
            let latest = call.tool == "device_media_latest"
            let read = call.tool == "device_media_read"
            let mediaId = call.args["mediaId"]?.stringValue
            if read, mediaId?.isEmpty != false { return finish("error", ["reason": "invalid_args"]) }
            let limit = read ? 1 : min(max(1, call.args["limit"]?.intValue ?? (latest ? 3 : 10)), latest ? 10 : 20)
            let includeThumbnail = call.args["includeThumbnail"]?.boolValue ?? false
            let uploadToRelay = call.args["uploadToRelay"]?.boolValue ?? read
            let mediaType = call.args["mediaType"]?.stringValue ?? (latest ? "image" : "all")
            let maxEdge = read ? min(max(128, call.args["maxEdgePx"]?.intValue ?? 1_280), uploadToRelay ? 2_048 : 384) : 512
            let fetched: Result<[MediaAssetSummary], DenialError>
            if latest, let provider = mediaLatestProvider {
                fetched = await provider(limit, includeThumbnail || uploadToRelay)
            } else {
                fetched = await Self.fetchPhotos(
                    limit: limit, mediaType: mediaType, query: call.args["query"]?.stringValue,
                    mediaId: read ? mediaId : nil, imageEdge: read || includeThumbnail || uploadToRelay ? maxEdge : nil
                )
            }
            guard canContinue() else { return finish("error", ["reason": "call_expired"]) }
            guard consentStore.mediaBridge else { return finish("denied", ["reason": "consent_disabled"]) }
            switch fetched {
            case .failure(let err):
                return finish("denied", ["reason": err.reason])
            case .success(let assets):
                var items: [[String: Any]] = []
                var inlineBudget = 36 * 1024
                for asset in assets {
                    guard canContinue() else { return finish("error", ["reason": "call_expired"]) }
                    guard consentStore.mediaBridge else { return finish("denied", ["reason": "consent_disabled"]) }
                    var entry: [String: Any] = [
                        "mediaId": asset.id,
                        "mediaType": asset.mediaType,
                        "width": asset.width,
                        "height": asset.height,
                        "createdAtMs": asset.createdAtMs,
                    ]
                    if let thumb = asset.thumbnailData, !thumb.isEmpty {
                        if let relayTransport, uploadToRelay {
                            if let meta = try? await relayTransport.createRelayItem(
                                IOSRelayItemCreateRequest(
                                    kind: "image",
                                    mimeType: "image/jpeg",
                                    filename: "photo-\(asset.id.prefix(8)).jpg",
                                    text: CrossDeviceRoundtripAttachment.relayText, dataBase64: thumb.base64EncodedString(),
                                    ttlSeconds: 900, scope: "collaboration", taskId: call.callId, silent: true
                                )
                            ) {
                                entry["relayId"] = meta.id
                                entry["relayExpiresAtMs"] = meta.expiresAtMs
                            }
                        }
                        if (read || includeThumbnail), entry["relayId"] == nil {
                            let base64 = thumb.base64EncodedString()
                            if base64.utf8.count <= inlineBudget {
                                inlineBudget -= base64.utf8.count
                                entry["thumbnailBase64"] = base64
                                entry["thumbnailMimeType"] = "image/jpeg"
                            }
                        }
                    }
                    items.append(entry)
                }
                if read {
                    guard var item = items.first, item["relayId"] != nil || item["thumbnailBase64"] != nil else {
                        return finish("error", ["reason": "media_content_unavailable"])
                    }
                    item["previewOnly"] = true
                    return finish("ok", item)
                }
                return finish("ok", [
                    "items": items,
                    "count": items.count,
                    "capturedAtMs": startedMs,
                ])
            }

        case "local_calendar_list":
            guard let fromMs = call.args["fromMs"]?.int64Value,
                  let toMs = call.args["toMs"]?.int64Value,
                  fromMs >= 0, toMs > fromMs, (toMs - fromMs) <= Self.maxCalendarSpanMs else {
                return finish("error", ["reason": "invalid_args"])
            }
            let fetched: Result<[[String: Any]], DenialError>
            if let provider = calendarProvider {
                fetched = await provider(fromMs, toMs)
            } else {
                fetched = Self.fetchCalendarEvents(fromMs: fromMs, toMs: toMs)
            }
            switch fetched {
            case .failure(let err):
                return finish("denied", ["reason": err.reason])
            case .success(let items):
                return finish("ok", [
                    "items": items,
                    "count": items.count,
                    "capturedAtMs": startedMs,
                ])
            }

        case "local_reminders_list":
            let includeCompleted = call.args["includeCompleted"]?.boolValue ?? false
            let limit = min(max(1, call.args["limit"]?.intValue ?? 20), 50)
            let fetched: Result<[[String: Any]], DenialError>
            if let provider = remindersProvider {
                fetched = await provider(includeCompleted, limit)
            } else {
                fetched = await Self.fetchReminders(includeCompleted: includeCompleted, limit: limit)
            }
            switch fetched {
            case .failure(let err):
                return finish("denied", ["reason": err.reason])
            case .success(let items):
                return finish("ok", [
                    "items": items,
                    "count": items.count,
                    "capturedAtMs": startedMs,
                ])
            }

        case IOSHealthAgentToolCatalog.toolName:
            let inputData = (try? JSONSerialization.data(
                withJSONObject: call.args.mapValues(\.jsonAny),
                options: [.sortedKeys]
            )) ?? Data("{}".utf8)
            let raw = await IOSHealthAgentToolExecutor.execute(input: String(decoding: inputData, as: UTF8.self))
            if let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
                let ok = (parsed["ok"] as? Bool) ?? false
                return finish(ok ? "ok" : "error", parsed)
            }
            return finish("error", ["reason": "health_encode_failed"])

        case IOSHealthAgentToolCatalog.detailToolName:
            let inputData = (try? JSONSerialization.data(
                withJSONObject: call.args.mapValues(\.jsonAny),
                options: [.sortedKeys]
            )) ?? Data("{}".utf8)
            let raw = await IOSHealthDetailToolExecutor.execute(input: String(decoding: inputData, as: UTF8.self))
            if let parsed = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] {
                let ok = (parsed["ok"] as? Bool) ?? false
                return finish(ok ? "ok" : "error", parsed)
            }
            return finish("error", ["reason": "health_encode_failed"])

        default:
            return finish("unsupported", ["reason": "unsupported_tool"])
        }
    }

    private static func defaultDeviceStatus() -> [String: Any] {
        let device = UIDevice.current
        let prevMonitoring = device.isBatteryMonitoringEnabled
        if !prevMonitoring { device.isBatteryMonitoringEnabled = true }
        let rawLevel = device.batteryLevel
        let batteryState = device.batteryState
        if !prevMonitoring { device.isBatteryMonitoringEnabled = false }

        var info: [String: Any] = [
            "deviceName": device.name,
            "model": device.model,
            "systemVersion": device.systemVersion,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "foreground": UIApplication.shared.applicationState == .active,
            "deviceLocked": !UIApplication.shared.isProtectedDataAvailable,
        ]
        if rawLevel >= 0 {
            info["batteryPercent"] = Int((rawLevel * 100).rounded())
            info["isCharging"] = (batteryState == .charging || batteryState == .full)
        }
        return info
    }

    private static func fetchPhotos(limit: Int, mediaType: String, query: String?, mediaId: String?,
                                    imageEdge: Int?) async -> Result<[MediaAssetSummary], DenialError> {
        let task = Task.detached { () -> Result<[MediaAssetSummary], DenialError> in
            let auth = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            guard auth == .authorized || auth == .limited else {
                return .failure(DenialError(reason: "photos_denied"))
            }
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let query = query?.trimmingCharacters(in: .whitespacesAndNewlines)
            options.fetchLimit = query?.isEmpty == false ? 200 : limit
            let fetched: PHFetchResult<PHAsset>
            if let mediaId {
                fetched = PHAsset.fetchAssets(withLocalIdentifiers: [mediaId], options: options)
            } else if mediaType == "video" {
                fetched = PHAsset.fetchAssets(with: .video, options: options)
            } else if mediaType == "all" {
                options.predicate = NSPredicate(format: "mediaType IN %@", [PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue])
                fetched = PHAsset.fetchAssets(with: options)
            } else {
                fetched = PHAsset.fetchAssets(with: .image, options: options)
            }
            let manager = PHImageManager.default()
            let request = PHImageRequestOptions()
            request.deliveryMode = .fastFormat
            request.resizeMode = .fast
            request.isNetworkAccessAllowed = false
            request.isSynchronous = true

            var results: [MediaAssetSummary] = []
            for index in 0..<fetched.count {
                guard !Task.isCancelled, results.count < limit else { break }
                let asset = fetched.object(at: index)
                if let query, !query.isEmpty,
                   !PHAssetResource.assetResources(for: asset).contains(where: { $0.originalFilename.localizedCaseInsensitiveContains(query) }) {
                    continue
                }
                var thumbnail: Data?
                if let imageEdge {
                    manager.requestImage(for: asset, targetSize: CGSize(width: imageEdge, height: imageEdge),
                        contentMode: .aspectFit, options: request) { image, _ in
                        thumbnail = image?.jpegData(compressionQuality: 0.7)
                    }
                }
                results.append(MediaAssetSummary(
                    id: asset.localIdentifier, mediaType: asset.mediaType == .video ? "video" : "image",
                    width: asset.pixelWidth, height: asset.pixelHeight,
                    createdAtMs: Int64((asset.creationDate?.timeIntervalSince1970 ?? 0) * 1_000), thumbnailData: thumbnail
                ))
            }
            return .success(results)
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    private static func fetchCalendarEvents(fromMs: Int64, toMs: Int64) -> Result<[[String: Any]], DenialError> {
        let status = EKEventStore.authorizationStatus(for: .event)
        guard status == .fullAccess else {
            return .failure(DenialError(reason: "calendar_denied"))
        }
        let store = EKEventStore()
        let start = Date(timeIntervalSince1970: Double(fromMs) / 1_000)
        let end = Date(timeIntervalSince1970: Double(toMs) / 1_000)
        let predicate = store.predicateForEvents(withStart: start, end: end, calendars: nil)
        let events = store.events(matching: predicate).prefix(50)
        let iso = ISO8601DateFormatter()
        let items: [[String: Any]] = events.map { ev in
            [
                "eventId": ev.eventIdentifier ?? "",
                "title": ev.title ?? "",
                "start": iso.string(from: ev.startDate),
                "end": iso.string(from: ev.endDate),
                "allDay": ev.isAllDay,
                "calendar": ev.calendar.title,
            ]
        }
        return .success(items)
    }

    private struct ReminderSnapshot: Sendable {
        let reminderId: String
        let title: String
        let completed: Bool
        let list: String
    }

    private static func fetchReminders(includeCompleted: Bool, limit: Int) async -> Result<[[String: Any]], DenialError> {
        let status = EKEventStore.authorizationStatus(for: .reminder)
        guard status == .fullAccess else {
            return .failure(DenialError(reason: "reminders_denied"))
        }
        let store = EKEventStore()
        let predicate = includeCompleted
            ? store.predicateForReminders(in: nil)
            : store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        let snapshots: [ReminderSnapshot] = await withCheckedContinuation { continuation in
            store.fetchReminders(matching: predicate) { list in
                let mapped = (list ?? []).prefix(limit).map { rem in
                    ReminderSnapshot(
                        reminderId: rem.calendarItemIdentifier,
                        title: rem.title ?? "",
                        completed: rem.isCompleted,
                        list: rem.calendar.title
                    )
                }
                continuation.resume(returning: mapped)
            }
        }
        let items: [[String: Any]] = snapshots.map { rem in
            [
                "reminderId": rem.reminderId,
                "title": rem.title,
                "completed": rem.completed,
                "list": rem.list,
            ]
        }
        return .success(items)
    }

    private static func boundedPayload(
        status: String,
        result: [String: Any],
        durationMs: Int64
    ) -> IOSDeviceCallResultPayload {
        let initial = IOSDeviceCallResultPayload(
            status: status,
            result: .from(jsonObject: result),
            durationMs: durationMs
        )
        if let data = try? initial.encodeJSONData(), data.count <= maxPayloadBytes {
            return initial
        }
        if let text = result["text"] as? String {
            var shortened = result
            shortened["truncated"] = true
            var length = text.unicodeScalars.count / 2
            while length > 0 {
                shortened["text"] = String(text.unicodeScalars.prefix(length))
                let payload = IOSDeviceCallResultPayload(status: status, result: .from(jsonObject: shortened), durationMs: durationMs)
                if let data = try? payload.encodeJSONData(), data.count <= maxPayloadBytes { return payload }
                length /= 2
            }
        }
        return IOSDeviceCallResultPayload(
            status: "error",
            result: .object([
                "reason": .string("payload_too_large"),
                "message": .string("设备工具结果超过 64 KiB 上限，已拒绝上传"),
                "truncated": .bool(true),
            ]),
            durationMs: durationMs
        )
    }
}

// MARK: - Lightweight Foreground-Aware Long-Poll Loop

@MainActor
@Observable
final class IOSDeviceToolLoop {
    enum ConnectionState: Equatable, Sendable {
        case stopped
        case connecting
        case live
        case offline(String)
        case revoked
    }

    private(set) var state: ConnectionState = .stopped
    private(set) var handledCallsCount = 0
    private(set) var isAppActive: Bool
    private(set) var isLongPollPaused: Bool = false

    let executor: IOSDeviceToolExecutor
    let executionArbiter: PeerDirectExecutionArbiter
    @ObservationIgnored var peerDirectIdentityProvider: (@MainActor () -> PeerDirectIdentityInfo?)?
    @ObservationIgnored var peerDirectDomainContextProvider: (@MainActor () -> (domainKey: String, selfDeviceId: String)?)?
    @ObservationIgnored var onConsentChanged: (@MainActor () -> Void)?
    @ObservationIgnored private var transport: (any IOSDeviceToolTransport)?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private var pollTask: Task<[IOSDeviceCallItem], Error>?
    @ObservationIgnored private var announcementTask: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()
    @ObservationIgnored private var needsAnnouncement = true
    @ObservationIgnored private var needsConsentAnnouncement = false
    @ObservationIgnored private var seenCallIds: [String] = []
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let pollWaitSeconds: Int
    @ObservationIgnored private let backoffSeconds: TimeInterval
    @ObservationIgnored private let onRevoked: (@MainActor (any IOSDeviceToolTransport) -> Void)?

    init(
        executor: IOSDeviceToolExecutor,
        executionArbiter: PeerDirectExecutionArbiter = PeerDirectExecutionArbiter(),
        appVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0",
        pollWaitSeconds: Int = 20,
        backoffSeconds: TimeInterval = 3.0,
        isAppActive: Bool = true,
        onRevoked: (@MainActor (any IOSDeviceToolTransport) -> Void)? = nil
    ) {
        self.executor = executor
        self.executionArbiter = executionArbiter
        self.appVersion = appVersion
        self.pollWaitSeconds = min(max(0, pollWaitSeconds), 25)
        self.backoffSeconds = max(0.05, backoffSeconds)
        self.isAppActive = isAppActive
        self.onRevoked = onRevoked
        executor.consentStore.onChanged = { [weak self] in
            self?.handleConsentChange()
        }
    }

    func executeUnified(
        _ item: IOSDeviceCallItem,
        relayTransport: (any IOSDeviceToolTransport)?,
        onAccepted: (@Sendable () async -> Void)? = nil
    ) async -> IOSDeviceCallResultPayload {
        let context = peerDirectDomainContextProvider?()
        let domainKey = context?.domainKey ?? "default"
        let selfId = context?.selfDeviceId ?? "self"
        let executorRef = executor
        // Only authenticated mailbox deliveries carry a transport. Direct RPCs must supply the peer identity.
        let mailboxOwner = relayTransport != nil && (item.tool == "block_run" || IOSMiniAppTools.names.contains(item.tool))
            ? "cloud" : nil
        let payload = await executionArbiter.executeDeduplicated(
            domainKey: domainKey,
            requesterDeviceId: item.requesterDeviceId ?? mailboxOwner,
            executorDeviceId: selfId,
            call: item,
            isConsentAllowed: { tool in
                await MainActor.run {
                    guard let key = IOSDeviceToolExecutor.consentKey(for: tool) else { return false }
                    return executorRef.consentStore.consentMap[key] == true
                }
            },
            onAccepted: onAccepted,
            runExecutor: { normalizedItem in
                await MainActor.run {
                    executorRef
                }.execute(normalizedItem, relayTransport: relayTransport)
            }
        )
        guard item.invocationId != nil, payload.status == "ok" else { return payload }
        guard let key = IOSDeviceToolExecutor.consentKey(for: item.tool),
              executorRef.consentStore.consentMap[key] == true,
              context?.domainKey == peerDirectDomainContextProvider?()?.domainKey else {
            return IOSDeviceCallResultPayload(status: "denied", result: .object([:]), durationMs: payload.durationMs)
        }
        guard item.tool == "screen.snapshot", let relayTransport else { return payload }
        guard let data = payload.screenshotJPEG, let requester = item.requesterDeviceId,
              let relay = try? await relayTransport.createRelayItem(.init(
                kind: "image", targetDeviceId: requester, targetPlatform: nil, mimeType: "image/jpeg",
                filename: "amber-screen.jpg", text: CrossDeviceRoundtripAttachment.relayText,
                dataBase64: data.base64EncodedString(), ttlSeconds: 900, scope: "collaboration",
                taskId: item.callId, silent: true
              )) else {
            return IOSDeviceCallResultPayload(status: "error", result: .object([
                "message": .string("暂时无法返回 Amber 画面")
            ]), durationMs: payload.durationMs)
        }
        return IOSDeviceCallResultPayload(status: "ok", result: .object([
            "relayId": .string(relay.id), "mimeType": .string(relay.mimeType)
        ]), durationMs: payload.durationMs)
    }

    var isRunning: Bool { loopTask?.isCancelled == false }

    func attach(transport: any IOSDeviceToolTransport) {
        stop()
        self.transport = transport
        seenCallIds.removeAll()
        reconcileLifecycle()
    }

    func detach() {
        stop()
        transport = nil
        seenCallIds.removeAll()
        needsConsentAnnouncement = false
    }

    func setAppActive(_ active: Bool) {
        isAppActive = active
        reconcileLifecycle()
    }

    /// Phase 2 §2.2: While SSE `/v2/events/stream` is connected, pause the redundant `/v2/devices/self/calls?wait=25`
    /// long-poll connection while still announcing capabilities on attach / consent changes.
    func setLongPollPaused(_ paused: Bool) {
        guard isLongPollPaused != paused else { return }
        isLongPollPaused = paused
        if paused {
            pollTask?.cancel()
            if transport != nil, isAppActive, executor.consentStore.anyEnabled || needsConsentAnnouncement {
                state = .live
                announceCapabilitiesIfNeeded()
            }
        } else {
            reconcileLifecycle()
        }
    }

    func pauseLongPollForEventStream() async {
        let pendingPoll = pollTask
        setLongPollPaused(true)
        _ = await pendingPoll?.result
    }

    func announceCapabilitiesIfNeeded() {
        guard let transport, isAppActive, needsAnnouncement || needsConsentAnnouncement else { return }
        announcementTask?.cancel()
        let generation = self.generation
        let peerDirect = peerDirectIdentityProvider?()
        announcementTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await transport.putDeviceCapabilities(
                    executor.buildCapabilitiesPayload(appVersion: appVersion, peerDirect: peerDirect)
                )
                guard generation == self.generation, !Task.isCancelled else { return }
                needsAnnouncement = false
                needsConsentAnnouncement = false
                if isLongPollPaused {
                    state = executor.consentStore.anyEnabled ? .live : .stopped
                }
            } catch MacGatewayError.unauthorized {
                guard generation == self.generation else { return }
                detach()
                onRevoked?(transport)
                state = .revoked
            } catch {
                // Keep needsAnnouncement true for retry on next event/reconnect
            }
        }
    }

    /// Announces self capabilities (including `peerDirect` identity) once even when all inbound tool consents are off,
    /// so paired peers can fetch our SPKI pin during authoritative `?peerDirect=1` sync (§2).
    func announcePeerDirectIdentityIfNeeded() async {
        guard let transport, isAppActive, let peerDirect = peerDirectIdentityProvider?() else { return }
        let activeGeneration = generation
        let payload = executor.buildCapabilitiesPayload(appVersion: appVersion, peerDirect: peerDirect)
        do {
            try await transport.putDeviceCapabilities(payload)
            guard generation == activeGeneration else { return }
            needsAnnouncement = false
            needsConsentAnnouncement = false
        } catch MacGatewayError.unauthorized {
            guard generation == activeGeneration else { return }
            detach()
            onRevoked?(transport)
            state = .revoked
        } catch {
            // Keep needsAnnouncement true for retry
        }
    }

    /// Phase 2 §2.2: Executes a `device_call.queued` item delivered over SSE and posts the result back.
    func handleStreamedCall(_ item: IOSDeviceCallItem) async {
        guard let transport, isAppActive else { return }
        let activeGeneration = generation
        guard !seenCallIds.contains(item.callId) else { return }
        seenCallIds.append(item.callId)
        if seenCallIds.count > 256 { seenCallIds.removeFirst() }
        let result = await executeUnified(item, relayTransport: transport)
        guard !Task.isCancelled, activeGeneration == generation else { return }
        handledCallsCount += 1
        do {
            let status = try await transport.submitDeviceCallResult(callId: item.callId, payload: result)
            if status >= 500 { throw MacGatewayError.server("HTTP \(status)") }
        } catch MacGatewayError.unauthorized {
            guard generation == activeGeneration else { return }
            detach()
            onRevoked?(transport)
            state = .revoked
        } catch {
            guard generation == activeGeneration, !Task.isCancelled,
                  item.deadlineAt <= 0 || Int64(Date().timeIntervalSince1970 * 1_000) < item.deadlineAt else { return }
            _ = try? await transport.submitDeviceCallResult(callId: item.callId, payload: result)
        }
    }

    /// §2.3 APNs `device_call_wakeup` one-shot bounded poll + execute + result submit.
    /// Runs safely while the app is in background without starting a persistent loop or SSE.
    @discardableResult
    func performWakeupPollAndExecute(
        transportOverride: (any IOSDeviceToolTransport)? = nil,
        waitSeconds: Int = 6,
        maxPolls: Int = 2,
        budgetSeconds: TimeInterval = 20.0
    ) async -> Bool {
        guard let activeTransport = transportOverride ?? transport,
              executor.consentStore.anyEnabled else { return false }
        let clampedMaxPolls = max(1, maxPolls)
        let clampedWait = min(max(0, waitSeconds), 25)
        let deadline = Date().addingTimeInterval(max(0.5, budgetSeconds))
        var handledAny = false

        for pollIndex in 0..<clampedMaxPolls {
            guard !Task.isCancelled else { break }
            let remaining = deadline.timeIntervalSinceNow
            let effectiveWait: Int
            if clampedWait == 0 {
                guard remaining > 0.05 else { break }
                effectiveWait = 0
            } else {
                guard remaining >= 1.5 else { break }
                effectiveWait = min(clampedWait, max(1, Int(floor(remaining - 0.5))))
            }

            let items: [IOSDeviceCallItem]
            do {
                items = try await activeTransport.pollDeviceCalls(waitSeconds: effectiveWait)
            } catch MacGatewayError.unauthorized {
                if transportOverride == nil {
                    detach()
                    onRevoked?(activeTransport)
                    state = .revoked
                }
                return handledAny
            } catch {
                if pollIndex + 1 < clampedMaxPolls, !Task.isCancelled, deadline.timeIntervalSinceNow >= 1.5 {
                    continue
                }
                return handledAny
            }

            guard !Task.isCancelled else { break }
            guard !items.isEmpty else { continue }

            for item in items {
                guard !Task.isCancelled else { return handledAny }
                guard !seenCallIds.contains(item.callId) else { continue }
                seenCallIds.append(item.callId)
                if seenCallIds.count > 256 { seenCallIds.removeFirst() }
                let result = await executeUnified(item, relayTransport: activeTransport)
                guard !Task.isCancelled else { return handledAny }
                handledCallsCount += 1
                do {
                    let status = try await activeTransport.submitDeviceCallResult(callId: item.callId, payload: result)
                    if status >= 500 { throw MacGatewayError.server("HTTP \(status)") }
                    handledAny = true
                } catch MacGatewayError.unauthorized {
                    if transportOverride == nil {
                        detach()
                        onRevoked?(activeTransport)
                        state = .revoked
                    }
                    return handledAny
                } catch {
                    guard !Task.isCancelled,
                          deadline.timeIntervalSinceNow > 0.2,
                          item.deadlineAt <= 0 || Int64(Date().timeIntervalSince1970 * 1_000) < item.deadlineAt else { continue }
                    if let status = try? await activeTransport.submitDeviceCallResult(callId: item.callId, payload: result),
                       status < 500 {
                        handledAny = true
                    }
                }
            }
            break
        }
        return handledAny
    }

    func reconcileLifecycle() {
        guard transport != nil, isAppActive, executor.consentStore.anyEnabled || needsConsentAnnouncement else {
            if isRunning { stop() }
            announcementTask?.cancel()
            announcementTask = nil
            return
        }
        if isLongPollPaused {
            state = executor.consentStore.anyEnabled ? .live : .stopped
            announceCapabilitiesIfNeeded()
            return
        }
        startIfNeeded()
    }

    private func handleConsentChange() {
        needsConsentAnnouncement = true
        onConsentChanged?()
        stop()
        reconcileLifecycle()
    }

    private func startIfNeeded() {
        guard loopTask == nil, transport != nil, !isLongPollPaused else { return }
        state = .connecting
        let generation = self.generation
        loopTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await runLoop(generation: generation)
            // Keep the cancelled task in place until the transport actually returns.
            loopTask = nil
            reconcileLifecycle()
        }
    }

    func stop() {
        generation = UUID()
        loopTask?.cancel()
        pollTask?.cancel()
        announcementTask?.cancel()
        announcementTask = nil
        needsAnnouncement = true
        state = .stopped
    }

    private func runLoop(generation: UUID) async {
        while generation == self.generation, !Task.isCancelled, !isLongPollPaused {
            guard let transport, isAppActive else { return }
            do {
                if needsAnnouncement || needsConsentAnnouncement {
                    let peerDirect = peerDirectIdentityProvider?()
                    try await transport.putDeviceCapabilities(
                        executor.buildCapabilitiesPayload(appVersion: appVersion, peerDirect: peerDirect)
                    )
                    guard generation == self.generation, !Task.isCancelled else { return }
                    needsAnnouncement = false
                    needsConsentAnnouncement = false
                }
                guard executor.consentStore.anyEnabled else {
                    state = .stopped
                    return
                }
                state = .live
                guard !isLongPollPaused else { return }
                let polling = Task { try await transport.pollDeviceCalls(waitSeconds: pollWaitSeconds) }
                pollTask = polling
                let polled = await polling.result
                pollTask = nil
                let items = try polled.get()
                guard generation == self.generation else { return }
                for item in items {
                    guard generation == self.generation, !Task.isCancelled else { return }
                    guard !seenCallIds.contains(item.callId) else { continue }
                    seenCallIds.append(item.callId)
                    if seenCallIds.count > 256 { seenCallIds.removeFirst() }
                    let result = await executeUnified(item, relayTransport: transport)
                    guard generation == self.generation, !Task.isCancelled else { return }
                    handledCallsCount += 1
                    do {
                        let status = try await transport.submitDeviceCallResult(callId: item.callId, payload: result)
                        if status >= 500 { throw MacGatewayError.server("HTTP \(status)") }
                    } catch MacGatewayError.unauthorized {
                        throw MacGatewayError.unauthorized
                    } catch {
                        guard generation == self.generation, !Task.isCancelled,
                              item.deadlineAt <= 0 || Int64(Date().timeIntervalSince1970 * 1_000) < item.deadlineAt else { continue }
                        _ = try await transport.submitDeviceCallResult(callId: item.callId, payload: result)
                    }
                }
                if items.isEmpty, pollWaitSeconds == 0 { try await Task.sleep(for: .milliseconds(100)) }
            } catch MacGatewayError.unauthorized {
                guard generation == self.generation else { return }
                detach()
                onRevoked?(transport)
                state = .revoked
                return
            } catch {
                guard generation == self.generation, !Task.isCancelled, !isLongPollPaused else { return }
                needsAnnouncement = true
                state = .offline(error.localizedDescription)
                try? await Task.sleep(for: .seconds(backoffSeconds))
            }
        }
    }
}
