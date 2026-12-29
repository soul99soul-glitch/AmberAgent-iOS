import AppKit
import Foundation
import IOKit.ps
import Observation
import ScreenCaptureKit

/// Wire DTOs for P3 `/v2/devices/self/*` endpoints.
struct DesktopDeviceCapabilitiesPayload: Codable, Equatable, Sendable {
    var protocolVersion: String = "device-tool/1"
    var appVersion: String
    var platform: String = "macos"
    var tools: [String]
    var consent: [String: Bool]
    var mailModelDestination: String? = nil
    var accountBinding: String?
    var lastReadAtMs: Int64?
    var lastErrorCategory: String?
    var toolSpecs: [DesktopDeviceToolSpec]? = nil
    var lanAccel: DesktopLanAccelDescriptor? = nil

    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol"
        case appVersion, platform, tools, consent, mailModelDestination, accountBinding, lastReadAtMs, lastErrorCategory
        case toolSpecs, lanAccel
    }
}

struct DesktopDeviceCallItem: Sendable, Equatable {
    let callId: String
    let tool: String
    let args: [String: AnySendableValue]
    let deadlineAt: Int64
    // Populated by the authenticated mailbox, never from the caller's arguments.
    var requesterDeviceId: String? = nil
    var originConversationId: String? = nil
    var workItemId: String? = nil
}

/// Minimal Sendable JSON value wrapper so P3 args/results cross actor boundaries cleanly in Swift 6.
enum AnySendableValue: Equatable, Sendable {
    case string(String)
    case int(Int64)
    case double(Double)
    case bool(Bool)
    case object([String: AnySendableValue])
    case array([AnySendableValue])
    case null

    static func from(jsonObject value: Any) -> AnySendableValue {
        switch value {
        case let s as String: return .string(s)
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return .bool(n.boolValue)
            }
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
    var objectValue: [String: AnySendableValue]? { if case .object(let o) = self { return o }; return nil }
}

struct DesktopDeviceCallResultPayload: Equatable, Sendable {
    let status: String
    let result: AnySendableValue
    let durationMs: Int64

