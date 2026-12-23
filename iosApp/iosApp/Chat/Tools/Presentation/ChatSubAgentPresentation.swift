import SwiftUI
import UIKit
import Shared

struct ChatSubAgentResolvedIdentity: Equatable, Sendable {
    let displayName: String
    let avatarIdentity: String
    /// Original identifier retained separately from the user-facing name.
    let debugIdentifier: String?
}

/// Unified display-name priority for all subagent presentation surfaces:
/// 1) Explicit Dragon-Quest RPG nickname (e.g. "魔王", "勇者", "史莱姆") -> 100% sprite-name match.
/// 2) Explicit meaningful Chinese role name (e.g. "来源核查", "探索者") -> kept with random sprite.
/// 3) English/slug `agentPath` (e.g. `explorer_2`, `research_3`) or empty/generic -> mapped to the
///    instance's randomly assigned DQ sprite name, stripping trailing numbers and demoting raw English
///    identifiers to `debugIdentifier`.
enum ChatSubAgentNaming {
    private static let genericNames: Set<String> = [
        "子代理", "主代理", "助手", "帮手", "小帮手", "代理", "任务",
        "subagent", "agent", "assistant", "worker", "helper"
    ]

    static func resolve(
        nickname: String? = nil,
        roleName: String? = nil,
        rawIdentifier: String? = nil,
        fallbackIdentity: String
    ) -> ChatSubAgentResolvedIdentity {
        let trimmedIdentity = fallbackIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawToken = firstNonEmpty([
            extractedPathTail(rawIdentifier),
            extractedPathTail(roleName),
            extractedPathTail(nickname)
        ])

        // ① Explicit Dragon-Quest RPG nickname (figure & name 100% aligned).
        for candidate in [nickname, roleName, rawIdentifier] {
            guard let candidate,
                  let index = ChatSubAgentPixelSpriteLibrary.spriteIndex(forName: candidate) else {
                continue
            }
            let dqName = ChatSubAgentPixelSpriteLibrary.spriteNames[index]
            let alignedIdentity: String
            if !trimmedIdentity.isEmpty,
               ChatSubAgentPixelSpriteLibrary.spriteIndex(for: trimmedIdentity) == index {
                alignedIdentity = trimmedIdentity
            } else if !trimmedIdentity.isEmpty {
                alignedIdentity = "dq:\(dqName)|\(trimmedIdentity)"
            } else {
                alignedIdentity = "dq:\(dqName)"
            }
            return ChatSubAgentResolvedIdentity(
                displayName: dqName,
                avatarIdentity: alignedIdentity,
                debugIdentifier: diagnosticIdentifier(rawToken: rawToken, excluding: dqName)
            )
        }

        // ② Explicit meaningful Chinese role name (keeps random sprite freedom).
        for candidate in [nickname, roleName] {
            guard let candidate else { continue }
            let cleaned = ChatSubAgentPixelSpriteLibrary.cleanFallbackDisplayName(candidate)
            if isMeaningfulChineseName(cleaned) {
                let effectiveIdentity = trimmedIdentity.isEmpty ? "dynamic:\(cleaned)" : trimmedIdentity
                return ChatSubAgentResolvedIdentity(
                    displayName: cleaned,
                    avatarIdentity: effectiveIdentity,
                    debugIdentifier: diagnosticIdentifier(rawToken: rawToken, excluding: cleaned)
                )
            }
        }

        // ③ English/slug `agentPath` or generic/empty -> random DQ sprite name matching its avatar.
        let effectiveIdentity: String
        if !trimmedIdentity.isEmpty {
            effectiveIdentity = trimmedIdentity
        } else if let rawToken, !rawToken.isEmpty {
            effectiveIdentity = "dynamic:\(rawToken.lowercased())"
        } else {
            effectiveIdentity = "dynamic:subagent"
        }
        let dqName = ChatSubAgentPixelSpriteLibrary.spriteName(for: effectiveIdentity)
        return ChatSubAgentResolvedIdentity(
            displayName: dqName,
            avatarIdentity: effectiveIdentity,
            debugIdentifier: diagnosticIdentifier(rawToken: rawToken, excluding: dqName)
        )
    }

    static func isMeaningfulChineseName(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !genericNames.contains(trimmed.lowercased()) else { return false }
        return trimmed.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private static func extractedPathTail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tail = trimmed
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init) ?? trimmed
        let cleaned = tail
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func firstNonEmpty(_ values: [String?]) -> String? {
        values.compactMap { $0 }.first { !$0.isEmpty }
    }

