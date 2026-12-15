import Foundation
import Observation
import SwiftUI
@preconcurrency import Shared
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Callback Payload & Parsing

struct IOSShortcutCallbackPayload: Equatable, Sendable {
    enum Outcome: String, Equatable, Sendable {
        case success
        case error
        case cancel
    }

    static let maximumResultLength = 32_000
    static let maximumErrorMessageLength = 2_000
    static let maximumErrorCodeLength = 128

    let token: String
    let outcome: Outcome
    let result: String?
    let errorMessage: String?
    let errorCode: String?

    init(
        token: String,
        outcome: Outcome,
        result: String? = nil,
        errorMessage: String? = nil,
        errorCode: String? = nil
    ) {
        self.token = token
        self.outcome = outcome
        self.result = Self.bounded(result, maxLength: Self.maximumResultLength)
        self.errorMessage = Self.bounded(errorMessage, maxLength: Self.maximumErrorMessageLength)
        self.errorCode = Self.bounded(errorCode, maxLength: Self.maximumErrorCodeLength)
    }

    private static func bounded(_ value: String?, maxLength: Int) -> String? {
        guard let value else { return nil }
        guard value.count > maxLength else { return value }
        return String(value.prefix(maxLength))
    }
}

// MARK: - Tool Catalog

enum IOSShortcutRunnerToolCatalog {
    nonisolated static let toolName = "run_ios_shortcut"
    nonisolated static let toolNames: Set<String> = [toolName]

    nonisolated static let runtimeGuidance = """
    Running iPhone Shortcuts (`run_ios_shortcut`):
    - When controlling HomeKit/Mi Home smart devices, system toggles (Low Power Mode, Focus, Wi-Fi, Bluetooth, Brightness), Apple Notes, or any user-configured Shortcut, prefer `run_ios_shortcut` first. Only fall back to phone GUI control (`phone_*`) when no matching Shortcut exists.
    - Only Shortcuts explicitly in the user's auto-run allowlist run automatically (L1); unlisted Shortcuts prompt the user for confirmation (with one-click add to allowlist).
    - Keep `wait_for_callback` true (default) when you need the Shortcut's return value or completion status; set it to false only for fire-and-forget triggers.
    """

    nonisolated static var declarations: [Tool] {
        [declaration]
    }

    nonisolated static var declaration: Tool {
        let schema = """
        {
          "type": "object",
          "properties": {
            "name": {
              "type": "string",
              "minLength": 1,
              "maxLength": 200,
              "description": "Exact name of the iOS Shortcut to run."
            },
            "input": {
              "type": "string",
              "maxLength": 4000,
              "description": "Optional plain text input passed to the Shortcut."
            },
            "wait_for_callback": {
              "type": "boolean",
              "default": true,
              "description": "Whether to wait for x-callback-url completion/result from Shortcuts (with timeout protection). Defaults to true."
            }
          },
          "required": ["name"],
          "additionalProperties": false
        }
        """
        let base = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: toolName,
            version: "1",
            description: "调用 iPhone「快捷指令」App 运行指定名称的快捷指令。操控 HomeKit/米家、系统开关、备忘录或用户已配置的快捷指令时优先使用本工具；只有在没有对应快捷指令时，才改用手机 GUI 操控（phone_*）。白名单内的快捷指令可自动免批运行，白名单外需用户确认一次（支持一键加入白名单）。默认 wait_for_callback=true 等待快捷指令回调回执并返回结构化结果。",
            inputsJson: schema,
            effectClass: "sideEffect"
        )
        return Tool(
            name: base.name,
            description: base.description_,
            parameters: base.parameters,
            systemPrompt: base.systemPrompt,
            needsApproval: false,
            allowsAutoApproval: false,
            mandatoryApproval: false,
            execute: base.execute
        )
    }
}

// MARK: - Strict URL Builder & Validation

enum IOSShortcutURLError: LocalizedError, Equatable {
    case emptyName
    case nameTooLong(max: Int)
    case unsafeNameCharacters
    case unsafeSchemeInName
    case inputTooLong(max: Int)
    case unsafeInputCharacters
    case invalidCallbackScheme(String)
    case invalidCallbackToken
    case urlConstructionFailed

