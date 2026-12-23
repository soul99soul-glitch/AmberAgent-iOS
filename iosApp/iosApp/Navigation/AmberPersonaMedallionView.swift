import SwiftUI
import UIKit

// MARK: - Persona pose (per state · per keyframe)

/// One keyframe of the built-in Canvas presets. All values are fractions of the medallion diameter
/// so the same drawing stays correct at any size.
struct AmberPersonaPose: Equatable {
    var tilt: CGFloat = 0
    /// Positive drops the head (nod); negative lifts it.
    var headDrop: CGFloat = 0
    var eyeOpen: CGFloat = 1
    var gazeX: CGFloat = 0
    var gazeY: CGFloat = 0
    /// Positive raises the ear tips, negative droops them.
    var earLift: CGFloat = 0
    /// 0…1 outward ear fall, used together with `earLift` for the blocked state.
    var earDroop: CGFloat = 0
    /// 0 = paw hidden, 1 = paw raised beside the cheek.
    var pawLift: CGFloat = 0
    var blush: CGFloat = 0

    /// Four keyframes per state, matching the generation prompt's row order.
    static func pose(for mood: AmberAgentPersonaMood, frame: Int) -> AmberPersonaPose {
        let index = max(0, min(3, frame))
        switch mood {
        case .idle:
            // calm gaze → half blink → closed breathing → eyes open with a small drift
            switch index {
            case 0: return AmberPersonaPose()
            case 1: return AmberPersonaPose(eyeOpen: 0.42)
            case 2: return AmberPersonaPose(headDrop: 0.012, eyeOpen: 0.06)
            default: return AmberPersonaPose(tilt: -0.035, gazeX: 0.03)
            }
        case .running:
            // lean in → review left → review right → determined nod
            switch index {
            case 0: return AmberPersonaPose(headDrop: -0.014)
            case 1: return AmberPersonaPose(tilt: -0.075, headDrop: -0.010, gazeX: -0.045)
            case 2: return AmberPersonaPose(tilt: 0.075, headDrop: -0.010, gazeX: 0.045)
            default: return AmberPersonaPose(headDrop: 0.026, eyeOpen: 0.80)
            }
        case .needsInput:
            // look up at you → head tilt → light wave → expectant gaze
            switch index {
            case 0: return AmberPersonaPose(headDrop: -0.030, eyeOpen: 1.05, blush: 0.18)
            case 1: return AmberPersonaPose(tilt: 0.105, gazeY: -0.010, blush: 0.22)
            case 2: return AmberPersonaPose(tilt: 0.060, eyeOpen: 0.82, pawLift: 1, blush: 0.26)
            default: return AmberPersonaPose(headDrop: -0.022, gazeY: -0.018, pawLift: 0.55, blush: 0.22)
            }
        case .blocked:
            // startled freeze → ears droop with a sigh → head in hands → cheering up
            switch index {
            case 0: return AmberPersonaPose(headDrop: -0.010, eyeOpen: 1.16)
            case 1: return AmberPersonaPose(headDrop: 0.020, eyeOpen: 0.46, earLift: -0.045, earDroop: 0.85)
            case 2: return AmberPersonaPose(tilt: -0.055, headDrop: 0.030, eyeOpen: 0.30, earLift: -0.032, earDroop: 1.0)
            default: return AmberPersonaPose(headDrop: -0.020, eyeOpen: 1.0, earLift: 0.018, earDroop: 0.15)
            }
        }
    }
}

// MARK: - Built-in Persona Bitmap Renderer & Cache (0 SwiftUI ViewGraph ticks)

