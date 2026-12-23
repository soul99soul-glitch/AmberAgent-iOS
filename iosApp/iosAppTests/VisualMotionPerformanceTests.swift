import CoreGraphics
import Observation
import QuartzCore
import SwiftUI
import UIKit
import XCTest
@testable import iosApp

@MainActor
final class VisualMotionPerformanceTests: XCTestCase {
    private let designDefaultsKey = "app.amber.ios.theme.design"
    private var runtime: AmberThemeRuntime { .shared }
    private var savedRuntimeDocument: AmberThemePackDocument?
    private var savedDesignData: Data?
    private var savedThemeID: String?
    private var savedThemeName: String?

    override func setUp() async throws {
        try await super.setUp()
        runtime.discardTryOn()
        savedRuntimeDocument = AmberThemePackTransfer.document(from: runtime)
        savedDesignData = UserDefaults.standard.data(forKey: designDefaultsKey)
        savedThemeID = runtime.selectedThemeID
        savedThemeName = runtime.selectedThemeName
    }

    override func tearDown() async throws {
        runtime.discardTryOn()
        if let savedRuntimeDocument {
            try? runtime.apply(savedRuntimeDocument)
        }
        runtime.rememberThemeIdentity(id: savedThemeID, displayName: savedThemeName)
        if let savedDesignData {
            UserDefaults.standard.set(savedDesignData, forKey: designDefaultsKey)
        } else {
            UserDefaults.standard.removeObject(forKey: designDefaultsKey)
        }
        try await super.tearDown()
    }

    // MARK: - 1. AmberTheme cached snapshot tokens & Observation

    func testAmberThemeTokensPreserveValueEqualityTraitColorsAndObservation() {
        runtime.apply(AmberThemeRuntime.Paper.paper)
        runtime.apply(AmberAccentOption.terracotta)

        // Value equality must hold across consecutive reads (regression check for
        // allocating a fresh UIDynamicProviderColor closure on every getter access).
        XCTAssertEqual(AmberTheme.background, AmberTheme.background)
        XCTAssertEqual(AmberTheme.elevatedPanel, AmberTheme.elevatedPanel)
        XCTAssertEqual(AmberTheme.surface, AmberTheme.surface)
        XCTAssertEqual(AmberTheme.surface2, AmberTheme.surface2)
        XCTAssertEqual(AmberTheme.surfaceElevated, AmberTheme.surfaceElevated)
        XCTAssertEqual(AmberTheme.foreground, AmberTheme.foreground)
        XCTAssertEqual(AmberTheme.foreground2, AmberTheme.foreground2)
        XCTAssertEqual(AmberTheme.muted, AmberTheme.muted)
        XCTAssertEqual(AmberTheme.muted2, AmberTheme.muted2)
        XCTAssertEqual(AmberTheme.border, AmberTheme.border)
        XCTAssertEqual(AmberTheme.borderSoft, AmberTheme.borderSoft)
        XCTAssertEqual(AmberTheme.glass, AmberTheme.glass)
        XCTAssertEqual(AmberTheme.glassStrong, AmberTheme.glassStrong)
        XCTAssertEqual(AmberTheme.separator, AmberTheme.separator)
        XCTAssertEqual(AmberTheme.press, AmberTheme.press)
        XCTAssertEqual(AmberTheme.hoverCard, AmberTheme.hoverCard)
        XCTAssertEqual(AmberTheme.activeCard, AmberTheme.activeCard)
        XCTAssertEqual(AmberTheme.section, AmberTheme.section)
        XCTAssertEqual(AmberTheme.avatarActive, AmberTheme.avatarActive)
        XCTAssertEqual(AmberTheme.avatarActiveInk, AmberTheme.avatarActiveInk)
        XCTAssertEqual(AmberTheme.avatarIdle, AmberTheme.avatarIdle)
        XCTAssertEqual(AmberTheme.avatarIdleInk, AmberTheme.avatarIdleInk)
        XCTAssertEqual(AmberTheme.activeAvatarGlow, AmberTheme.activeAvatarGlow)
        XCTAssertEqual(AmberTheme.homeGlassTop, AmberTheme.homeGlassTop)
        XCTAssertEqual(AmberTheme.homeGlassShadowAmbient, AmberTheme.homeGlassShadowAmbient)
        XCTAssertEqual(AmberTheme.cardShadowContact, AmberTheme.cardShadowContact)
        XCTAssertEqual(AmberTheme.cardShadowAmbient, AmberTheme.cardShadowAmbient)

        // Check trait-resolved RGBA matches resolvedCanvasPalette for paper, notion, and design override.
        let lightTrait = UITraitCollection(userInterfaceStyle: .light)
        let darkTrait = UITraitCollection(userInterfaceStyle: .dark)
        let customDesign = AmberThemeDesign(
            light: .init(
                background: "#F4F0E8",
                surface: "#FCFAF4",
                foreground: "#2A2420",
                mutedForeground: "#6B5D54",
                border: "#D6C8BA"
            ),
            dark: .init(
                background: "#17141A",
                surface: "#27232D",
                foreground: "#F4EEE6",
                mutedForeground: "#A9A0B2",
                border: "#4B4150"
            ),
            gradient: nil,
            patterns: [],
            components: .init(shadowOpacity: 0.2)
        )

        let recipes: [(AmberThemeRuntime.Paper, AmberAccentOption, AmberThemeDesign?)] = [
            (.paper, .terracotta, nil),
            (.notion, .notionBlue, nil),
            (.neutral, .steelBlue, customDesign)
        ]

        for (paper, accent, design) in recipes {
            runtime.apply(paper)
            runtime.apply(accent)
            runtime.design = design

            let expectedLight = AmberTheme.resolvedCanvasPalette(paper: paper, design: design, dark: false)
            let expectedDark = AmberTheme.resolvedCanvasPalette(paper: paper, design: design, dark: true)

            assertDynamicColor(AmberTheme.background, trait: lightTrait, equalsHex: expectedLight.background)
            assertDynamicColor(AmberTheme.background, trait: darkTrait, equalsHex: expectedDark.background)
            assertDynamicColor(AmberTheme.foreground, trait: lightTrait, equalsHex: expectedLight.foreground)
            assertDynamicColor(AmberTheme.foreground, trait: darkTrait, equalsHex: expectedDark.foreground)
            assertDynamicColor(AmberTheme.surface2, trait: lightTrait, equalsHex: expectedLight.surface2)
            assertDynamicColor(AmberTheme.surface2, trait: darkTrait, equalsHex: expectedDark.surface2)
        }

        // Verify @Observable tracking still fires on token dependency changes.
        nonisolated(unsafe) var observedPaperChange = false
        withObservationTracking {
            _ = AmberTheme.foreground
        } onChange: {
            observedPaperChange = true
        }
        runtime.apply(AmberThemeRuntime.Paper.white)
        XCTAssertTrue(observedPaperChange, "Changing runtime.paper must notify @Observable readers of AmberTheme.*")

        nonisolated(unsafe) var observedDesignChange = false
        withObservationTracking {
            _ = AmberTheme.background
        } onChange: {
            observedDesignChange = true
        }
        runtime.design = customDesign
        XCTAssertTrue(observedDesignChange, "Changing runtime.design must notify @Observable readers of AmberTheme.*")
    }