    func encodeJSONData() throws -> Data {
        let obj: [String: Any] = [
            "status": status,
            "result": result.jsonAny,
            "durationMs": durationMs,
        ]
        return try JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

/// Output artifact collected from a finished `mac_run_task` run for final result reporting.
struct DesktopMacTaskOutputArtifact: Equatable, Sendable {
    var name: String
    var mimeType: String
    var data: Data
}

/// Independent opt-in consent switches and non-sensitive diagnostic status for Mac P3 L1 connectors.
/// All switches default to `false`.
@MainActor @Observable final class DesktopDeviceToolConsentStore {
    struct State: Codable, Equatable, Sendable {
        var mailRead: Bool = false
        var mailWatch: Bool = false
        var calendar: Bool = false
        var reminders: Bool = false
        var history: Bool = false
        var memory: Bool = false
        var deviceStatus: Bool = false
        var clipboard: Bool = false
        var screenSnapshot: Bool = false
        var screenRecord: Bool = false
        var macRunTask: Bool = false
        var macOpenUrl: Bool = false
        var gmailAccountBinding: String = ""
        var mailModelDestination: String?
        var gwsExecutablePath: String = "/opt/homebrew/bin/gws"
        var lastSuccessAtMs: [String: Int64] = [:]
        var lastFailureCategory: [String: String] = [:]
        var lastFailureAtMs: [String: Int64] = [:]
        var mailPausedReason: String? = nil
        var lastFullMailWatchCheckAtMs: Int64? = nil
        var mailWatchGapNotice: String? = nil

        init() {}

        private enum CodingKeys: String, CodingKey {
            case mailRead, mailWatch, calendar, reminders, history, memory, deviceStatus, clipboard
            case screenSnapshot, screenRecord, macRunTask, macOpenUrl
            case gmailAccountBinding, mailModelDestination, gwsExecutablePath
            case lastSuccessAtMs, lastFailureCategory, lastFailureAtMs
            case mailPausedReason, lastFullMailWatchCheckAtMs, mailWatchGapNotice
        }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            mailRead = try c.decodeIfPresent(Bool.self, forKey: .mailRead) ?? false
            mailWatch = try c.decodeIfPresent(Bool.self, forKey: .mailWatch) ?? false
            calendar = try c.decodeIfPresent(Bool.self, forKey: .calendar) ?? false
            reminders = try c.decodeIfPresent(Bool.self, forKey: .reminders) ?? false
            history = try c.decodeIfPresent(Bool.self, forKey: .history) ?? false
            memory = try c.decodeIfPresent(Bool.self, forKey: .memory) ?? false
            deviceStatus = try c.decodeIfPresent(Bool.self, forKey: .deviceStatus) ?? false
            clipboard = try c.decodeIfPresent(Bool.self, forKey: .clipboard) ?? false
            screenSnapshot = try c.decodeIfPresent(Bool.self, forKey: .screenSnapshot) ?? false
            screenRecord = try c.decodeIfPresent(Bool.self, forKey: .screenRecord) ?? false
            macRunTask = try c.decodeIfPresent(Bool.self, forKey: .macRunTask) ?? false
            macOpenUrl = try c.decodeIfPresent(Bool.self, forKey: .macOpenUrl) ?? false
            mailModelDestination = try c.decodeIfPresent(String.self, forKey: .mailModelDestination)
            gmailAccountBinding = try c.decodeIfPresent(String.self, forKey: .gmailAccountBinding) ?? ""
            gwsExecutablePath = try c.decodeIfPresent(String.self, forKey: .gwsExecutablePath) ?? "/opt/homebrew/bin/gws"
            lastSuccessAtMs = try c.decodeIfPresent([String: Int64].self, forKey: .lastSuccessAtMs) ?? [:]
            lastFailureCategory = try c.decodeIfPresent([String: String].self, forKey: .lastFailureCategory) ?? [:]
            lastFailureAtMs = try c.decodeIfPresent([String: Int64].self, forKey: .lastFailureAtMs) ?? [:]
            mailPausedReason = try c.decodeIfPresent(String.self, forKey: .mailPausedReason)
            lastFullMailWatchCheckAtMs = try c.decodeIfPresent(Int64.self, forKey: .lastFullMailWatchCheckAtMs)
            mailWatchGapNotice = try c.decodeIfPresent(String.self, forKey: .mailWatchGapNotice)
        }
    }

    private static let storageKey = "desktop.cloud.p3.consent.v1"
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

    var mailRead: Bool {
        get { state.mailRead }
        set {
            update {
                $0.mailRead = newValue
                if newValue { $0.mailPausedReason = nil } else { $0.mailModelDestination = nil }
            }
        }
    }
    /// Called only from the trusted Mac settings after displaying the recipient.
    func confirmMailDestination(_ destination: String) {
        guard state.mailRead, !destination.isEmpty else { return }
        update { $0.mailModelDestination = destination }
    }

    func observeMailDestination(_ current: String?) {
        guard let approved = state.mailModelDestination, approved != current else { return }
        update { $0.mailModelDestination = nil }
    }

    var mailWatch: Bool {
        get { state.mailWatch }
        set { update { $0.mailWatch = newValue; if newValue { $0.mailPausedReason = nil } } }
    }
    var calendar: Bool {
        get { state.calendar }
        set { update { $0.calendar = newValue } }
    }
    var reminders: Bool {
        get { state.reminders }
        set { update { $0.reminders = newValue } }
    }
    var history: Bool {
        get { state.history }
        set { update { $0.history = newValue } }
    }
    var memory: Bool {
        get { state.memory }
        set { update { $0.memory = newValue } }
    }
    var deviceStatus: Bool {
        get { state.deviceStatus }
        set { update { $0.deviceStatus = newValue } }
    }
    var clipboard: Bool {
        get { state.clipboard }
        set { update { $0.clipboard = newValue } }
    }
    var screenSnapshot: Bool {
        get { state.screenSnapshot }
        set { update { $0.screenSnapshot = newValue } }
    }
    var screenRecord: Bool {
        get { state.screenRecord }
        set { update { $0.screenRecord = newValue } }
    }
    var macRunTask: Bool {
        get { state.macRunTask }
        set { update { $0.macRunTask = newValue } }
    }
    var macOpenUrl: Bool {
        get { state.macOpenUrl }
        set { update { $0.macOpenUrl = newValue } }
    }
    var gmailAccountBinding: String {
        get { state.gmailAccountBinding }
        set { update { $0.gmailAccountBinding = newValue.trimmingCharacters(in: .whitespacesAndNewlines) } }
    }
    var gwsExecutablePath: String {
        get { state.gwsExecutablePath }
        set { update { $0.gwsExecutablePath = newValue.trimmingCharacters(in: .whitespacesAndNewlines) } }
    }

    var anyEnabled: Bool {
        state.mailRead || state.mailWatch || state.calendar || state.reminders || state.history || state.memory
            || state.deviceStatus || state.clipboard || state.screenSnapshot || state.screenRecord
            || state.macRunTask || state.macOpenUrl
    }

    var consentMap: [String: Bool] {
        [
            "mailRead": state.mailRead && !state.gmailAccountBinding.isEmpty && state.mailPausedReason == nil,
            "mailWatch": state.mailWatch && state.mailRead && !state.gmailAccountBinding.isEmpty && state.mailPausedReason == nil,
            "calendar": state.calendar,
            "reminders": state.reminders,
            "history": state.history,
            "memory": state.memory,
            "deviceStatus": state.deviceStatus,
            "clipboard": state.clipboard,
            "screen.snapshot": state.screenSnapshot,
            "screen.record": state.screenRecord,
            "mac_run_task": state.macRunTask,
            "macRunTask": state.macRunTask,
            "block_run": state.macRunTask,
            "mac_open_url": state.macOpenUrl,
        ]
    }

    func recordMailWatchFullCheck(atMs: Int64, gapDetected: Bool) {
        state.lastFullMailWatchCheckAtMs = atMs
        state.mailWatchGapNotice = gapDetected ? "这段时间未完整检查（历史游标重建已超出覆盖窗口）" : nil
        persist()
    }

    func recordSuccess(capability: String, atMs: Int64) {
        state.lastSuccessAtMs[capability] = atMs
        state.lastFailureAtMs.removeValue(forKey: capability)
        state.lastFailureCategory.removeValue(forKey: capability)
        persist()
    }

    func recordFailure(capability: String, category: String, atMs: Int64, pauseMail: Bool = false) {
        state.lastFailureCategory[capability] = category
        state.lastFailureAtMs[capability] = atMs
        if pauseMail && capability == "mailRead" {
            state.mailPausedReason = category
        }
        persist()
    }

    func latestSuccessAtMs() -> Int64? {
        state.lastSuccessAtMs.values.max()
    }

    func latestFailureCategory() -> String? {
        guard let latestKey = state.lastFailureAtMs.max(by: { $0.value < $1.value })?.key else { return nil }
        return state.lastFailureCategory[latestKey]
    }

    private func update(_ mutate: (inout State) -> Void) {
        let old = state
        mutate(&state)
        guard state != old else { return }
        persist()
        onChanged?()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(state) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

/// Mac-local static L1 verifier & executor for P3 `device_tool_invoke` calls.
///
/// Enforces:
/// - Static local L1 whitelist (`max(cloudLevel, localLevel)` fail-closed: unknown/L2/L3 tools return `unsupported`)
/// - Independent local consent re-check (returns `denied` when switch is off)
/// - Read-only EventKit reuse (never calls write methods, never triggers background TCC dialogs)
/// - Local `gws` no-shell Gmail execution
/// - Sensitive / `localOnly` filtering on `local_memory_search`
/// - Strict <= 64 KiB serialized payload bound
@MainActor final class DesktopDeviceToolExecutor {
    static let maxPayloadBytes = 65_536
    static let maxCalendarSpanMs: Int64 = 31 * 86_400_000

    static let localAllowedL1Tools: Set<String> = [
        "local_mail_search",
        "local_mail_read",
        "local_mail_delta",
        "local_calendar_list",
        "local_reminders_list",
        "local_history_search",
        "local_memory_search",
        "device_status",
        "device_clipboard_read",
        "device_clipboard_write",
    ]

    var uploadScreen: (@MainActor (String, Data) async throws -> String)?
    var uploadRelayMedia: (@MainActor (_ targetDeviceId: String?, _ kind: String, _ mimeType: String, _ filename: String, _ data: Data, _ taskId: String?) async throws -> String)?
    weak var videoSettings: DesktopSettings?
    var runMacTask: (@MainActor (String, String, [String]) async throws -> String?)?
    // Only the live workspace can resolve a local, enabled, explicitly shared block.
    var runBlock: (@MainActor @Sendable (DesktopDeviceCallItem, String, String) async throws -> String?)?
    private var runningBlocks: [String: Task<String?, Error>] = [:]
    var scheduleControlHandler: (@MainActor ([String: AnySendableValue]) async -> (ok: Bool, result: [String: Any]))?
    var lanAccelDescriptorProvider: (@MainActor () -> DesktopLanAccelDescriptor?)?
    var screenRecorder: DesktopScreenRecorder = DesktopScreenRecorder()

    let consentStore: DesktopDeviceToolConsentStore
    private let calendarService: (any DesktopCalendarService)?
    private let conversationStorage: (any DesktopConversationStorage)?
    private let knowledgeStore: DesktopKnowledgeStore?
    private let makeGmailAdapter: @Sendable (_ executablePath: String, _ accountBinding: String?) -> DesktopGWSGmailAdapter
    private let clipboardReader: @MainActor () -> String?
    private let clipboardWriter: @MainActor (String) -> Void
    private let nowProvider: @Sendable () -> Date

    init(
        consentStore: DesktopDeviceToolConsentStore,
        calendarService: (any DesktopCalendarService)? = nil,
        conversationStorage: (any DesktopConversationStorage)? = nil,
        knowledgeStore: DesktopKnowledgeStore? = nil,
        makeGmailAdapter: (@Sendable (_ executablePath: String, _ accountBinding: String?) -> DesktopGWSGmailAdapter)? = nil,
        clipboardReader: (@MainActor () -> String?)? = nil,
        clipboardWriter: (@MainActor (String) -> Void)? = nil,
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.consentStore = consentStore
        self.calendarService = calendarService
        self.conversationStorage = conversationStorage
        self.knowledgeStore = knowledgeStore
        self.clipboardReader = clipboardReader ?? { NSPasteboard.general.string(forType: .string) }
        self.clipboardWriter = clipboardWriter ?? { text in
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
        self.nowProvider = nowProvider
        self.makeGmailAdapter = makeGmailAdapter ?? { path, binding in
            let configDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Amber/gws-config", isDirectory: true).path
            return DesktopGWSGmailAdapter(
                executablePath: path,
                configDirectory: configDir,
                expectedAccountBinding: binding
            )
        }
    }

    func requestCalendarAccess(_ kind: DesktopCalendarKind) async throws {
        guard let calendarService else { throw DesktopCalendarError.permissionDenied(kind: kind.displayName) }
        try await DesktopAppleScheduleTools.ensureAccess(kind, service: calendarService)
    }

    func verifiedMailWatchAccount() async throws -> String {
        guard consentStore.consentMap["mailWatch"] == true, consentStore.state.mailModelDestination != nil else {
            throw DesktopCloudError.server("请先在云端设置中确认主模型接收地址，并开启本机 Gmail 只读与后台跟进授权。")
        }
        let adapter = makeGmailAdapter(consentStore.gwsExecutablePath, consentStore.gmailAccountBinding)
        do {
            return try await adapter.verifyAccountBinding()
        } catch let error as DesktopGWSAdapterError {
            if case .accountBindingChanged = error {
                throw DesktopCloudError.server("实际登录的 Gmail 账号与本机授权账号不一致，请检查云端设置。")
            }
            throw DesktopCloudError.server("无法核实本机 Gmail 账号（\(error.failureCategory)），请检查 gws 登录状态。")
        }
    }

    func announcedTools() -> [String] {
        var tools = Self.localAllowedL1Tools
        if consentStore.screenSnapshot { tools.insert("screen.snapshot") }
        if consentStore.screenRecord { tools.insert("screen.record") }
        if consentStore.macRunTask {
            tools.insert("mac_run_task")
            tools.insert("video.watch")
            tools.insert("mac_schedule_control")
            if runBlock != nil { tools.insert("block_run") }
        }
        if consentStore.macOpenUrl { tools.insert("mac_open_url") }
        return tools.sorted()
    }

    static let maxToolSpecsBytes = 16 * 1024

    func buildToolSpecs(for tools: [String]) -> [DesktopDeviceToolSpec] {
        let catalog = Self.macToolSpecCatalog
        var specs: [DesktopDeviceToolSpec] = []
        let encoder = JSONEncoder()
        for tool in tools {
            guard let spec = catalog[tool] else { continue }
            var candidate = specs
            candidate.append(spec)
            if let data = try? encoder.encode(candidate), data.count <= Self.maxToolSpecsBytes {
                specs = candidate
            } else {
                break
            }
        }
        return specs
    }

    func buildCapabilitiesPayload(appVersion: String) -> DesktopDeviceCapabilitiesPayload {
        let tools = announcedTools()
        let specs = buildToolSpecs(for: tools)
        return DesktopDeviceCapabilitiesPayload(
            appVersion: appVersion,
            platform: "macos",
            tools: tools,
            consent: consentStore.consentMap,
            mailModelDestination: consentStore.consentMap["mailRead"] == true ? consentStore.state.mailModelDestination : nil,
            accountBinding: consentStore.consentMap["mailRead"] == true ? consentStore.gmailAccountBinding : nil,
            lastReadAtMs: consentStore.latestSuccessAtMs(),
            lastErrorCategory: consentStore.latestFailureCategory(),
            toolSpecs: specs.isEmpty ? nil : specs,
            lanAccel: lanAccelDescriptorProvider?()
        )
    }

    /// Captures a main-display JPEG frame when `screen.snapshot` consent and macOS screen recording permission are granted.
    func captureScreenJPEG(maxEdgePx: Int = 1280) async -> Data? {
        guard consentStore.screenSnapshot, CGPreflightScreenCaptureAccess() else { return nil }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else { return nil }
            let configuration = SCStreamConfiguration()
            let edge = min(2048, max(256, maxEdgePx))
            let scale = min(1, Double(edge) / Double(max(display.width, display.height)))
            configuration.width = max(1, Int(Double(display.width) * scale))
            configuration.height = max(1, Int(Double(display.height) * scale))
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            guard consentStore.screenSnapshot else { return nil }
            return NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.72])
        } catch {
            return nil
        }
    }

    static func executionBudget(tool: String, remaining: TimeInterval) -> TimeInterval {
        switch tool {
        case "video.watch": min(DesktopVideoWatchService.timeout, remaining)
        case "screen.record", "block_run": remaining
        default: min(DesktopGWSGmailAdapter.maxTimeoutSeconds, remaining)
        }
    }

    func execute(_ call: DesktopDeviceCallItem) async -> DesktopDeviceCallResultPayload {
        let startedAt = nowProvider()
        let startedMs = Int64(startedAt.timeIntervalSince1970 * 1_000)
        func finish(status: String, result: [String: Any]) -> DesktopDeviceCallResultPayload {
            let elapsed = max(0, Int64(nowProvider().timeIntervalSince1970 * 1_000) - startedMs)
            return Self.boundedPayload(status: status, result: result, durationMs: elapsed)
        }

        // 1. Local allowlist check: L1 tools plus explicitly consented Mac capabilities.
        let allowed = Self.localAllowedL1Tools.contains(call.tool)
            || call.tool == "mac_open_url"
            || call.tool == "block_run"
            || call.tool == "mac_run_task"
            || call.tool == "video.watch"
            || call.tool == "mac_schedule_control"
            || call.tool == "screen.snapshot"
            || call.tool == "screen.record"
        guard allowed else {
            return finish(status: "unsupported", result: ["reason": "not_in_local_l1_table"])
        }

        // 2. Local consent double-check.
        guard let consentKey = Self.consentKey(for: call.tool),
              consentStore.consentMap[consentKey] == true else {
            return finish(status: "denied", result: ["reason": "consent_disabled"])
        }

        let timeUntilDeadline = (Double(call.deadlineAt) - Double(startedMs)) / 1_000
        let remainingSec = Self.executionBudget(tool: call.tool, remaining: timeUntilDeadline)
        guard remainingSec > 0, !Task.isCancelled else {
            return finish(status: "error", result: ["reason": "timeout"])
        }
        let mailBinding = consentKey == "mailRead" || consentKey == "mailWatch" ? consentStore.gmailAccountBinding.lowercased() : nil
        let destination = call.args["mailModelDestination"]?.stringValue
        if mailBinding != nil, destination == nil || destination != consentStore.state.mailModelDestination {
            return finish(status: "denied", result: ["reason": "mail_destination_unconfirmed"])
        }
        if let mailBinding, let requested = call.args["accountBinding"], requested.stringValue?.lowercased() != mailBinding {
            return finish(status: "denied", result: ["reason": "account_binding_changed"])
        }
        let deadline = ContinuousClock.now.advanced(by: .seconds(remainingSec))
        let response = await DesktopGWSGmailAdapter.$callDeadline.withValue(deadline) {
            await executeAuthorized(call, startedMs: startedMs, remainingSec: remainingSec, finish: finish)
        }
        guard response.status == "ok" || response.status == "accepted" else { return response }
        guard !Task.isCancelled, ContinuousClock.now < deadline else {
            return finish(status: "error", result: ["reason": "timeout"])
        }
        guard consentStore.consentMap[consentKey] == true,
              mailBinding == nil || (mailBinding == consentStore.gmailAccountBinding.lowercased() && destination == consentStore.state.mailModelDestination) else {
            return finish(status: "denied", result: ["reason": "consent_changed"])
        }
        let finishedMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)
        consentStore.recordSuccess(capability: consentKey, atMs: finishedMs)
        if call.tool == "local_mail_delta", let result = response.result.objectValue, result["nextPageToken"] == nil {
            consentStore.recordMailWatchFullCheck(atMs: finishedMs, gapDetected: result["gapDetected"]?.boolValue == true)
        }
        return response
    }