/// CoreGraphics renderer for the built-in amber fox / amber crystal keyframes.
/// Mirrors the exact geometry, 1.16× center zoom, circular clip, and resolved colors of the
/// original SwiftUI Canvas so pre-rendered bitmaps are visually indistinguishable.
enum AmberPersonaPresetFrameRenderer {
    static func renderFrame(
        preset: AmberPersonaPreset,
        mood: AmberAgentPersonaMood,
        frame: Int,
        diameter: CGFloat,
        scale: CGFloat,
        accentColor: UIColor,
        backgroundColor: UIColor,
        foregroundColor: UIColor
    ) -> UIImage {
        let clampedDiameter = max(1, diameter)
        let size = CGSize(width: clampedDiameter, height: clampedDiameter)
        let format = UIGraphicsImageRendererFormat()
        format.scale = max(1, scale)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { rendererContext in
            let ctx = rendererContext.cgContext
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)
            let bounds = CGRect(origin: .zero, size: size)
            ctx.addPath(CGPath(ellipseIn: bounds, transform: nil))
            ctx.clip()

            ctx.translateBy(x: size.width * 0.5, y: size.height * 0.5)
            ctx.scaleBy(x: 1.16, y: 1.16)
            ctx.translateBy(x: -size.width * 0.5, y: -size.height * 0.5)

            let pose = AmberPersonaPose.pose(for: mood, frame: frame)
            switch preset {
            case .amberCrystal:
                drawCrystal(
                    in: ctx,
                    size: size,
                    mood: mood,
                    frame: frame,
                    pose: pose,
                    accentColor: accentColor,
                    backgroundColor: backgroundColor
                )
            case .amberFox, .customPortrait:
                drawFox(
                    in: ctx,
                    size: size,
                    pose: pose,
                    accentColor: accentColor,
                    backgroundColor: backgroundColor,
                    foregroundColor: foregroundColor
                )
            }
        }
    }

    private static func drawFox(
        in ctx: CGContext,
        size: CGSize,
        pose: AmberPersonaPose,
        accentColor: UIColor,
        backgroundColor: UIColor,
        foregroundColor: UIColor
    ) {
        let w = size.width
        let h = size.height
        let cx = w * 0.5
        let cy = h * 0.51 + h * pose.headDrop
        let eyeOpen = max(0.07, min(1.25, pose.eyeOpen))

        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)
        ctx.rotate(by: pose.tilt)
        ctx.translateBy(x: -cx, y: -cy)

        for sign in [-1.0, 1.0] {
            let s = CGFloat(sign)
            let tip = CGPoint(
                x: cx + s * (w * 0.25 + w * 0.07 * pose.earDroop),
                y: cy + h * (-0.30 + 0.12 * pose.earDroop) - h * pose.earLift
            )
            var ear = Path()
            ear.move(to: CGPoint(x: cx + s * w * 0.23, y: cy - h * 0.04))
            ear.addQuadCurve(
                to: tip,
                control: CGPoint(
                    x: cx + s * w * 0.29,
                    y: cy + h * (-0.18 + 0.06 * pose.earDroop) - h * pose.earLift * 0.4
                )
            )
            ear.addQuadCurve(
                to: CGPoint(x: cx + s * w * 0.06, y: cy - h * 0.14),
                control: CGPoint(x: cx + s * w * 0.14, y: cy - h * 0.26)
            )
            ear.closeSubpath()
            fill(ear, in: ctx, color: accentColor)

            var inner = Path()
            inner.move(to: CGPoint(x: cx + s * w * 0.19, y: cy - h * 0.09))
            inner.addLine(to: tip)
            inner.addLine(to: CGPoint(x: cx + s * w * 0.10, y: cy - h * 0.14))
            inner.closeSubpath()
            fill(inner, in: ctx, color: backgroundColor.withAlphaComponent(0.92))
        }

        let headW = w * 0.48
        let headH = h * 0.38
        let headRect = CGRect(x: cx - headW * 0.5, y: cy - headH * 0.48, width: headW, height: headH)
        fill(
            Path(roundedRect: headRect, cornerRadius: headH * 0.46, style: .continuous),
            in: ctx,
            color: accentColor
        )

        let cheekW = w * 0.39
        let cheekH = h * 0.20
        let cheekRect = CGRect(x: cx - cheekW * 0.5, y: cy - cheekH * 0.10, width: cheekW, height: cheekH)
        fill(
            Path(roundedRect: cheekRect, cornerRadius: cheekH * 0.48, style: .continuous),
            in: ctx,
            color: backgroundColor
        )

        if pose.blush > 0 {
            let blushColor = UIColor(hex: AmberTheme.statusAmberHex, alpha: 0.30 * pose.blush)
            for sign in [-1.0, 1.0] {
                let s = CGFloat(sign)
                let blushRect = CGRect(
                    x: cx + s * w * 0.135 - w * 0.035,
                    y: cy + h * 0.055,
                    width: w * 0.07,
                    height: h * 0.035
                )
                fill(Path(ellipseIn: blushRect), in: ctx, color: blushColor)
            }
        }

        let eyeY = cy - h * 0.04 + h * pose.gazeY
        let eyeOffset = w * 0.095
        let eyeR = max(1.8, w * 0.036)
        let eyeH = max(1.1, eyeR * 2 * eyeOpen)

        for sign in [-1.0, 1.0] {
            let ex = cx + CGFloat(sign) * eyeOffset + w * pose.gazeX
            let rect = CGRect(x: ex - eyeR, y: eyeY - eyeH * 0.5, width: eyeR * 2, height: eyeH)
            fill(Path(ellipseIn: rect), in: ctx, color: foregroundColor)
            guard eyeOpen > 0.45 else { continue }
            let specR = max(0.7, eyeR * 0.36)
            fill(
                Path(ellipseIn: CGRect(
                    x: ex - eyeR * 0.35 + w * pose.gazeX * 0.4,
                    y: eyeY - eyeR * 0.45,
                    width: specR * 2,
                    height: specR * 2
                )),
                in: ctx,
                color: UIColor.white.withAlphaComponent(0.92)
            )
        }

        let noseR = max(1.4, w * 0.023)
        fill(
            Path(ellipseIn: CGRect(
                x: cx - noseR,
                y: cy + h * 0.03 - noseR + h * pose.gazeY * 0.4,
                width: noseR * 2,
                height: noseR * 2
            )),
            in: ctx,
            color: foregroundColor
        )

        if pose.pawLift > 0.05 {
            let pawW = w * 0.15
            let pawH = h * 0.105
            let center = CGPoint(x: cx + w * 0.30, y: cy + h * (0.13 - 0.05 * pose.pawLift))
            ctx.saveGState()
            ctx.translateBy(x: center.x, y: center.y)
            ctx.rotate(by: -0.42 + 0.30 * pose.pawLift)
            ctx.translateBy(x: -center.x, y: -center.y)
            let rect = CGRect(
                x: center.x - pawW * 0.5,
                y: center.y - pawH * 0.5,
                width: pawW,
                height: pawH
            )
            fill(
                Path(roundedRect: rect, cornerRadius: pawH * 0.5, style: .continuous),
                in: ctx,
                color: accentColor.withAlphaComponent(0.92)
            )
            ctx.restoreGState()
        }

        ctx.restoreGState()
    }

    private static func drawCrystal(
        in ctx: CGContext,
        size: CGSize,
        mood: AmberAgentPersonaMood,
        frame: Int,
        pose: AmberPersonaPose,
        accentColor: UIColor,
        backgroundColor: UIColor
    ) {
        let w = size.width
        let h = size.height
        let cx = w * 0.5
        let cy = h * 0.47 + h * pose.headDrop
        let pulse = CGFloat(1 + [-0.02, 0.015, 0.03, 0.0][max(0, min(3, frame))])
        let r = w * 0.25 * pulse
        let eyeOpen = max(0.08, min(1.25, pose.eyeOpen))

        ctx.saveGState()
        ctx.translateBy(x: cx, y: cy)
        ctx.rotate(by: pose.tilt)
        ctx.translateBy(x: -cx, y: -cy)

        var gem = Path()
        gem.move(to: CGPoint(x: cx, y: cy - r * 1.15))
        gem.addLine(to: CGPoint(x: cx + r * 0.95, y: cy - r * 0.2))
        gem.addLine(to: CGPoint(x: cx + r * 0.65, y: cy + r * 0.95))
        gem.addLine(to: CGPoint(x: cx - r * 0.65, y: cy + r * 0.95))
        gem.addLine(to: CGPoint(x: cx - r * 0.95, y: cy - r * 0.2))
        gem.closeSubpath()
        fill(gem, in: ctx, color: accentColor)

        if mood == .blocked {
            var crack = Path()
            crack.move(to: CGPoint(x: cx - r * 0.20, y: cy - r * 0.62))
            crack.addLine(to: CGPoint(x: cx + r * 0.02, y: cy - r * 0.18))
            crack.addLine(to: CGPoint(x: cx - r * 0.16, y: cy + r * 0.16))
            ctx.addPath(crack.cgPath)
            ctx.setStrokeColor(backgroundColor.withAlphaComponent(0.65).cgColor)
            ctx.setLineWidth(max(0.8, w * 0.012))
            ctx.strokePath()
        }

        let eyeR = max(1.7, w * 0.032)
        let eyeH = max(1.0, eyeR * 2 * eyeOpen)
        for sign in [-1.0, 1.0] {
            let ex = cx + CGFloat(sign) * w * 0.075 + w * pose.gazeX
            let ey = cy - h * 0.02 + h * pose.gazeY
            fill(
                Path(ellipseIn: CGRect(x: ex - eyeR, y: ey - eyeH * 0.5, width: eyeR * 2, height: eyeH)),
                in: ctx,
                color: .white
            )
        }

        ctx.restoreGState()
    }

    private static func fill(_ path: Path, in ctx: CGContext, color: UIColor) {
        ctx.addPath(path.cgPath)
        ctx.setFillColor(color.cgColor)
        ctx.fillPath()
    }
}

