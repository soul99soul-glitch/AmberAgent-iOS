import Observation
import UIKit
import XCTest
@testable import iosApp

@MainActor
final class IOSWave1PerformanceTests: XCTestCase {

    // MARK: - 1. Thermal & Low Power Policy

    func testThermalPowerPolicyDefersOnFairOrLowPowerOnly() {
        XCTAssertFalse(
            IOSThermalPowerPolicy.shouldDeferBackgroundWork(
                thermalState: .nominal,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            IOSThermalPowerPolicy.shouldDeferBackgroundWork(
                thermalState: .fair,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            IOSThermalPowerPolicy.shouldDeferBackgroundWork(
                thermalState: .serious,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            IOSThermalPowerPolicy.shouldDeferBackgroundWork(
                thermalState: .critical,
                isLowPowerModeEnabled: false
            )
        )
        XCTAssertTrue(
            IOSThermalPowerPolicy.shouldDeferBackgroundWork(
                thermalState: .nominal,
                isLowPowerModeEnabled: true
            )
        )
    }

    // MARK: - 2. Audio Keep-Alive Foreground Suppression & Background Activation

    @MainActor
    private final class AudioSpy: BackgroundAudioKeepAliveControlling {
        var isActive = false
        var isStartingOrActive: Bool { isActive }
        var hasPlaybackIntent = false
        var startCount = 0
        var stopCount = 0
        func start() {
            startCount += 1
            hasPlaybackIntent = true
            isActive = true
        }
        func stop() {
            stopCount += 1
            hasPlaybackIntent = false
            isActive = false
        }
    }

    @MainActor
    private final class LocationSpy: BackgroundLocationKeepAliveControlling {
        var isActive = false
        func setNeeded(_ needed: Bool) { isActive = needed }
    }

    func testForegroundKeepAliveSuppressesAudioUntilBackgroundAndStopsWhenReturningForeground() {
        let audio = AudioSpy()
        let location = LocationSpy()
        var isForeground = true

        let keepAlive = BackgroundGenerationKeepAlive(
            beginBackgroundTask: { _, _ in UIBackgroundTaskIdentifier(rawValue: 1) },
            endBackgroundTask: { _ in },
            submitTaskRequest: { _ in },
            cancelTaskRequest: { _ in },
            registerLaunchHandler: { _, _ in true },
            isApplicationForeground: { isForeground },
            audioKeepAlive: audio,
            locationKeepAlive: location,
            isAudioKeepAliveEnabled: { true }
        )

        keepAlive.begin("run-fg", title: "Amber", subtitle: "Running", submitSystemTask: false, allowsAudioLeg: true)
        XCTAssertFalse(audio.isActive, "Foreground generation must not spin up AVAudioEngine")
        XCTAssertEqual(audio.startCount, 0)
        XCTAssertTrue(location.isActive, "The location session must be prepared while still in the foreground")

        isForeground = false
        NotificationCenter.default.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        XCTAssertTrue(audio.isActive, "Entering background with unadopted eligible lease must engage audio keep-alive")
        XCTAssertEqual(audio.startCount, 1)

        audio.isActive = false // An interruption stopped playback, but it can still resume.
        NotificationCenter.default.post(name: UIApplication.willEnterForegroundNotification, object: nil)
        XCTAssertFalse(audio.isActive, "Returning to foreground must stop silent audio keep-alive immediately")
        XCTAssertFalse(audio.hasPlaybackIntent, "An interrupted player must also lose its restart intent")

        isForeground = true
        keepAlive.end("run-fg")
    }

    // MARK: - 3. Zero-Alloc AssistantBubbleSplit Fast Path

    func testAssistantBubbleSplitFastPathPreservesAngleBracketsAndSplitsExplicitTags() {
        let codeAndMath = "Use Array<String> where a < b and <div>ok</div>."
        XCTAssertEqual(splitExplicitAssistantBubbles(text: codeAndMath), [codeAndMath])
        XCTAssertEqual(stripAssistantBubbleSplitMarkers(text: codeAndMath), codeAndMath)

        let explicit = "First bubble\n<AMBER-SPLIT />\nSecond bubble"
        XCTAssertEqual(splitExplicitAssistantBubbles(text: explicit), ["First bubble", "Second bubble"])

        let streamingTail = "Hello world\n<amber-sp"
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: streamingTail, stripIncompleteStreamingTail: true),
            ["Hello world"]
        )
        XCTAssertEqual(
            splitExplicitAssistantBubbles(text: "Hello <T> world", stripIncompleteStreamingTail: true),
            ["Hello <T> world"]
        )
    }

    // MARK: - 4. Cached Pixel Sprite Geometry

    func testCachedPixelSpriteMatchesVectorPixelsAtFractionalScale() throws {
        let identity = "subagent/勇者/worker-1"
        let spriteIndex = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: identity)
        let rect = CGRect(x: 0.5, y: 1.25, width: 17, height: 19)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 3
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24), format: format)
        func pixels(_ path: CGPath) -> Data? {
            renderer.image { context in
                context.cgContext.setFillColor(UIColor.black.cgColor)
                context.cgContext.addPath(path)
                context.cgContext.fillPath()
            }.pngData()
        }
        for step in ChatSubAgentPixelSpriteLibrary.stepSequence(forSprite: spriteIndex).indices {
            let layers = ChatSubAgentPixelSpriteLibrary.animatedLayers(forSprite: spriteIndex, identity: identity, step: step)
            for layer in layers {
                let reference = HomePixelSitShape(bits: layer.bits).path(in: rect)
                XCTAssertEqual(
                    try XCTUnwrap(pixels(layer.path(in: rect).cgPath)),
                    try XCTUnwrap(pixels(reference.cgPath))
                )
            }
        }
    }

    // MARK: - 5. Narrow hasDraftText Observation Boundary

    func testConversationRunStateHasDraftTextOnlyNotifiesOnEmptyBoundary() {
        let state = ChatConversationRunState(conversationId: nil)
        XCTAssertFalse(state.hasDraftText)

        nonisolated(unsafe) var notifications = 0
        withObservationTracking {
            _ = state.hasDraftText
        } onChange: {
            notifications += 1
        }
        state.inputText = "a"
        XCTAssertTrue(state.hasDraftText)
        XCTAssertEqual(notifications, 1, "Empty -> non-empty must notify hasDraftText observers")

        withObservationTracking {
            _ = state.hasDraftText
        } onChange: {
            notifications += 1
        }
        state.inputText = "ab"
        state.inputText = "abc"
        XCTAssertEqual(notifications, 1, "Subsequent keystrokes while non-empty must not notify hasDraftText observers")

        state.inputText = ""
        XCTAssertFalse(state.hasDraftText)
        XCTAssertEqual(notifications, 2, "Non-empty -> empty must notify hasDraftText observers")
    }
}
