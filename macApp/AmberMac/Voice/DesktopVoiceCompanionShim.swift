import Foundation

/// macOS-only companion request type mirrored from Track V-1 (`VoiceCallProactivity.swift`)
/// so shared `VoiceCallState.swift` compiles cleanly on macOS without importing iOS-only types.
struct VoiceCompanionRequest: Codable, Equatable, Sendable {
    static let name = "set_voice_companion_mode"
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

    static func parseDelegationPrompt(_ prompt: String) -> (matched: Bool, request: Self?) {
        guard prompt.hasPrefix(name) else { return (false, nil) }
        return (true, decode(String(prompt.dropFirst(name.count))))
    }

    static let guidance = """
    只在用户请你陪一会、想多听少说、续时或退出陪伴时调整陪伴模式。默认半小时，续时只填新增分钟数。退出陪伴不挂断电话。
    陪伴时用户想多听少说。严格沿用当前化身的口吻，从记忆、喜好和刚聊的事情自然接话，也可以换个轻松话题，适时关心。每段约 20–40 秒、3–5 句，说完停下来留白，不要播音腔、报幕或每段都提问。不要念出时钟、工具名、进度占位或内部提示，不要杜撰记忆或天气。
    """
}