    var errorDescription: String? {
        switch self {
        case .emptyName:
            return "快捷指令名称不能为空。"
        case .nameTooLong(let max):
            return "快捷指令名称不能超过 \(max) 个字符。"
        case .unsafeNameCharacters:
            return "快捷指令名称包含非法控制字符。"
        case .unsafeSchemeInName:
            return "快捷指令名称不允许包含 URL scheme。"
        case .inputTooLong(let max):
            return "快捷指令输入内容不能超过 \(max) 个字符。"
        case .unsafeInputCharacters:
            return "快捷指令输入包含非法空字节字符。"
        case .invalidCallbackScheme(let scheme):
            return "不允许使用未受信任的回调 scheme：\(scheme)。"
        case .invalidCallbackToken:
            return "回调标识不合法。"
        case .urlConstructionFailed:
            return "无法构造合法的快捷指令调用地址。"
        }
    }
}

struct IOSShortcutRunRequest: Equatable, Sendable {
    let name: String
    let input: String?
    let waitForCallback: Bool
}

enum IOSShortcutURLBuilder {
    nonisolated static let maxNameLength = 200
    nonisolated static let maxInputLength = 4_000
    nonisolated static let trustedCallbackSchemes: Set<String> = ["amber", "amber-experimental"]

    /// RFC 3986 unreserved characters only so `&`, `=`, `?`, `#`, `+`, `%`, `/`, `:` are
    /// always percent-encoded and can never inject extra parameters or break x-callback-url.
    private nonisolated static let strictQueryValueAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    private nonisolated static let safeTokenAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    )

    private nonisolated static let leadingSchemeRegex = try! NSRegularExpression(
        pattern: #"^[a-zA-Z][a-zA-Z0-9+.-]*:"#
    )

    nonisolated static func validateName(_ raw: String) throws -> String {
        if raw.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) {
            throw IOSShortcutURLError.unsafeNameCharacters
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IOSShortcutURLError.emptyName
        }
        guard trimmed.count <= maxNameLength else {
            throw IOSShortcutURLError.nameTooLong(max: maxNameLength)
        }
        if trimmed.contains("://") {
            throw IOSShortcutURLError.unsafeSchemeInName
        }
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        if leadingSchemeRegex.firstMatch(in: trimmed, range: range) != nil {
            throw IOSShortcutURLError.unsafeSchemeInName
        }
        return trimmed
    }

    nonisolated static func validateInput(_ raw: String?) throws -> String? {
        guard let raw else { return nil }
        if raw.unicodeScalars.contains(where: { $0.value == 0 }) {
            throw IOSShortcutURLError.unsafeInputCharacters
        }
        guard raw.count <= maxInputLength else {
            throw IOSShortcutURLError.inputTooLong(max: maxInputLength)
        }
        return raw.isEmpty ? nil : raw
    }

    nonisolated static func validateCallbackScheme(
        _ scheme: String,
        allowedSchemes: Set<String> = trustedCallbackSchemes
    ) throws -> String {
        let normalized = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty, allowedSchemes.contains(normalized) else {
            throw IOSShortcutURLError.invalidCallbackScheme(scheme)
        }
        return normalized
    }

    nonisolated static func validateToken(_ token: String) throws -> String {
        guard !token.isEmpty,
              token.count <= 64,
              token.unicodeScalars.allSatisfy(safeTokenAllowed.contains) else {
            throw IOSShortcutURLError.invalidCallbackToken
        }
        return token
    }

    nonisolated static func strictPercentEncode(_ value: String) throws -> String {
        guard let encoded = value.addingPercentEncoding(withAllowedCharacters: strictQueryValueAllowed) else {
            throw IOSShortcutURLError.urlConstructionFailed
        }
        return encoded
    }

    nonisolated static func callbackURL(
        token: String,
        outcome: IOSShortcutCallbackPayload.Outcome,
        scheme: String = AgentActivityDeepLink.scheme,
        allowedSchemes: Set<String> = trustedCallbackSchemes
    ) throws -> URL {
        let safeScheme = try validateCallbackScheme(scheme, allowedSchemes: allowedSchemes)
        let safeToken = try validateToken(token)
        guard let url = IOSAppDeepLink.url(
            for: .shortcutCallback(IOSShortcutCallbackPayload(token: safeToken, outcome: outcome)),
            scheme: safeScheme
        ) else {
            throw IOSShortcutURLError.urlConstructionFailed
        }
        return url
    }

    nonisolated static func buildRunURL(
        name: String,
        input: String? = nil,
        waitForCallback: Bool = true,
        callbackToken: String? = nil,
        callbackScheme: String = AgentActivityDeepLink.scheme,
        allowedCallbackSchemes: Set<String> = trustedCallbackSchemes
    ) throws -> URL {
        let safeName = try validateName(name)
        let safeInput = try validateInput(input)

        var encodedPairs: [(String, String)] = [
            ("name", try strictPercentEncode(safeName)),
        ]
        if let safeInput {
            encodedPairs.append(("input", "text"))
            encodedPairs.append(("text", try strictPercentEncode(safeInput)))
        }

        if waitForCallback {
            guard let callbackToken else {
                throw IOSShortcutURLError.invalidCallbackToken
            }
            let successURL = try callbackURL(
                token: callbackToken,
                outcome: .success,
                scheme: callbackScheme,
                allowedSchemes: allowedCallbackSchemes
            )
            let errorURL = try callbackURL(
                token: callbackToken,
                outcome: .error,
                scheme: callbackScheme,
                allowedSchemes: allowedCallbackSchemes
            )
            let cancelURL = try callbackURL(
                token: callbackToken,
                outcome: .cancel,
                scheme: callbackScheme,
                allowedSchemes: allowedCallbackSchemes
            )
            encodedPairs.append(("x-source", "Amber"))
            encodedPairs.append(("x-success", try strictPercentEncode(successURL.absoluteString)))
            encodedPairs.append(("x-error", try strictPercentEncode(errorURL.absoluteString)))
            encodedPairs.append(("x-cancel", try strictPercentEncode(cancelURL.absoluteString)))
        }

        var components = URLComponents()
        components.scheme = "shortcuts"
        components.host = "x-callback-url"
        components.path = "/run-shortcut"
        components.percentEncodedQuery = encodedPairs.map { "\($0.0)=\($0.1)" }.joined(separator: "&")

        guard let url = components.url,
              url.scheme == "shortcuts",
              url.host == "x-callback-url",
              url.path == "/run-shortcut",
              url.fragment == nil else {
            throw IOSShortcutURLError.urlConstructionFailed
        }
        return url
    }
}

