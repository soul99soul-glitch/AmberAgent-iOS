import Foundation

/// macOS-only companion request type mirrored from Track V-1 (`VoiceCallProactivity.swift`)
/// so shared `VoiceCallState.swift` compiles cleanly on macOS without importing iOS-only types.
enum VoiceCompanionDelegationCommand: Equatable, Sendable {
    case set(VoiceCompanionRequest)
    case invalidSet
    case status
    case none
}

struct VoiceCompanionRequest: Codable, Equatable, Sendable {
    static let name = "set_voice_companion_mode"
    static let statusToolName = "get_voice_companion_status"
    static let setToolDescription = "你的主动陪伴开关：打开后，通话安静停顿时系统会把话筒交回给你，让你可以自然主动开口陪聊。"
    static let statusToolDescription = "查询当前语音通话的真实状态，包括是否在通话中、是否已开启主动陪伴模式、陪伴剩余分钟数和当前场景线索。"
    let enabled: Bool
    var durationMinutes: Int?
    var contextHint: String?

    static func decode(_ json: String) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }

    // Preserve the desktop transport's existing JSON contract. Spoken inference belongs to iOS.
    static func decode(from arguments: [String: Any]) -> Self? {
        guard let data = try? JSONSerialization.data(withJSONObject: arguments) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }

    static func parseDelegationCommand(_ prompt: String) -> VoiceCompanionDelegationCommand {
        let trimmed = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == statusToolName || trimmed.hasPrefix(statusToolName) {
            return .status
        }
        let parsed = parseDelegationPrompt(trimmed)
        if parsed.matched {
            return parsed.request.map(VoiceCompanionDelegationCommand.set) ?? .invalidSet
        }
        return .none
    }

    static func parseDelegationPrompt(_ prompt: String) -> (matched: Bool, request: Self?) {
        guard prompt.hasPrefix(name) else { return (false, nil) }
        return (true, decode(String(prompt.dropFirst(name.count))))
    }

    static let guidance = """
    只在用户请你陪一会、想多听少说、续时或退出陪伴时调整陪伴模式。默认半小时，续时只填新增分钟数。退出陪伴不挂断电话。
    陪伴时用户想多听少说。严格沿用当前化身的口吻，从记忆、喜好和刚聊的事情自然接话，也可以换个轻松话题，适时关心。每段约 20–40 秒、3–5 句，说完停下来留白，不要播音腔、报幕或每段都提问。不要念出时钟、工具名、进度占位或内部提示，不要杜撰记忆或天气。
    """
}
