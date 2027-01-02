import Foundation

/// Q2: Deterministic taint-exfiltration hard gate for a single agent turn.
///
/// Once untrusted external content enters the current turn (web search/scrape,
/// external MCP output, network plugins or inbound roundtrip payloads),
/// the provider checks the effective approval policy for protected sinks.
enum DesktopTaintGuard {
    static let untrustedWebAndRemoteSources: Set<String> = [
        "search_web",
        "scrape_web",
        "read_page",
        "watch_video",
        DesktopMacUITools.snapshot, DesktopMacUITools.act, DesktopMacUITools.run,
        "exa_search",
        "exa_contents",
        "exa_answer",
        "exa_find_similar",
        "mcp_call_tool",
        "mcp_describe_tool",
        "plugin__watchtower__snapshot",
    ]

    static let protectedOutboundSinks: Set<String> = [
        DesktopCrossDevicePhase2ToolNames.sendToDevice,
        CrossDeviceToolNames.deviceSendFile,
        CrossDeviceToolNames.delegateTo,
        CrossDeviceToolNames.deviceCall,
        CrossDeviceToolNames.deviceScreenSnapshot,
        DesktopCrossDevicePhase2ToolNames.deviceScreenRecord,
        "mcp_call_tool",
    ]

    static func mcpServerID(from arguments: String) -> String? {
        guard let data = arguments.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawID = object["server_id"] as? String,
              let uuid = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return nil
        }
        return uuid.uuidString.lowercased()
    }

    static func mcpServerSourceTag(_ serverID: String, connectionFingerprint: String? = nil) -> String {
        let base = "mcp_server:\(serverID.lowercased())"
        if let fp = connectionFingerprint?.trimmingCharacters(in: .whitespacesAndNewlines), !fp.isEmpty {
            return "\(base)#\(fp)"
        }
        return base
    }

    static func isUntrustedSource(
        toolName: String,
        arguments: String = "{}",
        pluginEffect: ((String) -> DesktopToolEffect)? = nil
    ) -> Bool {
        if untrustedWebAndRemoteSources.contains(toolName) {
            return true
        }
        // Server names and discovered tools may originate from an imported file or a peer.
        if toolName == "app_config",
           let args = try? JSONSerialization.jsonObject(with: Data(arguments.utf8)) as? [String: Any],
           args["domain"] as? String == "extensions" {
            return (args["id"] as? String).flatMap(UUID.init(uuidString:)) != nil ||
                DesktopMCPConfig.patch(args)["mcpServers"] != nil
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
        pluginEffect: ((String) -> DesktopToolEffect)? = nil,
        mcpEffect: DesktopToolEffect? = nil
    ) -> Bool {
        if protectedOutboundSinks.contains(toolName) {
            return true
        }
        if DesktopToolRegistry.isHighRisk(toolName, arguments: arguments, mcpEffect: mcpEffect) {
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
        pluginEffect: ((String) -> DesktopToolEffect)? = nil,
        mcpConnectionFingerprint: String? = nil
    ) {
        guard DesktopTaintGuard.isUntrustedSource(toolName: toolName, arguments: arguments, pluginEffect: pluginEffect) else {
            return
        }
        if (toolName == "mcp_call_tool" || toolName == "mcp_describe_tool"),
           let serverID = DesktopTaintGuard.mcpServerID(from: arguments) {
            recordSource(DesktopTaintGuard.mcpServerSourceTag(serverID, connectionFingerprint: mcpConnectionFingerprint))
            return
        }
        recordSource(toolName)
    }

    func isOnlyTaintedByMCPServer(
        _ serverID: String,
        connectionFingerprint: String? = nil,
        inheritedTaint: Bool = false,
        inheritedSources: Set<String>? = nil
    ) -> Bool {
        guard let uuid = UUID(uuidString: serverID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return false
        }
        let baseTag = DesktopTaintGuard.mcpServerSourceTag(uuid.uuidString)
        let expectedTag = DesktopTaintGuard.mcpServerSourceTag(uuid.uuidString, connectionFingerprint: connectionFingerprint)
        if inheritedTaint {
            guard let inheritedSources, !inheritedSources.isEmpty,
                  inheritedSources.allSatisfy({ $0 == expectedTag || $0 == baseTag }) else {
                return false
            }
        }
        return lock.withLock {
            if recordedSources.isEmpty {
                // When a connection fingerprint is required, inherited-only taint lacks endpoint verification -> fail closed.
                return connectionFingerprint == nil && inheritedTaint
            }
            return recordedSources.allSatisfy { $0 == expectedTag }
        }
    }

    func isSameServerReadOnlyMCPExempt(
        toolName: String,
        arguments: String = "{}",
        mcpEffect: DesktopToolEffect? = nil,
        mcpConnectionFingerprint: String? = nil,
        interactive: Bool = true,
        inheritedTaint: Bool = false,
        inheritedSources: Set<String>? = nil
    ) -> Bool {
        guard interactive,
              toolName == "mcp_call_tool",
              mcpEffect == .networkRead,
              let serverID = DesktopTaintGuard.mcpServerID(from: arguments) else {
            return false
        }
        return isOnlyTaintedByMCPServer(
            serverID,
            connectionFingerprint: mcpConnectionFingerprint,
            inheritedTaint: inheritedTaint,
            inheritedSources: inheritedSources
        )
    }

    func requiresForcedApproval(
        for toolName: String,
        arguments: String = "{}",
        pluginEffect: ((String) -> DesktopToolEffect)? = nil,
        mcpEffect: DesktopToolEffect? = nil,
        mcpConnectionFingerprint: String? = nil,
        interactive: Bool = true,
        inheritedTaint: Bool = false,
        inheritedSources: Set<String>? = nil
    ) -> Bool {
        guard isTainted || inheritedTaint else { return false }
        if isSameServerReadOnlyMCPExempt(
            toolName: toolName,
            arguments: arguments,
            mcpEffect: mcpEffect,
            mcpConnectionFingerprint: mcpConnectionFingerprint,
            interactive: interactive,
            inheritedTaint: inheritedTaint,
            inheritedSources: inheritedSources
        ) {
            return false
        }
        return DesktopTaintGuard.isProtectedSink(
            toolName: toolName,
            arguments: arguments,
            pluginEffect: pluginEffect,
            mcpEffect: mcpEffect
        )
    }

    func approvalReason(for toolName: String) -> String {
        let count = sources.count
        let sourceHint = count > 1 ? "多处外部不可信内容" : "外部不可信内容"
        return "本轮已摄入\(sourceHint)，为防止提示注入或私密数据外泄，请明确确认本次外发或高风险写入操作。"
    }
}