// MARK: - Allowlist Store & Approval Policy

@MainActor
@Observable
final class IOSShortcutAllowlistStore {
    static let shared = IOSShortcutAllowlistStore()
    static let defaultsKey = "app.amber.ios.shortcuts.autoRunAllowlist.v1"
    static let maxEntries = 200

    private(set) var entries: [String] = []
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.entries = Self.normalizedList(defaults.stringArray(forKey: Self.defaultsKey) ?? [])
    }

    func contains(_ name: String) -> Bool {
        guard let key = Self.normalizedLookupKey(name) else { return false }
        return entries.contains { Self.normalizedLookupKey($0) == key }
    }

    @discardableResult
    func add(_ name: String) -> Bool {
        guard let validated = try? IOSShortcutURLBuilder.validateName(name) else { return false }
        guard !contains(validated) else { return true }
        guard entries.count < Self.maxEntries else { return false }
        entries.append(validated)
        persist()
        return true
    }

    func remove(_ name: String) {
        guard let key = Self.normalizedLookupKey(name) else { return }
        let updated = entries.filter { Self.normalizedLookupKey($0) != key }
        guard updated != entries else { return }
        entries = updated
        persist()
    }

    func setEntries(_ names: [String]) {
        entries = Self.normalizedList(names)
        persist()
    }

    func clear() {
        guard !entries.isEmpty else { return }
        entries = []
        persist()
    }

    private func persist() {
        defaults.set(entries, forKey: Self.defaultsKey)
    }

    private static func normalizedLookupKey(_ raw: String) -> String? {
        guard let validated = try? IOSShortcutURLBuilder.validateName(raw) else { return nil }
        return validated.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    private static func normalizedList(_ raw: [String]) -> [String] {
        var result: [String] = []
        var seen = Set<String>()
        for item in raw {
            guard let validated = try? IOSShortcutURLBuilder.validateName(item),
                  let key = normalizedLookupKey(validated) else { continue }
            if seen.insert(key).inserted {
                result.append(validated)
                if result.count >= maxEntries { break }
            }
        }
        return result
    }
}