/// Pre-rendered 4-keyframe cache for built-in persona presets, keyed by
/// `(preset, mood, accentHex, backgroundHex, foregroundHex, dark, diameter, scale)`.
@MainActor
final class AmberPersonaPresetFrameCache {
    static let shared = AmberPersonaPresetFrameCache()

    private final class Box {
        let frames: [UIImage]
        init(_ frames: [UIImage]) { self.frames = frames }
    }

    private let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 24
        return cache
    }()

    func frames(
        preset: AmberPersonaPreset,
        mood: AmberAgentPersonaMood,
        accentColor: Color,
        dark: Bool,
        diameter: CGFloat = ChatTopBarLayout.avatarDiameter,
        scale: CGFloat
    ) -> [UIImage] {
        let normalizedPreset: AmberPersonaPreset = preset == .amberCrystal ? .amberCrystal : .amberFox
        let trait = UITraitCollection(userInterfaceStyle: dark ? .dark : .light)
        let resolvedAccent = UIColor(accentColor).resolvedColor(with: trait)
        let resolvedBackground = UIColor(AmberTheme.background).resolvedColor(with: trait)
        let resolvedForeground = UIColor(AmberTheme.foreground).resolvedColor(with: trait)
        let clampedScale = max(1, min(scale, 3))
        let diameterTenths = Int((max(1, diameter) * 10).rounded())
        let scalePercent = Int((clampedScale * 100).rounded())

        let key = "\(normalizedPreset.rawValue)|\(mood.rawValue)|\(Self.rgbaHex(resolvedAccent))|\(Self.rgbaHex(resolvedBackground))|\(Self.rgbaHex(resolvedForeground))|\(dark ? 1 : 0)|\(diameterTenths)|\(scalePercent)" as NSString

        if let hit = cache.object(forKey: key) {
            return hit.frames
        }

        let rendered = (0..<4).map { frame in
            AmberPersonaPresetFrameRenderer.renderFrame(
                preset: normalizedPreset,
                mood: mood,
                frame: frame,
                diameter: diameter,
                scale: clampedScale,
                accentColor: resolvedAccent,
                backgroundColor: resolvedBackground,
                foregroundColor: resolvedForeground
            )
        }
        cache.setObject(Box(rendered), forKey: key)
        return rendered
    }

    func clearForTesting() {
        cache.removeAllObjects()
    }

    private static func rgbaHex(_ color: UIColor) -> UInt32 {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        if !color.getRed(&r, green: &g, blue: &b, alpha: &a) {
            var white: CGFloat = 0
            if color.getWhite(&white, alpha: &a) {
                r = white; g = white; b = white
            }
        }
        let ri = UInt32(max(0, min(255, Int((r * 255).rounded()))))
        let gi = UInt32(max(0, min(255, Int((g * 255).rounded()))))
        let bi = UInt32(max(0, min(255, Int((b * 255).rounded()))))
        let ai = UInt32(max(0, min(255, Int((a * 255).rounded()))))
        return (ri << 24) | (gi << 16) | (bi << 8) | ai
    }
}