    private func executeAuthorized(
        _ call: DesktopDeviceCallItem, startedMs: Int64, remainingSec: TimeInterval,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {

        switch call.tool {
        case "video.watch":
            let service = DesktopVideoWatchService.configured(videoSettings)
            let report = await service.watch(call.args, remote: true, timeout: remainingSec,
                                             requesterDeviceId: call.requesterDeviceId, conversationId: call.originConversationId)
            guard let data = try? report.encoded(),
                  let result = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return finish("error", ["reason": "invalid_video_result"])
            }
            return finish("ok", result)
        case "local_mail_search":
            return await executeMailSearch(args: call.args, timeoutSec: remainingSec, finish: finish)
        case "local_mail_read":
            return await executeMailRead(args: call.args, timeoutSec: remainingSec, finish: finish)
        case "local_mail_delta":
            return await executeMailDelta(args: call.args, timeoutSec: remainingSec, finish: finish)
        case "local_calendar_list":
            return executeCalendarList(args: call.args, startedMs: startedMs, finish: finish)
        case "local_reminders_list":
            return await executeRemindersList(args: call.args, startedMs: startedMs, finish: finish)
        case "local_history_search":
            return await executeHistorySearch(args: call.args, startedMs: startedMs, finish: finish)
        case "local_memory_search":
            return executeMemorySearch(args: call.args, startedMs: startedMs, finish: finish)
        case "device_status":
            return executeDeviceStatus(startedMs: startedMs, finish: finish)
        case "device_clipboard_read":
            return executeClipboardRead(args: call.args, startedMs: startedMs, finish: finish)
        case "device_clipboard_write":
            return executeClipboardWrite(args: call.args, startedMs: startedMs, finish: finish)
        case "block_run":
            return await executeBlock(call, remainingSec: remainingSec, finish: finish)
        case "screen.snapshot":
            guard CGPreflightScreenCaptureAccess() else {
                return finish("denied", ["message": "请在 Mac 上允许 Amber 录制屏幕"])
            }
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard let display = content.displays.first(where: { $0.displayID == CGMainDisplayID() }) else {
                    return finish("error", ["message": "Mac 的主显示器暂不可用"])
                }
                let configuration = SCStreamConfiguration()
                let edge = min(1280, max(256, call.args["maxEdgePx"]?.intValue ?? 1280))
                let scale = min(1, Double(edge) / Double(max(display.width, display.height)))
                configuration.width = max(1, Int(Double(display.width) * scale))
                configuration.height = max(1, Int(Double(display.height) * scale))
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
                guard consentStore.screenSnapshot, !Task.isCancelled,
                      Int64(nowProvider().timeIntervalSince1970 * 1_000) < call.deadlineAt,
                      let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg,
                        properties: [.compressionFactor: 0.72]) else {
                    return finish("denied", ["message": "本次看屏已结束或权限已撤回"])
                }
                if let targetDeviceId = call.args["targetDeviceId"]?.stringValue,
                   !targetDeviceId.isEmpty, let uploadScreen {
                    let relayId = try await uploadScreen(targetDeviceId, data)
                    return finish("ok", ["relayId": relayId, "mimeType": "image/jpeg"])
                }
                let encoded = data.base64EncodedString()
                guard encoded.utf8.count <= 60_000 else {
                    return finish("error", ["message": "请通过跨设备中转查看这张画面"])
                }
                return finish("ok", ["dataBase64": encoded, "mimeType": "image/jpeg"])
            } catch {
                return finish("error", ["message": "暂时无法获取 Mac 屏幕画面"])
            }
        case "mac_open_url":
            guard let raw = call.args["url"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "http" || scheme == "https" else {
                return finish("error", ["reason": "invalid_url", "message": "仅支持打开 http 或 https 链接"])
            }
            let opened = NSWorkspace.shared.open(url)
            return finish(opened ? "ok" : "error", ["opened": opened, "url": url.absoluteString])
        case "mac_run_task":
            let task = call.args["task"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !task.isEmpty else {
                return finish("error", ["reason": "invalid_args", "message": "缺少任务内容"])
            }
            var relayIds: [String] = []
            if let value = call.args["inputRelayIds"] {
                guard case .array(let items) = value, items.count <= 6 else {
                    return finish("error", ["reason": "invalid_args", "message": "最多可以为 Mac 任务附加六个文件"])
                }
                relayIds = items.compactMap(\.stringValue).filter { !$0.isEmpty }
                guard relayIds.count == items.count else {
                    return finish("error", ["reason": "invalid_args", "message": "任务附件无法识别"])
                }
            }
            do {
                guard let workItemId = try await runMacTask?(call.callId, task, relayIds) else {
                    return finish("error", ["message": "Mac 暂时无法接手任务"])
                }
                // Stage 1 receipt: accepted. Final result (`ok` / `error` + summary)
                // is posted via `POST /v2/devices/self/calls/{callId}/result` once `workItemId` settles.
                return finish("accepted", ["accepted": true, "workItemId": workItemId])
            } catch {
                return finish("error", ["message": "Mac 暂时无法接手任务"])
            }
        case "mac_schedule_control":
            guard let handler = scheduleControlHandler else {
                return finish("unsupported", ["reason": "scheduler_unavailable", "message": "定时任务控制暂不可用"])
            }
            let outcome = await handler(call.args)
            return finish(outcome.ok ? "ok" : "error", outcome.result)
        case "screen.record":
            guard let targetDeviceId = call.args["targetDeviceId"]?.stringValue, !targetDeviceId.isEmpty,
                  let uploadRelayMedia else {
                return finish("error", ["message": "无法将录屏发送到请求设备"])
            }
            let seconds = DesktopScreenRecorder.clampedSeconds(call.args["seconds"]?.intValue)
            do {
                let output = try await screenRecorder.record(seconds: seconds, promptPermissionOnSpot: false)
                let videoURL = URL(fileURLWithPath: output.videoPath)
                defer {
                    try? FileManager.default.removeItem(at: videoURL)
                    if let posterPath = output.posterPath { try? FileManager.default.removeItem(atPath: posterPath) }
                }
                guard consentStore.screenRecord, !Task.isCancelled,
                      Int64(nowProvider().timeIntervalSince1970 * 1_000) < call.deadlineAt else {
                    return finish("denied", ["message": "本次录屏已结束或权限已撤回"])
                }
                let videoData = try Data(contentsOf: videoURL)
                guard videoData.count == output.sizeBytes, !videoData.isEmpty,
                      videoData.count <= Int(DesktopScreenRecorder.maxBytes) else {
                    return finish("error", ["message": "录屏文件大小异常，请重试"])
                }
                let videoRelayId = try await uploadRelayMedia(
                    targetDeviceId, "video", "video/mp4", videoURL.lastPathComponent, videoData, nil
                )
                var result: [String: Any] = [
                    "relayId": videoRelayId,
                    "videoRef": videoRelayId,
                    "mimeType": "video/mp4",
                    "durationMs": output.durationMs,
                    "sizeBytes": output.sizeBytes,
                ]
                if let posterPath = output.posterPath,
                   let posterData = try? Data(contentsOf: URL(fileURLWithPath: posterPath)),
                   !posterData.isEmpty {
                    result["posterRef"] = try? await uploadRelayMedia(
                        targetDeviceId,
                        "image",
                        "image/jpeg",
                        "mac-screen-poster.jpg",
                        posterData, nil
                    )
                }
                return finish("ok", result)
            } catch DesktopScreenRecordError.permissionDenied {
                return finish("denied", ["reason": "permission_denied", "message": DesktopScreenRecordError.permissionDenied.localizedDescription])
            } catch {
                return finish("error", ["reason": "screen_record_failed", "message": "暂时无法录制或发送 Mac 屏幕，请重试"])
            }
        default:
            return finish("unsupported", ["reason": "not_in_local_l1_table"])
        }
    }