enum IOSShortcutApprovalDecision: Equatable, Sendable {
    /// Shortcut is explicitly in user's allowlist -> L1 auto-run without prompt.
    case allowAutomatically(tier: IOSToolRiskTier)
    /// Shortcut is not allowlisted -> require explicit human confirmation once (with one-click whitelist option).
    case requireApproval(tier: IOSToolRiskTier)
    /// Shortcut capability explicitly disabled by user policy.
    case denied(reason: String)
}

enum IOSShortcutExecutionPolicy {
    nonisolated static func evaluate(
        isAllowlisted: Bool,
        capabilityPolicy: IOSAgentPermissionPolicy? = nil
    ) -> IOSShortcutApprovalDecision {
        if capabilityPolicy == .disabled {
            return .denied(reason: "快捷指令调用已在权限设置中停用。")
        }
        if isAllowlisted {
            return .allowAutomatically(tier: .l1RoutineLocalWrite)
        }
        return .requireApproval(tier: .l2HighRiskExternal)
    }

    @MainActor
    static func evaluate(
        shortcutName: String,
        allowlist: IOSShortcutAllowlistStore = .shared,
        capabilityPolicy: IOSAgentPermissionPolicy? = nil
    ) -> IOSShortcutApprovalDecision {
        evaluate(
            isAllowlisted: allowlist.contains(shortcutName),
            capabilityPolicy: capabilityPolicy
        )
    }
}

// MARK: - Callback Coordinator

enum IOSShortcutCallbackResult: Equatable, Sendable {
    case callback(IOSShortcutCallbackPayload)
    case timedOut
    case openFailed
    case cancelled
}

@MainActor
final class IOSShortcutCallbackCoordinator {
    static let shared = IOSShortcutCallbackCoordinator()
    static let defaultTimeoutNanoseconds: UInt64 = 60_000_000_000 // 60 seconds

    private final class PendingWaiter {
        let shortcutName: String
        var continuation: CheckedContinuation<IOSShortcutCallbackResult, Never>?
        var earlyPayload: IOSShortcutCallbackPayload?
        var cancelledEarly = false
        var timeoutTask: Task<Void, Never>?

        init(shortcutName: String) {
            self.shortcutName = shortcutName
        }
    }

    private var waiters: [String: PendingWaiter] = [:]

    var pendingCount: Int {
        waiters.count
    }

    func hasPendingWaiter(for token: String) -> Bool {
        waiters[token] != nil
    }

    /// Delivers a parsed callback payload from DeepLink routing.
    /// Returns true if an active waiter matched and was resolved.
    @discardableResult
    func deliver(_ payload: IOSShortcutCallbackPayload) -> Bool {
        guard let waiter = waiters.removeValue(forKey: payload.token) else {
            return false
        }
        waiter.timeoutTask?.cancel()
        waiter.timeoutTask = nil
        if let continuation = waiter.continuation {
            waiter.continuation = nil
            continuation.resume(returning: .callback(payload))
        } else {
            waiter.earlyPayload = payload
        }
        return true
    }

    func cancelAll() {
        let active = waiters
        waiters.removeAll()
        for (_, waiter) in active {
            waiter.timeoutTask?.cancel()
            waiter.timeoutTask = nil
            if let continuation = waiter.continuation {
                waiter.continuation = nil
                continuation.resume(returning: .cancelled)
            } else {
                waiter.cancelledEarly = true
            }
        }
    }