    private static func diagnosticIdentifier(rawToken: String?, excluding displayName: String) -> String? {
        guard let rawToken, !rawToken.isEmpty else { return nil }
        let lower = rawToken.lowercased()
        if rawToken == displayName || genericNames.contains(lower) {
            return nil
        }
        return rawToken
    }
}

/// The compact identity/status projection used by a subagent capsule.
///
/// The model output is deliberately kept out of the row. A dispatch can return
/// a long report and that report must never become a continuously remeasured
/// label in the chat timeline. The capsule only gets a bounded role name,
/// status, and one short work hint; the detail sheet remains the place for the
/// full objective and report.
struct ChatSubAgentCapsulePresentation: Equatable {
    let identity: String
    let displayName: String
    let rawIdentifier: String?
    let status: String
    let workSummary: String?
    /// The child conversation that owns this orchestration request. This is
    /// intentionally kept separate from the display identity so a dynamic
    /// name can be changed without losing the durable run lookup key.
    let threadID: String?
    /// Only successful spawn/followup receipts may be reconciled with a child
    /// run. A failed request can still contain a target id, but its old child
    /// status must never repaint the failed tool capsule as completed.
    let hasAcceptedReceipt: Bool

    init(
        identity: String,
        displayName: String,
        status: String,
        workSummary: String?,
        threadID: String?,
        hasAcceptedReceipt: Bool,
        rawIdentifier: String? = nil,
        nickname: String? = nil
    ) {
        let resolved = ChatSubAgentNaming.resolve(
            nickname: nickname,
            roleName: displayName,
            rawIdentifier: rawIdentifier ?? displayName,
            fallbackIdentity: identity
        )
        self.identity = resolved.avatarIdentity
        self.displayName = resolved.displayName
        self.rawIdentifier = resolved.debugIdentifier
        self.status = status
        self.workSummary = workSummary
        self.threadID = threadID
        self.hasAcceptedReceipt = hasAcceptedReceipt
    }

    var statusLine: String {
        guard let workSummary, !workSummary.isEmpty else { return status }
        return "\(status) · \(workSummary)"
    }
}

/// Runtime-only projection for orchestration capsules. The tool receipt says
/// that a request was accepted; this value says what the child run actually
/// did. It is intentionally not persisted back into the historical tool part.
enum ChatSubAgentRunVisualState: Equatable {
    case queued
    case running
    case completed
    case failed
    case cancelled
    case unknown

    init?(rawStatus: String?) {
        guard let rawStatus else { return nil }
        let normalized = rawStatus
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty, normalized != "none" else { return nil }
        switch normalized {
        case "created", "queued", "pending", "waiting", "waiting_user", "waiting_external",
             "awaiting_permission", "recovery_pending", "resumable":
            self = .queued
        case "started", "running":
            self = .running
        case "completed", "complete", "done":
            self = .completed
        case "failed", "failure", "error":
            self = .failed
        case "cancelled", "canceled", "interrupted":
            self = .cancelled
        case "outcome_unknown", "unknown":
            self = .unknown
        default:
            self = .unknown
        }
    }

    var stepState: ChatToolStepState {
        switch self {
        case .queued, .completed:
            .done
        case .unknown:
            // The child may have produced an irreversible side effect before
            // the app lost its outcome. Reuse the existing exclamation slot
            // so this cannot be mistaken for a successful green dot.
            .failed
        case .running:
            .active
        case .failed:
            .failed
        case .cancelled:
            .cancelled
        }
    }

    /// A dot is reserved for an accepted request whose work is still queued.
    /// An unknown outcome uses the exclamation slot instead of looking healthy.
    var usesPendingIndicator: Bool {
        switch self {
        case .queued:
            true
        case .running, .completed, .failed, .cancelled, .unknown:
            false
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .queued:
            IOSAppLocalization.string("已排队", defaultValue: "已排队")
        case .running:
            IOSAppLocalization.string("进行中", defaultValue: "进行中")
        case .completed:
            IOSAppLocalization.string("已完成", defaultValue: "已完成")
        case .failed:
            IOSAppLocalization.string("执行失败", defaultValue: "执行失败")
        case .cancelled:
            IOSAppLocalization.string("已取消", defaultValue: "已取消")
        case .unknown:
            IOSAppLocalization.string("状态未知", defaultValue: "状态未知")
        }
    }
}

