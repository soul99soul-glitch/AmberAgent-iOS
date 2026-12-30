import Foundation

// Shared wire protocol, signaling client, errors, and constants live in
// `iosApp/iosApp/Voice/CodexRealtimeSignalingClient.swift` (shared via macApp/project.yml).

/// Production macOS credential resolver reusing `IOSCodexOAuthClient` & `IOSCodexAuthStore`.
final class DesktopCodexRealtimeCredentialProvider: CodexRealtimeCredentialProviding, @unchecked Sendable {
    private weak var settings: DesktopSettings?
    private let tokenFetcher: @Sendable (_ providerId: String, _ forceRefresh: Bool) async throws -> String
    private let accountIdLookup: @Sendable (_ providerId: String) -> String?

    init(
        settings: DesktopSettings,
        tokenFetcher: (@Sendable (_ providerId: String, _ forceRefresh: Bool) async throws -> String)? = nil,
        accountIdLookup: (@Sendable (_ providerId: String) -> String?)? = nil
    ) {
        self.settings = settings
        self.tokenFetcher = tokenFetcher ?? { providerId, forceRefresh in
            try await IOSCodexOAuthClient(providerId: providerId).getValidAccessToken(forceRefresh: forceRefresh)
        }
        self.accountIdLookup = accountIdLookup ?? { providerId in
            let tokens = IOSCodexAuthStore.load(providerId: providerId)
            if let accountId = tokens?.accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !accountId.isEmpty {
                return accountId
            }
            if let idToken = tokens?.idToken, let extracted = Self.extractAccountIdFromJWT(idToken) {
                return extracted
            }
            if let accessToken = tokens?.accessToken, let extracted = Self.extractAccountIdFromJWT(accessToken) {
                return extracted
            }
            return nil
        }
    }

    func resolveCredentials(forceRefresh: Bool) async throws -> CodexRealtimeCredentials {
        let providerId: String? = await MainActor.run { [self] in
            self.settings?.signedInCodexVoiceAccount()?.providerId
        }
        guard let providerId else {
            throw CodexRealtimeError.notSignedIn
        }
        let accessToken = try await tokenFetcher(providerId, forceRefresh)
        let trimmedToken = accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw CodexRealtimeError.notSignedIn
        }
        let rawAccountId = accountIdLookup(providerId) ?? Self.extractAccountIdFromJWT(trimmedToken)
        let trimmedAccountId = rawAccountId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmedAccountId.isEmpty else {
            throw CodexRealtimeError.missingAccountId
        }
        return CodexRealtimeCredentials(
            accessToken: trimmedToken,
            accountId: trimmedAccountId,
            providerId: providerId
        )
    }

    static func extractAccountIdFromJWT(_ jwt: String) -> String? {
        let parts = jwt.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = base64.count % 4
        if remainder != 0 {
            base64 += String(repeating: "=", count: 4 - remainder)
        }
        guard let data = Data(base64Encoded: base64),
              let payload = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        if let auth = payload["https://api.openai.com/auth"] as? [String: Any],
           let accountId = (auth["chatgpt_account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountId.isEmpty {
            return accountId
        }
        if let accountId = (payload["chatgpt_account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountId.isEmpty {
            return accountId
        }
        return nil
    }
}

// MARK: - Prompt & Context Helpers (macOS)

enum DesktopCodexRealtimePromptBuilder {
    @MainActor
    static func buildInstructions(agentName: String, soulMarkdown: String? = nil, clientDelegation: Bool = true) -> String {
        let name = agentName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Amber"
            : agentName.trimmingCharacters(in: .whitespacesAndNewlines)
        var sections: [String] = [
            "你是 \(name)，用户的个人 AI 助手，正在通过 macOS 实时全双工语音通话与用户交流。",
            VoiceCallPromptPolicy.spokenStylePrompt,
            """
            【主脑委派规则】
            - 日常闲聊、快速问答、追问澄清请直接自然口语回答。
            \(VoiceCallPromptPolicy.realtimeHangupInstruction)
            \(VoiceCallPromptPolicy.peerDelegation)
            - 当用户需要查询联网信息、查看或记录个人记忆、操作日程/待办/工作区文件、运行本地终端或调用 MCP 工具时，立即\(clientDelegation ? "发起 client 委派（delegation）" : "调用 delegate_to_main_brain")，由 Amber macOS 主脑执行真实工具。
            - 委派执行期间最多用 1 句简短自然的话安抚对方；在收到主脑回传的核实结果前，绝对不要假装正在看屏幕、不要编造进度或臆测内容。
            - 收到主脑回传的结果后，立即用 1–3 句自然口语提炼重点播报；如果主脑提示权限未开启、需要确认或执行受阻/失败，必须第一时间如实口头告知用户，并提醒按文字记录中的步骤处理。
            """
        ]
        if let soul = soulMarkdown?.trimmingCharacters(in: .whitespacesAndNewlines),
           !DesktopAgentSoulStore.matchesFrozenFactoryDefault(soul) {
            sections.append("【人设要点（精简）】\n\(String(soul.prefix(600)))")
        }
        return sections.joined(separator: "\n\n")
    }

    static func buildInitialItems(
        from messages: [DesktopMessage],
        maxMessages: Int = 8,
        maxTotalChars: Int = 2_400
    ) -> [CodexRealtimeInitialItem] {
        var collected: [CodexRealtimeInitialItem] = []
        var usedChars = 0

        for message in messages.reversed() {
            guard collected.count < maxMessages else { break }
            guard !message.isHiddenFromTimeline, !message.isVoiceCallSummary else { continue }
            let role: CodexRealtimeInitialItem.Role
            switch message.role {
            case .user: role = .user
            case .assistant: role = .assistant
            default: continue
            }
            let cleaned = stripAssistantBubbleSplitMarkers(text: message.text)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cleaned.isEmpty else { continue }
            let clipped = String(cleaned.prefix(400))
            if usedChars + clipped.count > maxTotalChars && !collected.isEmpty {
                break
            }
            usedChars += clipped.count
            collected.append(CodexRealtimeInitialItem(role: role, text: clipped))
        }

        return collected.reversed()
    }
}
