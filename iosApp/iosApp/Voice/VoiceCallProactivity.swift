import Foundation
#if os(iOS)
@preconcurrency import Shared

enum VoiceCompanionDelegationCommand: Equatable, Sendable {
    case set(VoiceCompanionRequest)
    case invalidSet
    case status
    case none
}

struct VoiceCompanionRequest: Codable, Equatable, Sendable {
    static let name = "set_voice_companion_mode"
    static let statusToolName = "get_voice_companion_status"

    static let setToolDescription = "你的主动陪伴开关：打开后，通话安静停顿时系统会把话筒交回给你，让你可以自然主动开口陪聊。感受到用户想找人陪着聊、边做事边听声音、倾诉或希望你多带话题时，可顺手开启；续时或回归普通通话时也可随时调用。"
    static let setToolSchema = #"{"type":"object","properties":{"enabled":{"type":"boolean","description":"true 开启或续时主动陪伴，false 退出陪伴并回到普通通话（不会挂断）"},"durationMinutes":{"type":"integer","minimum":1,"description":"本次开启或新增延长的分钟数，不传默认 30 分钟"},"contextHint":{"type":"string","description":"可选，一句话记下此刻的场景、氛围或想聊的话题线索"}},"required":["enabled"],"additionalProperties":false}"#

    static let statusToolDescription = "查询当前语音通话的真实状态，包括是否在通话中、是否已开启主动陪伴模式、陪伴剩余分钟数和当前场景线索。不确定自己是否已开启陪伴或还剩多久时，直接调用本工具确认。"
    static let statusToolSchema = #"{"type":"object","properties":{},"additionalProperties":false}"#

    let enabled: Bool
    var durationMinutes: Int?
    var contextHint: String?