/// Pre-renders and caches the 4 pixel-sprite frames per `(spriteIndex, identity, size, scale)`
/// so subagent avatars render from cached bitmaps instead of SwiftUI `TimelineView + ForEach(Path)`.
@MainActor
final class ChatSubAgentPixelSpriteFrameCache {
    static let shared = ChatSubAgentPixelSpriteFrameCache()

    private final class Box {
        let frames: [UIImage]
        init(_ frames: [UIImage]) { self.frames = frames }
    }

    private let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 128
        return cache
    }()

    func frames(
        spriteIndex: Int,
        identity: String,
        size: CGFloat,
        scale: CGFloat
    ) -> [UIImage] {
        let clampedSize = max(1, size)
        let clampedScale = max(1, min(scale, 3))
        let sizeTenths = Int((clampedSize * 10).rounded())
        let scalePercent = Int((clampedScale * 100).rounded())
        let key = "\(spriteIndex)|\(identity)|\(sizeTenths)|\(scalePercent)" as NSString
        if let cached = cache.object(forKey: key) {
            return cached.frames
        }

        let sequence = ChatSubAgentPixelSpriteLibrary.stepSequence(forSprite: spriteIndex)
        let backgroundColor = UIColor(ChatSubAgentPixelSpriteLibrary.background(for: identity))
        var renderedByGeometry: [Int: UIImage] = [:]
        renderedByGeometry.reserveCapacity(3)

        let stepCount = ChatSubAgentPixelSpriteLibrary.animationStepCount
        var stepFrames: [UIImage] = []
        stepFrames.reserveCapacity(stepCount)

        for step in 0..<stepCount {
            let geometryFrame = sequence[step % sequence.count]
            if let existing = renderedByGeometry[geometryFrame] {
                stepFrames.append(existing)
                continue
            }
            let layers = ChatSubAgentPixelSpriteLibrary.animatedLayers(
                forSprite: spriteIndex,
                identity: identity,
                step: step
            )
            let image = renderSpriteFrame(
                size: clampedSize,
                scale: clampedScale,
                backgroundColor: backgroundColor,
                layers: layers
            )
            renderedByGeometry[geometryFrame] = image
            stepFrames.append(image)
        }

        cache.setObject(Box(stepFrames), forKey: key)
        return stepFrames
    }

    func clearForTesting() {
        cache.removeAllObjects()
    }

    private func renderSpriteFrame(
        size: CGFloat,
        scale: CGFloat,
        backgroundColor: UIColor,
        layers: [ChatSubAgentPixelSpriteLibrary.Layer]
    ) -> UIImage {
        let canvasSize = CGSize(width: size, height: size)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
        return renderer.image { rendererContext in
            let ctx = rendererContext.cgContext
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let bounds = CGRect(origin: .zero, size: canvasSize)
            let bgPath = Path(
                roundedRect: bounds,
                cornerRadius: max(4, size * 0.24),
                style: .continuous
            )
            ctx.addPath(bgPath.cgPath)
            ctx.setFillColor(backgroundColor.cgColor)
            ctx.fillPath()

            let inset = size * 0.10
            let spriteRect = bounds.insetBy(dx: inset, dy: inset)
            for layer in layers {
                ctx.addPath(layer.path(in: spriteRect).cgPath)
                ctx.setFillColor(UIColor(layer.color).cgColor)
                ctx.fillPath()
            }
        }
    }
}

/// UIKit `UIImageView` playing the 4 pre-rendered pixel-sprite frames via CoreAnimation
/// (`CAKeyframeAnimation` on `contents`) with zero SwiftUI ViewGraph ticks.
@MainActor
final class ChatSubAgentPixelFrameUIImageView: UIImageView {
    private static let animationKey = "amber.subagent.pixelCycle"

    private var frames: [UIImage] = []
    private var frameIdentityToken: [ObjectIdentifier] = []
    private var frameInterval: TimeInterval = 0.4
    private var phase: Int = 0
    private var isExternallyRunning = false
    private var isSceneBackgrounded = false

