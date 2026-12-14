import ImageIO
import Observation
import SwiftUI
import UIKit

// MARK: - §6 Real-Time Remote Virtual Screen Preview State & Layout Policy

enum PeerScreenPreviewDockEdge: Equatable, Sendable {
    case leading
    case trailing
}

enum PeerScreenPreviewDisplayMode: Equatable, Sendable {
    case hidden
    case floating
    case expanded
    case collapsedCapsule
}

struct PeerScreenPreviewBinding: Equatable, Sendable {
    let conversationId: String
    let targetDeviceId: String
    let targetDeviceName: String
    let runId: String
    let invocationId: String
    var streamId: String
    var maxEdgePx: Int = 960
    var maxFps: Int = 10
}

/// Pure layout calculator for §6 mini-window, expanded view, and magnetic edge docking.
enum PeerScreenPreviewLayout {
    static let defaultMiniWidth: CGFloat = 144
    static let cornerRadius: CGFloat = 14
    static let safeEdgeMargin: CGFloat = 12
    static let topBarHeight: CGFloat = 44
    static let minTouchTarget: CGFloat = 44
    static let maxAvailableHeightFraction: CGFloat = 0.45
    static let defaultAspectRatio: CGFloat = 9.0 / 16.0 // portrait 9:16 preferred
    static let minReadableMiniWidth: CGFloat = 104
    static let minReadableMiniHeight: CGFloat = 120

    struct ComputedFrame: Equatable, Sendable {
        let size: CGSize
        let mustCollapse: Bool
    }

    /// Computes mini-window size respecting §6:
    /// - Default width 144 pt, aspect-fit matching frame ratio (default 9:16)
    /// - Total window height <= 45% of available height, scaling down proportionally when tight
    /// - Auto-collapses if remaining available rect cannot fit readable mini-window
    static func miniWindowSize(
        availableRect: CGRect,
        frameAspectRatio: CGFloat? = nil
    ) -> ComputedFrame {
        let ratio = clampedAspectRatio(frameAspectRatio)
        let maxW = max(0, availableRect.width - safeEdgeMargin * 2)
        let maxH = max(0, availableRect.height * maxAvailableHeightFraction)
        guard maxW >= minReadableMiniWidth, maxH >= minReadableMiniHeight else {
            return ComputedFrame(size: .zero, mustCollapse: true)
        }
        var width = min(defaultMiniWidth, maxW)
        var imageHeight = width / ratio
        var totalHeight = topBarHeight + imageHeight
        if totalHeight > maxH {
            let maxImageHeight = max(40, maxH - topBarHeight)
            imageHeight = maxImageHeight
            width = min(width, imageHeight * ratio)
            totalHeight = topBarHeight + imageHeight
        }
        if width < minReadableMiniWidth || totalHeight < minReadableMiniHeight {
            return ComputedFrame(size: .zero, mustCollapse: true)
        }
        return ComputedFrame(size: CGSize(width: floor(width), height: floor(totalHeight)), mustCollapse: false)
    }

    /// Computes expanded view size proportionally inside the same available rect (§6).
    static func expandedWindowSize(
        availableRect: CGRect,
        frameAspectRatio: CGFloat? = nil
    ) -> CGSize {
        let ratio = clampedAspectRatio(frameAspectRatio)
        let maxW = max(minReadableMiniWidth, availableRect.width - safeEdgeMargin * 2)
        let maxH = max(minReadableMiniHeight, availableRect.height - safeEdgeMargin * 2)
        let maxImageH = max(60, maxH - topBarHeight)
        var width = maxW
        var imageH = width / ratio
        if imageH > maxImageH {
            imageH = maxImageH
            width = min(maxW, imageH * ratio)
        }
        return CGSize(width: floor(width), height: floor(topBarHeight + imageH))
    }

