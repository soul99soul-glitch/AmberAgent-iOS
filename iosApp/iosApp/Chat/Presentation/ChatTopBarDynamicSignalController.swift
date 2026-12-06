import Foundation
import Observation
import Photos
import UIKit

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
        case .clipboard:
            return "doc.on.clipboard"
        }
    }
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
    // L2: 15-20s Foreground Dewdrop
    var dewdrop: ChatTopBarDewdropKind? = nil
    var isUserTyping: Bool = false
    // L2: Amber Whisper
    var whisperCandidate: ChatTopBarWhisperCandidate? = nil
    // L3: Offscreen High-Value Artifact
    var offscreenArtifact: ChatTopBarOffscreenArtifact? = nil
}

// MARK: - Signal Controller (Low-Overhead Leaf Owner)

@MainActor
@Observable
final class ChatTopBarDynamicSignalController {
    var activeDewdrop: ChatTopBarDewdropKind? = nil
    var dismissedIDs: Set<String> = []
    var retriedFailureIDs: Set<String> = []
    var latestTurnArtifact: ChatTopBarOffscreenArtifact? = nil
    var isLatestTurnArtifactOffscreen: Bool = false
    var isViewportScrolledOffBottom: Bool = false

    @ObservationIgnored private var dewdropExpiryTask: Task<Void, Never>?
    @ObservationIgnored private var lastObservedPasteboardChangeCount = 0
    @ObservationIgnored private var hasBeenBackgrounded: Bool = false
    @ObservationIgnored private var screenshotObserver: NSObjectProtocol?
    @ObservationIgnored private var pendingViewportScrolledOffBottom: Bool?
    @ObservationIgnored private var isViewportUpdateScheduled = false

    static let dewdropTTLSeconds: TimeInterval = 18.0
    static let checkpointFreshnessSeconds: TimeInterval = 180.0

    func startObservingScreenshots() {
        guard screenshotObserver == nil else { return }
        screenshotObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.userDidTakeScreenshotNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.armScreenshotDewdrop()
            }
        }
    }

    func stopObservingScreenshots() {
        if let observer = screenshotObserver {
            NotificationCenter.default.removeObserver(observer)
            screenshotObserver = nil
        }
        clearDewdrop()
    }

    func noteEnteredBackground() {
        hasBeenBackgrounded = true
        lastObservedPasteboardChangeCount = UIPasteboard.general.changeCount
    }

    /// Checks non-prompting pasteboard metadata on foreground return so iOS never triggers a paste permission banner.
    func noteReturnedToForeground(isUserTyping: Bool) {
        guard hasBeenBackgrounded else { return }
        hasBeenBackgrounded = false
        let currentCount = UIPasteboard.general.changeCount
        guard currentCount != lastObservedPasteboardChangeCount else { return }
        lastObservedPasteboardChangeCount = currentCount
        guard !isUserTyping else { return }
        let pb = UIPasteboard.general
        let hasURL = pb.hasURLs
        let hasString = pb.hasStrings
        guard hasURL || hasString else { return }
        armDewdrop(.clipboard(changeCount: currentCount, isURL: hasURL))
    }

    func armScreenshotDewdrop(id: String = UUID().uuidString.lowercased()) {
        armDewdrop(.screenshot(id: id))
    }

    func armDewdrop(_ kind: ChatTopBarDewdropKind, ttlSeconds: TimeInterval = dewdropTTLSeconds) {
        guard !dismissedIDs.contains(kind.dismissID) else { return }
        activeDewdrop = kind
        dewdropExpiryTask?.cancel()
        dewdropExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(max(1, ttlSeconds)))
            guard let self, !Task.isCancelled, self.activeDewdrop == kind else { return }
            self.activeDewdrop = nil
        }
    }

    func clearDewdrop() {
        dewdropExpiryTask?.cancel()
        dewdropExpiryTask = nil
        if activeDewdrop != nil {
            activeDewdrop = nil
        }
    }

    func dismiss(id: String) {
        dismissedIDs.insert(id)
        if activeDewdrop?.dismissID == id {
            clearDewdrop()
        }
        if id.hasPrefix("voice-recap:") {
            VoiceCallRuntimeRegistry.shared.clearRecapCandidate(id: id)
        }
    }

    func noteUserSentMessage() {
        clearDewdrop()
        latestTurnArtifact = nil
        isLatestTurnArtifactOffscreen = false
    }

    func noteUserTypingChanged(isTyping: Bool) {
        if isTyping {
            clearDewdrop()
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
