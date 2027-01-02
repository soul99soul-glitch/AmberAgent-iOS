import Foundation

/// Deterministic request budget for the macOS chat path.
///
/// It only ever projects the request: stored history is never rewritten, and every cut happens at a user
/// turn so an assistant `tool_use` block and its `tool_result` reply are never separated.
enum DesktopContextBudget {
    /// One blocking trigger, matching iOS `IOSCompactPolicy`'s effective `forceRatio`.
    static let autoCompactionRatio = 0.85
    /// Headroom kept for the reply when the model has no explicit output cap.
    static let defaultOutputReserve = 8_192
    private static let minimumBudget = 1_024
    // Match the media estimates used by the KMP DesktopMessage projection (Contract §3.2).
    private static let imageTokens = 1_600
    private static let defaultVideoTokens = 2_400
    private static let defaultAudioTokens = 1_125

    static func estimatedVideoTokens(durationSeconds: Double?, fileSizeBytes: Int64?) -> Int {
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            return min(max(Int(ceil(durationSeconds)) * 260, 1_200), 32_000)
        }
        if let fileSizeBytes, fileSizeBytes > 0 {
            return min(max(max(2_400, Int(fileSizeBytes / 2_048)), 2_400), 32_000)
        }
        return defaultVideoTokens
    }

    static func estimatedAudioTokens(durationSeconds: Double?, fileSizeBytes: Int64?) -> Int {
        if let durationSeconds, durationSeconds.isFinite, durationSeconds > 0 {
            return min(max(Int(ceil(durationSeconds)) * 32, 400), 16_000)
        }
        if let fileSizeBytes, fileSizeBytes > 0 {
            return min(max(max(1_125, Int(fileSizeBytes / 4_096)), 1_125), 16_000)
        }
        return defaultAudioTokens
    }

    struct Fit: Equatable, Sendable {
        let messages: [DesktopMessage]
        let droppedCount: Int

        var trimmed: Bool { droppedCount > 0 }
    }

    /// Token estimate for a request; `extraText` carries the system prompt, dynamic envelope, and/or draft.
    static func estimate<S: Sequence>(_ messages: S, extraText: String = "") -> Int where S.Element == DesktopMessage {
        messages.reduce(0) { $0 + messageTokens($1) + 4 } + textTokens(extraText)
    }

    private struct MessageTokenCacheEntry {
        let text: String
        let reasoning: String
        let canonicalJSON: String?
        let parts: [DesktopMessageContentPart]
        let images: [DesktopMessageImage]
        let videos: [DesktopVideoMedia]
        let audios: [DesktopAudioMedia]
        let tools: [DesktopToolCall]
        let tokens: Int

        func matches(_ message: DesktopMessage) -> Bool {
            text == message.text
                && reasoning == message.reasoning
                && canonicalJSON == message.canonicalJSON
                && parts == message.parts
                && images == message.images
                && videos == message.videos
                && audios == message.audios
                && tools == message.tools
        }
    }

    private final class MessageTokenCache: @unchecked Sendable {
        static let shared = MessageTokenCache()
        private let lock = NSLock()
        private let capacity = 1024
        private var entries: [UUID: MessageTokenCacheEntry] = [:]
        private var order: [UUID] = []

        func value(for message: DesktopMessage) -> Int? {
            lock.withLock {
                guard let entry = entries[message.id], entry.matches(message) else { return nil }
                return entry.tokens
            }
        }

        func store(_ tokens: Int, for message: DesktopMessage) {
            let entry = MessageTokenCacheEntry(
                text: message.text,
                reasoning: message.reasoning,
                canonicalJSON: message.canonicalJSON,
                parts: message.parts,
                images: message.images,
                videos: message.videos,
                audios: message.audios,
                tools: message.tools,
                tokens: tokens
            )
            lock.withLock {
                let existed = entries[message.id] != nil
                entries[message.id] = entry
                if !existed {
                    order.append(message.id)
                    if order.count > capacity {
                        let oldest = order.removeFirst()
                        entries.removeValue(forKey: oldest)
                    }
                }
            }
        }
    }

    /// Estimates tokens for one message, accounting for `canonicalJSON` parts and media attachments when
    /// a precomputed `estimatedTokens` value is absent.
    static func messageTokens(_ message: DesktopMessage) -> Int {
        if let estimated = message.estimatedTokens {
            return estimated
        }
        if let cached = MessageTokenCache.shared.value(for: message) {
            return cached
        }
        let computed = computeMessageTokens(message)
        MessageTokenCache.shared.store(computed, for: message)
        return computed
    }

    private static func computeMessageTokens(_ message: DesktopMessage) -> Int {
        let baseTextTokens = textTokens(message.text + message.reasoning)
        if message.canonicalJSON == nil,
           message.parts.isEmpty,
           message.images.isEmpty,
           message.videos.isEmpty,
           message.audios.isEmpty {
            return baseTextTokens
        }
        var extraMediaTokens = 0
        var structuredTextTokens = 0
        if let canonical = message.canonicalJSON,
           let data = canonical.data(using: .utf8),
           let document = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let canonicalParts = document["parts"] as? [[String: Any]] {
            for part in canonicalParts {
                let type = (part["type"] as? String ?? "").lowercased()
                switch type {
                case "text", "reasoning":
                    let value = (part["text"] as? String) ?? (part["reasoning"] as? String) ?? ""
                    structuredTextTokens += textTokens(value)
                case "image":
                    extraMediaTokens += imageTokens
                case "video":
                    let meta = part["metadata"] as? [String: Any]
                    let duration = (meta?["durationSeconds"] as? NSNumber)?.doubleValue
                    let size = (meta?["fileSizeBytes"] as? NSNumber)?.int64Value
                    extraMediaTokens += estimatedVideoTokens(durationSeconds: duration, fileSizeBytes: size)
                case "audio":
                    let meta = part["metadata"] as? [String: Any]
                    let duration = (meta?["durationSeconds"] as? NSNumber)?.doubleValue
                    let size = (meta?["fileSizeBytes"] as? NSNumber)?.int64Value
                    extraMediaTokens += estimatedAudioTokens(durationSeconds: duration, fileSizeBytes: size)
                case "file", "document":
                    extraMediaTokens += 256
                    if let text = part["text"] as? String, !text.isEmpty {
                        structuredTextTokens += textTokens(text)
                    }
                case "tool", "tool_call", "tool_result":
                    let input = part["input"] as? String ?? ""
                    let output = part["output"] as? String ?? ""
                    structuredTextTokens += textTokens(input + output)
                default:
                    extraMediaTokens += 64
                }
            }
            return max(baseTextTokens, structuredTextTokens) + extraMediaTokens
        }
        if !message.parts.isEmpty {
            for part in message.parts {
                switch part.kind {
                case .text, .reasoning:
                    structuredTextTokens += textTokens(part.text ?? "")
                case .image:
                    extraMediaTokens += imageTokens
                case .video:
                    extraMediaTokens += estimatedVideoTokens(
                        durationSeconds: part.video?.durationSeconds,
                        fileSizeBytes: part.video?.fileSizeBytes
                    )
                case .audio:
                    extraMediaTokens += estimatedAudioTokens(
                        durationSeconds: part.audio?.durationSeconds,
                        fileSizeBytes: part.audio?.fileSizeBytes
                    )
                case .tool:
                    if let tool = part.tool {
                        structuredTextTokens += textTokens(tool.input + tool.output)
                    }
                }
            }
            return max(baseTextTokens, structuredTextTokens) + extraMediaTokens
        }
        extraMediaTokens = message.images.count * imageTokens
            + message.videos.reduce(0) { $0 + estimatedVideoTokens(durationSeconds: $1.durationSeconds, fileSizeBytes: $1.fileSizeBytes) }
            + message.audios.reduce(0) { $0 + estimatedAudioTokens(durationSeconds: $1.durationSeconds, fileSizeBytes: $1.fileSizeBytes) }
        return baseTextTokens + extraMediaTokens
    }

    /// The prompt budget for a model: its window minus the reply headroom it may use. The reserve never
    /// takes more than half the window, so a small window still leaves a usable prompt budget.
    static func promptBudget(for model: DesktopModelConfiguration?) -> Int? {
        guard let limit = model?.effectiveContextWindowTokens, limit > 0 else { return nil }
        let reserve = min(model?.maxOutputTokens ?? defaultOutputReserve, limit / 2)
        return max(minimumBudget, limit - reserve)
    }

    /// True when this conversation is close enough to the window that a summary should be produced
    /// before the next turn. Requires a model window; without one there is nothing to measure against.
    static func needsCompaction<S: Sequence>(_ messages: S, model: DesktopModelConfiguration?, extraText: String = "") -> Bool where S.Element == DesktopMessage {
        guard let limit = model?.effectiveContextWindowTokens, limit > 0 else { return false }
        return estimate(messages, extraText: extraText) >= Int(Double(limit) * autoCompactionRatio)
    }

    /// Oldest index a compaction may start from, so the summary keeps the tail verbatim and never
    /// splits a tool round trip. Mirrors the manual compaction rule (keep the last two user turns).
    static func compactionBoundary(_ messages: [DesktopMessage]) -> Int? {
        let userStarts = messages.indices.filter { messages[$0].role == .user }
        guard userStarts.count > 2 else { return nil }
        let boundary = userStarts[userStarts.count - 2]
        // The cut lands on a user turn; a tool call and its result always sit after it.
        return messages[boundary].role == .user ? boundary : nil
    }

    /// Drops the oldest turns until the request fits the budget.
    ///
    /// Two things are never trimmed: the leading run of system messages (the stable prefix and any compaction
    /// summary, which come first) and the newest user turn. Trimming therefore starts at the first user turn
    /// after that block, so a request always keeps its system rules. When even the remaining tail is too large
    /// there is nothing left to trim and the provider decides.
    static func fitting(_ messages: [DesktopMessage], model: DesktopModelConfiguration?,
                        extraText: String = "", checkpointID: UUID? = nil) -> Fit {
        guard let budget = promptBudget(for: model) else { return Fit(messages: messages, droppedCount: 0) }
        // The verified handoff is a user message for provider compatibility, but belongs to the fixed prefix.
        let userStarts = messages.indices.filter { messages[$0].role == .user && messages[$0].id != checkpointID }
        guard var start = userStarts.first, let lastUser = userStarts.last else {
            return Fit(messages: messages, droppedCount: 0)
        }
        let perMessage = messages.map { messageTokens($0) + 4 }
        let pinned = messages[..<start]
        let pinnedTokens = perMessage[..<start].reduce(0, +) + textTokens(extraText)
        var remainingTokens = perMessage[start...].reduce(0, +)
        var dropped = 0
        for candidate in userStarts where candidate > start {
            guard pinnedTokens + remainingTokens > budget else { break }
            guard candidate <= lastUser else { break }
            remainingTokens -= perMessage[start..<candidate].reduce(0, +)
            dropped += candidate - start
            start = candidate
        }
        guard dropped > 0 else { return Fit(messages: messages, droppedCount: 0) }
        // Everything before the first user turn is the pinned system block; it is kept verbatim.
        return Fit(messages: Array(pinned) + Array(messages[start...]), droppedCount: dropped)
    }

    /// Stable fingerprint of the turn-invariant part of a request: the system block plus the earliest turns
    /// that never change. Equal fingerprints mean a provider that supports prefix caching can reuse it.
    static func prefixFingerprint(_ messages: [DesktopMessage]) -> UInt64 {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        func mix(_ bytes: some Sequence<UInt8>) {
            for byte in bytes {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
        }
        // Only the text, never the message id: every turn builds a fresh UUID, so mixing ids made the fingerprint
        // change on every request and no provider prefix cache could ever hit.
        for message in messages.prefix(while: { $0.role == .system }) {
            mix(String(describing: message.role).utf8)
            mix([0x1f]) // field separator so "ab"+"c" and "a"+"bc" differ
            mix(message.text.utf8)
        }
        return hash
    }

    /// Providers report a context overflow with different wording; recognise the ones Amber can act on.
    static func isContextOverflow(_ message: String) -> Bool {
        let lowered = message.lowercased()
        return ["context length", "context_length", "maximum context", "context window",
                "too many tokens", "prompt is too long", "exceeds the maximum", "input is too long",
                "tokens exceed", "context size"].contains { lowered.contains($0) }
    }

    private static func textTokens(_ text: String) -> Int {
        tokens(forWeight: textWeight(text))
    }

    static func tokens(forWeight weight: Int) -> Int { (weight + 3) / 4 }

    static func textWeight(_ text: String) -> Int {
        // Same CJK weighting as the iOS compaction estimator; this is not a tokenizer.
        text.unicodeScalars.reduce(0) { total, scalar in
            let cjk = (0x3400...0x9FFF).contains(scalar.value)
                || (0x20000...0x2FA1F).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
            return total + (cjk ? 4 : 1)
        }
    }
}