    /// Snaps dragged origin to nearest left/right edge with 12 pt margin, clamped vertically inside `availableRect`.
    static func snappedOrigin(
        proposedCenter: CGPoint,
        windowSize: CGSize,
        availableRect: CGRect
    ) -> (origin: CGPoint, edge: PeerScreenPreviewDockEdge) {
        let midX = availableRect.midX
        let edge: PeerScreenPreviewDockEdge = proposedCenter.x < midX ? .leading : .trailing
        let x: CGFloat = edge == .leading
            ? availableRect.minX + safeEdgeMargin
            : max(availableRect.minX + safeEdgeMargin, availableRect.maxX - safeEdgeMargin - windowSize.width)
        let minY = availableRect.minY + safeEdgeMargin
        let maxY = max(minY, availableRect.maxY - safeEdgeMargin - windowSize.height)
        let y = min(max(proposedCenter.y - windowSize.height / 2, minY), maxY)
        return (CGPoint(x: x, y: y), edge)
    }

    private static func clampedAspectRatio(_ value: CGFloat?) -> CGFloat {
        guard let value, value.isFinite, value > 0.25, value < 4.0 else {
            return defaultAspectRatio
        }
        return value
    }
}

// MARK: - §6 High-Frequency Frame Store (Observed ONLY by the Image Canvas Subview)

/// Isolated frame container so decoding & updating frames NEVER invalidates root `ChatView` body (§6 & iosApp/AGENTS.md).
@MainActor
@Observable
final class PeerScreenPreviewFrameBuffer {
    private(set) var latestImage: UIImage?
    private(set) var latestSeq: UInt32 = 0
    private(set) var aspectRatio: CGFloat = PeerScreenPreviewLayout.defaultAspectRatio

    func applyDecodedFrame(image: UIImage, seq: UInt32, width: Int, height: Int) {
        guard seq > latestSeq else { return }
        latestImage = image
        latestSeq = seq
        if width > 0 && height > 0 {
            let ratio = CGFloat(width) / CGFloat(height)
            if abs(ratio - aspectRatio) > 0.01 {
                aspectRatio = ratio
            }
        }
    }

    func clear() {
        latestImage = nil
        latestSeq = 0
    }
}

// MARK: - §6 Preview Session Controller

@MainActor
@Observable
final class PeerScreenPreviewController {
    typealias SendControlFrame = @Sendable (_ peerDeviceId: String, _ frame: PeerDirectTextFrame) async -> Void
    typealias SendStopRunCommand = @Sendable (_ targetDeviceId: String, _ runId: String, _ conversationId: String) async -> Bool

    private(set) var binding: PeerScreenPreviewBinding?
    private(set) var displayMode: PeerScreenPreviewDisplayMode = .hidden
    private(set) var hasReceivedFirstFrame = false
    private(set) var isStopping = false
    private(set) var stopFailureMessage: String?
    private(set) var userCollapsed = false

    @ObservationIgnored let frameBuffer = PeerScreenPreviewFrameBuffer()
    private var currentConversationId: String?
    private var isChatTabVisible: Bool = true
    private var isAppForeground: Bool = true
    private var isOccluded: Bool = false
    @ObservationIgnored private var subscribedStreamId: String?
    @ObservationIgnored private var decodeInFlight = false
    @ObservationIgnored private var pendingFrame: (streamId: String, seq: UInt32, width: UInt16, height: UInt16, data: Data)?
    @ObservationIgnored private var sendControlFrame: SendControlFrame?
    @ObservationIgnored private var sendStopRunCommand: SendStopRunCommand?
    @ObservationIgnored private var isPeerReadyWithScreen: (@Sendable (String) async -> Bool)?

    var isVisible: Bool {
        guard let binding, canObserveNow(for: binding) else { return false }
        return displayMode != .hidden && (hasReceivedFirstFrame || displayMode == .collapsedCapsule || stopFailureMessage != nil)
    }

    func configureHandlers(
        sendControlFrame: @escaping SendControlFrame,
        sendStopRunCommand: @escaping SendStopRunCommand,
        isPeerReadyWithScreen: @escaping @Sendable (String) async -> Bool
    ) {
        self.sendControlFrame = sendControlFrame
        self.sendStopRunCommand = sendStopRunCommand
        self.isPeerReadyWithScreen = isPeerReadyWithScreen
    }