    // MARK: - Tool Implementations

    func cancelBlockRuns() {
        for task in runningBlocks.values { task.cancel() }
    }

    private func executeBlock(
        _ call: DesktopDeviceCallItem, remainingSec: TimeInterval,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {
        guard let runBlock else { return finish("unsupported", ["reason": "blocks_unavailable"]) }
        guard !call.callId.isEmpty, runningBlocks[call.callId] == nil,
              let block = DesktopRemoteBlockRequest(call.args.mapValues(\.jsonAny)),
              let data = try? JSONSerialization.data(withJSONObject: block.inputs, options: [.sortedKeys]) else {
            return finish("error", ["code": "invalid_args"])
        }
        let name = block.name
        // The local executor pushes the requested block itself. Reserve only its remote ancestors.
        let ancestors = Array(repeating: DesktopBlockStack.Frame(name: "<remote>", hash: nil), count: block.depth - 1)
        let inputs = String(decoding: data, as: UTF8.self)
        let task = Task { @MainActor in
            try Task.checkCancellation()
            return try await DesktopBlockStack.$frames.withValue(ancestors) {
                try await runBlock(call, name, inputs)
            }
        }
        runningBlocks[call.callId] = task
        let timeout = Task {
            try await Task.sleep(for: .seconds(remainingSec))
            task.cancel()
        }
        defer {
            timeout.cancel()
            runningBlocks[call.callId] = nil
        }
        do {
            let output = try await withTaskCancellationHandler {
                try await task.value
            } onCancel: { task.cancel() }
            guard !task.isCancelled else { throw CancellationError() }
            guard let output else { return finish("denied", ["reason": "block_not_allowed"]) }
            guard let result = try? JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any] else {
                return finish("error", ["code": "outcome_unknown"])
            }
            let status = result["status"] as? String ?? ""
            let error = result["error"] as? [String: Any]
            let errorKey = (result["error"] as? String).flatMap { DesktopBlockFailure.failureStatus(for: $0) == nil ? nil : $0 }
            let code = result["code"] as? String ?? error?["code"] as? String ?? errorKey
            let failed = result["ok"] as? Bool == false || result["fatal"] as? Bool == true || status == "failed"
                || DesktopBlockFailure.failureStatus(for: status) != nil
                || code.flatMap(DesktopBlockFailure.failureStatus(for:)) != nil
            guard failed else { return finish("ok", result) }
            var failure = result
            failure["code"] = code ?? (status.isEmpty ? "block_failed" : status)
            return finish(status == "denied" ? "denied" : "error", failure)
        } catch is CancellationError {
            return finish("error", ["code": "call_cancelled"])
        } catch let failure as DesktopBlockFailure {
            switch failure.kind {
            case .denied: return finish("denied", ["reason": "block_not_allowed"])
            case .unknown: return finish("error", ["code": "outcome_unknown"])
            case .durability: return finish("error", ["code": "durability_failure"])
            }
        } catch {
            return finish("error", ["code": "block_failed"])
        }
    }