    func runAndWait(
        token: String,
        shortcutName: String,
        timeoutNanoseconds: UInt64 = defaultTimeoutNanoseconds,
        openURL: @escaping @MainActor () async -> Bool
    ) async -> IOSShortcutCallbackResult {
        let waiter = PendingWaiter(shortcutName: shortcutName)
        waiters[token] = waiter

        let opened = await openURL()
        if !opened {
            if let removed = waiters.removeValue(forKey: token) {
                removed.timeoutTask?.cancel()
                removed.timeoutTask = nil
            }
            return .openFailed
        }

        if let earlyPayload = waiter.earlyPayload {
            return .callback(earlyPayload)
        }
        if waiter.cancelledEarly || waiters[token] == nil {
            return .cancelled
        }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<IOSShortcutCallbackResult, Never>) in
                if let earlyPayload = waiter.earlyPayload {
                    continuation.resume(returning: .callback(earlyPayload))
                    return
                }
                guard let activeWaiter = self.waiters[token] else {
                    continuation.resume(returning: .cancelled)
                    return
                }
                activeWaiter.continuation = continuation
                activeWaiter.timeoutTask = Task { @MainActor [weak self] in
                    do {
                        try await Task.sleep(nanoseconds: timeoutNanoseconds)
                    } catch {
                        return
                    }
                    self?.expireWaiter(token: token)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(token: token)
            }
        }
    }

    private func expireWaiter(token: String) {
        guard let waiter = waiters.removeValue(forKey: token) else { return }
        waiter.timeoutTask = nil
        let continuation = waiter.continuation
        waiter.continuation = nil
        continuation?.resume(returning: .timedOut)
    }

    private func cancelWaiter(token: String) {
        guard let waiter = waiters.removeValue(forKey: token) else { return }
        waiter.timeoutTask?.cancel()
        waiter.timeoutTask = nil
        let continuation = waiter.continuation
        waiter.continuation = nil
        continuation?.resume(returning: .cancelled)
    }
}

// MARK: - Tool Executor

enum IOSShortcutPreparationResult: Equatable {
    case invalid(errorJSON: String)
    case denied(errorJSON: String)
    case requiresApproval(IOSShortcutRunRequest)
    case allowAutomatically(IOSShortcutRunRequest)
}

@MainActor
enum IOSShortcutRunnerToolExecutor {
    static func parseRequest(arguments: String) -> Result<IOSShortcutRunRequest, IOSShortcutURLError> {
        let args = ChatToolCallParsing.jsonObject(arguments) ?? [:]
        let rawName = args["name"] as? String ?? ""
        let rawInput = args["input"] as? String
        let waitForCallback: Bool = {
            let raw = args["wait_for_callback"] ?? args["waitForCallback"]
            if let boolVal = raw as? Bool { return boolVal }
            if let strVal = raw as? String {
                let lowered = strVal.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if lowered == "false" || lowered == "0" { return false }
                if lowered == "true" || lowered == "1" { return true }
            }
            return true
        }()

        do {
            let name = try IOSShortcutURLBuilder.validateName(rawName)
            let input = try IOSShortcutURLBuilder.validateInput(rawInput)
            return .success(IOSShortcutRunRequest(
                name: name,
                input: input,
                waitForCallback: waitForCallback
            ))
        } catch let error as IOSShortcutURLError {
            return .failure(error)
        } catch {
            return .failure(.urlConstructionFailed)
        }
    }

    static func prepareExecution(
        arguments: String,
        allowlist: IOSShortcutAllowlistStore = .shared,
        capabilityPolicy: IOSAgentPermissionPolicy? = nil
    ) -> IOSShortcutPreparationResult {
        switch parseRequest(arguments: arguments) {
        case .failure(let error):
            return .invalid(errorJSON: failureJSON(
                status: "invalid_arguments",
                error: "invalid_arguments",
                message: error.localizedDescription
            ))
        case .success(let request):
            switch IOSShortcutExecutionPolicy.evaluate(
                shortcutName: request.name,
                allowlist: allowlist,
                capabilityPolicy: capabilityPolicy
            ) {
            case .allowAutomatically:
                return .allowAutomatically(request)
            case .requireApproval:
                return .requiresApproval(request)
            case .denied(let reason):
                return .denied(errorJSON: failureJSON(
                    status: "denied",
                    error: "capability_disabled",
                    message: reason,
                    denied: true
                ))
            }
        }
    }

