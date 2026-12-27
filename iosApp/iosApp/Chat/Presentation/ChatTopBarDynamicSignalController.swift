import Foundation
import Observation
import Photos
import UIKit
@preconcurrency import Shared

// MARK: - Top-Bar 40pt Unified Dynamic Dock Models

struct ChatTopBarContinuityCandidate: Equatable, Sendable {
    enum SourceKind: Equatable, Sendable {
        case handoff(IOSHandoffItem)
        case checkpoint(IOSDeviceSessionCheckpoint)
        case relay(IOSRelayItemMetadata)
    }

    let id: String
    let sourceDeviceId: String
    let sourceDeviceName: String
    let sourcePlatform: String
    let title: String
    let whatJustHappened: String
    let artifactCount: Int
    let memoryCount: Int
    let toolCount: Int
    let isRemoteRunning: Bool
    let supportsRemoteScreen: Bool
    let source: SourceKind

    var deviceSymbolName: String {
        switch sourcePlatform.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "macos", "mac":
            return "laptopcomputer"
        case "ipad", "ipados":
            return "ipad"
        default:
            return "iphone"
        }
    }
}

enum ChatTopBarDewdropKind: Equatable, Sendable {
    case screenshot(id: String)
    case clipboard(changeCount: Int, isURL: Bool)

    var dismissID: String {
        switch self {
        case .screenshot(let id):
            return "dewdrop:screenshot:\(id)"
        case .clipboard(let changeCount, _):
            return "dewdrop:clipboard:\(changeCount)"
        }
    }

    var symbolName: String {
        switch self {
        case .screenshot:
            return "camera.viewfinder"
        case .clipboard(_, let isURL):
            return isURL ? "link" : "doc.on.clipboard"
        }
    }
}

enum ChatTopBarDewdropIntent: Equatable, Sendable {
    case url
    case screenshot
    case schedule
    case codeOrError
    case foreignText
    case generalText

    var symbolName: String {
        switch self {
        case .url:
            return "link"
        case .screenshot:
            return "camera.viewfinder"
        case .schedule:
            return "calendar.badge.plus"
        case .codeOrError:
            return "ladybug"
        case .foreignText:
            return "character.book.closed"
        case .generalText:
            return "doc.on.clipboard"
        }
    }

    var categoryLabel: String {
        switch self {
        case .url:
            return "剪贴板链接"
        case .screenshot:
            return "刚刚的截图"
        case .schedule:
            return "日程时间"
        case .codeOrError:
            return "报错 / 代码"
        case .foreignText:
            return "外语片段"
        case .generalText:
            return "剪贴板内容"
        }
    }

    var primaryActionTitle: String {
        switch self {
        case .url:
            return "速读划重点"
        case .screenshot:
            return "提炼重点"
        case .schedule:
            return "记成日程"
        case .codeOrError:
            return "查根因"
        case .foreignText:
            return "翻成人话"
        case .generalText:
            return "帮我理重点"
        }
    }

    var secondaryActionTitle: String {
        switch self {
        case .url:
            return "填入输入框"
        case .screenshot:
            return "看图聊两句"
        case .schedule, .codeOrError, .foreignText, .generalText:
            return "直接粘贴"
        }
    }

    func prefillText(rawText: String?, primary: Bool) -> String? {
        switch self {
        case .screenshot:
            return primary ? "帮我提炼这张截图里的重点" : nil
        case .url:
            guard let raw = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return primary ? "帮我速读一下这个链接，划出重点：\n\(raw)" : raw
        case .schedule:
            guard let raw = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return primary ? "帮我把这段内容整理成日程提醒：\n\(raw)" : raw
        case .codeOrError:
            guard let raw = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return primary ? "帮我看看这段报错或代码，排查一下根因：\n\(raw)" : raw
        case .foreignText:
            guard let raw = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return primary ? "帮我把这段话翻成自然好懂的中文：\n\(raw)" : raw
        case .generalText:
            guard let raw = rawText?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return nil }
            return primary ? "帮我理一下这段话的重点：\n\(raw)" : raw
        }
    }
}

struct ChatTopBarDewdropCardContent: Equatable, Sendable {
    let dismissID: String
    let intent: ChatTopBarDewdropIntent
    let previewText: String
    let rawText: String?
    let screenshotDataUrl: String?
    let screenshotPreviewData: Data?
}

struct ChatTopBarAfterglowCandidate: Equatable, Sendable {
    let id: String
    let messageID: String
    let previewSummary: String
    let isSubAgentReport: Bool
}

struct ChatTopBarWhisperCandidate: Equatable, Sendable {
    enum SourceKind: Equatable, Sendable {
        case proactive(IOSProactiveWhisperEvent)
        case backgroundNotice(ConversationActivityNotice)
        case voiceCallRecap(id: String, durationSeconds: Int, conversationId: String?)
    }

