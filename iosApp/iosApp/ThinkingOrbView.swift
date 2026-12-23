// SwiftUI wrapper around a UIKit canvas that renders the thinking-orb dot
// engine via CADisplayLink + CGContext. This deliberately avoids SwiftUI's
// TimelineView/Canvas combo: a permanent SwiftUI animation loop pins the
// ViewGraph display link at 60 fps and burns ~240 ms CPU/s on long chat
// lists (measured 2026-07-10, see ChatMiscViews.swift header comment). The
// UIKit path runs on the CA layer — zero per-frame SwiftUI cost.

import SwiftUI
import UIKit
import QuartzCore

// MARK: - UIViewRepresentable

struct ThinkingOrbView: UIViewRepresentable {
    let state: OrbState
    let size: CGFloat
    let preset: OrbPreset
    var speed: Double = 1
    var paused: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    func makeUIView(context: Context) -> OrbCanvasView {
        let view = OrbCanvasView()
        view.configure(
            state: state, preset: preset, size: size, speed: speed,
            paused: paused, reduceMotion: reduceMotion,
            dark: colorScheme == .dark
        )
        return view
    }

    func updateUIView(_ view: OrbCanvasView, context: Context) {
        view.configure(
            state: state, preset: preset, size: size, speed: speed,
            paused: paused, reduceMotion: reduceMotion,
            dark: colorScheme == .dark
        )
    }
}

// MARK: - Shared CADisplayLink UIKit canvas base

/// Weak proxy breaks the CADisplayLink → target retain cycle. If the view
/// is deallocated without didMoveToWindow(nil) firing (SwiftUI edge case),
/// the next tick sees a nil weak ref and self-invalidates.
@MainActor
private final class AmberDisplayLinkProxy: NSObject {
    weak var view: AmberDisplayLinkCanvasView?
    init(_ view: AmberDisplayLinkCanvasView) { self.view = view }
    @objc func tick(_ link: CADisplayLink) {
        guard let view else { link.invalidate(); return }
        view.tickFromProxy()
    }
}

/// Base UIKit canvas with 24–30 fps `CADisplayLink` scheduling, scene
/// background/foreground pause gating, and hidden/alpha/window throttling.
/// Shared by `OrbCanvasView` and `IslandGlowCanvasView`.
@MainActor
class AmberDisplayLinkCanvasView: UIView {
    var isPaused = false
    var isReduceMotion = false
    private var isSceneBackgrounded = false
    private var displayLink: CADisplayLink?

    var isDisplayLinkRunningForTesting: Bool {
        displayLink != nil && displayLink?.isPaused == false
    }

    var shouldAnimateDisplayLink: Bool { true }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        // Cap at 2x: matches the reference (min(2, dpr)) and avoids the
        // iOS 26 UIScreen.main deprecation. All modern iOS devices are ≥2x.
        contentScaleFactor = 2
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    func updateDisplayLinkRunning() {
        let shouldRun = shouldAnimateDisplayLink
            && !isPaused && !isReduceMotion && !isSceneBackgrounded
            && window?.isHidden == false && !isHidden && alpha > 0.01
        if shouldRun {
            if displayLink == nil {
                let proxy = AmberDisplayLinkProxy(self)
                let link = CADisplayLink(target: proxy, selector: #selector(AmberDisplayLinkProxy.tick(_:)))
                link.preferredFrameRateRange = CAFrameRateRange(minimum: 24, maximum: 30, preferred: 30)
                link.add(to: .main, forMode: .common)
                displayLink = link
            } else {
                displayLink?.isPaused = false
            }
        } else {
            displayLink?.isPaused = true
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: UIScene.didEnterBackgroundNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: UIScene.willEnterForegroundNotification, object: nil)
        if let window {
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleSceneDidEnterBackground(_:)),
                name: UIScene.didEnterBackgroundNotification, object: nil
            )
            NotificationCenter.default.addObserver(
                self, selector: #selector(handleSceneWillEnterForeground(_:)),
                name: UIScene.willEnterForegroundNotification, object: nil
            )
            isSceneBackgrounded = window.windowScene?.activationState == .background
            updateDisplayLinkRunning()
            setNeedsDisplay()
        } else {
            isSceneBackgrounded = false
            displayLink?.invalidate()
            displayLink = nil
        }
    }

    @objc private func handleSceneDidEnterBackground(_ notification: Notification) {
        if let scene = notification.object as? UIScene, let myScene = window?.windowScene, scene !== myScene { return }
        isSceneBackgrounded = true
        updateDisplayLinkRunning()
    }

    @objc private func handleSceneWillEnterForeground(_ notification: Notification) {
        if let scene = notification.object as? UIScene, let myScene = window?.windowScene, scene !== myScene { return }
        isSceneBackgrounded = false
        updateDisplayLinkRunning()
        if window != nil { setNeedsDisplay() }
    }

    override var isHidden: Bool { didSet { updateDisplayLinkRunning() } }
    override var alpha: CGFloat { didSet { updateDisplayLinkRunning() } }

    @objc func tickFromProxy() { setNeedsDisplay() }
}

// MARK: - UIKit canvas

@MainActor
final class OrbCanvasView: AmberDisplayLinkCanvasView {
    private var resolved: OrbResolved?
    // SwiftUI may call updateUIView for every unrelated state change in the
    // containing chat. Keep the preset identity separately so those updates
    // do not rebuild and compare the option dictionary on every pass.
    private var configuredState: OrbState?
    private var configuredPreset: OrbPreset?
    private var effSpeed: Double = 1
    private var isDark = false
    private var configuredSize: CGFloat = 24
    private var scratch = OrbScratch()

    override var intrinsicContentSize: CGSize {
        CGSize(width: configuredSize, height: configuredSize)
    }

    func configure(
        state: OrbState, preset: OrbPreset, size: CGFloat, speed: Double,
        paused: Bool, reduceMotion: Bool, dark: Bool
    ) {
        let configChanged = resolved == nil
            || configuredState != state
            || configuredPreset != preset
        if configChanged {
            resolved = orbResolvePreset(state, preset)
            configuredState = state
            configuredPreset = preset
        }
        effSpeed = (resolved?.speed ?? 1) * speed
        let sizeChanged = configuredSize != size
        configuredSize = size

        let darkChanged = isDark != dark
        isDark = dark

        let pausedChanged = isPaused != paused
        isPaused = paused

        let motionChanged = isReduceMotion != reduceMotion
        isReduceMotion = reduceMotion

        if configChanged || sizeChanged || motionChanged || pausedChanged {
            updateDisplayLinkRunning()
            if sizeChanged { invalidateIntrinsicContentSize() }
            setNeedsDisplay()
        } else if darkChanged {
            setNeedsDisplay()
        }
    }

    // MARK: Drawing

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(),
              let resolved else { return }
        let t = isReduceMotion ? 0.6 : CACurrentMediaTime() * effSpeed
        orbDraw(resolved, ctx, size: Double(configuredSize), t: t, dark: isDark, scratch: &scratch)
    }
}