// MARK: - Lightweight UIKit Frame Sequence Player (0 SwiftUI ViewGraph ticks)

/// Drives discrete keyframe playback directly on `UIImageView.layer` via `CAKeyframeAnimation`
/// (with `AmberPersonaIdleRhythmPolicy` rest intervals for `.idle` mood), avoiding any SwiftUI
/// `TimelineView` or permanent 2Hz ViewGraph rebuilds.
@MainActor
final class AmberPersonaFramePlayerUIImageView: UIImageView {
    private static let animationKey = "amber.persona.frameSequence"

    private var frames: [UIImage] = []
    private var frameIntervalSeconds: Double = 0.55
    private var usesIdleRestRhythm = false
    private var isExternallyPaused = false
    private var isSceneBackgrounded = false
    private var circularClip = true
    private var lastPreviewToken = 0
    nonisolated(unsafe) private var restTimer: Timer?
    private var hasActiveContinuousAnimation = false
    private var frameIdentityToken: [ObjectIdentifier] = []

    var isIdleRestTimerScheduledForTesting: Bool {
        restTimer != nil && restTimer?.isValid == true
    }

    var isFrameAnimationRunningForTesting: Bool {
        layer.animation(forKey: Self.animationKey) != nil
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        contentMode = .scaleAspectFill
        clipsToBounds = true
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
        restTimer?.invalidate()
    }

