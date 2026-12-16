import Foundation
@preconcurrency import Shared

struct VoiceCompanionRequest: Codable, Equatable, Sendable {
    static let name = "set_voice_companion_mode"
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

    /// Parses realtime client-delegation prompts targeting companion mode, tolerating
    /// JSON, parenthesized JSON, and key=value call forms.
    static func parseDelegationPrompt(_ raw: String) -> (matched: Bool, request: Self?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(name) {
            var body = String(trimmed.dropFirst(name.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix("("), body.hasSuffix(")") {
                body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let decoded = decode(body) { return (true, decoded) }
            return (true, parseKeyValueBody(body))
        }
        if trimmed.hasPrefix(VoiceCallTool.name) {
            var body = String(trimmed.dropFirst(VoiceCallTool.name.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.hasPrefix("("), body.hasSuffix(")") {
                body = String(body.dropFirst().dropLast()).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if body.contains(name) {
                if let decoded = decode(body) { return (true, decoded) }
                return (true, parseKeyValueBody(body))
            }
        }
        return (false, nil)
    }

    /// Lightweight deterministic fallback for explicit spoken companion requests so verbal-only
    /// model confirmations (or remote/specialist hosts lacking the local tool) still activate
    /// and deactivate the proactive companion loop reliably.
    static func inferFromUserUtterance(_ raw: String, currentlyActive: Bool) -> Self? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return nil }
        let lowered = trimmed.lowercased()

        // Never trigger on retrospective mentions or meta questions about companion mode.
        let nonDirectiveMarkers = [
            "帮我查", "查一下", "搜索", "什么是", "介绍一下", "解释一下",
            "昨天", "上次", "以前", "刚才你陪", "陪我聊得", "陪我聊完",
            "陪我聊过", "陪聊过", "陪聊了", "谢谢你陪", "陪聊软件", "陪聊服务"
        ]
        if nonDirectiveMarkers.contains(where: { lowered.contains($0) }) {
            return nil
        }

        // A negated mode change ("不要退出陪伴模式") is not a command to exit.
        if lowered.range(of: #"(?:不想|不要|别|不用|不需要)再?(?:开启|进入|打开|启动|退出|关闭|结束|停止|取消)陪伴"#,
                         options: .regularExpression) != nil { return nil }

        let exitPhrases = [
            "退出陪伴", "关闭陪伴", "结束陪伴", "停止陪伴", "取消陪伴",
            "不用陪聊", "不用陪我", "不用再陪", "别陪聊", "别陪我", "不要陪聊", "不要陪我",
            "不要再陪", "别再陪", "先别主动聊", "不用主动聊", "不需要陪伴",
            "exit companion", "stop companion", "turn off companion", "disable companion"
        ]
        if exitPhrases.contains(where: { lowered.contains($0) }) {
            return currentlyActive ? Self(enabled: false, durationMinutes: nil, contextHint: nil) : nil
        }

        let negationGuards = [
            "陪我聊了", "不用陪", "别陪", "不要陪", "不需要陪", "不想让你陪", "不想陪", "不想你陪", "不想再陪",
            "不想多听少说", "不想再聊", "不用再聊", "不要再聊",
            "don't keep me company", "do not keep me company", "don't enable companion", "don't start companion"
        ]
        if negationGuards.contains(where: { lowered.contains($0) }) {
            return nil
        }

        let parsedDuration = parseDurationMinutes(from: lowered)
        let explicitStartPhrases = [
            "开启陪伴", "进入陪伴", "打开陪伴", "启动陪伴", "想多听少说",
            "陪我聊", "陪聊", "陪我一会", "陪我待一会", "陪我呆一会", "陪我走一会",
            "陪我散步", "陪我半小时", "陪我半个小时", "陪我一小时", "陪我一个小时", "陪我一刻钟",
            "enable companion mode", "start companion mode", "keep me company", "talk with me for", "chat with me for"
        ]
        let hasCompanionVerbWithDuration = parsedDuration != nil && (
            lowered.contains("陪我") || lowered.contains("多聊") || lowered.contains("再聊")
                || lowered.contains("talk to me") || lowered.contains("chat with me")
        )
        let isExtensionWhileActive = currentlyActive && (
            (parsedDuration != nil && (lowered.contains("再陪") || lowered.contains("多陪")
                || lowered.hasPrefix("续") || lowered.contains("续时") || lowered.contains("延长陪伴") || lowered.hasPrefix("延长")
                || lowered.hasPrefix("extend")))
                || ["再陪我一会", "再陪我一会儿", "再聊一会", "再聊一会儿", "多陪我一会", "多陪我一会儿", "续一会儿", "延长一下"]
                    .contains(where: { lowered.contains($0) })
        )

        guard lowered == "陪伴模式" || lowered == "companion mode"
                || explicitStartPhrases.contains(where: { lowered.contains($0) })
                || hasCompanionVerbWithDuration
                || isExtensionWhileActive else {
            return nil
        }
        return Self(enabled: true, durationMinutes: parsedDuration, contextHint: String(trimmed.prefix(120)))
    }

    static func parseDurationMinutes(from text: String) -> Int? {
        let normalized = text.lowercased()
        if normalized.contains("一个半小时") || normalized.contains("1个半小时") || normalized.contains("1.5小时") || normalized.contains("1.5个小时") {
            return 90
        }
        if normalized.contains("两个半小时") || normalized.contains("2个半小时") || normalized.contains("2.5小时") || normalized.contains("2.5个小时") {
            return 150
        }
        if normalized.contains("半小时") || normalized.contains("半个小时") || normalized.contains("半钟头") || normalized.contains("half an hour") || normalized.contains("half hour") {
            return 30
        }
        if normalized.contains("三刻钟") { return 45 }
        if normalized.contains("一刻钟") { return 15 }

        if let hours = firstMatchedInt(in: normalized, pattern: #"(\d+)\s*(?:个)?(?:小时|钟头|hours?|hrs?|h\b)"#),
           hours > 0 {
            return min(3, hours) * 60
        }
        if let cnHours = firstMatchedString(in: normalized, pattern: #"([一二两三四])\s*(?:个)?(?:小时|钟头)"#),
           let hours = parseChineseNumber(cnHours), hours > 0 {
            return min(180, hours * 60)
        }
        if let minutes = firstMatchedInt(in: normalized, pattern: #"(\d+)\s*(?:分钟|分|minutes?|mins?)"#),
           minutes > 0 {
            return min(180, minutes)
        }
        if let cnMinutes = firstMatchedString(in: normalized, pattern: #"([一二两三四五六七八九十]+)\s*(?:分钟|分)"#),
           let minutes = parseChineseNumber(cnMinutes), minutes > 0 {
            return min(180, minutes)
        }
        return nil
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

    private static func parseChineseNumber(_ text: String) -> Int? {
        let digits: [Character: Int] = [
            "一": 1, "二": 2, "两": 2, "三": 3, "四": 4,
            "五": 5, "六": 6, "七": 7, "八": 8, "九": 9
        ]
        if let single = digits[text.first ?? " "], text.count == 1 { return single }
        if text == "十" { return 10 }
        guard let tenIdx = text.firstIndex(of: "十") else { return nil }
        let prefix = text[..<tenIdx]
        let suffix = text[text.index(after: tenIdx)...]
        let tens: Int
        if prefix.isEmpty {
            tens = 1
        } else if prefix.count == 1, let value = digits[prefix.first!] {
            tens = value
        } else {
            return nil
        }
        let ones: Int
        if suffix.isEmpty {
            ones = 0
        } else if suffix.count == 1, let value = digits[suffix.first!] {
            ones = value
        } else {
            return nil
        }
        return tens * 10 + ones
    }

    static let guidance = """
    当用户请你陪聊、陪一会、想多听少说、续时或退出陪伴时，必须调用陪伴模式工具（仅口头答应不会启动陪伴计时与主动开口）。默认半小时，续时只填新增分钟数，退出陪伴不挂断电话。
    陪伴时用户想多听少说。严格沿用当前化身的口吻，从记忆、喜好和刚聊的事情自然接话，也可以换个轻松话题，适时关心。每段约 20–40 秒、3–5 句，说完停下来留白，不要播音腔、报幕或每段都提问。不要念出时钟、工具名、进度占位或内部提示，不要杜撰记忆或天气。
    """
}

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

    init(start: Date) {
        self.start = start
        lastInteraction = start
    }

    mutating func interacted(at now: Date, user: Bool) {
        lastInteraction = now
        if user { checkedInSince = nil }
    }

    mutating func configure(_ request: VoiceCompanionRequest, now: Date, extensionBase: Date? = nil) -> Bool {
        let minutes = request.durationMinutes ?? 30
        guard !request.enabled || minutes > 0 else { return false }
        if request.enabled {
            let base = extensionBase ?? max(now, companionEnd ?? now)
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

    static func summary(host: String, text: String) -> String {
        let clean = SpeechTextNormalizer.assistantReply(stripAssistantBubbleSplitMarkers(text: text))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, !VoiceMilestoneThrottle.isInternal(clean) else { return "\(host)那边已经处理好了。" }
        return "\(host)有结果了。\(VoiceDualTrackFormatter.format(clean).spokenSummary)"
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