    let id: String
    let title: String
    let summary: String
    let sourceLabel: String
    let source: SourceKind
}

struct ChatTopBarOffscreenArtifact: Equatable, Sendable {
    let id: String
    let title: String
    let source: ConversationArtifactIndex.Source
}

struct ChatTopBarDockSignals: Equatable {
    var deviceTask: IOSCrossDeviceTask? = nil
    // L1: Approval
    var pendingCrossDeviceApproval: IOSPendingApprovalItem? = nil
    var offscreenAskUserID: String? = nil
    var awaitingUserNotice: ConversationActivityNotice? = nil
    // L1: Emergency Stop
    var isTakeoverActiveOutsideLiveControl: Bool = false
    var activeTakeoverID: String? = nil
    var activeTakeoverLabel: String? = nil
    // L1: Recoverable Retry
    var recoverableFailureID: String? = nil
    var recoverableFailureReason: String? = nil
    var hasRetriedFailure: Bool = false
    // L2: Cross-Device Continuity
    var continuityCandidate: ChatTopBarContinuityCandidate? = nil
    // L2: 18s Foreground Dewdrop
    var dewdrop: ChatTopBarDewdropKind? = nil
    var isUserTyping: Bool = false
    // L2: Amber Whisper
    var whisperCandidate: ChatTopBarWhisperCandidate? = nil
    // L2: Conversation Afterglow (appears 1.2s after high-info reply, auto-clears after 12s or typing)
    var afterglowCandidate: ChatTopBarAfterglowCandidate? = nil
    // L3: Offscreen High-Value Artifact
    var offscreenArtifact: ChatTopBarOffscreenArtifact? = nil
}

// MARK: - Signal Controller (Low-Overhead Leaf Owner)

@MainActor
@Observable
final class ChatTopBarDynamicSignalController {
    private(set) var activeDewdrop: ChatTopBarDewdropKind? = nil
    private(set) var activeDewdropExpiresAt: Date? = nil
    private(set) var activeAfterglow: ChatTopBarAfterglowCandidate? = nil
    var selectedDeviceTaskID: String?
    var dismissedIDs: Set<String> = []
    var retriedFailureIDs: Set<String> = []
    var latestTurnArtifact: ChatTopBarOffscreenArtifact? = nil
    var isLatestTurnArtifactOffscreen: Bool = false
    var isViewportScrolledOffBottom: Bool = false

    @ObservationIgnored private var dewdropExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var afterglowTask: Task<Void, Never>?
    @ObservationIgnored private var lastObservedPasteboardChangeCount = 0
    @ObservationIgnored private var hasBeenBackgrounded: Bool = false
    @ObservationIgnored private var screenshotObserver: NSObjectProtocol?
    @ObservationIgnored private var pendingViewportScrolledOffBottom: Bool?
    @ObservationIgnored private var isViewportUpdateScheduled = false

    static let dewdropTTLSeconds: TimeInterval = 18.0
    static let dewdropCountdownArcLeadSeconds: TimeInterval = 5.0
    static let afterglowRevealDelaySeconds: TimeInterval = 1.2
    static let afterglowTTLSeconds: TimeInterval = 12.0
    static let checkpointFreshnessSeconds: TimeInterval = 180.0