    private func executeMailSearch(
        args: [String: AnySendableValue],
        timeoutSec: TimeInterval,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {
        let filterObj = args["filter"]?.objectValue ?? [:]
        let filter = DesktopMailSearchFilter(
            query: filterObj["query"]?.stringValue,
            from: filterObj["from"]?.stringValue,
            to: filterObj["to"]?.stringValue,
            subject: filterObj["subject"]?.stringValue,
            threadId: filterObj["threadId"]?.stringValue,
            afterEpochSec: filterObj["afterEpochSec"]?.int64Value,
            beforeEpochSec: filterObj["beforeEpochSec"]?.int64Value,
            days: min(max(1, filterObj["days"]?.intValue ?? 30), 365)
        )
        let limit = min(max(1, args["limit"]?.intValue ?? 5), 5)
        let adapter = makeGmailAdapter(consentStore.gwsExecutablePath, consentStore.gmailAccountBinding)
        let nowMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)
        do {
            let result = try await adapter.search(filter: filter, limit: limit, timeoutSeconds: timeoutSec)
            return finish("ok", result.jsonObject)
        } catch let error as DesktopGWSAdapterError {
            guard adapter.expectedAccountBinding == consentStore.gmailAccountBinding.lowercased() else {
                return finish("denied", ["reason": "account_binding_changed"])
            }
            return mapMailError(error, nowMs: nowMs, finish: finish)
        } catch {
            consentStore.recordFailure(capability: "mailRead", category: "unknown_error", atMs: nowMs)
            return finish("error", ["reason": "mail_search_failed", "message": "邮件检索失败"])
        }
    }

    private func executeMailRead(
        args: [String: AnySendableValue],
        timeoutSec: TimeInterval,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {
        guard let mailRef = args["mailRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !mailRef.isEmpty else {
            return finish("error", ["reason": "invalid_args", "message": "缺少 mailRef"])
        }
        let adapter = makeGmailAdapter(consentStore.gwsExecutablePath, consentStore.gmailAccountBinding)
        let nowMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)
        do {
            let result = try await adapter.read(mailRef: mailRef, timeoutSeconds: timeoutSec)
            return finish("ok", result.jsonObject)
        } catch let error as DesktopGWSAdapterError {
            guard adapter.expectedAccountBinding == consentStore.gmailAccountBinding.lowercased() else {
                return finish("denied", ["reason": "account_binding_changed"])
            }
            return mapMailError(error, nowMs: nowMs, finish: finish)
        } catch {
            consentStore.recordFailure(capability: "mailRead", category: "unknown_error", atMs: nowMs)
            return finish("error", ["reason": "mail_read_failed", "message": "邮件读取失败"])
        }
    }