    /// Attaches a remote virtual screen run discovered via `rpc.progress(stage: "running", runId:)` or completed result (§6).
    func attachRemoteRun(
        conversationId: String,
        targetDeviceId: String,
        targetDeviceName: String,
        runId: String,
        invocationId: String,
        peerSupportsScreen: Bool
    ) async {
        guard peerSupportsScreen, !runId.isEmpty, !conversationId.isEmpty else { return }

        // If same run is already bound, update invocationId cleanly without tearing down live view
        if var existing = binding,
           existing.conversationId == conversationId,
           existing.targetDeviceId == targetDeviceId,
           existing.runId == runId {
            existing = PeerScreenPreviewBinding(
                conversationId: conversationId,
                targetDeviceId: targetDeviceId,
                targetDeviceName: targetDeviceName,
                runId: runId,
                invocationId: invocationId,
                streamId: existing.streamId,
                maxEdgePx: existing.maxEdgePx,
                maxFps: existing.maxFps
            )
            binding = existing
            return
        }

        // Unsubscribe any prior run cleanly
        if let old = binding, subscribedStreamId == old.streamId {
            Task { await sendUnsubscribe(binding: old, reason: .hidden) }
        }
        displayMode = .hidden
        frameBuffer.clear()
        pendingFrame = nil
        hasReceivedFirstFrame = false
        stopFailureMessage = nil
        isStopping = false
        userCollapsed = false

        let newBinding = PeerScreenPreviewBinding(
            conversationId: conversationId,
            targetDeviceId: targetDeviceId,
            targetDeviceName: targetDeviceName,
            runId: runId,
            invocationId: invocationId,
            streamId: UUID().uuidString.lowercased()
        )
        binding = newBinding

        if canObserveNow(for: newBinding) {
            await sendSubscribe(binding: newBinding)
        }
    }

    /// Receives a binary `screen.frame` on the active connection.
    /// Decodes JPEG off MainActor, verifies positive dimensions & maxEdgePx, keeps ONLY the latest frame, and sends `screen.ack(seq)`.
    func handleInboundBinaryFrame(_ frame: PeerDirectBinaryFrame, fromPeer peerDeviceId: String) {
        guard frame.kind == .screenFrame,
              let active = binding,
              active.targetDeviceId == peerDeviceId,
              active.streamId == frame.id, subscribedStreamId == frame.id, !isStopping,
              canObserveNow(for: active),
              !userCollapsed else {
            return // Ignore stale frames from old stream/run (§4.3 & §6)
        }
        let maxEdge = active.maxEdgePx
        guard Int(frame.width) > 0, Int(frame.height) > 0,
              max(Int(frame.width), Int(frame.height)) <= maxEdge else {
            // Drop oversize frame and ack so sender adapts down
            sendAck(peerDeviceId: peerDeviceId, streamId: frame.id, seq: frame.seq)
            return
        }

        if decodeInFlight {
            // Keep ONLY the newest pending frame; ack the replaced older candidate so flow control never stalls
            if let dropped = pendingFrame {
                sendAck(peerDeviceId: peerDeviceId, streamId: dropped.streamId, seq: dropped.seq)
            }
            pendingFrame = (frame.id, frame.seq, frame.width, frame.height, frame.payload)
            return
        }

        startBackgroundDecode(
            peerDeviceId: peerDeviceId,
            streamId: frame.id,
            seq: frame.seq,
            declaredWidth: Int(frame.width),
            declaredHeight: Int(frame.height),
            maxEdgePx: maxEdge,
            jpegData: frame.payload
        )
    }

    func handleInboundUnsubscribe(_ frame: PeerDirectScreenUnsubscribeFrame, fromPeer peerDeviceId: String) {
        guard let active = binding,
              active.targetDeviceId == peerDeviceId,
              active.streamId == frame.streamId else {
            return // Ignore stale unsubscribe from old stream (§6)
        }
        subscribedStreamId = nil
        switch frame.reason {
        case .ended, .denied, .unavailable:
            clearAndRemoveBinding()
        case .hidden, .stop, .timeout:
            frameBuffer.clear()
            if displayMode == .floating || displayMode == .expanded {
                displayMode = .collapsedCapsule
            }
        }
    }

    func handlePeerDisconnected(_ peerDeviceId: String) {
        guard let active = binding, active.targetDeviceId == peerDeviceId else { return }
        frameBuffer.clear()
        pendingFrame = nil
        subscribedStreamId = nil
        // Hide live preview on disconnect (no cloud video fallback, §5.1); allow restore on reconnect if run still alive
        if displayMode == .floating || displayMode == .expanded {
            displayMode = .hidden
        }
    }