    func startObservingScreenshots() {
        guard screenshotObserver == nil else { return }
        screenshotObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.userDidTakeScreenshotNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.armScreenshotDewdrop()
            }
        }
    }

    func stopObservingScreenshots() {
        if let observer = screenshotObserver {
            NotificationCenter.default.removeObserver(observer)
            screenshotObserver = nil
        }
        hasBeenBackgrounded = false
        clearDewdrop()
        clearAfterglow()
    }

    func noteEnteredBackground() {
        hasBeenBackgrounded = true
        lastObservedPasteboardChangeCount = UIPasteboard.general.changeCount
        clearDewdrop()
        clearAfterglow()
    }

    /// Pure metadata-only dewdrop detector — never reads pasteboard string/URL content.
    static func detectClipboardDewdrop(
        previousChangeCount: Int,
        currentChangeCount: Int,
        hasURLs: Bool,
        hasStrings: Bool,
        isUserTyping: Bool
    ) -> ChatTopBarDewdropKind? {
        guard currentChangeCount != previousChangeCount, !isUserTyping else { return nil }
        guard hasURLs || hasStrings else { return nil }
        return .clipboard(changeCount: currentChangeCount, isURL: hasURLs)
    }

    /// Checks non-prompting pasteboard metadata on foreground return so iOS never triggers a paste permission banner.
    func noteReturnedToForeground(isUserTyping: Bool) {
        guard hasBeenBackgrounded else { return }
        hasBeenBackgrounded = false
        let currentCount = UIPasteboard.general.changeCount
        let previousCount = lastObservedPasteboardChangeCount
        guard currentCount != previousCount else { return }
        lastObservedPasteboardChangeCount = currentCount
        guard !isUserTyping else { return }
        let pb = UIPasteboard.general
        let hasURL = pb.hasURLs
        let hasString = pb.hasStrings
        guard let kind = Self.detectClipboardDewdrop(
            previousChangeCount: previousCount,
            currentChangeCount: currentCount,
            hasURLs: hasURL,
            hasStrings: hasString,
            isUserTyping: isUserTyping
        ) else { return }
        armDewdrop(kind)
    }

    func armScreenshotDewdrop(id: String = UUID().uuidString.lowercased()) {
        armDewdrop(.screenshot(id: id))
    }

    func armDewdrop(_ kind: ChatTopBarDewdropKind, ttlSeconds: TimeInterval = dewdropTTLSeconds) {
        guard !hasBeenBackgrounded, !dismissedIDs.contains(kind.dismissID) else { return }
        let clampedTTL = max(0.2, ttlSeconds)
        dewdropExpiryTask?.cancel()
        if activeDewdrop != kind { activeDewdrop = kind }
        activeDewdropExpiresAt = Date().addingTimeInterval(clampedTTL)
        dewdropExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(clampedTTL))
            guard let self, !Task.isCancelled, self.activeDewdrop == kind else { return }
            self.clearDewdrop()
        }
    }

    /// The opened card stays readable until closed; its ambient cue is consumed on close.
    func keepOpenedCardVisible(id: String) {
        if activeDewdrop?.dismissID == id {
            dewdropExpiryTask?.cancel()
            dewdropExpiryTask = nil
            if activeDewdropExpiresAt != nil { activeDewdropExpiresAt = nil }
        }
        if activeAfterglow?.id == id {
            afterglowTask?.cancel()
            afterglowTask = nil
        }
    }

    func clearDewdrop() {
        dewdropExpiryTask?.cancel()
        dewdropExpiryTask = nil
        if activeDewdrop != nil {
            activeDewdrop = nil
        }
        if activeDewdropExpiresAt != nil {
            activeDewdropExpiresAt = nil
        }
    }

    func scheduleAfterglow(
        _ candidate: ChatTopBarAfterglowCandidate,
        delaySeconds: TimeInterval = afterglowRevealDelaySeconds,
        ttlSeconds: TimeInterval = afterglowTTLSeconds
    ) {
        guard !hasBeenBackgrounded, !dismissedIDs.contains(candidate.id) else { return }
        afterglowTask?.cancel()
        if activeAfterglow != nil {
            activeAfterglow = nil
        }
        let clampedDelay = max(0, delaySeconds)
        let clampedTTL = max(0.2, ttlSeconds)
        afterglowTask = Task { @MainActor [weak self] in
            if clampedDelay > 0 {
                try? await Task.sleep(for: .seconds(clampedDelay))
            }
            guard !Task.isCancelled, self?.dismissedIDs.contains(candidate.id) == false else { return }
            self?.activeAfterglow = candidate
            try? await Task.sleep(for: .seconds(clampedTTL))
            guard !Task.isCancelled, self?.activeAfterglow == candidate else { return }
            self?.clearAfterglow()
        }
    }

    func clearAfterglow() {
        afterglowTask?.cancel()
        afterglowTask = nil
        if activeAfterglow != nil {
            activeAfterglow = nil
        }
    }

    func dismiss(id: String) {
        if !dismissedIDs.contains(id) { dismissedIDs.insert(id) }
        if activeDewdrop?.dismissID == id {
            clearDewdrop()
        }
        if activeAfterglow?.id == id {
            clearAfterglow()
        }
        if id.hasPrefix("voice-recap:") {
            VoiceCallRuntimeRegistry.shared.clearRecapCandidate(id: id)
        }
    }

    func noteUserSentMessage() {
        clearDewdrop()
        clearAfterglow()
        latestTurnArtifact = nil
        isLatestTurnArtifactOffscreen = false
    }

    func noteUserTypingChanged(isTyping: Bool) {
        if isTyping {
            clearDewdrop()
            clearAfterglow()
        }
    }

    func recordLatestTurnArtifact(_ artifact: ChatTopBarOffscreenArtifact?) {
        if latestTurnArtifact != artifact {
            latestTurnArtifact = artifact
        }
        let offBottom = pendingViewportScrolledOffBottom ?? isViewportScrolledOffBottom
        updateArtifactOffscreen(offBottom && artifact != nil)
    }

    /// Coalesces scroll-off-bottom transitions onto the next main-queue turn (matching
    /// `ChatScrollToBottomState.setVisibleDeferred`) so `onScrollGeometryChange` never
    /// synchronously mutates `@Observable` state during a ScrollView layout pass.
    func updateViewportScrolledOffBottom(_ offBottom: Bool) {
        pendingViewportScrolledOffBottom = offBottom
        let targetArtifactOffscreen = offBottom && latestTurnArtifact != nil
        guard offBottom != isViewportScrolledOffBottom
            || targetArtifactOffscreen != isLatestTurnArtifactOffscreen else {
            return
        }
        guard !isViewportUpdateScheduled else { return }
        isViewportUpdateScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isViewportUpdateScheduled = false
            guard let target = self.pendingViewportScrolledOffBottom else { return }
            self.pendingViewportScrolledOffBottom = nil
            if self.isViewportScrolledOffBottom != target {
                self.isViewportScrolledOffBottom = target
            }
            let artifactOffscreen = target && self.latestTurnArtifact != nil
            if self.isLatestTurnArtifactOffscreen != artifactOffscreen {
                self.isLatestTurnArtifactOffscreen = artifactOffscreen
            }
        }
    }

    func updateViewportScrolledOffBottomImmediately(_ offBottom: Bool) {
        pendingViewportScrolledOffBottom = nil
        if isViewportScrolledOffBottom != offBottom {
            isViewportScrolledOffBottom = offBottom
        }
        let artifactOffscreen = offBottom && latestTurnArtifact != nil
        if isLatestTurnArtifactOffscreen != artifactOffscreen {
            isLatestTurnArtifactOffscreen = artifactOffscreen
        }
    }

    func updateArtifactOffscreen(_ offscreen: Bool) {
        if isLatestTurnArtifactOffscreen != offscreen {
            isLatestTurnArtifactOffscreen = offscreen
        }
    }

    func markFailureRetried(_ failureID: String) {
        retriedFailureIDs.insert(failureID)
    }

    /// Pure deterministic classification for L1 Retry (`auth` / `429` / `network`).
    static func recoverableFailureReason(from text: String) -> String? {
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return nil }
        if lower.contains("429") || lower.contains("rate limit") || lower.contains("too many requests")
            || lower.contains("quota") || lower.contains("限流") || lower.contains("频率") {
            return "触发限流，可切换备选模型重试"
        }
        if lower.contains("401") || lower.contains("403") || lower.contains("unauthorized")
            || lower.contains("invalid api key") || lower.contains("authentication")
            || lower.contains("鉴权") || lower.contains("密钥") || lower.contains("token 已过期") {
            return "认证异常，可切换备选模型重试"
        }
        if lower.contains("network") || lower.contains("timed out") || lower.contains("timeout")
            || lower.contains("connection") || lower.contains("offline")
            || lower.contains("502") || lower.contains("503") || lower.contains("504")
            || lower.contains("网络") || lower.contains("超时") || lower.contains("连接中断") {
            return "网络波动，可换备选模型重试"
        }
        return nil
    }

    /// Pure builder for the highest-priority L2 Cross-Device Continuity candidate.
    static func resolveContinuityCandidate(
        handoffs: [IOSHandoffItem],
        checkpoints: [IOSDeviceSessionCheckpoint],
        relays: [IOSRelayItemMetadata],
        capabilities: [IOSPairedDeviceCapabilitiesSnapshot],
        dismissedIDs: Set<String>,
        now: Date = .now
    ) -> ChatTopBarContinuityCandidate? {
        let nowMs = Int64(now.timeIntervalSince1970 * 1_000)
        func supportsScreen(deviceId: String, platform: String) -> Bool {
            if let cap = capabilities.first(where: { $0.deviceId == deviceId && $0.live }) {
                return cap.tools.contains("screen.snapshot") || cap.tools.contains("android_virtual_screen_screenshot")
            }
            let lower = platform.lowercased()
            return lower == "android" || lower == "macos"
        }

        if let handoff = handoffs.first(where: { $0.expiresAtMs > nowMs && !dismissedIDs.contains("handoff:\($0.id)") }) {
            let continuity = handoff.continuity
            let topic = (handoff.title ?? continuity?.topicTitle)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let happened = (continuity?.whatJustHappened.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
                ? continuity!.whatJustHappened
                : handoff.summary
            return ChatTopBarContinuityCandidate(
                id: "handoff:\(handoff.id)",
                sourceDeviceId: handoff.sourceDeviceId,
                sourceDeviceName: handoff.sourceDeviceName.isEmpty ? "另一台设备" : handoff.sourceDeviceName,
                sourcePlatform: handoff.sourcePlatform,
                title: (topic?.isEmpty == false ? topic! : "对话接力"),
                whatJustHappened: happened,
                artifactCount: continuity?.artifactRefs.count ?? 0,
                memoryCount: continuity?.workingMemories.count ?? 0,
                toolCount: continuity?.toolSummaries.count ?? 0,
                isRemoteRunning: continuity?.activeTaskStatus?.lowercased() == "running",
                supportsRemoteScreen: supportsScreen(deviceId: handoff.sourceDeviceId, platform: handoff.sourcePlatform),
                source: .handoff(handoff)
            )
        }

        let minCheckpointMs = nowMs - Int64(checkpointFreshnessSeconds * 1_000)
        if let cp = checkpoints.first(where: {
            $0.expiresAtMs > nowMs && $0.updatedAtMs >= minCheckpointMs
                && !dismissedIDs.contains("checkpoint:\($0.deviceId):\($0.updatedAtMs)")
        }) {
            let continuity = cp.continuity
            return ChatTopBarContinuityCandidate(
                id: "checkpoint:\(cp.deviceId):\(cp.updatedAtMs)",
                sourceDeviceId: cp.deviceId,
                sourceDeviceName: cp.deviceName.isEmpty ? "另一台设备" : cp.deviceName,
                sourcePlatform: cp.platform,
                title: cp.resolvedTitle,
                whatJustHappened: cp.resolvedWhatJustHappened,
                artifactCount: continuity?.artifactRefs.count ?? 0,
                memoryCount: continuity?.workingMemories.count ?? 0,
                toolCount: continuity?.toolSummaries.count ?? 0,
                isRemoteRunning: cp.isRunningTask,
                supportsRemoteScreen: supportsScreen(deviceId: cp.deviceId, platform: cp.platform),
                source: .checkpoint(cp)
            )
        }

        if let relay = relays.first(where: {
            $0.expiresAtMs > nowMs && !dismissedIDs.contains("relay:\($0.id)") &&
                !CrossDeviceScreenRelay.isCapture(id: $0.id, mimeType: $0.mimeType, filename: $0.filename, textPreview: $0.textPreview)
        }) {
            return ChatTopBarContinuityCandidate(
                id: "relay:\(relay.id)",
                sourceDeviceId: relay.sourceDeviceId,
                sourceDeviceName: relay.sourceDeviceName.isEmpty ? "另一台设备" : relay.sourceDeviceName,
                sourcePlatform: relay.sourcePlatform,
                title: relay.filename ?? (relay.kind == "clipboard" ? "来自他端的剪贴板" : "跨端文件"),
                whatJustHappened: relay.textPreview ?? "收到来自 \(relay.sourceDeviceName) 的跨端内容，点此查看并接续。",
                artifactCount: 1,
                memoryCount: 0,
                toolCount: 0,
                isRemoteRunning: false,
                supportsRemoteScreen: supportsScreen(deviceId: relay.sourceDeviceId, platform: relay.sourcePlatform),
                source: .relay(relay)
            )
        }
        return nil
    }

    /// Pure builder for L2 Amber Whisper (proactive.whisper / background completed task / >20s voice call recap).
    static func resolveWhisperCandidate(
        proactiveWhispers: [IOSProactiveWhisperEvent],
        notices: [ConversationActivityNotice],
        voiceRecap: VoiceCallRecapCandidate?,
        dismissedIDs: Set<String>
    ) -> ChatTopBarWhisperCandidate? {
        if let whisper = proactiveWhispers.first(where: { !dismissedIDs.contains("whisper:\($0.signalId)") }) {
            return ChatTopBarWhisperCandidate(
                id: "whisper:\(whisper.signalId)",
                title: whisper.title,
                summary: whisper.summary,
                sourceLabel: whisper.sourceLabel ?? "Amber 悄悄话",
                source: .proactive(whisper)
            )
        }
        if let completed = notices.first(where: {
            $0.kind == .completed && !dismissedIDs.contains("whisper:notice:\($0.conversationId)")
        }) {
            return ChatTopBarWhisperCandidate(
                id: "whisper:notice:\(completed.conversationId)",
                title: completed.title,
                summary: completed.preview ?? "后台任务已完成，点击可展开聊或记为待办。",
                sourceLabel: "后台已完成",
                source: .backgroundNotice(completed)
            )
        }
        if let voiceRecap, voiceRecap.durationSeconds > 20, !dismissedIDs.contains(voiceRecap.id) {
            let mins = voiceRecap.durationSeconds / 60
            let secs = voiceRecap.durationSeconds % 60
            let durationText = mins > 0 ? "\(mins) 分 \(secs) 秒" : "\(secs) 秒"
            return ChatTopBarWhisperCandidate(
                id: voiceRecap.id,
                title: "整理刚才的语音通话纪要",
                summary: "刚才通话持续了 \(durationText)，需要我顺手提炼要点与待办吗？",
                sourceLabel: "语音通话结束",
                source: .voiceCallRecap(
                    id: voiceRecap.id,
                    durationSeconds: voiceRecap.durationSeconds,
                    conversationId: voiceRecap.conversationId
                )
            )
        }
        return nil
    }

    // MARK: - Local Zero-LLM Dewdrop Intent Classification

    /// Classifies pasted clipboard content locally in milliseconds (zero LLM calls).
    /// Only called AFTER the user taps the dewdrop button.
    static func classifyClipboardText(_ text: String, hintedIsURL: Bool = false) -> ChatTopBarDewdropIntent {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .generalText }

        if hintedIsURL || isLikelySingleURL(trimmed) {
            return .url
        }

        if isLikelyCodeOrError(trimmed) {
            return .codeOrError
        }

        if isLikelyScheduleText(trimmed) {
            return .schedule
        }

        if isLikelyForeignPassage(trimmed) {
            return .foreignText
        }

        return .generalText
    }

    static func makeClipboardDewdropCard(
        dismissID: String,
        strings: [String],
        hintedIsURL: Bool
    ) -> ChatTopBarDewdropCardContent? {
        let raw = strings
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        guard !raw.isEmpty else { return nil }
        let intent = classifyClipboardText(raw, hintedIsURL: hintedIsURL)
        return ChatTopBarDewdropCardContent(
            dismissID: dismissID,
            intent: intent,
            previewText: compactSingleLinePreview(raw, limit: 88),
            rawText: raw,
            screenshotDataUrl: nil,
            screenshotPreviewData: nil
        )
    }

    static func makeScreenshotDewdropCard(
        dismissID: String,
        dataUrl: String,
        previewData: Data
    ) -> ChatTopBarDewdropCardContent {
        ChatTopBarDewdropCardContent(
            dismissID: dismissID,
            intent: .screenshot,
            previewText: "刚截好的屏幕画面，可直接提炼重点或发到对话里聊。",
            rawText: nil,
            screenshotDataUrl: dataUrl,
            screenshotPreviewData: previewData
        )
    }

    private static func isLikelySingleURL(_ trimmed: String) -> Bool {
        guard !trimmed.contains(where: \.isNewline),
              !trimmed.contains(" ") else {
            return false
        }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://") else {
            return false
        }
        guard let url = URL(string: trimmed), let host = url.host, !host.isEmpty else {
            return false
        }
        return true
    }

    private static func isLikelyCodeOrError(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        let strongErrorMarkers = [
            "traceback (most recent call last)",
            "fatal error:",
            "uncaught ",
            "nullpointerexception",
            "assertionerror",
            "typeerror:",
            "syntaxerror:",
            "referenceerror:",
            "valueerror:",
            "keyerror:",
            "exc_bad_access",
            "sigabrt",
            "sigsegv",
            "stack trace",
            "panic:",
            "exit code ",
            "failed with status",
            "error:",
            "exception in thread",
            "nsinvalidargumentexception",
            "undefined is not"
        ]
        if strongErrorMarkers.contains(where: { lower.contains($0) }) {
            return true
        }
        if trimmed.contains("```") {
            return true
        }
        if trimmed.range(of: #"(?m)^\s*at\s+\S+\([^)]+:\d+\)"#, options: .regularExpression) != nil {
            return true
        }
        if trimmed.range(of: #"File\s+"[^"]+",\s+line\s+\d+"#, options: .regularExpression) != nil {
            return true
        }
        let codeTokens = [
            "func ", "class ", "struct ", "enum ", "import ", "const ", "let ", "var ",
            "def ", "return ", "async ", "await ", "=>", "->", "();", "{\n", "}\n"
        ]
        let codeHits = codeTokens.reduce(0) { partial, token in
            partial + (trimmed.contains(token) ? 1 : 0)
        }
        return codeHits >= 2
    }

    private static func isLikelyScheduleText(_ trimmed: String) -> Bool {
        let lower = trimmed.lowercased()
        let hasClockTime = trimmed.range(
            of: #"\b([01]?\d|2[0-3]):[0-5]\d\b|\d{1,2}\s*点(半|\d{1,2}\s*分)?|\b\d{1,2}\s*(am|pm)\b"#,
            options: [.regularExpression, .caseInsensitive]
        ) != nil
        let hasCalendarDate = trimmed.range(
            of: #"\d{4}[-/年]\d{1,2}[-/月]\d{1,2}|\d{1,2}\s*月\s*\d{1,2}\s*[日号]"#,
            options: .regularExpression
        ) != nil
        let relativeDayMarkers = [
            "明天", "后天", "今晚", "明早", "今早", "下周", "本周", "这周",
            "周一", "周二", "周三", "周四", "周五", "周六", "周日", "周天",
            "星期一", "星期二", "星期三", "星期四", "星期五", "星期六", "星期日", "星期天",
            "tomorrow", "tonight", "next week", "next monday", "next tuesday",
            "next wednesday", "next thursday", "next friday"
        ]
        let hasRelativeDay = relativeDayMarkers.contains(where: { lower.contains($0) })
        let scheduleEventMarkers = [
            "开会", "会议", "碰头", "对齐", "评审", "面试", "提醒", "日程", "预约",
            "截止", "ddl", "deadline", "航班", "高铁", "聚餐", "约一下", "约了",
            "meeting", "sync", "standup", "schedule", "appointment", "calendar"
        ]
        let hasEventCue = scheduleEventMarkers.contains(where: { lower.contains($0) })

        if hasClockTime && (hasCalendarDate || hasRelativeDay || hasEventCue) {
            return true
        }
        if hasCalendarDate && hasEventCue {
            return true
        }
        if hasRelativeDay && hasEventCue {
            return true
        }
        return false
    }

    private static func isLikelyForeignPassage(_ trimmed: String) -> Bool {
        var hanCount = 0
        var latinCount = 0
        var nonHanForeignCount = 0
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                hanCount += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) || (0x00C0...0x024F).contains(v) {
                latinCount += 1
            } else if (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0x0400...0x04FF).contains(v) {
                nonHanForeignCount += 1
            }
        }
        if nonHanForeignCount >= 8 && nonHanForeignCount > hanCount {
            return true
        }
        let totalLetters = hanCount + latinCount + nonHanForeignCount
        guard latinCount >= 24, totalLetters > 0 else { return false }
        let latinRatio = Double(latinCount) / Double(totalLetters)
        let wordCount = trimmed.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).count
        return latinRatio >= 0.72 && wordCount >= 4
    }

    // MARK: - Conversation Afterglow Detector (Local Zero-LLM)

    /// Evaluates whether the just-finished local turn is high-information enough to offer afterglow capture.
    static func makeAfterglowCandidate(from messages: [UIMessage]) -> ChatTopBarAfterglowCandidate? {
        guard !messages.isEmpty else { return nil }
        let lastUserIdx = messages.lastIndex { msg in
            msg.role == MessageRole.user
                && !ChatMessageProjector.isSubAgentResult(msg)
                && IosMailboxMessageBridge.shared.kind(message: msg) == nil
        }
        let tailMessages: [UIMessage] = if let lastUserIdx {
            Array(messages[lastUserIdx...])
        } else {
            Array(messages.suffix(4))
        }

        // Check for subagent return card or completed subagent report tool call in the latest turn.
        if let subAgentMsg = tailMessages.last(where: { isSubAgentReportMessage($0) }) {
            let msgID = ChatMessageProjector.messageId(for: subAgentMsg)
            let rawText = subAgentReportSummaryText(from: subAgentMsg)
            let summary = compactSingleLinePreview(rawText, limit: 54)
            return ChatTopBarAfterglowCandidate(
                id: "afterglow:\(msgID)",
                messageID: msgID,
                previewSummary: summary.isEmpty ? "刚收到子代理归队报告，要顺手提炼待办或记入记忆吗？" : summary,
                isSubAgentReport: true
            )
        }

        // Check latest non-error assistant reply in the latest turn.
        guard let lastAssistant = tailMessages.last(where: {
            $0.role == MessageRole.assistant && !ChatViewModel.isLocalGenerationError($0)
        }) else {
            return nil
        }
        let text = lastAssistant.toText().trimmingCharacters(in: .whitespacesAndNewlines)
        guard isHighInformationReplyText(text) else { return nil }
        let msgID = ChatMessageProjector.messageId(for: lastAssistant)
        let summary = compactSingleLinePreview(text, limit: 54)
        return ChatTopBarAfterglowCandidate(
            id: "afterglow:\(msgID)",
            messageID: msgID,
            previewSummary: summary.isEmpty ? "这段回复信息量比较高，可以顺手收一下。" : summary,
            isSubAgentReport: false
        )
    }

    static func isHighInformationReplyText(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 140 else { return false }

        let lines = trimmed
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }

        let structuredLineCount = lines.reduce(0) { count, line in
            let isBullet = line.hasPrefix("- ")
                || line.hasPrefix("* ")
                || line.hasPrefix("• ")
                || line.hasPrefix("· ")
                || line.range(of: #"^(\d+[\.、\)]|[①②③④⑤⑥⑦⑧⑨⑩])"#, options: .regularExpression) != nil
            return count + (isBullet ? 1 : 0)
        }
        if structuredLineCount >= 3 {
            return true
        }

        let hasHeadingOrTable = lines.contains { line in
            line.hasPrefix("## ") || line.hasPrefix("### ") || line.contains("| ---") || line.contains("|---")
        }
        if hasHeadingOrTable && trimmed.count >= 160 {
            return true
        }

        let highInfoKeywords = [
            "对比", "优缺点", "优点", "缺点", "方案", "建议", "步骤",
            "结论", "要点", "清单", "排期", "行动项", "待办", "总结"
        ]
        let keywordHits = highInfoKeywords.reduce(0) { count, kw in
            count + (trimmed.contains(kw) ? 1 : 0)
        }
        if keywordHits >= 2 && lines.count >= 3 && trimmed.count >= 160 {
            return true
        }

        return trimmed.count >= 320 && lines.count >= 3
    }

    private static func isSubAgentReportMessage(_ message: UIMessage) -> Bool {
        if ChatMessageProjector.isSubAgentResult(message) {
            return true
        }
        for part in message.parts {
            guard let tool = part as? UIMessagePart.Tool else { continue }
            if (tool.toolName == "subagent_report" || tool.toolName == "subagent_dispatch"),
               !tool.output.isEmpty,
               ChatToolOutputFormatter.failureReason(from: tool.output) == nil {
                return true
            }
        }
        return false
    }

    private static func subAgentReportSummaryText(from message: UIMessage) -> String {
        let textParts = message.parts.compactMap { $0 as? UIMessagePart.Text }
        let projected = textParts
            .map { IOSSubAgentOutputProjection.userFacingMailboxDisplayText(part: $0) }
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: " ")
        if !projected.isEmpty { return projected }
        return message.toText()
    }

    // MARK: - Humanized Whisper & Continuity Copy Helpers

    /// Generates a natural human continuation phrase for the whisper floating card (no robotic template prefixes).
    static func whisperContinuationPrefill(for candidate: ChatTopBarWhisperCandidate) -> String {
        let cleanTitle = candidate.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！？!?.：:"))
        let shortTitle = String(cleanTitle.prefix(26))
        switch candidate.source {
        case .proactive:
            if shortTitle.isEmpty {
                return "刚想说的那件事，展开跟我聊聊？"
            }
            return "关于「\(shortTitle)」，具体跟我说说？"
        case .voiceCallRecap:
            return "把刚才电话里聊到的重点帮我理一下，顺便列几条待办。"
        case .backgroundNotice:
            if shortTitle.isEmpty {
                return "刚跑完的那个结果，帮我划一下重点。"
            }
            return "刚跑完的「\(shortTitle)」，帮我划一下重点。"
        }
    }

    /// Generates a single natural human sentence for cross-device continuity without engineering count pills.
    static func continuityHumanSentence(for candidate: ChatTopBarContinuityCandidate) -> String {
        let rawDevice = candidate.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = rawDevice.isEmpty ? "另一台设备" : rawDevice
        let rawTopic = candidate.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let topic = rawTopic.isEmpty ? "刚才那段对话" : String(rawTopic.prefix(24))

        if candidate.isRemoteRunning {
            return "刚在 \(device) 上还在处理「\(topic)」，要接着在手机上看吗？"
        }
        if case let .relay(relay) = candidate.source {
            if relay.kind == "clipboard" {
                return "刚在 \(device) 上复制了一段内容，要直接接着用吗？"
            }
            return "刚在 \(device) 上发来「\(topic)」，要在手机上接着看吗？"
        }
        return "刚在 \(device) 上聊到一半的「\(topic)」，接着在手机上聊？"
    }

    static func compactSingleLinePreview(_ raw: String, limit: Int) -> String {
        let cleaned = raw
            .replacingOccurrences(of: #"(?m)^#{1,6}\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard cleaned.count > limit else { return cleaned }
        return String(cleaned.prefix(max(1, limit - 1))) + "…"
    }

    /// Loads the latest recent screenshot image from Photos if permission is already granted (zero unexpected prompt).
    static func fetchLatestScreenshotImageIfAuthorized() async -> (dataUrl: String, previewData: Data)? {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard status == .authorized || status == .limited else { return nil }
        return await withCheckedContinuation { continuation in
            let options = PHFetchOptions()
            options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]
            let earliest = Date().addingTimeInterval(-dewdropTTLSeconds - 1)
            options.predicate = NSPredicate(format: "(mediaSubtype & %d) != 0 AND creationDate >= %@",
                                            PHAssetMediaSubtype.photoScreenshot.rawValue, earliest as NSDate)
            options.fetchLimit = 1
            let result = PHAsset.fetchAssets(with: .image, options: options)
            guard let asset = result.firstObject else {
                continuation.resume(returning: nil)
                return
            }
            let reqOptions = PHImageRequestOptions()
            reqOptions.deliveryMode = .highQualityFormat
            reqOptions.isNetworkAccessAllowed = true
            reqOptions.isSynchronous = false
            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: reqOptions) { data, _, _, _ in
                guard let data, let image = UIImage(data: data),
                      let jpeg = image.jpegData(compressionQuality: 0.82) else {
                    continuation.resume(returning: nil)
                    return
                }
                let dataUrl = "data:image/jpeg;base64,\(jpeg.base64EncodedString())"
                continuation.resume(returning: (dataUrl, jpeg))
            }
        }
    }
}