    // MARK: - 2. Canvas texture overlays static colors & batched pixel equivalence

    func testCanvasTextureOverlaysStaticColorIdentityAndPixelEquivalence() throws {
        XCTAssertEqual(AmberDotGridOverlay.dotColor, AmberDotGridOverlay.dotColor)
        XCTAssertEqual(AmberPaperGrainOverlay.grainColor, AmberPaperGrainOverlay.grainColor)
        XCTAssertEqual(AmberLineGridOverlay.lineColor, AmberLineGridOverlay.lineColor)
        XCTAssertEqual(AmberLineGridOverlay.dotColor, AmberLineGridOverlay.dotColor)

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let dotActual = try renderPNG(
                AmberDotGridOverlay(spacing: 18, radius: 0.7)
                    .padding(EdgeInsets(top: 7, leading: 11, bottom: 0, trailing: 0))
                    .frame(width: 90, height: 90),
                colorScheme: scheme
            )
            let dotReference = try renderPNG(
                ReferenceDotGridOverlay(spacing: 18, radius: 0.7)
                    .padding(EdgeInsets(top: 7, leading: 11, bottom: 0, trailing: 0))
                    .frame(width: 90, height: 90),
                colorScheme: scheme
            )
            XCTAssertEqual(dotActual, dotReference, "Static-color dot grid must match legacy dynamic-closure pixels in \(scheme)")

            let grainActual = try renderPNG(
                AmberPaperGrainOverlay(cell: 4)
                    .padding(EdgeInsets(top: 5, leading: 3, bottom: 0, trailing: 0))
                    .frame(width: 90, height: 90),
                colorScheme: scheme
            )
            let grainReference = try renderPNG(
                ReferencePaperGrainOverlay(cell: 4)
                    .padding(EdgeInsets(top: 5, leading: 3, bottom: 0, trailing: 0))
                    .frame(width: 90, height: 90),
                colorScheme: scheme
            )
            XCTAssertEqual(grainActual, grainReference, "Static-color paper grain must match legacy dynamic-closure pixels in \(scheme)")

            let lineActual = try renderPNG(
                AmberLineGridOverlay(spacing: 18, lineWidth: 1)
                    .padding(EdgeInsets(top: 7, leading: 11, bottom: 0, trailing: 0))
                    .frame(width: 90, height: 90),
                colorScheme: scheme
            )
            let lineReference = try renderPNG(
                ReferenceLineGridOverlay(spacing: 18, lineWidth: 1)
                    .padding(EdgeInsets(top: 7, leading: 11, bottom: 0, trailing: 0))
                    .frame(width: 90, height: 90),
                colorScheme: scheme
            )
            XCTAssertEqual(lineActual, lineReference, "Static-color line grid must match legacy dynamic-closure pixels including intersections in \(scheme)")
        }
    }

    // MARK: - 3. ThinkingOrbEngine cached/rebuilt plan equivalence & scratch reuse

    func testThinkingOrbPreResolvedPlanMatchesRebuiltPlanPixelsAndReusesScratch() throws {
        let times = [0.0, 0.6, 1.23, 3.77]
        for state in OrbState.allCases {
            for preset in [OrbPreset.small, OrbPreset.large] {
                let resolved = orbResolvePreset(state, preset)
                let size = preset == .small ? 24.0 : 64.0
                var scratch = OrbScratch()
                for dark in [false, true] {
                    for t in times {
                        let renderer = UIGraphicsImageRenderer(size: CGSize(width: size, height: size))
                        let plannedImage = renderer.image { ctx in
                            orbDraw(resolved, ctx.cgContext, size: size, t: t, dark: dark, scratch: &scratch)
                        }
                        // Both entry points use the same painter. This checks plan
                        // reuse; comparison to pre-refactor pixels needs a frozen baseline.
                        let rebuiltPlanImage = renderer.image { ctx in
                            orbDraw(resolved.mode, ctx.cgContext, size: size, t: t, dark: dark, opts: resolved.opts)
                        }
                        XCTAssertEqual(
                            plannedImage.pngData(),
                            rebuiltPlanImage.pngData(),
                            "Orb \(state.rawValue) (\(preset)) t=\(t) dark=\(dark) pixels diverged"
                        )
                    }
                }
            }
        }

        // Verify scratch buffer capacity stabilizes after frame 1 across 120 frames.
        for state in OrbState.allCases {
            let resolved = orbResolvePreset(state, .large)
            var scratch = OrbScratch()
            var firstCapacity = 0
            let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64))
            for frame in 0..<120 {
                _ = renderer.image { ctx in
                    orbDraw(resolved, ctx.cgContext, size: 64, t: Double(frame) * (1.0 / 30.0), dark: true, scratch: &scratch)
                }
                if frame == 0 {
                    firstCapacity = scratch.dots.capacity
                    XCTAssertGreaterThan(firstCapacity, 0)
                } else {
                    XCTAssertEqual(
                        scratch.dots.capacity,
                        firstCapacity,
                        "Scratch buffer grew on frame \(frame) for \(state.rawValue)"
                    )
                }
            }
        }
    }

    // MARK: - 4. Orb & IslandGlow CADisplayLink pause on scene background

    func testOrbAndIslandGlowPauseDisplayLinkOnSceneBackgroundAndResumeOnForeground() {
        let window = makeHostedWindow(size: CGSize(width: 100, height: 100))
        defer {
            window.isHidden = true
        }

        let orb = OrbCanvasView(frame: CGRect(x: 0, y: 0, width: 24, height: 24))
        orb.configure(state: .working, preset: .small, size: 24, speed: 1, paused: false, reduceMotion: false, dark: false)

        let glow = IslandGlowCanvasView(frame: CGRect(x: 0, y: 0, width: 100, height: 48))
        glow.configure(spec: .spectral(rotationPeriod: 14, breathing: true), opacity: 1, paused: false, reduceMotion: false)

        window.addSubview(orb)
        window.addSubview(glow)
        defer {
            orb.removeFromSuperview()
            glow.removeFromSuperview()
        }

        let sceneObject = window.windowScene
        if window.windowScene?.activationState == .background {
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        }
        XCTAssertTrue(orb.isDisplayLinkRunningForTesting)
        XCTAssertTrue(glow.isDisplayLinkRunningForTesting)

        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: sceneObject)
        XCTAssertFalse(orb.isDisplayLinkRunningForTesting)
        XCTAssertFalse(glow.isDisplayLinkRunningForTesting)

        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        XCTAssertTrue(orb.isDisplayLinkRunningForTesting)
        XCTAssertTrue(glow.isDisplayLinkRunningForTesting)
    }

    // MARK: - 5. RelativeTimeFormatter equivalence & AvatarGlow idempotence

    func testRelativeTimeFormatterEquivalenceAndAvatarGlowIdempotentAnimation() throws {
        let reference = Date(timeIntervalSince1970: 1_763_000_000)
        let offsets: [TimeInterval] = [-10, -180, -7200, -86400, -400_000]
        let localeIDs = ["zh-Hans", "en_US", "ja_JP"]

        for localeID in localeIDs {
            let locale = Locale(identifier: localeID)
            let baselineFormatter = RelativeDateTimeFormatter()
            baselineFormatter.locale = locale
            baselineFormatter.unitsStyle = .abbreviated
            for offset in offsets {
                let targetDate = reference.addingTimeInterval(offset)
                let cached = ConversationRelativeTimeFormatter.string(
                    for: targetDate,
                    relativeTo: reference,
                    locale: locale
                )
                let baseline = baselineFormatter.localizedString(for: targetDate, relativeTo: reference)
                XCTAssertEqual(cached, baseline, "Locale \(localeID) offset \(offset) mismatch")
            }
        }

        let driver = AvatarGlowTestDriver()
        let rootView = AvatarGlowTestContainer(driver: driver)
        let hosting = UIHostingController(rootView: rootView)
        let window = makeHostedWindow(size: CGSize(width: 80, height: 80))
        window.rootViewController = hosting
        defer {
            window.rootViewController = nil
            window.isHidden = true
        }
        hosting.view.layoutIfNeeded()
        pumpRunLoop()

        let animatedLayer = try XCTUnwrap(findLayer(in: hosting.view, animationKey: "homeAvatarGlowBreath"))
        let initialAnimation = try XCTUnwrap(animatedLayer.animation(forKey: "homeAvatarGlowBreath"))

        // Unrelated parent re-render must preserve the existing CAAnimation instance (no strip & rebuild).
        driver.tick += 1
        pumpRunLoop()
        let afterTickAnimation = try XCTUnwrap(animatedLayer.animation(forKey: "homeAvatarGlowBreath"))
        XCTAssertTrue(initialAnimation === afterTickAnimation, "Unrelated parent updates must not recreate CAKeyframeAnimation")

        // Reduce motion change must remove the animation, then restore when re-enabled.
        driver.reduceMotion = true
        pumpRunLoop()
        XCTAssertNil(animatedLayer.animation(forKey: "homeAvatarGlowBreath"))

        driver.reduceMotion = false
        pumpRunLoop()
        XCTAssertNotNil(animatedLayer.animation(forKey: "homeAvatarGlowBreath"))
    }

    // MARK: - 6. Persona preset bitmap cache, idle rhythm & zero TimelineView

    func testPersonaPresetFrameCacheEquivalenceIdleRhythmAndZeroTimelineView() throws {
        let medallionSource = try readAppCodeLines("Navigation/AmberPersonaMedallionView.swift")
        XCTAssertFalse(
            medallionSource.contains("TimelineView"),
            "AmberPersonaMedallionView must not schedule any SwiftUI TimelineView"
        )

        let cache = AmberPersonaPresetFrameCache.shared
        cache.clearForTesting()
        defer { cache.clearForTesting() }

        for preset in [AmberPersonaPreset.amberFox, .amberCrystal] {
            for mood in AmberAgentPersonaMood.allCases {
                let first = cache.frames(
                    preset: preset,
                    mood: mood,
                    accentColor: AmberTheme.accent,
                    dark: false,
                    diameter: ChatTopBarLayout.avatarDiameter,
                    scale: 2
                )
                let second = cache.frames(
                    preset: preset,
                    mood: mood,
                    accentColor: AmberTheme.accent,
                    dark: false,
                    diameter: ChatTopBarLayout.avatarDiameter,
                    scale: 2
                )
                XCTAssertEqual(first.count, 4)
                for idx in 0..<4 {
                    XCTAssertTrue(first[idx] === second[idx], "Cache hit must return identical UIImage reference")
                    XCTAssertEqual(first[idx].size.width, ChatTopBarLayout.avatarDiameter, accuracy: 0.5)
                    XCTAssertEqual(first[idx].size.height, ChatTopBarLayout.avatarDiameter, accuracy: 0.5)
                }

                let darkFrames = cache.frames(
                    preset: preset,
                    mood: mood,
                    accentColor: AmberTheme.accent,
                    dark: true,
                    diameter: ChatTopBarLayout.avatarDiameter,
                    scale: 2
                )
                XCTAssertEqual(darkFrames.count, 4)
                XCTAssertFalse(first[0] === darkFrames[0], "Dark mode must cache separate bitmap frames")
            }
        }

        // Verify bitmap equivalence between pre-rendered frames and legacy SwiftUI Canvas math.
        for preset in [AmberPersonaPreset.amberFox, .amberCrystal] {
            let frames = cache.frames(
                preset: preset,
                mood: .idle,
                accentColor: AmberTheme.accent,
                dark: false,
                diameter: ChatTopBarLayout.avatarDiameter,
                scale: 2
            )
            for frame in 0..<4 {
                let expected = try renderPNG(
                    ReferencePersonaCanvasView(
                        preset: preset,
                        mood: .idle,
                        frame: frame,
                        accentColor: AmberTheme.accent
                    ),
                    colorScheme: .light
                )
                let actual = try XCTUnwrap(frames[frame].pngData())
                XCTAssertGreaterThan(actual.count, 100)
                XCTAssertLessThan(
                    try maxNormalizedChannelDifference(actualPNG: actual, referencePNG: expected),
                    0.06,
                    "Pre-rendered \(preset.rawValue) frame \(frame) must visually match SwiftUI Canvas baseline"
                )
            }
        }

        // Verify UIKit player idle rhythm vs active CAKeyframeAnimation and pause/background gating.
        let window = makeHostedWindow(size: CGSize(width: 96, height: 96))
        defer { window.isHidden = true }
        let frames = cache.frames(
            preset: .amberFox,
            mood: .idle,
            accentColor: AmberTheme.accent,
            dark: false,
            diameter: 76,
            scale: 2
        )
        let player = AmberPersonaFramePlayerUIImageView(frame: CGRect(x: 0, y: 0, width: 76, height: 76))
        window.addSubview(player)
        defer { player.removeFromSuperview() }
        let sceneObject = window.windowScene
        if window.windowScene?.activationState == .background {
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        }

        // Idle mood starts calmly on frame 0 with an idle rest timer (no permanent 2Hz loop).
        player.configure(
            frames: frames,
            frameIntervalMs: 550,
            usesIdleRestRhythm: true,
            isPaused: false,
            immediateIdlePreviewToken: 0,
            circularClip: true
        )
        XCTAssertTrue(player.isIdleRestTimerScheduledForTesting)
        XCTAssertFalse(player.isFrameAnimationRunningForTesting)

        // Triggering immediate idle preview runs one burst immediately.
        player.configure(
            frames: frames,
            frameIntervalMs: 550,
            usesIdleRestRhythm: true,
            isPaused: false,
            immediateIdlePreviewToken: 1,
            circularClip: true
        )
        XCTAssertTrue(player.isFrameAnimationRunningForTesting)

        // Running mood runs continuous discrete CAKeyframeAnimation without a rest timer.
        player.configure(
            frames: frames,
            frameIntervalMs: 550,
            usesIdleRestRhythm: false,
            isPaused: false,
            immediateIdlePreviewToken: 1,
            circularClip: true
        )
        XCTAssertTrue(player.isFrameAnimationRunningForTesting)
        XCTAssertFalse(player.isIdleRestTimerScheduledForTesting)

        // Backgrounding pauses immediately and foregrounding resumes.
        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: sceneObject)
        XCTAssertFalse(player.isFrameAnimationRunningForTesting)
        XCTAssertFalse(player.isIdleRestTimerScheduledForTesting)

        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        XCTAssertTrue(player.isFrameAnimationRunningForTesting)

        // Explicit pause stops immediately.
        player.configure(
            frames: frames,
            frameIntervalMs: 550,
            usesIdleRestRhythm: false,
            isPaused: true,
            immediateIdlePreviewToken: 1,
            circularClip: true
        )
        XCTAssertFalse(player.isFrameAnimationRunningForTesting)
    }

    // MARK: - 7. Subagent pixel sprite cache & zero TimelineView

    func testSubAgentPixelSpriteCacheEquivalenceAndZeroTimelineView() throws {
        let source = try readAppCodeLines("Chat/Tools/Presentation/ChatSubAgentPresentation.swift")
        XCTAssertFalse(source.contains("TimelineView"))
        XCTAssertFalse(source.contains("ForEach(ChatSubAgentPixelSpriteLibrary.animatedLayers"))

        let cache = ChatSubAgentPixelSpriteFrameCache.shared
        cache.clearForTesting()
        defer { cache.clearForTesting() }

        let identity = "dq:勇者"
        let spriteIndex = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: identity)
        let frames = cache.frames(spriteIndex: spriteIndex, identity: identity, size: 28, scale: 2)
        let cachedFrames = cache.frames(spriteIndex: spriteIndex, identity: identity, size: 28, scale: 2)
        XCTAssertEqual(frames.count, ChatSubAgentPixelSpriteLibrary.animationStepCount)
        for i in 0..<frames.count {
            XCTAssertTrue(frames[i] === cachedFrames[i])
        }
        // `.hop` has sequence [0, 1, 2, 0]: step 3 reuses step 0 bitmap.
        XCTAssertTrue(frames[0] === frames[3])

        let reference = try renderPNG(
            ReferencePixelSpriteView(identity: identity, size: 28, step: 0),
            colorScheme: .light
        )
        let actual = try XCTUnwrap(frames[0].pngData())
        XCTAssertLessThan(
            try maxNormalizedChannelDifference(actualPNG: actual, referencePNG: reference),
            0.05,
            "Cached pixel sprite bitmap must match legacy SwiftUI ForEach(Path) output"
        )

        let window = makeHostedWindow(size: CGSize(width: 48, height: 48))
        defer { window.isHidden = true }
        let pixelView = ChatSubAgentPixelFrameUIImageView(frame: CGRect(x: 0, y: 0, width: 28, height: 28))
        window.addSubview(pixelView)
        defer { pixelView.removeFromSuperview() }
        let sceneObject = window.windowScene
        if window.windowScene?.activationState == .background {
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        }

        pixelView.configure(frames: frames, frameInterval: 0.4, phase: 1, isRunning: true)
        XCTAssertTrue(pixelView.isFrameAnimationRunningForTesting)

        NotificationCenter.default.post(name: UIScene.didEnterBackgroundNotification, object: sceneObject)
        XCTAssertFalse(pixelView.isFrameAnimationRunningForTesting)

        NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        XCTAssertTrue(pixelView.isFrameAnimationRunningForTesting)

        pixelView.configure(frames: frames, frameInterval: 0.4, phase: 1, isRunning: false)
        XCTAssertFalse(pixelView.isFrameAnimationRunningForTesting)
    }

    // MARK: - 8. DotPlaceholder & TypingDots CADisplayLink off-screen pause & zero TimelineView

    func testDotPlaceholderAndTypingDotsDisplayLinkViewportPauseAndZeroTimelineView() throws {
        let gridSource = try readAppCodeLines("Chat/Media/GeneratedImages/ChatGeneratedImageGrid.swift")
        let supportSource = try readAppCodeLines("ChatMessageListSupport.swift")
        XCTAssertFalse(gridSource.contains("TimelineView"))
        XCTAssertFalse(supportSource.contains("TimelineView"))

        // Viewport visibility gate backed by ChatMediaViewport.
        let size = CGSize(width: 240, height: 180)
        XCTAssertEqual(
            ChatGeneratedImageDotPlaceholder.isVisibleInViewport(
                size: size,
                vertical: CGRect(x: 0, y: 0, width: 390, height: 800),
                horizontal: nil
            ),
            true
        )
        XCTAssertEqual(
            ChatGeneratedImageDotPlaceholder.isVisibleInViewport(
                size: size,
                vertical: nil,
                horizontal: nil
            ),
            true
        )
        // Scrolled just outside the vertical scroll viewport -> immediately false (pauses display link).
        XCTAssertEqual(
            ChatGeneratedImageDotPlaceholder.isVisibleInViewport(
                size: size,
                vertical: CGRect(x: 0, y: 220, width: 390, height: 800),
                horizontal: nil
            ),
            false
        )
        // Far away (.distant) -> false.
        XCTAssertEqual(
            ChatGeneratedImageDotPlaceholder.isVisibleInViewport(
                size: size,
                vertical: CGRect(x: 0, y: -2000, width: 390, height: 500),
                horizontal: nil
            ),
            false
        )

        let window = makeHostedWindow(size: CGSize(width: 260, height: 220))
        defer { window.isHidden = true }
        let sceneObject = window.windowScene
        if window.windowScene?.activationState == .background {
            NotificationCenter.default.post(name: UIScene.willEnterForegroundNotification, object: sceneObject)
        }

        let dotCanvas = ChatGeneratedImageDotCanvasView(frame: CGRect(x: 0, y: 0, width: 200, height: 160))
        dotCanvas.configure(
            accentColor: UIColor(AmberTheme.accent),
            mutedColor: UIColor(AmberTheme.muted),
            paused: false,
            reduceMotion: false,
            dark: false
        )
        let typingCanvas = TypingDotsCanvasView(frame: CGRect(x: 0, y: 0, width: 20, height: 8))
        typingCanvas.configure(
            mutedColor: UIColor(AmberTheme.muted),
            paused: false,
            reduceMotion: false,
            dark: false
        )

        window.addSubview(dotCanvas)
        window.addSubview(typingCanvas)
        defer {
            dotCanvas.removeFromSuperview()
            typingCanvas.removeFromSuperview()
        }

        XCTAssertTrue(dotCanvas.isDisplayLinkRunningForTesting)
        XCTAssertTrue(typingCanvas.isDisplayLinkRunningForTesting)

        // Simulating off-screen / occluded pause -> isDisplayLinkRunning == false immediately.
        dotCanvas.configure(
            accentColor: UIColor(AmberTheme.accent),
            mutedColor: UIColor(AmberTheme.muted),
            paused: true,
            reduceMotion: false,
            dark: false
        )
        typingCanvas.configure(
            mutedColor: UIColor(AmberTheme.muted),
            paused: true,
            reduceMotion: false,
            dark: false
        )
        XCTAssertFalse(dotCanvas.isDisplayLinkRunningForTesting)
        XCTAssertFalse(typingCanvas.isDisplayLinkRunningForTesting)

        // Resume, then detach from window -> stops immediately.
        dotCanvas.configure(
            accentColor: UIColor(AmberTheme.accent),
            mutedColor: UIColor(AmberTheme.muted),
            paused: false,
            reduceMotion: false,
            dark: false
        )
        XCTAssertTrue(dotCanvas.isDisplayLinkRunningForTesting)
        dotCanvas.removeFromSuperview()
        XCTAssertFalse(dotCanvas.isDisplayLinkRunningForTesting)
    }

    // MARK: - 9. Shared 1Hz second ticker & zero TimelineView in Activity/Reasoning/Pending

    func testSharedSecondTickerCoalescesAndZeroTimelineViewInElapsedConsumers() throws {
        let activityBarSource = try readAppCodeLines("ChatSubAgentActivityBar.swift")
        let miscSource = try readAppCodeLines("ChatMiscViews.swift")
        let supportSource = try readAppCodeLines("ChatMessageListSupport.swift")
        XCTAssertFalse(activityBarSource.contains("TimelineView"))
        XCTAssertFalse(miscSource.contains("TimelineView"))
        XCTAssertFalse(supportSource.contains("TimelineView"))

        let ticker = AmberSharedSecondTicker.shared
        let baselineSubscribers = ticker.activeSubscriberCountForTesting

        let window = makeHostedWindow(size: CGSize(width: 240, height: 100))
        defer { window.isHidden = true }

        let labelA = AmberLiveElapsedUILabel(frame: CGRect(x: 0, y: 0, width: 120, height: 20))
        labelA.configure(
            textStyle: .footnote,
            weight: .medium,
            design: .default,
            monospacedDigits: true,
            color: .label,
            isLive: true,
            compressesHorizontally: false,
            formatText: { _ in "思考中 3 秒" },
            formatAccessibilityLabel: nil
        )
        let labelB = AmberLiveElapsedUILabel(frame: CGRect(x: 0, y: 24, width: 120, height: 20))
        labelB.configure(
            textStyle: .caption2,
            weight: .medium,
            design: .rounded,
            monospacedDigits: true,
            color: .secondaryLabel,
            isLive: true,
            compressesHorizontally: true,
            formatText: { _ in "正在查资料… · 4 秒" },
            formatAccessibilityLabel: { _ in "正在查资料…，用时 4 秒" }
        )

        // Detached labels must not subscribe to the timer.
        XCTAssertEqual(ticker.activeSubscriberCountForTesting, baselineSubscribers)

        window.addSubview(labelA)
        window.addSubview(labelB)
        XCTAssertEqual(ticker.activeSubscriberCountForTesting, baselineSubscribers + 2)
        XCTAssertTrue(ticker.isTimerRunningForTesting)
        XCTAssertEqual(labelA.text, "思考中 3 秒")
        XCTAssertEqual(labelB.accessibilityLabel, "正在查资料…，用时 4 秒")

        labelA.removeFromSuperview()
        labelB.removeFromSuperview()
        XCTAssertEqual(ticker.activeSubscriberCountForTesting, baselineSubscribers)
        if baselineSubscribers == 0 {
            XCTAssertFalse(ticker.isTimerRunningForTesting)
        }
    }

    // MARK: - 10. VoiceMessageBar leaf waveform (2 paths) & zero global body subscriptions

    func testVoiceMessageBarLeafWaveformAndZeroGlobalBodySubscriptions() throws {
        let videoSource = try readAppSource("ChatVideoView.swift")
        let barSlice = try XCTUnwrap(videoSource.range(of: "struct VoiceMessageBar: View")).lowerBound
        let barTail = String(videoSource[barSlice...])
        let bodyStart = try XCTUnwrap(barTail.range(of: "var body: some View")).lowerBound
        let toggleStart = try XCTUnwrap(barTail.range(of: "private func toggleTranscript()")).lowerBound
        let bodySlice = String(barTail[bodyStart..<toggleStart])
        XCTAssertFalse(bodySlice.contains("VoiceCallSession.appSession.isActive"))
        XCTAssertFalse(bodySlice.contains("IOSTTSPlayer.shared.isSpeaking"))
        XCTAssertTrue(bodySlice.contains("VoiceWaveformView("))

        // Verify 28 precomputed bar levels match the exact legacy formula.
        let levels = VoiceWaveformView.barLevels(for: 17)
        XCTAssertEqual(levels.count, 28)
        for i in 0..<28 {
            let expected = CGFloat(0.2 + 0.8 * abs(sin(Double(i + 17) * 1.73) * cos(Double(i) * 0.37)))
            XCTAssertEqual(levels[i], expected, accuracy: 0.0001)
        }

        // Verify played/unplayed 2-path split at progress = 0, 0.5, 1.0.
        let atZero = VoiceWaveformView.buildPaths(size: CGSize(width: 112, height: 24), levels: levels, progress: 0)
        XCTAssertTrue(atZero.played.isEmpty)
        XCTAssertFalse(atZero.unplayed.isEmpty)

        let atHalf = VoiceWaveformView.buildPaths(size: CGSize(width: 112, height: 24), levels: levels, progress: 0.5)
        XCTAssertFalse(atHalf.played.isEmpty)
        XCTAssertFalse(atHalf.unplayed.isEmpty)

        let atFull = VoiceWaveformView.buildPaths(size: CGSize(width: 112, height: 24), levels: levels, progress: 1.0)
        XCTAssertFalse(atFull.played.isEmpty)
        XCTAssertTrue(atFull.unplayed.isEmpty)

        // Verify evaluating VoiceMessageBar.body does not register @Observable tracking on IOSTTSPlayer.isSpeaking.
        let clip = VoiceClip(
            url: URL.temporaryDirectory.appending(path: "perf-check.mp3"),
            seconds: 12,
            transcript: "测试语音条"
        )
        let savedSpeaking = IOSTTSPlayer.shared.isSpeaking
        defer { IOSTTSPlayer.shared.isSpeaking = savedSpeaking }
        nonisolated(unsafe) var observedTTSChange = false
        withObservationTracking {
            let host = UIHostingController(rootView: VoiceMessageBar(clip: clip))
            host.view.frame = CGRect(x: 0, y: 0, width: 320, height: 64)
            host.view.layoutIfNeeded()
        } onChange: {
            observedTTSChange = true
        }
        IOSTTSPlayer.shared.isSpeaking = !savedSpeaking
        XCTAssertFalse(
            observedTTSChange,
            "VoiceMessageBar.body must not subscribe to IOSTTSPlayer.shared.isSpeaking"
        )
    }

    // MARK: - 11. ChatTopBarView generic Dialogue & no GeometryReader in chrome

    func testChatTopBarViewGenericConcreteDialogueCompatibilityAndNoGeometryReader() throws {
        let topBarSource = try readAppSource("ChatTopBarView.swift")
        XCTAssertTrue(topBarSource.contains("struct ChatTopBarView<Dialogue: View>: View"))
        XCTAssertTrue(topBarSource.contains("extension ChatTopBarView where Dialogue == AnyView"))
        let chromeStart = try XCTUnwrap(topBarSource.range(of: "private func chrome(includesToolbar: Bool)")).lowerBound
        let islandStart = try XCTUnwrap(topBarSource.range(of: "private func island(maxWidth: CGFloat)")).lowerBound
        let chromeSlice = String(topBarSource[chromeStart..<islandStart])
        XCTAssertFalse(chromeSlice.contains("GeometryReader"), "chrome(includesToolbar:) must use onGeometryChange instead of GeometryReader")
        XCTAssertTrue(chromeSlice.contains(".onGeometryChange(for: CGFloat.self)"))

        // 1. Generic concrete Dialogue (no AnyView type erasure).
        let concreteBar = ChatTopBarView(
            presentation: .idle(.conversationTitle("泛型顶栏")),
            conversationID: "generic-topbar",
            hasMessages: true,
            isGenerating: false,
            notices: [],
            shelfHeight: 360,
            onBack: {},
            onIslandTap: { _ in },
            onCancel: {},
            onOpenConversation: { _ in true },
            onDismiss: { _ in },
            onNewConversation: {},
            loadPreview: { _ in nil },
            previewRevision: { _ in nil },
            dialogue: Text("concrete dialogue")
        )
        XCTAssertTrue(type(of: concreteBar) == ChatTopBarView<Text>.self)

        // 2. Default compatibility initializer omitting dialogue infers AnyView.
        let compatBar = ChatTopBarView(
            presentation: .idle(.conversationTitle("兼容顶栏")),
            conversationID: "compat-topbar",
            hasMessages: true,
            isGenerating: false,
            notices: [],
            shelfHeight: 360,
            onBack: {},
            onIslandTap: { _ in },
            onCancel: {},
            onOpenConversation: { _ in true },
            onDismiss: { _ in },
            onNewConversation: {},
            loadPreview: { _ in nil },
            previewRevision: { _ in nil }
        )
        XCTAssertTrue(type(of: compatBar) == ChatTopBarView<AnyView>.self)
        XCTAssertEqual(ChatTopBarView.shouldTriggerHorizontalBotSwipe(dx: -48, dy: 8), 1)
    }

    // MARK: - Helpers

    private func readAppSource(_ relativePath: String) throws -> String {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("iosApp", isDirectory: true)
        return try String(contentsOf: root.appendingPathComponent(relativePath), encoding: .utf8)
    }

    private func readAppCodeLines(_ relativePath: String) throws -> String {
        try readAppSource(relativePath)
            .components(separatedBy: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private func maxNormalizedChannelDifference(actualPNG: Data, referencePNG: Data) throws -> Double {
        let actualImage = try XCTUnwrap(UIImage(data: actualPNG)?.cgImage)
        let refImage = try XCTUnwrap(UIImage(data: referencePNG)?.cgImage)
        XCTAssertEqual(actualImage.width, refImage.width)
        XCTAssertEqual(actualImage.height, refImage.height)
        let width = actualImage.width
        let height = actualImage.height
        let bytesPerRow = width * 4
        var actualBytes = [UInt8](repeating: 0, count: height * bytesPerRow)
        var refBytes = [UInt8](repeating: 0, count: height * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let draw: (CGImage, inout [UInt8]) -> Void = { cg, buffer in
            buffer.withUnsafeMutableBytes { raw in
                guard let ctx = CGContext(
                    data: raw.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                ) else { return }
                ctx.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
        draw(actualImage, &actualBytes)
        draw(refImage, &refBytes)

        var totalAbsDiff: Double = 0
        for i in 0..<actualBytes.count {
            totalAbsDiff += abs(Double(actualBytes[i]) - Double(refBytes[i])) / 255.0
        }
        return totalAbsDiff / Double(max(1, actualBytes.count))
    }

    private func assertDynamicColor(
        _ color: Color,
        trait: UITraitCollection,
        equalsHex expectedHex: UInt32,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let actual = UIColor(color).resolvedColor(with: trait)
        let expected = UIColor(hex: expectedHex)
        var ar: CGFloat = 0, ag: CGFloat = 0, ab: CGFloat = 0, aa: CGFloat = 0
        var er: CGFloat = 0, eg: CGFloat = 0, eb: CGFloat = 0, ea: CGFloat = 0
        actual.getRed(&ar, green: &ag, blue: &ab, alpha: &aa)
        expected.getRed(&er, green: &eg, blue: &eb, alpha: &ea)
        XCTAssertEqual(ar, er, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(ag, eg, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(ab, eb, accuracy: 0.002, file: file, line: line)
        XCTAssertEqual(aa, ea, accuracy: 0.002, file: file, line: line)
    }

    private func renderPNG<V: View>(_ view: V, colorScheme: ColorScheme) throws -> Data {
        let renderer = ImageRenderer(content: view.environment(\.colorScheme, colorScheme))
        renderer.scale = 2
        let image = try XCTUnwrap(renderer.uiImage)
        return try XCTUnwrap(image.pngData())
    }

    private func makeHostedWindow(size: CGSize) -> UIWindow {
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        window.frame = CGRect(origin: .zero, size: size)
        window.isHidden = false
        return window
    }

    private func pumpRunLoop() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
    }

    private func findLayer(in view: UIView, animationKey: String) -> CALayer? {
        if view.layer.animation(forKey: animationKey) != nil {
            return view.layer
        }
        for subview in view.subviews {
            if let match = findLayer(in: subview, animationKey: animationKey) {
                return match
            }
        }
        return nil
    }
}

// MARK: - Reference unbatched overlay baselines

private enum AmberCanvasGridPhase {
    static func firstLocal(globalOrigin: CGFloat, spacing: CGFloat, base: CGFloat = 0) -> CGFloat {
        let shifted = globalOrigin - base
        let rem = shifted.truncatingRemainder(dividingBy: spacing)
        let positive = rem >= 0 ? rem : rem + spacing
        return positive == 0 ? 0 : spacing - positive
    }
}

private struct ReferenceDotGridOverlay: View {
    let spacing: CGFloat
    let radius: CGFloat

    var body: some View {
        let color = Color(uiColor: UIColor { trait in
            let dark = trait.userInterfaceStyle == .dark
            let hex: UInt32 = dark ? 0xF4F1ED : 0x281F14
            return UIColor(hex: hex, alpha: dark ? AmberDotGridOverlay.darkAlpha : AmberDotGridOverlay.lightAlpha)
        })
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let half = spacing * 0.5
            let x0 = AmberCanvasGridPhase.firstLocal(globalOrigin: origin.x, spacing: spacing, base: half)
            let y0 = AmberCanvasGridPhase.firstLocal(globalOrigin: origin.y, spacing: spacing, base: half)
            Canvas { context, size in
                var y = y0 - spacing
                while y < size.height + spacing {
                    var x = x0 - spacing
                    while x < size.width + spacing {
                        let rect = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                        context.fill(Path(ellipseIn: rect), with: .color(color))
                        x += spacing
                    }
                    y += spacing
                }
            }
        }
    }
}

private struct ReferencePaperGrainOverlay: View {
    let cell: CGFloat

    var body: some View {
        let color = Color(uiColor: UIColor { trait in
            let dark = trait.userInterfaceStyle == .dark
            let hex: UInt32 = dark ? 0xF4F1ED : 0x281F14
            return UIColor(hex: hex, alpha: dark ? AmberPaperGrainOverlay.darkAlpha : AmberPaperGrainOverlay.lightAlpha)
        })
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let x0 = AmberCanvasGridPhase.firstLocal(globalOrigin: origin.x, spacing: cell)
            let y0 = AmberCanvasGridPhase.firstLocal(globalOrigin: origin.y, spacing: cell)
            Canvas { context, size in
                var y = y0 - cell
                while y < size.height + cell {
                    var x = x0 - cell
                    while x < size.width + cell {
                        let gx = Int(((origin.x + x) / cell).rounded(.down))
                        let gy = Int(((origin.y + y) / cell).rounded(.down))
                        let h = (gx &* 374_761) &+ (gy &* 668_265)
                        if h & 0x7 == 0 {
                            context.fill(Path(CGRect(x: x, y: y, width: 1, height: 1)), with: .color(color))
                        }
                        x += cell
                    }
                    y += cell
                }
            }
        }
    }
}

private struct ReferenceLineGridOverlay: View {
    let spacing: CGFloat
    let lineWidth: CGFloat

    var body: some View {
        let line = Color(uiColor: UIColor { trait in
            let dark = trait.userInterfaceStyle == .dark
            let hex: UInt32 = dark ? 0xF4F1ED : 0x281F14
            return UIColor(hex: hex, alpha: dark ? 0.11 : 0.08)
        })
        let dot = Color(uiColor: UIColor { trait in
            let dark = trait.userInterfaceStyle == .dark
            let hex: UInt32 = dark ? 0xF4F1ED : 0x281F14
            return UIColor(hex: hex, alpha: dark ? 0.14 : 0.10)
        })
        GeometryReader { geo in
            let origin = geo.frame(in: .global).origin
            let x0 = AmberCanvasGridPhase.firstLocal(globalOrigin: origin.x, spacing: spacing)
            let y0 = AmberCanvasGridPhase.firstLocal(globalOrigin: origin.y, spacing: spacing)
            Canvas { context, size in
                var x = x0 - spacing
                while x <= size.width + spacing {
                    var path = Path()
                    path.move(to: CGPoint(x: x, y: 0))
                    path.addLine(to: CGPoint(x: x, y: size.height))
                    context.stroke(path, with: .color(line), lineWidth: lineWidth)
                    x += spacing
                }
                var y = y0 - spacing
                while y <= size.height + spacing {
                    var path = Path()
                    path.move(to: CGPoint(x: 0, y: y))
                    path.addLine(to: CGPoint(x: size.width, y: y))
                    context.stroke(path, with: .color(line), lineWidth: lineWidth)
                    y += spacing
                }
                let r: CGFloat = 0.65
                y = y0 - spacing
                while y <= size.height + spacing {
                    x = x0 - spacing
                    while x <= size.width + spacing {
                        let rect = CGRect(x: x - r, y: y - r, width: r * 2, height: r * 2)
                        context.fill(Path(ellipseIn: rect), with: .color(dot))
                        x += spacing
                    }
                    y += spacing
                }
            }
        }
    }
}

@MainActor
@Observable
private final class AvatarGlowTestDriver {
    var tick = 0
    var start = Date()
    var reduceMotion = false
}

private struct AvatarGlowTestContainer: View {
    let driver: AvatarGlowTestDriver

    var body: some View {
        let _ = driver.tick
        AvatarGlowOpacityHost(
            start: driver.start,
            reduceMotion: driver.reduceMotion,
            glowColor: AmberTheme.activeAvatarGlow
        ) {
            Circle()
                .fill(AmberTheme.activeAvatarGlow)
                .frame(width: 44, height: 44)
        }
        .frame(width: 52, height: 52)
    }
}

// MARK: - Reference Persona & Pixel Sprite Baselines

private struct ReferencePersonaCanvasView: View {
    let preset: AmberPersonaPreset
    let mood: AmberAgentPersonaMood
    let frame: Int
    let accentColor: Color
    private var diameter: CGFloat { ChatTopBarLayout.avatarDiameter }
    private var pose: AmberPersonaPose { .pose(for: mood, frame: frame) }

    var body: some View {
        Group {
            if preset == .amberCrystal {
                Canvas { context, size in
                    let w = size.width
                    let h = size.height
                    let cx = w * 0.5
                    let cy = h * 0.47 + h * pose.headDrop
                    let pulse = CGFloat(1 + [-0.02, 0.015, 0.03, 0.0][max(0, min(3, frame))])
                    let r = w * 0.25 * pulse
                    let eyeOpen = max(0.08, min(1.25, pose.eyeOpen))

                    context.drawLayer { layer in
                        layer.translateBy(x: cx, y: cy)
                        layer.rotate(by: .radians(pose.tilt))
                        layer.translateBy(x: -cx, y: -cy)

                        var gem = Path()
                        gem.move(to: CGPoint(x: cx, y: cy - r * 1.15))
                        gem.addLine(to: CGPoint(x: cx + r * 0.95, y: cy - r * 0.2))
                        gem.addLine(to: CGPoint(x: cx + r * 0.65, y: cy + r * 0.95))
                        gem.addLine(to: CGPoint(x: cx - r * 0.65, y: cy + r * 0.95))
                        gem.addLine(to: CGPoint(x: cx - r * 0.95, y: cy - r * 0.2))
                        gem.closeSubpath()
                        layer.fill(gem, with: .color(accentColor))

                        let eyeR = max(1.7, w * 0.032)
                        let eyeH = max(1.0, eyeR * 2 * eyeOpen)
                        for sign in [-1.0, 1.0] {
                            let ex = cx + CGFloat(sign) * w * 0.075 + w * pose.gazeX
                            let ey = cy - h * 0.02 + h * pose.gazeY
                            layer.fill(
                                Path(ellipseIn: CGRect(x: ex - eyeR, y: ey - eyeH * 0.5, width: eyeR * 2, height: eyeH)),
                                with: .color(.white)
                            )
                        }
                    }
                }
            } else {
                Canvas { context, size in
                    let w = size.width
                    let h = size.height
                    let cx = w * 0.5
                    let cy = h * 0.51 + h * pose.headDrop
                    let eyeOpen = max(0.07, min(1.25, pose.eyeOpen))

                    context.drawLayer { layer in
                        layer.translateBy(x: cx, y: cy)
                        layer.rotate(by: .radians(pose.tilt))
                        layer.translateBy(x: -cx, y: -cy)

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
                            layer.fill(ear, with: .color(accentColor))

                            var inner = Path()
                            inner.move(to: CGPoint(x: cx + s * w * 0.19, y: cy - h * 0.09))
                            inner.addLine(to: tip)
                            inner.addLine(to: CGPoint(x: cx + s * w * 0.10, y: cy - h * 0.14))
                            inner.closeSubpath()
                            layer.fill(inner, with: .color(AmberTheme.background.opacity(0.92)))
                        }

                        let headW = w * 0.48
                        let headH = h * 0.38
                        let headRect = CGRect(x: cx - headW * 0.5, y: cy - headH * 0.48, width: headW, height: headH)
                        layer.fill(
                            Path(roundedRect: headRect, cornerRadius: headH * 0.46, style: .continuous),
                            with: .color(accentColor)
                        )

                        let cheekW = w * 0.39
                        let cheekH = h * 0.20
                        let cheekRect = CGRect(x: cx - cheekW * 0.5, y: cy - cheekH * 0.10, width: cheekW, height: cheekH)
                        layer.fill(
                            Path(roundedRect: cheekRect, cornerRadius: cheekH * 0.48, style: .continuous),
                            with: .color(AmberTheme.background)
                        )

                        let eyeY = cy - h * 0.04 + h * pose.gazeY
                        let eyeOffset = w * 0.095
                        let eyeR = max(1.8, w * 0.036)
                        let eyeH = max(1.1, eyeR * 2 * eyeOpen)

                        for sign in [-1.0, 1.0] {
                            let ex = cx + CGFloat(sign) * eyeOffset + w * pose.gazeX
                            let rect = CGRect(x: ex - eyeR, y: eyeY - eyeH * 0.5, width: eyeR * 2, height: eyeH)
                            layer.fill(Path(ellipseIn: rect), with: .color(AmberTheme.foreground))
                            guard eyeOpen > 0.45 else { continue }
                            let specR = max(0.7, eyeR * 0.36)
                            layer.fill(
                                Path(ellipseIn: CGRect(
                                    x: ex - eyeR * 0.35 + w * pose.gazeX * 0.4,
                                    y: eyeY - eyeR * 0.45,
                                    width: specR * 2,
                                    height: specR * 2
                                )),
                                with: .color(.white.opacity(0.92))
                            )
                        }

                        let noseR = max(1.4, w * 0.023)
                        layer.fill(
                            Path(ellipseIn: CGRect(
                                x: cx - noseR,
                                y: cy + h * 0.03 - noseR + h * pose.gazeY * 0.4,
                                width: noseR * 2,
                                height: noseR * 2
                            )),
                            with: .color(AmberTheme.foreground)
                        )
                    }
                }
            }
        }
        .scaleEffect(1.16)
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
    }
}

private struct ReferencePixelSpriteView: View {
    let identity: String
    let size: CGFloat
    let step: Int

    var body: some View {
        let spriteIndex = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: identity)
        ZStack {
            RoundedRectangle(cornerRadius: max(4, size * 0.24), style: .continuous)
                .fill(ChatSubAgentPixelSpriteLibrary.background(for: identity))
            ForEach(ChatSubAgentPixelSpriteLibrary.animatedLayers(forSprite: spriteIndex, identity: identity, step: step)) { layer in
                layer.fill(layer.color)
            }
            .padding(size * 0.10)
        }
        .frame(width: size, height: size)
    }
}
