import Foundation
@preconcurrency import Shared

struct VoiceCompanionRequest: Codable, Equatable, Sendable {
    static let name = "set_voice_companion_mode"
    let enabled: Bool
    var durationMinutes: Int?
    var contextHint: String?

    static func decode(_ json: String) -> Self? {
        try? JSONDecoder().decode(Self.self, from: Data(json.utf8))
    }

    static let guidance = """
    只在用户请你陪一会、想多听少说、续时或退出陪伴时调整陪伴模式。默认半小时，续时只填新增分钟数。退出陪伴不挂断电话。
    陪伴时用户想多听少说。严格沿用当前化身的口吻，从记忆、喜好和刚聊的事情自然接话，也可以换个轻松话题，适时关心。每段约 20–40 秒、3–5 句，说完停下来留白，不要播音腔、报幕或每段都提问。不要念出时钟、工具名、进度占位或内部提示，不要杜撰记忆或天气。
    """
}

/// One call owns the clock, including across transport reconnects. A quiet check-in
/// does not count as a user response and must not keep an abandoned call alive.
struct VoiceCallPacing {
    enum Pulse: Equatable {
        case companion(minutesLeft: Int), offerExtension, checkIn, goodbye
    }

    let start: Date
    private(set) var lastInteraction: Date
    private(set) var companionEnd: Date?
    private var lastPulse: Date?
    private var offeredExtension = false
    private var checkedInSince: Date?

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
        companionEnd = request.enabled
            ? max(now, companionEnd ?? now).addingTimeInterval(Double(minutes) * 60) : nil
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
            guard silence >= 20 else { return nil }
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