    func configure(
        frames: [UIImage],
        frameIntervalMs: Int,
        usesIdleRestRhythm: Bool,
        isPaused: Bool,
        immediateIdlePreviewToken: Int,
        circularClip: Bool
    ) {
        let nextToken = frames.map(ObjectIdentifier.init)
        let interval = Double(max(300, frameIntervalMs)) / 1000.0
        let framesChanged = nextToken != frameIdentityToken
        let intervalChanged = abs(interval - frameIntervalSeconds) > 0.001
        let rhythmChanged = usesIdleRestRhythm != self.usesIdleRestRhythm
        let pausedChanged = isPaused != isExternallyPaused
        let previewRequested = usesIdleRestRhythm && immediateIdlePreviewToken != lastPreviewToken

        self.frames = frames
        self.frameIdentityToken = nextToken
        self.frameIntervalSeconds = interval
        self.usesIdleRestRhythm = usesIdleRestRhythm
        self.isExternallyPaused = isPaused
        self.circularClip = circularClip
        if immediateIdlePreviewToken != lastPreviewToken {
            lastPreviewToken = immediateIdlePreviewToken
        }

        if framesChanged || image == nil {
            image = frames.first
        }

        if framesChanged || intervalChanged || rhythmChanged || pausedChanged || previewRequested {
            syncPlayback(triggerIdleBurstImmediately: previewRequested)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if circularClip {
            let radius = min(bounds.width, bounds.height) * 0.5
            if abs(layer.cornerRadius - radius) > 0.25 {
                layer.cornerRadius = radius
            }
        } else if layer.cornerRadius != 0 {
            layer.cornerRadius = 0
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
            syncPlayback(triggerIdleBurstImmediately: false)
        } else {
            isSceneBackgrounded = false
            stopPlayback()
        }
    }

    override var isHidden: Bool {
        didSet { syncPlayback(triggerIdleBurstImmediately: false) }
    }

    override var alpha: CGFloat {
        didSet { syncPlayback(triggerIdleBurstImmediately: false) }
    }

    @objc private func handleSceneDidEnterBackground(_ notification: Notification) {
        if let scene = notification.object as? UIScene, let myScene = window?.windowScene, scene !== myScene { return }
        isSceneBackgrounded = true
        syncPlayback(triggerIdleBurstImmediately: false)
    }

    @objc private func handleSceneWillEnterForeground(_ notification: Notification) {
        if let scene = notification.object as? UIScene, let myScene = window?.windowScene, scene !== myScene { return }
        isSceneBackgrounded = false
        syncPlayback(triggerIdleBurstImmediately: false)
    }

    private var canPlay: Bool {
        frames.count > 1
            && !isExternallyPaused
            && !isSceneBackgrounded
            && window?.isHidden == false
            && !isHidden
            && alpha > 0.01
    }

    private func pingPongCGImages() -> [CGImage] {
        guard frames.count > 1 else { return [] }
        let cycle: [Int]
        if frames.count == 2 {
            cycle = [0, 1]
        } else {
            let forward = Array(0..<frames.count)
            let backward = Array((1..<(frames.count - 1)).reversed())
            cycle = forward + backward
        }
        return cycle.compactMap { frames[$0].cgImage }
    }

    private func syncPlayback(triggerIdleBurstImmediately: Bool) {
        guard canPlay else {
            stopPlayback()
            return
        }

        if usesIdleRestRhythm {
            hasActiveContinuousAnimation = false
            layer.removeAnimation(forKey: Self.animationKey)
            restTimer?.invalidate()
            restTimer = nil
            if triggerIdleBurstImmediately {
                playSingleIdleBurstAndScheduleNextRest()
            } else {
                scheduleIdleRestTimer(delay: AmberPersonaIdleRhythmPolicy.restDurationSeconds())
            }
        } else {
            restTimer?.invalidate()
            restTimer = nil
            let values = pingPongCGImages()
            guard values.count > 1 else {
                stopPlayback()
                return
            }
            let animation = CAKeyframeAnimation(keyPath: "contents")
            animation.values = values
            animation.calculationMode = .discrete
            animation.duration = Double(values.count) * frameIntervalSeconds
            animation.repeatCount = .infinity
            animation.isRemovedOnCompletion = false
            layer.removeAnimation(forKey: Self.animationKey)
            layer.add(animation, forKey: Self.animationKey)
            hasActiveContinuousAnimation = true
        }
    }

    private func playSingleIdleBurstAndScheduleNextRest() {
        guard canPlay, usesIdleRestRhythm else {
            stopPlayback()
            return
        }
        let values = pingPongCGImages()
        guard values.count > 1 else {
            stopPlayback()
            return
        }
        let burstDuration = Double(values.count) * frameIntervalSeconds
        let animation = CAKeyframeAnimation(keyPath: "contents")
        animation.values = values
        animation.calculationMode = .discrete
        animation.duration = burstDuration
        animation.repeatCount = 1
        animation.isRemovedOnCompletion = true
        layer.removeAnimation(forKey: Self.animationKey)
        layer.add(animation, forKey: Self.animationKey)

        scheduleIdleRestTimer(delay: burstDuration + AmberPersonaIdleRhythmPolicy.restDurationSeconds())
    }

    private func scheduleIdleRestTimer(delay: TimeInterval) {
        restTimer?.invalidate()
        let timer = Timer(timeInterval: max(0.2, delay), repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.playSingleIdleBurstAndScheduleNextRest()
            }
        }
        timer.tolerance = min(0.5, max(0.05, delay * 0.08))
        RunLoop.main.add(timer, forMode: .common)
        restTimer = timer
    }