/// Provider-reported token usage for one finished message, read from the canonical payload the KMP
/// provider wrote. `cachedTokens` is only meaningful when the provider reports prompt caching at all.
struct DesktopTokenUsage: Equatable, Sendable {
    var promptTokens: Int
    var cachedTokens: Int

    var cacheHitRatio: Double? {
        guard promptTokens > 0, cachedTokens > 0 else { return nil }
        return min(1, Double(cachedTokens) / Double(promptTokens))
    }

    static func decode(_ message: DesktopMessage?) -> DesktopTokenUsage? {
        guard let json = message?.canonicalJSON,
              let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let usage = object["usage"] as? [String: Any] else { return nil }
        let prompt = usage["promptTokens"] as? Int ?? 0
        guard prompt > 0 else { return nil }
        return DesktopTokenUsage(promptTokens: prompt, cachedTokens: usage["cachedTokens"] as? Int ?? 0)
    }

    /// The newest finished assistant reply that carries usage, newest first.
    static func latest(in messages: [DesktopMessage]) -> DesktopTokenUsage? {
        for message in messages.reversed() where message.role == .assistant && message.state != .streaming {
            if let usage = decode(message) { return usage }
        }
        return nil
    }
}

/// Decides when an idle, over-budget conversation is summarised again.
///
/// Kept separate from the workspace so the agent loop can change independently, and so the cooldown rule is
/// testable without a provider: a failed attempt must not be retried on every following turn.
struct DesktopAutoCompactionPolicy {
    /// How long a failed attempt waits before it may try again.
    var cooldown: TimeInterval = 90
    private var retryAfter: [UUID: Date] = [:]

    func mayCompact(_ owner: UUID, now: Date = Date()) -> Bool {
        guard let deadline = retryAfter[owner] else { return true }
        // Compare as an interval rather than with `Date.>=`: the operator symbol resolves to a missing
        // Foundation symbol on this Xcode 27 SDK/runtime pairing and traps with EXC_BAD_ACCESS.
        return now.timeIntervalSince(deadline) >= 0
    }

    mutating func record(_ owner: UUID, succeeded: Bool, now: Date = Date()) {
        if succeeded { retryAfter[owner] = nil }
        else { retryAfter[owner] = now.addingTimeInterval(cooldown) }
    }

    mutating func forget(_ owner: UUID) { retryAfter[owner] = nil }
}