    func handlePeerReconnected(_ peerDeviceId: String, supportsScreen: Bool) async {
        guard supportsScreen, var active = binding, active.targetDeviceId == peerDeviceId else { return }
        guard canObserveNow(for: active), !userCollapsed, !isStopping, stopFailureMessage == nil else { return }
        // Re-subscribe with a fresh streamId (§4.3)
        active.streamId = UUID().uuidString.lowercased()
        binding = active
        frameBuffer.clear()
        hasReceivedFirstFrame = false
        await sendSubscribe(binding: active)
    }

    // MARK: - User Actions (§6)

    func collapseToCapsule() {
        guard let active = binding else { return }
        userCollapsed = true
        displayMode = .collapsedCapsule
        frameBuffer.clear()
        pendingFrame = nil
        Task { [weak self] in
            await self?.sendUnsubscribe(binding: active, reason: .hidden)
        }
    }

    func restoreFromCapsule() {
        guard var active = binding, !isStopping, canObserveNow(for: active) else { return }
        hasReceivedFirstFrame = false
        userCollapsed = false
        stopFailureMessage = nil
        active.streamId = UUID().uuidString.lowercased()
        binding = active
        displayMode = .floating
        Task { [weak self] in
            guard let self else { return }
            if let check = isPeerReadyWithScreen, !(await check(active.targetDeviceId)) {
                return
            }
            await self.sendSubscribe(binding: active)
        }
    }

    func toggleExpanded() {
        guard binding != nil else { return }
        if displayMode == .expanded {
            displayMode = .floating
        } else if displayMode == .floating {
            displayMode = .expanded
        }
    }

    /// §6 Stop: immediately stop local preview + send `screen.unsubscribe(stop)`,
    /// then issue ONE NEW `android_virtual_screen_run` with `{"action":"stop","runId":"<original>"}`.
    func stopRemoteControl() {
        guard let active = binding, !isStopping else { return }
        guard !active.runId.isEmpty else { return } // Never send generic stop without runId (§6)
        isStopping = true
        stopFailureMessage = nil
        frameBuffer.clear()
        pendingFrame = nil
        displayMode = .collapsedCapsule
        Task { [weak self] in
            guard let self else { return }
            await self.sendUnsubscribe(binding: active, reason: .stop)
            let stopped = await self.sendStopRunCommand?(active.targetDeviceId, active.runId, active.conversationId) ?? false
            guard self.binding?.streamId == active.streamId else { return }
            self.isStopping = false
            if stopped {
                self.clearAndRemoveBinding()
            } else {
                // §6: Keep recheck entry on failure
                self.stopFailureMessage = "画面已关闭，尚未确认对方停止"
                self.displayMode = .collapsedCapsule
            }
        }
    }

    func dismissStopFailureBanner() {
        clearAndRemoveBinding()
    }

    // MARK: - Visibility / Lifecycle Coordination (§6)

    func updateVisibility(
        conversationId: String?,
        isChatTabVisible: Bool,
        isAppForeground: Bool,
        isOccluded: Bool = false
    ) {
        self.currentConversationId = conversationId
        self.isChatTabVisible = isChatTabVisible
        self.isAppForeground = isAppForeground
        self.isOccluded = isOccluded

        guard var active = binding else { return }
        if !canObserveNow(for: active) {
            frameBuffer.clear()
            pendingFrame = nil
            if displayMode != .collapsedCapsule { displayMode = .hidden }
            if subscribedStreamId == active.streamId {
                subscribedStreamId = nil
                Task { [weak self, active] in
                    await self?.sendUnsubscribe(binding: active, reason: .hidden)
                }
            }
        } else if !userCollapsed && displayMode == .hidden && subscribedStreamId == nil {
            // Returning to original conversation while run is still alive & not collapsed: re-subscribe with new streamId (§6)
            active.streamId = UUID().uuidString.lowercased()
            binding = active
            hasReceivedFirstFrame = false
            Task { [weak self] in
                guard let self else { return }
                if let check = isPeerReadyWithScreen, !(await check(active.targetDeviceId)) {
                    return
                }
                await self.sendSubscribe(binding: active)
            }
        }
    }