    func stopPlayback() {
        restTimer?.invalidate()
        restTimer = nil
        hasActiveContinuousAnimation = false
        layer.removeAnimation(forKey: Self.animationKey)
        image = frames.first
    }
}

private struct AmberPersonaFramePlayerView: UIViewRepresentable {
    let frames: [UIImage]
    let frameIntervalMs: Int
    let usesIdleRestRhythm: Bool
    let isPaused: Bool
    let immediateIdlePreviewToken: Int
    var circularClip: Bool = true

    func makeUIView(context: Context) -> AmberPersonaFramePlayerUIImageView {
        let view = AmberPersonaFramePlayerUIImageView(frame: .zero)
        view.configure(
            frames: frames,
            frameIntervalMs: frameIntervalMs,
            usesIdleRestRhythm: usesIdleRestRhythm,
            isPaused: isPaused,
            immediateIdlePreviewToken: immediateIdlePreviewToken,
            circularClip: circularClip
        )
        return view
    }

    func updateUIView(_ view: AmberPersonaFramePlayerUIImageView, context: Context) {
        view.configure(
            frames: frames,
            frameIntervalMs: frameIntervalMs,
            usesIdleRestRhythm: usesIdleRestRhythm,
            isPaused: isPaused,
            immediateIdlePreviewToken: immediateIdlePreviewToken,
            circularClip: circularClip
        )
    }

    static func dismantleUIView(_ uiView: AmberPersonaFramePlayerUIImageView, coordinator: ()) {
        uiView.stopPlayback()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AmberPersonaFramePlayerUIImageView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }
}

// MARK: - Canvas presets (static cached bitmap view)