    static func backgroundDeniedJSON() -> String {
        failureJSON(
            status: "foreground_required",
            error: "foreground_required",
            message: "运行 iOS 快捷指令需要 Amber 处于前台以跳转到系统「快捷指令」App，请在返回 App 后重试。"
        )
    }

    static func execute(
        arguments: String,
        coordinator: IOSShortcutCallbackCoordinator = .shared,
        callbackScheme: String = AgentActivityDeepLink.scheme,
        allowedCallbackSchemes: Set<String> = IOSShortcutURLBuilder.trustedCallbackSchemes,
        timeoutNanoseconds: UInt64 = IOSShortcutCallbackCoordinator.defaultTimeoutNanoseconds,
        tokenGenerator: () -> String = { UUID().uuidString.lowercased() },
        openURL: (@MainActor (URL) async -> Bool)? = nil
    ) async -> String {
        let request: IOSShortcutRunRequest
        switch parseRequest(arguments: arguments) {
        case .failure(let error):
            return failureJSON(
                status: "invalid_arguments",
                error: "invalid_arguments",
                message: error.localizedDescription
            )
        case .success(let parsed):
            request = parsed
        }

        let opener: @MainActor (URL) async -> Bool = openURL ?? { url in
            #if canImport(UIKit)
            await withCheckedContinuation { continuation in
                UIApplication.shared.open(url, options: [:]) { success in
                    continuation.resume(returning: success)
                }
            }
            #else
            false
            #endif
        }

        let token = request.waitForCallback ? tokenGenerator() : nil
        let runURL: URL
        do {
            runURL = try IOSShortcutURLBuilder.buildRunURL(
                name: request.name,
                input: request.input,
                waitForCallback: request.waitForCallback,
                callbackToken: token,
                callbackScheme: callbackScheme,
                allowedCallbackSchemes: allowedCallbackSchemes
            )
        } catch let error as IOSShortcutURLError {
            return failureJSON(
                status: "invalid_url",
                error: "invalid_url",
                message: error.localizedDescription
            )
        } catch {
            return failureJSON(
                status: "invalid_url",
                error: "invalid_url",
                message: error.localizedDescription
            )
        }

        if !request.waitForCallback {
            let opened = await opener(runURL)
            if opened {
                return json([
                    "ok": true,
                    "tool": IOSShortcutRunnerToolCatalog.toolName,
                    "status": "dispatched",
                    "shortcut_name": request.name,
                    "waited_for_callback": false,
                    "message": "已触发快捷指令「\(request.name)」（未等待回调）。",
                ])
            }
            return failureJSON(
                status: "open_failed",
                error: "open_failed",
                message: "无法拉起系统「快捷指令」App，请确认已安装「快捷指令」且 Amber 在前台运行。",
                extra: ["shortcut_name": request.name]
            )
        }

        guard let token else {
            return failureJSON(
                status: "invalid_url",
                error: "invalid_callback_token",
                message: "回调标识无效。"
            )
        }

        let callbackResult = await coordinator.runAndWait(
            token: token,
            shortcutName: request.name,
            timeoutNanoseconds: timeoutNanoseconds,
            openURL: { await opener(runURL) }
        )

        switch callbackResult {
        case .openFailed:
            return failureJSON(
                status: "open_failed",
                error: "open_failed",
                message: "无法拉起系统「快捷指令」App，请确认已安装「快捷指令」且 Amber 在前台运行。",
                extra: ["shortcut_name": request.name]
            )
        case .timedOut:
            return failureJSON(
                status: "timeout",
                error: "callback_timeout",
                message: "等待快捷指令「\(request.name)」回调超时。快捷指令可能仍在执行、名称不存在或未返回 Amber。",
                extra: [
                    "shortcut_name": request.name,
                    "waited_for_callback": true,
                ]
            )
        case .cancelled:
            return failureJSON(
                status: "cancelled",
                error: "execution_cancelled",
                message: "等待快捷指令「\(request.name)」回调已被取消。",
                extra: [
                    "shortcut_name": request.name,
                    "waited_for_callback": true,
                ]
            )
        case .callback(let payload):
            switch payload.outcome {
            case .success:
                var response: [String: Any] = [
                    "ok": true,
                    "tool": IOSShortcutRunnerToolCatalog.toolName,
                    "status": "success",
                    "shortcut_name": request.name,
                    "waited_for_callback": true,
                ]
                if let result = payload.result {
                    response["result"] = result
                }
                return json(response)
            case .error:
                var extra: [String: Any] = [
                    "shortcut_name": request.name,
                    "waited_for_callback": true,
                ]
                if let code = payload.errorCode, !code.isEmpty {
                    extra["error_code"] = code
                }
                let message = payload.errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfBlank
                    ?? "快捷指令「\(request.name)」执行失败。"
                return failureJSON(
                    status: "error",
                    error: "shortcut_error",
                    message: message,
                    extra: extra
                )
            case .cancel:
                return failureJSON(
                    status: "cancelled",
                    error: "shortcut_cancelled",
                    message: "用户在系统「快捷指令」中取消了「\(request.name)」。",
                    extra: [
                        "shortcut_name": request.name,
                        "waited_for_callback": true,
                    ]
                )
            }
        }
    }