    func clearAndRemoveBinding() {
        binding = nil
        subscribedStreamId = nil
        displayMode = .hidden
        hasReceivedFirstFrame = false
        isStopping = false
        stopFailureMessage = nil
        userCollapsed = false
        pendingFrame = nil
        frameBuffer.clear()
    }

    // MARK: - Private Helpers

    private func canObserveNow(for target: PeerScreenPreviewBinding) -> Bool {
        isAppForeground && isChatTabVisible && !isOccluded && currentConversationId == target.conversationId
    }

    private func sendSubscribe(binding: PeerScreenPreviewBinding) async {
        guard self.binding?.streamId == binding.streamId, canObserveNow(for: binding),
              !isStopping, !userCollapsed, subscribedStreamId != binding.streamId else { return }
        subscribedStreamId = binding.streamId
        let frame = PeerDirectScreenSubscribeFrame(
            streamId: binding.streamId,
            runId: binding.runId,
            invocationId: binding.invocationId,
            maxEdgePx: binding.maxEdgePx,
            maxFps: binding.maxFps
        )
        await sendControlFrame?(binding.targetDeviceId, .screenSubscribe(frame))
    }

    private func sendUnsubscribe(binding: PeerScreenPreviewBinding, reason: PeerDirectScreenUnsubscribeReason) async {
        if subscribedStreamId == binding.streamId { subscribedStreamId = nil }
        let frame = PeerDirectScreenUnsubscribeFrame(streamId: binding.streamId, reason: reason)
        await sendControlFrame?(binding.targetDeviceId, .screenUnsubscribe(frame))
    }

    private func sendAck(peerDeviceId: String, streamId: String, seq: UInt32) {
        Task { [weak self] in
            await self?.sendControlFrame?(peerDeviceId, .screenAck(PeerDirectScreenAckFrame(streamId: streamId, seq: seq)))
        }
    }

    private func startBackgroundDecode(
        peerDeviceId: String,
        streamId: String,
        seq: UInt32,
        declaredWidth: Int,
        declaredHeight: Int,
        maxEdgePx: Int,
        jpegData: Data
    ) {
        decodeInFlight = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let decoded: (UIImage, Int, Int)? = Self.decodeValidatedJPEG(
                jpegData,
                declaredWidth: declaredWidth,
                declaredHeight: declaredHeight,
                maxEdgePx: maxEdgePx
            )
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.decodeInFlight = false
                // Always ack after present or drop (§4.3)
                self.sendAck(peerDeviceId: peerDeviceId, streamId: streamId, seq: seq)

                if let (image, w, h) = decoded,
                   let active = self.binding,
                   active.streamId == streamId, self.subscribedStreamId == streamId, !self.isStopping,
                   self.canObserveNow(for: active),
                   !self.userCollapsed {
                    self.frameBuffer.applyDecodedFrame(image: image, seq: seq, width: w, height: h)
                    if !self.hasReceivedFirstFrame {
                        self.hasReceivedFirstFrame = true
                        if self.displayMode == .hidden {
                            self.displayMode = .floating
                        }
                    }
                }

                if let next = self.pendingFrame {
                    self.pendingFrame = nil
                    if let active = self.binding, active.streamId == next.streamId {
                        self.startBackgroundDecode(
                            peerDeviceId: active.targetDeviceId,
                            streamId: next.streamId,
                            seq: next.seq,
                            declaredWidth: Int(next.width),
                            declaredHeight: Int(next.height),
                            maxEdgePx: active.maxEdgePx,
                            jpegData: next.data
                        )
                    } else {
                        self.sendAck(peerDeviceId: peerDeviceId, streamId: next.streamId, seq: next.seq)
                    }
                }
            }
        }
    }

    nonisolated static func decodeValidatedJPEG(
        _ data: Data,
        declaredWidth: Int,
        declaredHeight: Int,
        maxEdgePx: Int
    ) -> (UIImage, Int, Int)? {
        guard !data.isEmpty, data.count <= PeerDirectWireLimits.maxScreenFramePayloadBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == "public.jpeg",
              CGImageSourceGetCount(source) >= 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0,
              w == declaredWidth, h == declaredHeight,
              max(w, h) <= maxEdgePx,
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return (UIImage(cgImage: cgImage), w, h)
    }
}

// MARK: - §6 SwiftUI Overlay Mounted in ChatView