/// Built-in amber fox / amber crystal mascot. `frame` drives the state's four keyframes;
/// callers pass `0` when Reduce Motion is enabled.
struct AmberAgentPersonaCanvasView: View {
    let preset: AmberPersonaPreset
    let mood: AmberAgentPersonaMood
    let frame: Int
    let accentColor: Color
    var diameter: CGFloat = ChatTopBarLayout.avatarDiameter

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let frames = AmberPersonaPresetFrameCache.shared.frames(
            preset: preset,
            mood: mood,
            accentColor: accentColor,
            dark: colorScheme == .dark,
            diameter: diameter,
            scale: displayScale
        )
        let clamped = max(0, min(frames.count - 1, frame))
        Image(uiImage: frames[clamped])
            .resizable()
            .scaledToFill()
            .frame(width: diameter, height: diameter)
            .clipShape(Circle())
    }
}

// MARK: - Medallion (built-in presets + custom static / multi-frame, all four states)

struct AmberAgentPersonaMedallionView: View {
    let mood: AmberAgentPersonaMood
    var diameter: CGFloat = ChatTopBarLayout.avatarDiameter
    var presetOverride: AmberPersonaPreset? = nil
    var accentOverride: Color? = nil
    var storeOverride: AmberPersonaStore? = nil
    var showStagedPreview: Bool = false
    var reduceMotionOverride: Bool? = nil
    var motionSlotOverride: AmberPersonaMotionSlot? = nil
    var isScrollPaused: Bool = false
    var immediateIdlePreviewToken: Int = 0

    @Environment(\.accessibilityReduceMotion) private var systemReduceMotion
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.displayScale) private var displayScale

    private var store: AmberPersonaStore { storeOverride ?? AmberPersonaStore.shared }

    private var effectiveReduceMotion: Bool {
        (reduceMotionOverride ?? systemReduceMotion) || isUnderlyingSheetPresented
    }

    private var isAnimationPaused: Bool {
        effectiveReduceMotion || isScrollPaused || scenePhase != .active
    }

    private var activePreset: AmberPersonaPreset {
        if showStagedPreview, store.hasPendingPreview {
            return .customPortrait
        }
        return presetOverride ?? store.preset
    }

    private var activeAnimationFrames: [UIImage] {
        if showStagedPreview, store.hasPendingPreview {
            return store.pendingFrames(for: mood)
        }
        if activePreset == .customPortrait, store.hasActiveMultiFrameAnimation {
            return store.frames(for: mood)
        }
        return []
    }

    private var activeStaticImage: UIImage? {
        if showStagedPreview, store.pendingPreviewKind == .staticImage, let preview = store.pendingPreviewImage {
            return preview
        }
        if showStagedPreview, store.hasPendingPreview, let first = activeAnimationFrames.first {
            return first
        }
        return store.customAvatarImage
    }

    private var accentColor: Color {
        if let accentOverride { return accentOverride }
        return mood == .blocked ? AmberTheme.accentRed : AmberTheme.accent
    }

    /// Deterministic frame selector for discrete multi-frame animation.
    /// Strictly returns frame `0` when `reduceMotion` is enabled or fewer than 2 frames exist.
    static func activeFrameIndex(
        at date: Date,
        frameCount: Int,
        frameIntervalMs: Int = 550,
        reduceMotion: Bool
    ) -> Int {
        guard frameCount > 1, !reduceMotion else { return 0 }
        let cycle: [Int]
        if frameCount == 2 {
            cycle = [0, 1]
        } else {
            let forward = Array(0..<frameCount)
            let backward = Array((1..<(frameCount - 1)).reversed())
            cycle = forward + backward
        }
        let intervalSeconds = Double(max(300, frameIntervalMs)) / 1000.0
        let step = Int(floor(max(0, date.timeIntervalSinceReferenceDate) / intervalSeconds))
        return cycle[step % cycle.count]
    }

    var body: some View {
        content
            .frame(width: diameter, height: diameter)
            .modifier(
                PersonaMedallionBackdropGlass(
                    diameter: diameter,
                    mood: mood,
                    accentColor: accentColor
                )
            )
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var content: some View {
        switch activePreset {
        case .customPortrait:
            if !(showStagedPreview && store.hasPendingPreview),
               store.hasActiveCustomMotionAvatar,
               let resolvedMotion = store.resolvedMotionSlot(for: mood, requestedSlot: motionSlotOverride) {
                AmberPersonaMotionAvatarView(
                    url: resolvedMotion.url,
                    firstFrame: resolvedMotion.thumbnail,
                    resolvedSlot: resolvedMotion.slot,
                    diameter: diameter,
                    isPaused: isAnimationPaused,
                    isScrollPaused: isScrollPaused,
                    immediateIdlePreviewToken: immediateIdlePreviewToken
                )
            } else {
                let frames = activeAnimationFrames
                if frames.count > 1 {
                    if isAnimationPaused {
                        portraitImageCircle(frames[0])
                    } else {
                        AmberPersonaFramePlayerView(
                            frames: frames,
                            frameIntervalMs: store.animationFrameIntervalMs,
                            usesIdleRestRhythm: mood == .idle,
                            isPaused: isAnimationPaused,
                            immediateIdlePreviewToken: immediateIdlePreviewToken,
                            circularClip: true
                        )
                        .frame(width: max(1, diameter - 2), height: max(1, diameter - 2))
                        .clipShape(Circle())
                    }
                } else if let uiImage = activeStaticImage {
                    portraitImageCircle(uiImage)
                } else {
                    builtInPresetAvatar
                }
            }
        case .amberCrystal, .amberFox:
            builtInPresetAvatar
        }
    }

    @ViewBuilder
    private var builtInPresetAvatar: some View {
        let resolvedPreset: AmberPersonaPreset = activePreset == .amberCrystal ? .amberCrystal : .amberFox
        let frames = AmberPersonaPresetFrameCache.shared.frames(
            preset: resolvedPreset,
            mood: mood,
            accentColor: accentColor,
            dark: colorScheme == .dark,
            diameter: diameter,
            scale: displayScale
        )
        if isAnimationPaused {
            Image(uiImage: frames[0])
                .resizable()
                .scaledToFill()
                .frame(width: diameter, height: diameter)
                .clipShape(Circle())
        } else {
            AmberPersonaFramePlayerView(
                frames: frames,
                frameIntervalMs: store.animationFrameIntervalMs,
                usesIdleRestRhythm: mood == .idle,
                isPaused: isAnimationPaused,
                immediateIdlePreviewToken: immediateIdlePreviewToken,
                circularClip: true
            )
            .frame(width: diameter, height: diameter)
            .clipShape(Circle())
        }
    }

    private func portraitImageCircle(_ uiImage: UIImage) -> some View {
        Image(uiImage: uiImage)
            .resizable()
            .scaledToFill()
            .frame(width: max(1, diameter - 2), height: max(1, diameter - 2))
            .clipShape(Circle())
    }
}