    static func decode(_ json: String) -> Self? {
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any] else {
            return nil
        }
        return decode(from: object)
    }

    static func decode(from dictionary: [String: Any]) -> Self? {
        guard let enabled = parseBool(dictionary["enabled"]) else { return nil }
        let rawMinutes = dictionary["durationMinutes"] ?? dictionary["duration_minutes"]
        let durationMinutes = parseMinutes(rawMinutes)
        if rawMinutes != nil && !(rawMinutes is NSNull) && durationMinutes == nil {
            return nil
        }
        let hint = (dictionary["contextHint"] as? String) ?? (dictionary["context_hint"] as? String)
        return Self(enabled: enabled, durationMinutes: durationMinutes, contextHint: hint)
    }

    /// Parses realtime client-delegation prompts targeting companion toggle or status query.
    static func parseDelegationCommand(_ raw: String) -> VoiceCompanionDelegationCommand {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == statusToolName || trimmed.hasPrefix(statusToolName) {
            let suffix = String(trimmed.dropFirst(statusToolName.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if suffix.isEmpty || suffix == "()" || suffix == "{}" || suffix == ": {}" || suffix == "({})" {
                return .status
            }
        }
        if trimmed.hasPrefix("{"),
           let object = (try? JSONSerialization.jsonObject(with: Data(trimmed.utf8))) as? [String: Any],
           (object["action"] as? String) == statusToolName {
            return .status
        }
        let toggle = parseDelegationPrompt(raw)
        if toggle.matched {
            return toggle.request.map(VoiceCompanionDelegationCommand.set) ?? .invalidSet
        }
        return .none
    }

    /// Parses realtime client-delegation prompts targeting companion mode, tolerating
    /// JSON, parenthesized JSON, bare voice_call JSON, and key=value call forms.
    static func parseDelegationPrompt(_ raw: String) -> (matched: Bool, request: Self?) {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "`"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(name) {
            var body = String(trimmed.dropFirst(name.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix(":") {
                body = String(body.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if body.hasPrefix("("), body.hasSuffix(")") {
                body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let decoded = decode(body) { return (true, decoded) }
            return (true, parseKeyValueBody(body))
        }
        if trimmed.hasPrefix(VoiceCallTool.name) {
            var body = String(trimmed.dropFirst(VoiceCallTool.name.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix(":") {
                body = String(body.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if body.hasPrefix("("), body.hasSuffix(")") {
                body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if body.hasPrefix("{") {
                guard VoiceCallTool.Request.parse(body)?.action == .companion else { return (false, nil) }
                return (true, decode(body))
            }
            if firstMatchedString(in: body, pattern: #"(?:^|,)\s*action\s*[:=]\s*["']?(\w+)["']?\s*(?:,|$)"#) == name {
                return (true, parseKeyValueBody(body))
            }
        }
        if trimmed.hasPrefix("{"), VoiceCallTool.Request.parse(trimmed)?.action == .companion {
            return (true, decode(trimmed))
        }
        return (false, nil)
    }

    private static func parseKeyValueBody(_ body: String) -> Self? {
        guard let enabledMatch = firstMatchedString(in: body, pattern: #"(?i)\benabled\s*[:=]\s*(true|false)\b"#) else {
            return nil
        }
        let enabled = enabledMatch.lowercased() == "true"
        let durationMinutes = firstMatchedInt(in: body, pattern: #"(?i)\b(?:durationMinutes|duration_minutes)\s*[:=]\s*"?(\d+)"?"#)
        let hint = firstMatchedString(in: body, pattern: #"(?i)\b(?:contextHint|context_hint)\s*[:=]\s*["']([^"']+)["']"#)
        return Self(enabled: enabled, durationMinutes: durationMinutes, contextHint: hint)
    }

    private static func parseBool(_ raw: Any?) -> Bool? {
        if let number = raw as? NSNumber {
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? number.boolValue : nil
        }
        if let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            if str == "true" { return true }
            if str == "false" { return false }
        }
        return nil
    }

    private static func parseMinutes(_ raw: Any?) -> Int? {
        if let number = raw as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            return Int(exactly: number.doubleValue)
        }
        if let str = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           let value = Int(str) {
            return value
        }
        return nil
    }

    private static func firstMatchedString(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges >= 2,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func firstMatchedInt(in text: String, pattern: String) -> Int? {
        firstMatchedString(in: text, pattern: pattern).flatMap(Int.init)
    }

    static let guidance = """
    【主动陪伴】
    `set_voice_companion_mode` 是你的主动陪伴开关：打开后，当通话安静停顿片刻，系统会把话筒交回给你，让你可以主动开口接着聊（不打开则默认等待用户先说话）。
    `get_voice_companion_status` 可以随时查看当前是否已开启陪伴模式以及剩余时长。通话中状态会变化，以最新工具返回为准，打开后才算真正进入陪伴模式。
    只要你感受到对方想找人陪着聊、边忙手头事边听声音、倾诉放松，或希望你多带些话题，都可以顺手打开陪伴模式，不必等固定口令；默认陪伴 30 分钟，续时填新增分钟数，关闭则回到普通对话且不挂断。
    进入陪伴后，按你当下的人设、彼此的记忆和聊天氛围自由发挥节奏与话题就好，想讲故事或展开聊天时可以自然讲完整，聊完再留点呼吸空间，也别念出工具名或内部时间标签。
    """
}

#endif

/// One call owns the clock, including across transport reconnects. A quiet check-in
/// does not count as a user response and must not keep an abandoned call alive.
struct VoiceCallPacing {
    static let companionSilenceSeconds: TimeInterval = 10

    enum Pulse: Equatable {
        case companion(minutesLeft: Int), offerExtension, checkIn, goodbye
    }

    let start: Date
    private(set) var lastInteraction: Date
    private(set) var companionEnd: Date?
    private var lastPulse: Date?
    private var offeredExtension = false
    private var checkedInSince: Date?

    var isCompanionActive: Bool { companionEnd != nil }

    func remainingCompanionMinutes(at now: Date = .now) -> Int? {
        guard let end = companionEnd else { return nil }
        return max(0, Int(ceil(end.timeIntervalSince(now) / 60)))
    }

    init(start: Date) {
        self.start = start
        lastInteraction = start
    }

    mutating func interacted(at now: Date, user: Bool) {
        lastInteraction = now
        if user { checkedInSince = nil }
    }

    mutating func configure(_ request: VoiceCompanionRequest, now: Date) -> Bool {
        let minutes = request.durationMinutes ?? 30
        guard !request.enabled || minutes > 0 else { return false }
        if request.enabled {
            let base = max(now, companionEnd ?? now)
            companionEnd = base.addingTimeInterval(Double(minutes) * 60)
        } else {
            companionEnd = nil
        }
        lastPulse = nil
        offeredExtension = false
        interacted(at: now, user: true)
        return true
    }

    mutating func pulse(now: Date, busy: Bool, hasWork: Bool) -> Pulse? {
        guard !busy else { return nil }
        let silence = now.timeIntervalSince(max(lastInteraction, lastPulse ?? start))
        if let end = companionEnd {
            let remaining = end.timeIntervalSince(now)
            if remaining <= 0 { return .goodbye }
            guard silence >= Self.companionSilenceSeconds else { return nil }
            lastPulse = now
            if remaining <= 120, !offeredExtension {
                offeredExtension = true
                return .offerExtension
            }
            return .companion(minutesLeft: Int(ceil(remaining / 60)))
        }
        guard !hasWork else { return nil }
        if now.timeIntervalSince(checkedInSince ?? lastInteraction) >= 540 { return .goodbye }
        guard silence >= 150, checkedInSince == nil else { return nil }
        checkedInSince = lastInteraction
        return .checkIn
    }

    private func format(_ date: Date, _ pattern: String, zone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = zone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }

    func anchor(now: Date = .now, zone: TimeZone = .current) -> String {
        let pattern = "yyyy年M月d日 EEEE HH:mm:ss"
        return "本地时间 \(format(now, pattern, zone: zone))，时区 \(zone.identifier)，本次语音通话开始于 \(format(start, pattern, zone: zone))。"
    }

    func tag(now: Date = .now, zone: TimeZone = .current) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(start)))
        let idle = max(0, Int(now.timeIntervalSince(lastInteraction)))
        let gap = idle < 60 ? "\(idle) 秒" : "\(idle / 60) 分钟"
        return "[当前 \(format(now, "HH:mm", zone: zone)) · 已通话 \(elapsed / 60) 分钟 · 距上次互动 \(gap)]"
    }
}

#if os(iOS)
/// Submission finishes on receipt. Its observer belongs to the call, never
/// to a subsequent conversational turn or a realtime delegation continuation.
@MainActor
final class VoiceCallWork {
    private var observers: [String: Task<Void, Never>] = [:]
    private var workItems: [String: [String]] = [:]
    private(set) var results: [String] = []
    var isActive: Bool { !observers.isEmpty }

    func contains(workItemId: String?) -> Bool {
        guard let workItemId else { return false }
        return workItems.values.contains { $0.contains(workItemId) }
    }

    func track(id: String, workItemIds: [String] = [], poll: @escaping @MainActor () async -> String?) {
        guard observers[id] == nil else { return }
        workItems[id] = workItemIds
        observers[id] = Task { [weak self] in
            while !Task.isCancelled, self != nil {
                if let result = await poll() {
                    guard !Task.isCancelled, let self else { return }
                    self.observers[id] = nil
                    self.workItems[id] = nil
                    self.results.append(result)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    func trackLocal(runId: String) {
        let coordinator = IOSChatBackgroundGenerationCoordinator.shared
        var job = coordinator.interjectionJob(runId: runId)?.job
        track(id: runId) {
            if job == nil { job = coordinator.interjectionJob(runId: runId)?.job }
            guard let row = try? await coordinator.runStore.snapshot(runId: runId),
                  row.status.isTerminal else { return nil }
            guard row.status == .completed else {
                return row.status == .cancelled ? "刚才的本机任务已取消。" : "刚才的本机任务没能完成。"
            }
            let text = job.flatMap { IOSWakeTaskOutput.text(in: $0.messagesSnapshot.messages, baseline: $0.runDisplayBaseline) }
            return Self.summary(host: "本机", text: text ?? "")
        }
    }

    static func summary(host: String, text: String, producedVisibleTimelineReply: Bool = true) -> String {
        let clean = SpeechTextNormalizer.assistantReply(stripAssistantBubbleSplitMarkers(text: text))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !VoiceMilestoneThrottle.isInternal(clean) else { return "\(host)那边已经处理好了。" }
        return "\(host)有结果了。\(VoiceDualTrackFormatter.format(clean, producedVisibleTimelineReply: producedVisibleTimelineReply, speakFullProse: false).spokenSummary)"
    }

    func enqueue(_ text: String) { results.append(text) }
    func delivered() { results.removeFirst() }

    func stop() {
        for observer in observers.values { observer.cancel() }
        observers.removeAll()
        workItems.removeAll()
        results.removeAll()
    }
}
#endif