/// Leaf image canvas that subscribes ONLY to `PeerScreenPreviewFrameBuffer` so per-frame updates
/// never trigger `ChatView` body invalidations (§6 & iosApp/AGENTS.md).
@MainActor
private struct PeerScreenPreviewFrameCanvas: View {
    let buffer: PeerScreenPreviewFrameBuffer

    var body: some View {
        Group {
            if let image = buffer.latestImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.92))
    }
}

@MainActor
struct PeerScreenPreviewOverlay: View {
    let controller: PeerScreenPreviewController
    let topExclusionHeight: CGFloat
    let bottomExclusionHeight: CGFloat

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dockEdge: PeerScreenPreviewDockEdge = .trailing
    @State private var dockedYFraction: CGFloat = 0.0
    @State private var dragTranslation: CGSize = .zero

    private var transitionAnimation: Animation {
        reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.22)
    }

    var body: some View {
        if controller.isVisible, let binding = controller.binding {
            GeometryReader { proxy in
                // GeometryReader inside ChatView's overlay is already inset by system safe areas,
                // keyboard, and the bottom safeAreaInset composer/activity bar (§6: never double-subtract).
                let availableRect = CGRect(
                    x: 0,
                    y: topExclusionHeight,
                    width: max(0, proxy.size.width),
                    height: max(0, proxy.size.height - topExclusionHeight - bottomExclusionHeight)
                )
                overlayContent(binding: binding, availableRect: availableRect)
            }
            .animation(transitionAnimation, value: controller.displayMode)
        }
    }

    @ViewBuilder
    private func overlayContent(binding: PeerScreenPreviewBinding, availableRect: CGRect) -> some View {
        let miniComputed = PeerScreenPreviewLayout.miniWindowSize(
            availableRect: availableRect,
            frameAspectRatio: controller.frameBuffer.aspectRatio
        )
        let effectiveMode: PeerScreenPreviewDisplayMode = {
            if controller.stopFailureMessage != nil { return .collapsedCapsule }
            if controller.displayMode == .floating && miniComputed.mustCollapse { return .collapsedCapsule }
            return controller.displayMode
        }()

        switch effectiveMode {
        case .hidden:
            EmptyView()

        case .collapsedCapsule:
            let capsuleSize = CGSize(width: controller.stopFailureMessage != nil ? min(320, max(0, availableRect.width - 24)) : 112, height: 44)
            let baseOrigin = anchoredOrigin(for: capsuleSize, in: availableRect)
            collapsedCapsuleView(binding: binding)
                .frame(width: capsuleSize.width)
                .gesture(dragGesture(windowSize: capsuleSize, availableRect: availableRect))
                .position(
                    x: baseOrigin.x + capsuleSize.width / 2 + dragTranslation.width,
                    y: baseOrigin.y + capsuleSize.height / 2 + dragTranslation.height
                )
                .transition(.opacity)

        case .floating:
            let size = miniComputed.size
            let baseOrigin = anchoredOrigin(for: size, in: availableRect)
            floatingWindowView(size: size, isExpanded: false, availableRect: availableRect)
                .position(
                    x: baseOrigin.x + size.width / 2 + dragTranslation.width,
                    y: baseOrigin.y + size.height / 2 + dragTranslation.height
                )
                .transition(.opacity)

        case .expanded:
            let size = PeerScreenPreviewLayout.expandedWindowSize(
                availableRect: availableRect,
                frameAspectRatio: controller.frameBuffer.aspectRatio
            )
            floatingWindowView(size: size, isExpanded: true, availableRect: availableRect)
                .position(x: availableRect.midX, y: availableRect.midY)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func floatingWindowView(size: CGSize, isExpanded: Bool, availableRect: CGRect) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Button {
                    controller.collapseToCapsule()
                } label: {
                    Image(systemName: "chevron.down.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground.opacity(0.85))
                        .frame(minWidth: PeerScreenPreviewLayout.minTouchTarget, minHeight: PeerScreenPreviewLayout.topBarHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起画面")

                Spacer(minLength: 4)

                Button {
                    controller.stopRemoteControl()
                } label: {
                    Image(systemName: "stop.circle.fill")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(MacDelegationSemanticInk.danger)
                        .frame(minWidth: PeerScreenPreviewLayout.minTouchTarget, minHeight: PeerScreenPreviewLayout.topBarHeight)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(controller.isStopping)
                .accessibilityLabel("停止控制")
            }
            .frame(height: PeerScreenPreviewLayout.topBarHeight)
            .background(AmberTheme.surface.opacity(0.94))
            .gesture(
                isExpanded
                    ? nil
                    : dragGesture(windowSize: size, availableRect: availableRect)
            )

            Button {
                controller.toggleExpanded()
            } label: {
                PeerScreenPreviewFrameCanvas(buffer: controller.frameBuffer)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isExpanded ? "收起画面" : "展开画面")
        }
        .frame(width: size.width, height: size.height)
        .background(AmberTheme.surface)
        .clipShape(RoundedRectangle(cornerRadius: PeerScreenPreviewLayout.cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: PeerScreenPreviewLayout.cornerRadius, style: .continuous)
                .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.75)
        )
        .shadow(color: Color.black.opacity(0.14), radius: 10, x: 0, y: 4)
    }

    @ViewBuilder
    private func collapsedCapsuleView(binding: PeerScreenPreviewBinding) -> some View {
        if let failureMsg = controller.stopFailureMessage {
            HStack(spacing: 8) {
                Text(verbatim: failureMsg)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(1)
                Button {
                    controller.stopRemoteControl()
                } label: {
                    Text(verbatim: "重试")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("停止控制")
                Button {
                    controller.dismissStopFailureBanner()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(minWidth: 44, minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("收起画面")
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .background(AmberTheme.surface.opacity(0.96), in: Capsule())
            .overlay(Capsule().strokeBorder(AmberTheme.borderSoft, lineWidth: 0.75))
            .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
        } else {
            Button {
                controller.restoreFromCapsule()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "smartphone")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                    Text(verbatim: "查看画面")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 36)
                .background(AmberTheme.surface.opacity(0.96), in: Capsule())
                .overlay(Capsule().strokeBorder(AmberTheme.borderSoft, lineWidth: 0.75))
                .shadow(color: Color.black.opacity(0.10), radius: 6, x: 0, y: 2)
                .frame(minHeight: PeerScreenPreviewLayout.minTouchTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("展开画面")
        }
    }

    private func anchoredOrigin(for size: CGSize, in availableRect: CGRect) -> CGPoint {
        let x: CGFloat = dockEdge == .leading
            ? availableRect.minX + PeerScreenPreviewLayout.safeEdgeMargin
            : max(
                availableRect.minX + PeerScreenPreviewLayout.safeEdgeMargin,
                availableRect.maxX - PeerScreenPreviewLayout.safeEdgeMargin - size.width
            )
        let minY = availableRect.minY + PeerScreenPreviewLayout.safeEdgeMargin
        let maxY = max(minY, availableRect.maxY - PeerScreenPreviewLayout.safeEdgeMargin - size.height)
        let clampedFraction = min(1, max(0, dockedYFraction))
        let y = minY + (maxY - minY) * clampedFraction
        return CGPoint(x: x, y: y)
    }

    private func dragGesture(
        windowSize: CGSize,
        availableRect rect: CGRect
    ) -> some Gesture {
        DragGesture(minimumDistance: 6)
            .onChanged { value in
                dragTranslation = value.translation
            }
            .onEnded { value in
                let currentOrigin = anchoredOrigin(for: windowSize, in: rect)
                let proposedCenter = CGPoint(
                    x: currentOrigin.x + windowSize.width / 2 + value.translation.width,
                    y: currentOrigin.y + windowSize.height / 2 + value.translation.height
                )
                let snapped = PeerScreenPreviewLayout.snappedOrigin(
                    proposedCenter: proposedCenter,
                    windowSize: windowSize,
                    availableRect: rect
                )
                let minY = rect.minY + PeerScreenPreviewLayout.safeEdgeMargin
                let maxY = max(minY, rect.maxY - PeerScreenPreviewLayout.safeEdgeMargin - windowSize.height)
                let span = maxY - minY
                withAnimation(transitionAnimation) {
                    dockEdge = snapped.edge
                    dockedYFraction = span > 1 ? min(1, max(0, (snapped.origin.y - minY) / span)) : 0
                    dragTranslation = .zero
                }
            }
    }
}