/// Applies the medallion glass/material backdrop strictly behind the foreground avatar content (`content`),
/// preventing a sibling `Circle().glassEffect(...)` from compositing in front of and blurring the avatar.
private struct PersonaMedallionBackdropGlass: ViewModifier {
    let diameter: CGFloat
    let mood: AmberAgentPersonaMood
    let accentColor: Color

    private var tintOverlay: some View {
        Circle()
            .fill(AmberTheme.glass.opacity(0.18))
            .overlay {
                RadialGradient(
                    colors: [
                        accentColor.opacity(mood == .running || mood == .needsInput ? 0.16 : 0.09),
                        Color.clear,
                    ],
                    center: .init(x: 0.5, y: 0.45),
                    startRadius: 2,
                    endRadius: diameter * 0.46
                )
                .clipShape(Circle())
            }
    }

    private var legacyBaseBackdrop: some View {
        Circle()
            .fill(.ultraThinMaterial)
            .overlay { tintOverlay }
    }

    private var borderOverlay: some View {
        Circle()
            .strokeBorder(
                mood == .blocked ? AmberTheme.accentRed.opacity(0.45) : AmberTheme.border.opacity(0.32),
                lineWidth: 0.75
            )
            .allowsHitTesting(false)
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
                .background { tintOverlay }
                .glassEffect(.regular, in: Circle())
                .overlay { borderOverlay }
        } else {
            content
                .background { legacyBaseBackdrop }
                .overlay { borderOverlay }
                .shadow(color: .black.opacity(0.06), radius: 8, x: 0, y: 3)
        }
    }
}
