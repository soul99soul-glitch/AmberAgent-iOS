import Foundation

/// Q2: Deterministic taint-exfiltration hard gate for a single agent turn.
///
/// Once untrusted external content enters the current turn (web search/scrape,
/// external MCP output, cross-device remote reads, external network plugins, or
/// incoming cross-device roundtrip payloads), any unapproved outbound or
/// high-risk write tool MUST force explicit per-call user approval even under
/// `dailyAuto` or `fullAutonomy`.
enum DesktopTaintGuard {
    static let untrustedWebAndRemoteSources: Set<String> = [
        "search_web",
        "scrape_web",
        "exa_search",
        "exa_contents",
        "exa_answer",
        "exa_find_similar",
        "mcp_call_tool",
        "mcp_describe_tool",
        CrossDeviceToolNames.deviceCall,
        CrossDeviceToolNames.deviceScreenSnapshot,
        "plugin__watchtower__snapshot",
    ]

    static let protectedOutboundSinks: Set<String> = [
        DesktopCrossDevicePhase2ToolNames.sendToDevice,
        CrossDeviceToolNames.deviceSendFile,
        CrossDeviceToolNames.delegateTo,
        CrossDeviceToolNames.deviceCall,
        CrossDeviceToolNames.deviceScreenSnapshot,
        DesktopCrossDevicePhase2ToolNames.deviceScreenRecord,
    ]

    static func isUntrustedSource(
        toolName: String,
        arguments: String = "{}",
        pluginEffect: ((String) -> DesktopToolEffect)? = nil
    ) -> Bool {
        if untrustedWebAndRemoteSources.contains(toolName) {
            return true
        }
        if toolName.hasPrefix("plugin__") {
            let resolved = DesktopToolRegistry.effect(for: toolName, arguments: arguments, pluginEffect: pluginEffect)
            if resolved == .networkRead {
                return true
            }
        }
        return false
    }

    static func isProtectedSink(
        toolName: String,
        arguments: String = "{}",
        pluginEffect: ((String) -> DesktopToolEffect)? = nil
    ) -> Bool {
        if protectedOutboundSinks.contains(toolName) {
            return true
        }
        if DesktopToolRegistry.isHighRisk(toolName) || DesktopToolRegistry.alwaysAsks(toolName) {
            return true
        }
        if toolName == VoiceCallTool.name {
            return VoiceCallTool.Request.parse(arguments)?.action == .start
        }
        if toolName.hasPrefix("plugin__") {
            let resolved = DesktopToolRegistry.effect(for: toolName, arguments: arguments, pluginEffect: pluginEffect)
            return resolved == .sideEffect || resolved == .idempotent
        }
        return false
    }
}

/// Thread-safe per-turn taint state held by `DesktopAgentExecutor`.
final class DesktopTurnTaintState: @unchecked Sendable {
    private let lock = NSLock()
    private var recordedSources: [String] = []

    init(initialSources: [String] = []) {
        for source in initialSources {
            let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !recordedSources.contains(trimmed) {
                recordedSources.append(trimmed)
            }
        }
    }

    var isTainted: Bool {
        lock.withLock { !recordedSources.isEmpty }
    }

    var sources: [String] {
        lock.withLock { recordedSources }
    }

    func recordSource(_ source: String) {
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        lock.withLock {
            if !recordedSources.contains(trimmed) {
                recordedSources.append(trimmed)
            }
        }
    }

    func recordToolCompletionIfUntrusted(
        toolName: String,
        arguments: String = "{}",
        pluginEffect: ((String) -> DesktopToolEffect)? = nil
    ) {
        guard DesktopTaintGuard.isUntrustedSource(toolName: toolName, arguments: arguments, pluginEffect: pluginEffect) else {
            return
        }
        recordSource(toolName)
    }

    func requiresForcedApproval(
        for toolName: String,
        arguments: String = "{}",
        pluginEffect: ((String) -> DesktopToolEffect)? = nil
    ) -> Bool {
        guard isTainted else { return false }
        return DesktopTaintGuard.isProtectedSink(toolName: toolName, arguments: arguments, pluginEffect: pluginEffect)
    }

    func approvalReason(for toolName: String) -> String {
        let count = sources.count
        let sourceHint = count > 1 ? "多处外部不可信内容" : "外部不可信内容"
        return "本轮已摄入\(sourceHint)，为防止提示注入或私密数据外泄，请明确确认本次外发或高风险写入操作。"
    }
}