    var isFrameAnimationRunningForTesting: Bool {
        layer.animation(forKey: Self.animationKey) != nil
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .scaleAspectFit
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func configure(
        frames: [UIImage],
        frameInterval: TimeInterval,
        phase: Int,
        isRunning: Bool
    ) {
        let nextToken = frames.map(ObjectIdentifier.init)
        let changed = nextToken != frameIdentityToken
            || abs(frameInterval - self.frameInterval) > 0.001
            || phase != self.phase
            || isRunning != isExternallyRunning

        self.frames = frames
        self.frameIdentityToken = nextToken
        self.frameInterval = max(0.1, frameInterval)
        self.phase = phase
        self.isExternallyRunning = isRunning

        if image == nil || changed {
            image = frames.first
        }
        if changed {
            syncAnimation()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIScene.willEnterForegroundNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSceneDidEnterBackground(_:)),
                name: UIScene.didEnterBackgroundNotification,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleSceneWillEnterForeground(_:)),
                name: UIScene.willEnterForegroundNotification,
                object: nil
            )
            isSceneBackgrounded = window.windowScene?.activationState == .background
            syncAnimation()
        } else {
            isSceneBackgrounded = false
            layer.removeAnimation(forKey: Self.animationKey)
        }
    }

    override var isHidden: Bool { didSet { syncAnimation() } }
    override var alpha: CGFloat { didSet { syncAnimation() } }

    @objc private func handleSceneDidEnterBackground(_ notification: Notification) {
        if let scene = notification.object as? UIScene, let myScene = window?.windowScene, scene !== myScene { return }
        isSceneBackgrounded = true
        syncAnimation()
    }

    @objc private func handleSceneWillEnterForeground(_ notification: Notification) {
        if let scene = notification.object as? UIScene, let myScene = window?.windowScene, scene !== myScene { return }
        isSceneBackgrounded = false
        syncAnimation()
    }

    private func syncAnimation() {
        let shouldRun = isExternallyRunning
            && frames.count > 1
            && !isSceneBackgrounded
            && window?.isHidden == false
            && !isHidden
            && alpha > 0.01

        guard shouldRun else {
            layer.removeAnimation(forKey: Self.animationKey)
            image = frames.first
            return
        }

        let count = frames.count
        let offset = ((phase % count) + count) % count
        let rotated = (0..<count).compactMap { frames[($0 + offset) % count].cgImage }
        guard rotated.count > 1 else {
            layer.removeAnimation(forKey: Self.animationKey)
            return
        }

        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = rotated
        animation.calculationMode = .discrete
        animation.duration = frameInterval * Double(rotated.count)
        animation.repeatCount = .infinity
        animation.isRemovedOnCompletion = false
        layer.removeAnimation(forKey: Self.animationKey)
        layer.add(animation, forKey: Self.animationKey)
    }
}

private struct ChatSubAgentPixelFramePlayerView: UIViewRepresentable {
    let frames: [UIImage]
    let frameInterval: TimeInterval
    let phase: Int
    let isRunning: Bool

    func makeUIView(context: Context) -> ChatSubAgentPixelFrameUIImageView {
        let view = ChatSubAgentPixelFrameUIImageView(frame: .zero)
        view.configure(frames: frames, frameInterval: frameInterval, phase: phase, isRunning: isRunning)
        return view
    }

    func updateUIView(_ view: ChatSubAgentPixelFrameUIImageView, context: Context) {
        view.configure(frames: frames, frameInterval: frameInterval, phase: phase, isRunning: isRunning)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: ChatSubAgentPixelFrameUIImageView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

struct ChatSubAgentPixelAvatar: View {
    let identity: String
    var size: CGFloat = 20
    /// While a child run is active the sprite loops its 4-step pixel cycle
    /// (stand → crouch → hop …); queued and terminal states stay on the base
    /// frame so motion itself signals "working".
    var isRunning: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @Environment(\.displayScale) private var displayScale

    private var shouldAnimate: Bool {
        isRunning && !reduceMotion && scenePhase == .active && !isUnderlyingSheetPresented
    }

    var body: some View {
        let spriteIndex = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: identity)
        let frames = ChatSubAgentPixelSpriteFrameCache.shared.frames(
            spriteIndex: spriteIndex,
            identity: identity,
            size: size,
            scale: displayScale
        )
        Group {
            if shouldAnimate {
                ChatSubAgentPixelFramePlayerView(
                    frames: frames,
                    frameInterval: ChatSubAgentPixelSpriteLibrary.frameInterval(for: identity),
                    phase: ChatSubAgentPixelSpriteLibrary.animationPhase(for: identity),
                    isRunning: true
                )
            } else if let baseFrame = frames.first {
                Image(uiImage: baseFrame)
                    .resizable()
                    .scaledToFit()
            }
        }
        // Frame swaps change pixel content only; the fixed frame keeps the
        // surrounding row layout perfectly still.
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