    private func executeMailDelta(
        args: [String: AnySendableValue],
        timeoutSec: TimeInterval,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {
        guard let watchRef = args["watchRef"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !watchRef.isEmpty else {
            return finish("error", ["reason": "invalid_args", "message": "缺少 watchRef"])
        }
        let filterObj = args["filter"]?.objectValue ?? [:]
        var keywords: [String] = []
        if case .array(let arr) = filterObj["keywords"] {
            keywords = arr.compactMap(\.stringValue)
        }
        let filter = DesktopMailWatchFilter(
            from: filterObj["from"]?.stringValue,
            subject: filterObj["subject"]?.stringValue,
            threadId: filterObj["threadId"]?.stringValue,
            keywords: keywords
        )
        let startHistoryId = args["startHistoryId"]?.stringValue
        let continuation = args["continuation"]?.stringValue
        let lastFullCheckAtMs = args["lastFullCheckAtMs"]?.int64Value
        let windowStartMs = args["windowStartMs"]?.int64Value
        let windowEndMs = args["windowEndMs"]?.int64Value
        let maxMatches = min(max(1, args["maxMatches"]?.intValue ?? 5), 5)

        let adapter = makeGmailAdapter(consentStore.gwsExecutablePath, consentStore.gmailAccountBinding)
        let nowMs = Int64(nowProvider().timeIntervalSince1970 * 1_000)
        do {
            let result = try await adapter.fetchMailDelta(
                startHistoryId: startHistoryId,
                continuation: continuation,
                filter: filter,
                lastFullCheckAtMs: lastFullCheckAtMs,
                windowStartMs: windowStartMs,
                windowEndMs: windowEndMs,
                maxMatches: maxMatches,
                timeoutSeconds: timeoutSec
            )
            var json = result.jsonObject
            json["watchRef"] = watchRef
            return finish("ok", json)
        } catch let error as DesktopGWSAdapterError {
            guard adapter.expectedAccountBinding == consentStore.gmailAccountBinding.lowercased() else {
                return finish("denied", ["reason": "account_binding_changed"])
            }
            return mapMailError(error, nowMs: nowMs, finish: finish)
        } catch {
            consentStore.recordFailure(capability: "mailWatch", category: "unknown_error", atMs: nowMs)
            return finish("error", ["reason": "mail_delta_failed", "message": "邮件增量检查失败"])
        }
    }

    private func mapMailError(
        _ error: DesktopGWSAdapterError,
        nowMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) -> DesktopDeviceCallResultPayload {
        switch error {
        case .deviceLocked:
            consentStore.recordFailure(capability: "mailRead", category: "device_locked", atMs: nowMs)
            return finish("device_locked", ["reason": "keychain_locked", "message": "Mac 钥匙串已锁定，无法在后台读取邮件"])
        case .reauthRequired(let reason):
            consentStore.recordFailure(capability: "mailRead", category: reason, atMs: nowMs, pauseMail: true)
            return finish("error", ["reason": reason, "message": "Gmail 授权已失效，请在 Mac 设置页重新授权"])
        case .accountBindingChanged:
            consentStore.recordFailure(capability: "mailRead", category: "account_binding_changed", atMs: nowMs, pauseMail: true)
            return finish("error", ["reason": "account_binding_changed", "message": "检测到 Gmail 登录账号已变更，已暂停该来源并清空引用"])
        case .policyDenied(let reason):
            consentStore.recordFailure(capability: "mailRead", category: reason, atMs: nowMs)
            return finish("error", ["reason": reason, "message": "组织或账号策略拒绝访问 Gmail"])
        case .permissionDenied(let reason):
            consentStore.recordFailure(capability: "mailRead", category: reason, atMs: nowMs)
            return finish("denied", ["reason": reason, "message": "缺少 Gmail 只读权限"])
        case .quotaExceeded(let retry), .rateLimited(let retry):
            consentStore.recordFailure(capability: "mailRead", category: error.failureCategory, atMs: nowMs)
            var payload: [String: Any] = ["reason": error.failureCategory, "message": "Gmail 请求配额受限，请稍后再试"]
            if let retry { payload["retryAfter"] = retry }
            return finish("error", payload)
        case .messageNotFound:
            return finish("error", ["reason": "not_found", "message": "指定邮件已不可用或已删除"])
        case .timeout:
            consentStore.recordFailure(capability: "mailRead", category: "timeout", atMs: nowMs)
            return finish("error", ["reason": "timeout", "message": "本地读取 Gmail 超时，无法确认是否存在目标邮件"])
        default:
            consentStore.recordFailure(capability: "mailRead", category: error.failureCategory, atMs: nowMs)
            return finish("error", ["reason": error.failureCategory, "message": "Gmail 连接器暂不可用"])
        }
    }

    private func executeCalendarList(
        args: [String: AnySendableValue],
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) -> DesktopDeviceCallResultPayload {
        guard let service = calendarService else {
            return finish("unsupported", ["reason": "calendar_service_unavailable"])
        }
        // Unattended read MUST NOT trigger a TCC dialog; check authorization status only.
        guard service.authorization(for: .calendar) == .granted else {
            consentStore.recordFailure(capability: "calendar", category: "tcc_denied", atMs: startedMs)
            return finish("denied", ["reason": "tcc_denied", "message": "Mac 未授予日历只读权限"])
        }
        guard let fromMs = args["fromMs"]?.int64Value,
              let toMs = args["toMs"]?.int64Value,
              fromMs >= 0, toMs > fromMs,
              (toMs - fromMs) <= Self.maxCalendarSpanMs else {
            return finish("error", ["reason": "invalid_args", "message": "日历查询范围不合法或超过 31 天"])
        }
        let start = Date(timeIntervalSince1970: Double(fromMs) / 1_000.0)
        let end = Date(timeIntervalSince1970: Double(toMs) / 1_000.0)
        do {
            let records = try service.events(from: start, to: end, limit: 51)
            let items: [[String: Any]] = records.prefix(50).map { rec in
                [
                    "eventId": rec.id,
                    "title": DesktopHistoryRedaction.redact(rec.title),
                    "start": rec.start,
                    "end": rec.end,
                    "allDay": rec.isAllDay,
                    "calendar": rec.calendar,
                    "location": DesktopHistoryRedaction.redact(rec.location),
                ]
            }
            return finish("ok", [
                "items": items,
                "count": items.count,
                "capturedAtMs": startedMs,
                "truncated": records.count > 50,
            ])
        } catch {
            consentStore.recordFailure(capability: "calendar", category: "eventkit_error", atMs: startedMs)
            return finish("error", ["reason": "eventkit_error", "message": "读取本机日历失败"])
        }
    }

    private func executeRemindersList(
        args: [String: AnySendableValue],
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {
        guard let service = calendarService else {
            return finish("unsupported", ["reason": "reminders_service_unavailable"])
        }
        guard service.authorization(for: .reminders) == .granted else {
            consentStore.recordFailure(capability: "reminders", category: "tcc_denied", atMs: startedMs)
            return finish("denied", ["reason": "tcc_denied", "message": "Mac 未授予提醒事项只读权限"])
        }
        let includeCompleted = args["includeCompleted"]?.boolValue ?? false
        let limit = min(max(1, args["limit"]?.intValue ?? 20), 50)
        do {
            let fetched = try await service.reminders(dueBefore: nil, limit: limit + 1, includeCompleted: includeCompleted)
            let truncated = fetched.count > limit
            let slice = fetched.prefix(limit)
            let items: [[String: Any]] = slice.map { rec in
                var obj: [String: Any] = [
                    "reminderId": rec.id,
                    "title": DesktopHistoryRedaction.redact(rec.title),
                    "completed": rec.isCompleted,
                    "list": rec.list,
                ]
                if let due = rec.due { obj["due"] = due }
                return obj
            }
            return finish("ok", [
                "items": items,
                "count": items.count,
                "capturedAtMs": startedMs,
                "truncated": truncated,
            ])
        } catch {
            consentStore.recordFailure(capability: "reminders", category: "eventkit_error", atMs: startedMs)
            return finish("error", ["reason": "eventkit_error", "message": "读取本机提醒事项失败"])
        }
    }

    private func executeHistorySearch(
        args: [String: AnySendableValue],
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) async -> DesktopDeviceCallResultPayload {
        guard let storage = conversationStorage else {
            return finish("unsupported", ["reason": "history_storage_unavailable"])
        }
        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return finish("error", ["reason": "invalid_args", "message": "缺少搜索关键词"])
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 5), 10)
        let sinceMs = args["sinceMs"]?.int64Value
        do {
            // Use SQLite FTS5 search first so we never deserialize every conversation on disk.
            let searchHits = try await storage.search(query)
            var candidateIDs: [UUID] = []
            var seenIDs: Set<UUID> = []
            for hit in searchHits {
                if let sinceMs, Int64(hit.updatedAt.timeIntervalSince1970 * 1_000) < sinceMs {
                    continue
                }
                if seenIDs.insert(hit.conversationID).inserted {
                    candidateIDs.append(hit.conversationID)
                }
            }
            var hits: [[String: Any]] = []
            var hasMore = false
            for convID in candidateIDs {
                guard let conv = try await storage.load(convID) else { continue }
                let convHits = DesktopHistoryTools.search(query: query, in: conv.messages, covered: [], limit: limit + 1)
                for hit in convHits {
                    if hits.count >= limit {
                        hasMore = true
                        break
                    }
                    hits.append([
                        "conversationId": conv.id.uuidString.lowercased(),
                        "title": DesktopHistoryRedaction.redact(conv.title),
                        "messageId": hit.messageID.uuidString.lowercased(),
                        "role": hit.role,
                        "snippet": hit.snippet,
                    ])
                }
                if hasMore { break }
            }
            return finish("ok", [
                "items": hits,
                "count": hits.count,
                "capturedAtMs": startedMs,
                "truncated": hasMore,
            ])
        } catch {
            consentStore.recordFailure(capability: "history", category: "storage_error", atMs: startedMs)
            return finish("error", ["reason": "storage_error", "message": "检索本机历史记录失败"])
        }
    }

    private func executeMemorySearch(
        args: [String: AnySendableValue],
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) -> DesktopDeviceCallResultPayload {
        guard let knowledgeStore else {
            return finish("unsupported", ["reason": "memory_store_unavailable"])
        }
        guard let query = args["query"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !query.isEmpty else {
            return finish("error", ["reason": "invalid_args", "message": "缺少记忆搜索关键词"])
        }
        let limit = min(max(1, args["limit"]?.intValue ?? 5), 10)
        let recalled = knowledgeStore.recall(query: query, limit: limit + 1, now: startedMs, deviceSearch: true)
        let truncated = recalled.count > limit
        let items: [[String: Any]] = recalled.prefix(limit).map { rec in
            [
                "id": rec.id,
                "scope": rec.scope.rawValue,
                "kind": rec.kind.rawValue,
                "content": String(DesktopHistoryRedaction.redact(rec.content).prefix(400)),
                "updatedAt": rec.updatedAt,
                "localOnly": false,
            ]
        }
        return finish("ok", [
            "items": items,
            "count": items.count,
            "capturedAtMs": startedMs,
            "truncated": truncated,
        ])
    }

    private func executeDeviceStatus(
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) -> DesktopDeviceCallResultPayload {
        var payload: [String: Any] = [
            "platform": "macos",
            "deviceName": Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
            "lowPowerMode": ProcessInfo.processInfo.isLowPowerModeEnabled,
            "isActive": NSApp?.isActive ?? false,
            "osVersion": ProcessInfo.processInfo.operatingSystemVersionString,
            "capturedAtMs": startedMs,
        ]
        if let battery = Self.readMacBattery() {
            payload["batteryPercent"] = battery.percent
            payload["isCharging"] = battery.isCharging
        }
        return finish("ok", payload)
    }

    private func executeClipboardRead(
        args: [String: AnySendableValue],
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) -> DesktopDeviceCallResultPayload {
        let maxChars = min(max(1, args["maxChars"]?.intValue ?? 4_000), 16_000)
        let raw = clipboardReader() ?? ""
        let truncated = raw.count > maxChars
        let text = truncated ? String(raw.prefix(maxChars)) : raw
        return finish("ok", [
            "text": text,
            "hasText": !raw.isEmpty,
            "truncated": truncated,
            "capturedAtMs": startedMs,
        ])
    }

    private func executeClipboardWrite(
        args: [String: AnySendableValue],
        startedMs: Int64,
        finish: (String, [String: Any]) -> DesktopDeviceCallResultPayload
    ) -> DesktopDeviceCallResultPayload {
        guard let text = args["text"]?.stringValue, !text.isEmpty, text.count <= 16_000 else {
            return finish("error", ["reason": "invalid_args", "message": "缺少要写入剪贴板的文本"])
        }
        clipboardWriter(text)
        return finish("ok", [
            "written": true,
            "charCount": text.count,
            "capturedAtMs": startedMs,
        ])
    }

    private static func readMacBattery() -> (percent: Int, isCharging: Bool)? {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(snapshot)?.takeRetainedValue() as? [CFTypeRef] else {
            return nil
        }
        for source in list {
            guard let desc = IOPSGetPowerSourceDescription(snapshot, source)?.takeUnretainedValue() as? [String: Any],
                  let current = desc[kIOPSCurrentCapacityKey] as? Int,
                  let maxCap = desc[kIOPSMaxCapacityKey] as? Int, maxCap > 0 else { continue }
            let pct = min(max(Int((Double(current) / Double(maxCap) * 100.0).rounded()), 0), 100)
            let isCharging = (desc[kIOPSIsChargingKey] as? Bool) ?? false
            return (pct, isCharging)
        }
        return nil
    }

    // MARK: - Helpers

    static func consentKey(for tool: String) -> String? {
        switch tool {
        case "local_mail_search", "local_mail_read": "mailRead"
        case "local_mail_delta": "mailWatch"
        case "local_calendar_list": "calendar"
        case "local_reminders_list": "reminders"
        case "local_history_search": "history"
        case "local_memory_search": "memory"
        case "device_status": "deviceStatus"
        case "device_clipboard_read", "device_clipboard_write": "clipboard"
        case "screen.snapshot": "screen.snapshot"
        case "screen.record": "screen.record"
        case "video.watch": "macRunTask"
        case "mac_run_task", "mac_schedule_control": "mac_run_task"
        case "block_run": "block_run"
        case "mac_open_url": "mac_open_url"
        default: nil
        }
    }

    /// D-lite: canonical tool specifications advertised in `PUT /v2/devices/self/capabilities`.
    static let macToolSpecCatalog: [String: DesktopDeviceToolSpec] = [
        "block_run": DesktopDeviceToolSpec(
            name: "block_run",
            description: "运行这台 Mac 已启用并允许跨端的本地 Recipe 或脚本。name 使用 recipe__名称 或 script__名称，仅传入参。",
            parameters: .object([
                "type": .string("object"),
                "properties": .object([
                    "name": .object(["type": .string("string")]),
                    "inputs": .object(["type": .string("object")]),
                    "depth": .object(["type": .string("integer"), "minimum": .int(1),
                                      "maximum": .int(Int64(DesktopBlockStack.maxDepth))])
                ]),
                "required": .array([.string("name")]),
                "additionalProperties": .bool(false)
            ])
        ),
        "device_status": DesktopDeviceToolSpec(
            name: "device_status",
            description: "查询这台 Mac 的电量、充电状态、系统版本与当前活跃状态。",
            parameters: .object(["type": .string("object"), "properties": .object([:])])
        ),
        "device_clipboard_read": DesktopDeviceToolSpec(
            name: "device_clipboard_read",
            description: "读取这台 Mac 的当前剪贴板文本内容。",
            parameters: .object(["type": .string("object"), "properties": .object(["maxChars": .object(["type": .string("integer")])])])
        ),
        "device_clipboard_write": DesktopDeviceToolSpec(
            name: "device_clipboard_write",
            description: "向这台 Mac 的剪贴板写入一段文本。",
            parameters: .object(["type": .string("object"), "properties": .object(["text": .object(["type": .string("string")])]), "required": .array([.string("text")])])
        ),
        "local_calendar_list": DesktopDeviceToolSpec(
            name: "local_calendar_list",
            description: "按时间范围只读查询这台 Mac 的日历日程。",
            parameters: .object(["type": .string("object"), "properties": .object(["fromMs": .object(["type": .string("integer")]), "toMs": .object(["type": .string("integer")])]), "required": .array([.string("fromMs"), .string("toMs")])])
        ),
        "local_reminders_list": DesktopDeviceToolSpec(
            name: "local_reminders_list",
            description: "只读查询这台 Mac 的提醒事项列表。",
            parameters: .object(["type": .string("object"), "properties": .object(["includeCompleted": .object(["type": .string("boolean")]), "limit": .object(["type": .string("integer")])])])
        ),
        "local_history_search": DesktopDeviceToolSpec(
            name: "local_history_search",
            description: "按关键词检索这台 Mac 上的历史对话片段。",
            parameters: .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")]), "limit": .object(["type": .string("integer")])]), "required": .array([.string("query")])])
        ),
        "local_memory_search": DesktopDeviceToolSpec(
            name: "local_memory_search",
            description: "按关键词检索这台 Mac 上的非敏感记忆条目。",
            parameters: .object(["type": .string("object"), "properties": .object(["query": .object(["type": .string("string")]), "limit": .object(["type": .string("integer")])]), "required": .array([.string("query")])])
        ),
        "local_mail_search": DesktopDeviceToolSpec(
            name: "local_mail_search",
            description: "按条件搜索这台 Mac 已绑定邮箱的邮件列表。",
            parameters: .object(["type": .string("object"), "properties": .object(["filter": .object(["type": .string("object")]), "limit": .object(["type": .string("integer")])])])
        ),
        "local_mail_read": DesktopDeviceToolSpec(
            name: "local_mail_read",
            description: "读取指定邮件引用（mailRef）的正文内容。",
            parameters: .object(["type": .string("object"), "properties": .object(["mailRef": .object(["type": .string("string")])]), "required": .array([.string("mailRef")])])
        ),
        "local_mail_delta": DesktopDeviceToolSpec(
            name: "local_mail_delta",
            description: "检查绑定邮箱的增量新邮件变更。",
            parameters: .object(["type": .string("object"), "properties": .object(["watchRef": .object(["type": .string("string")])]), "required": .array([.string("watchRef")])])
        ),
        "screen.snapshot": DesktopDeviceToolSpec(
            name: "screen.snapshot",
            description: "截取这台 Mac 主显示器的当前屏幕画面。",
            parameters: .object(["type": .string("object"), "properties": .object(["maxEdgePx": .object(["type": .string("integer")])])])
        ),
        "screen.record": DesktopDeviceToolSpec(
            name: "screen.record",
            description: "录制这台 Mac 屏幕短视频（1-30 秒，H.264 MP4，不超过 8 MB）。",
            parameters: .object(["type": .string("object"), "properties": .object(["seconds": .object(["type": .string("integer"), "minimum": .int(1), "maximum": .int(30)])])])
        ),
        "video.watch": DesktopDeviceToolSpec(
            name: "video.watch", description: "阅读公开视频、播客和音频，按时间段转写或观察画面。",
            parameters: .object(["type": .string("object"), "required": .array([.string("url")]),
                "properties": .object([
                    "url": .object(["type": .string("string")]), "question": .object(["type": .string("string")]),
                    "focus": .object(["type": .string("string")]),
                    "focus_start_sec": .object(["type": .string("integer")]), "focus_end_sec": .object(["type": .string("integer")]),
                    "include_frames": .object(["type": .string("boolean")]), "prefetched_title": .object(["type": .string("string")]),
                    "source_ref": .object(["type": .string("string")]),
                    "prefetched_subtitles": .object(["type": .string("string")])
                ])])
        ),
        "mac_run_task": DesktopDeviceToolSpec(
            name: "mac_run_task",
            description: "把一项任务交给这台 Mac 的本地 Agent 执行，可附带输入中转文件 inputRelayIds。",
            parameters: .object(["type": .string("object"), "properties": .object(["task": .object(["type": .string("string")]), "inputRelayIds": .object(["type": .string("array"), "items": .object(["type": .string("string")])])]), "required": .array([.string("task")])])
        ),
        "mac_open_url": DesktopDeviceToolSpec(
            name: "mac_open_url",
            description: "在这台 Mac 的默认浏览器中打开一个 http/https 链接。",
            parameters: .object(["type": .string("object"), "properties": .object(["url": .object(["type": .string("string")])]), "required": .array([.string("url")])])
        ),
        "mac_schedule_control": DesktopDeviceToolSpec(
            name: "mac_schedule_control",
            description: "创建、启停或立即运行这台 Mac 上的定时任务。",
            parameters: .object(["type": .string("object"), "properties": .object(["action": .object(["type": .string("string"), "enum": .array([.string("create"), .string("set_enabled"), .string("run")])]), "scheduleId": .object(["type": .string("string")]), "enabled": .object(["type": .string("boolean")]), "draft": .object(["type": .string("object")])]), "required": .array([.string("action")])])
        ),
    ]

    static let maxInlineArtifactBytes = 65_536
    static let maxRelayArtifactBytes = 8 * 1024 * 1024

    /// Builds the terminal `POST /v2/devices/self/calls/{callId}/result` payload for a settled `mac_run_task`.
    /// - `status`: `"ok"` or `"error"`
    /// - `result`: always contains `summary` (and optional `detailText`, `workItemId`, `attachments`)
    /// - Artifacts `<= 64 KiB` that fit within the 64 KiB total body budget are inlined with `dataBase64`;
    ///   larger artifacts (or those whose inline base64 would push the total payload over 64 KiB) are uploaded
    ///   to `/v2/relay/items` first and referenced by `relayId` in `attachments` (per Phase 1 §2.1 & Phase 2 §4.2).
    func buildMacTaskFinalResultPayload(
        callId: String,
        workItemId: String,
        succeeded: Bool,
        summary: String,
        detailText: String? = nil,
        artifacts: [DesktopMacTaskOutputArtifact] = [],
        targetDeviceId: String? = nil,
        durationMs: Int64
    ) async -> DesktopDeviceCallResultPayload {
        let trimmedSummary = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let boundedSummary = String((trimmedSummary.isEmpty ? (succeeded ? "任务已完成。" : "Mac 端执行未完成。") : trimmedSummary).prefix(800))
        guard succeeded else {
            return DesktopDeviceCallResultPayload(
                status: "error",
                result: .object(["workItemId": .string(workItemId), "summary": .string(boundedSummary)]),
                durationMs: max(0, durationMs)
            )
        }
        let trimmedDetail = detailText?.trimmingCharacters(in: .whitespacesAndNewlines)

        func makePayload(summary: String, detail: String?, attachmentObjects: [[String: Any]]) -> DesktopDeviceCallResultPayload {
            var resultObj: [String: Any] = [
                "workItemId": workItemId,
                "summary": summary,
            ]
            if let detail, !detail.isEmpty, detail != summary {
                resultObj["detailText"] = detail
            }
            if !attachmentObjects.isEmpty {
                resultObj["attachments"] = attachmentObjects
                if let firstRelay = attachmentObjects.first(where: { ($0["relayId"] as? String)?.isEmpty == false }),
                   let relayId = firstRelay["relayId"] as? String {
                    resultObj["relayId"] = relayId
                    if let mime = firstRelay["mimeType"] as? String {
                        resultObj["mimeType"] = mime
                    }
                }
            }
            return DesktopDeviceCallResultPayload(
                status: "ok",
                result: .from(jsonObject: resultObj),
                durationMs: max(0, durationMs)
            )
        }

        func fitsIn64KiB(_ payload: DesktopDeviceCallResultPayload) -> Bool {
            (try? payload.encodeJSONData().count).map { $0 <= Self.maxPayloadBytes } ?? false
        }

        let outputs = artifacts.prefix(6)
        let names = outputs.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "artifact" : $0.name }
        // An early inline file must leave room to report a later failure, even if the relay is offline.
        let overBudget = "回执超过 64 KiB 上限"
        var failures = Array<String?>(repeating: overBudget, count: outputs.count)
        func deliveryNotice() -> String {
            let issues = failures.indices.compactMap { index in
                failures[index].map { "\(names[index].prefix(80))（\($0)）" }
            }
            return issues.isEmpty ? "" : "以下附件未交付\n" + issues.joined(separator: "、") + "。\n\n"
        }

        var attachmentObjects: [[String: Any]] = []
        func appendIfFits(_ entry: [String: Any]) -> Bool {
            // Detail is optional. Decide whether a file fits before spending the remainder on text.
            let candidate = makePayload(summary: deliveryNotice() + boundedSummary, detail: nil,
                                        attachmentObjects: attachmentObjects + [entry])
            guard fitsIn64KiB(candidate) else { return false }
            attachmentObjects.append(entry)
            return true
        }

        for (index, artifact) in outputs.enumerated() {
            guard !artifact.data.isEmpty, artifact.data.count <= Self.maxRelayArtifactBytes else {
                failures[index] = artifact.data.isEmpty ? "文件为空" : "文件超过 8 MiB"
                continue
            }
            let mime = artifact.mimeType.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "application/octet-stream"
                : artifact.mimeType
            let name = names[index]
            failures[index] = nil
            var entry: [String: Any] = ["name": name, "mimeType": mime, "sizeBytes": artifact.data.count]
            if artifact.data.count <= Self.maxInlineArtifactBytes {
                entry["dataBase64"] = artifact.data.base64EncodedString()
                if appendIfFits(entry) { continue }
                entry["dataBase64"] = nil
            }
            guard let uploadRelayMedia else {
                failures[index] = "中继不可用"
                continue
            }
            let relayKind = mime.lowercased().hasPrefix("image/") ? "image" : "file"
            do {
                let relayId = try await uploadRelayMedia(targetDeviceId, relayKind, mime, name, artifact.data, callId)
                guard !relayId.isEmpty else {
                    failures[index] = "中继未返回引用"
                    continue
                }
                entry["relayId"] = relayId
                if !appendIfFits(entry) { failures[index] = overBudget }
            } catch {
                failures[index] = "中继上传失败"
            }
        }

        // Different clients display the summary or the detail first. Keep the execution outcome in both.
        let notice = deliveryNotice()
        let reportedSummary = String((notice + boundedSummary).prefix(800))
        var resolvedDetail = trimmedDetail.flatMap { $0.isEmpty ? nil : String($0.prefix(12_000)) }
        func finalPayload() -> DesktopDeviceCallResultPayload {
            makePayload(summary: reportedSummary, detail: resolvedDetail.map { notice + $0 },
                        attachmentObjects: attachmentObjects)
        }
        var payload = finalPayload()
        while !fitsIn64KiB(payload), let currentDetail = resolvedDetail, !currentDetail.isEmpty {
            resolvedDetail = currentDetail.count > 256 ? String(currentDetail.prefix(currentDetail.count / 2)) : nil
            payload = finalPayload()
        }
        return payload
    }

    private static func boundedPayload(
        status: String,
        result: [String: Any],
        durationMs: Int64
    ) -> DesktopDeviceCallResultPayload {
        let initial = DesktopDeviceCallResultPayload(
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
                let payload = DesktopDeviceCallResultPayload(status: status, result: .from(jsonObject: shortened), durationMs: durationMs)
                if let data = try? payload.encodeJSONData(), data.count <= maxPayloadBytes { return payload }
                length /= 2
            }
        }
        return DesktopDeviceCallResultPayload(
            status: "error",
            result: .object([
                "reason": .string("payload_too_large"),
                "message": .string("本机工具结果超过 64 KiB 上限，已截断拒绝上传"),
                "truncated": .bool(true),
            ]),
            durationMs: durationMs
        )
    }
}