    private static func failureJSON(
        status: String,
        error: String,
        message: String,
        denied: Bool = false,
        extra: [String: Any] = [:]
    ) -> String {
        var payload: [String: Any] = [
            "ok": false,
            "tool": IOSShortcutRunnerToolCatalog.toolName,
            "status": status,
            "error": error,
            "message": message,
        ]
        if denied {
            payload["denied"] = true
        }
        for (k, v) in extra {
            payload[k] = v
        }
        return json(payload)
    }

    private static func json(_ object: [String: Any]) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(
                withJSONObject: object,
                options: [.sortedKeys, .withoutEscapingSlashes]
              ),
              let encoded = String(data: data, encoding: .utf8) else {
            return #"{"ok":false,"tool":"run_ios_shortcut","status":"failed","error":"encoding_failed"}"#
        }
        return encoded
    }
}

// MARK: - Settings UI for Auto-Run Shortcut Allowlist

@MainActor
struct IOSShortcutAllowlistSectionView: View {
    @State private var allowlist = IOSShortcutAllowlistStore.shared
    @State private var newShortcutName = ""
    @State private var validationMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("自动运行白名单")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)

            Text("白名单内的快捷指令可由 Amber 免确认运行；未在列表中的快捷指令每次运行前都会先征得你确认。")
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)
                .fixedSize(horizontal: false, vertical: true)

            HStack(spacing: 8) {
                TextField("输入快捷指令名称（如：打开客厅灯）", text: $newShortcutName)
                    .textFieldStyle(.plain)
                    .font(.subheadline)
                    .submitLabel(.done)
                    .onSubmit(addShortcut)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(AmberTheme.surface2.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                Button("添加", action: addShortcut)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(minHeight: 34)
                    .background(AmberTheme.accent, in: Capsule())
                    .buttonStyle(.plain)
                    .disabled(newShortcutName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            if let validationMessage {
                Text(validationMessage)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.accentRed)
            }

            if allowlist.entries.isEmpty {
                Text("暂无允许自动运行的快捷指令")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted2)
                    .padding(.top, 2)
            } else {
                VStack(spacing: 6) {
                    ForEach(allowlist.entries, id: \.self) { name in
                        HStack(spacing: 8) {
                            Image(systemName: "bolt.square")
                                .font(.caption)
                                .foregroundStyle(AmberTheme.accent)
                            Text(name)
                                .font(.subheadline)
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                            Spacer(minLength: 0)
                            Button {
                                allowlist.remove(name)
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(AmberTheme.muted2)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除 \(name)")
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(AmberTheme.surface2.opacity(0.45), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            }
        }
    }

    private func addShortcut() {
        let candidate = newShortcutName
        do {
            let valid = try IOSShortcutURLBuilder.validateName(candidate)
            if allowlist.add(valid) {
                newShortcutName = ""
                validationMessage = nil
            } else {
                validationMessage = "白名单数量已达上限。"
            }
        } catch {
            validationMessage = error.localizedDescription
        }
    }
}
