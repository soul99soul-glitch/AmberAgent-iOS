import ImageIO
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import iosApp

@MainActor
final class AmberPersonaMotionAvatarTests: XCTestCase {

    func testSpecialistBotAnimatedPortrait() throws {
        let gif = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.08, 0.16], side: 120)
        let portrait = try SpecialistBotPortrait(gif)
        for bytes in [portrait.data, try SpecialistBotPortrait(portrait.data).data] {
            let source = try XCTUnwrap(AmberAnimatedImageDecoder.imageSource(data: bytes))
            let meta = try XCTUnwrap(AmberAnimatedImageDecoder.inspectMetadata(source: source))
            XCTAssertEqual(meta.frameCount, 2)
            XCTAssertEqual(meta.frameDelaysMs, [80, 160])
            XCTAssertNotNil(AmberAnimatedImageDecoder.decodeThumbnail(from: source, at: 1, maxPixelSize: 96))
        }
    }

    /// Synthesizes an in-memory variable-delay GIF so CI/sandbox tests never depend on external files.
    private func makeSyntheticVariableDelayGIF(delaysSeconds: [Double], side: Int = 80) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data,
            UTType.gif.identifier as CFString,
            delaysSeconds.count,
            nil
        ) else {
            throw NSError(domain: "AmberPersonaMotionAvatarTests", code: 1)
        }
        let gifProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [
                kCGImagePropertyGIFLoopCount: 0
            ]
        ]
        CGImageDestinationSetProperties(destination, gifProps as CFDictionary)

        for (idx, delay) in delaysSeconds.enumerated() {
            let color = UIColor(
                hue: CGFloat(idx) / CGFloat(max(1, delaysSeconds.count)),
                saturation: 0.72,
                brightness: 0.85,
                alpha: 1.0
            )
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { ctx in
                color.setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
            guard let cgImage = image.cgImage else {
                throw NSError(domain: "AmberPersonaMotionAvatarTests", code: 2)
            }
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFUnclampedDelayTime: delay,
                    kCGImagePropertyGIFDelayTime: delay,
                ]
            ]
            CGImageDestinationAddImage(destination, cgImage, frameProps as CFDictionary)
        }

        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "AmberPersonaMotionAvatarTests", code: 3)
        }
        return data as Data
    }

    func testVariableDelayGIFParsingPreservesSub300msNativeTimingsAndOnDemandThumbnails() throws {
        let gifData = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.04, 0.08, 0.50])
        let source = try XCTUnwrap(AmberAnimatedImageDecoder.imageSource(data: gifData))
        let metadata = try XCTUnwrap(AmberAnimatedImageDecoder.inspectMetadata(source: source))
        XCTAssertTrue(metadata.isAnimated)
        XCTAssertEqual(metadata.frameCount, 3)
        XCTAssertEqual(metadata.frameDelaysMs, [40, 80, 500])
        XCTAssertEqual(metadata.totalDurationMs, 620)
        XCTAssertEqual(AmberAnimatedImageDecoder.preferredFileExtension(for: source), "gif")

        for index in 0..<metadata.frameCount {
            let thumb = try XCTUnwrap(
                AmberAnimatedImageDecoder.decodeThumbnail(from: source, at: index, maxPixelSize: 64)
            )
            XCTAssertEqual(thumb.size, CGSize(width: 64, height: 64))
        }
    }

    func testMuseIdleRhythmPolicyBoundsRestIntervalsBetweenSixAndTwelveSeconds() {
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.minPauseSeconds, 6.0, accuracy: 0.001)
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.maxPauseSeconds, 12.0, accuracy: 0.001)
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.restDurationSeconds(randomUnit: 0.0), 6.0, accuracy: 0.001)
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.restDurationSeconds(randomUnit: 0.5), 9.0, accuracy: 0.001)
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.restDurationSeconds(randomUnit: 1.0), 12.0, accuracy: 0.001)
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.restDurationSeconds(randomUnit: -2.0), 6.0, accuracy: 0.001)
        XCTAssertEqual(AmberPersonaIdleRhythmPolicy.restDurationSeconds(randomUnit: 3.5), 12.0, accuracy: 0.001)
        for _ in 0..<20 {
            let value = AmberPersonaIdleRhythmPolicy.restDurationSeconds()
            XCTAssertGreaterThanOrEqual(value, 6.0)
            XCTAssertLessThanOrEqual(value, 12.0)
        }
    }

    func testFourStateToolRoutingAndFallbackChains() {
        // 1. Handoff / cross-device tools
        for tool in [
            "handoff_to_device",
            "delegate_to",
            "relay_send_to_device",
            "send_to_device",
            "device_wake",
            "device_list",
            "device_send_file",
            "device_call",
            "device_screen_snapshot",
            "device_screen_record",
        ] {
            XCTAssertEqual(
                AmberPersonaMotionSlot.resolve(mood: .running, activeToolName: tool),
                .handoff,
                "Expected \(tool) to route to .handoff"
            )
        }

        // 2. Searching / retrieval tools & web browsing
        for tool in [
            "web_search",
            "search",
            "memory_search",
            "memory_query",
            "read_file",
            "workspace_file_read",
            "file_search",
            "grep",
        ] {
            XCTAssertEqual(
                AmberPersonaMotionSlot.resolve(mood: .running, activeToolName: tool),
                .searching,
                "Expected \(tool) to route to .searching"
            )
        }
        XCTAssertEqual(
            AmberPersonaMotionSlot.resolve(mood: .running, activeToolName: nil, isWebBrowsing: true),
            .searching
        )
        XCTAssertEqual(AmberPersonaMotionSlot.classifyTool(name: "memory_tool", input: #"{"action":"search"}"#), .searching)
        XCTAssertEqual(AmberPersonaMotionSlot.classifyTool(name: "memory_tool", input: #"{"action":"write"}"#), .working)

        // 3. Working / general execution / internal tool_search / idle / legacy moods
        XCTAssertEqual(AmberPersonaMotionSlot.resolve(mood: .running, activeToolName: "tool_search"), .working)
        XCTAssertEqual(
            AmberPersonaMotionSlot.classifyTool(name: "tool_search", title: "正在查找可用工具"),
            .working,
            "Internal tool_search must stay on .working instead of flashing .searching"
        )
        XCTAssertEqual(AmberPersonaMotionSlot.resolve(mood: .running, activeToolName: "write_file"), .working)
        XCTAssertEqual(AmberPersonaMotionSlot.resolve(mood: .running, activeToolName: nil), .working)
        XCTAssertEqual(AmberPersonaMotionSlot.resolve(mood: .idle), .idle)
        XCTAssertEqual(AmberPersonaMotionSlot.resolve(mood: .needsInput), .idle)
        XCTAssertEqual(AmberPersonaMotionSlot.resolve(mood: .blocked), .idle)

        // 4. Fallback chain contracts
        XCTAssertEqual(AmberPersonaMotionSlot.handoff.fallbackChain, [.handoff, .working, .idle])
        XCTAssertEqual(AmberPersonaMotionSlot.searching.fallbackChain, [.searching, .working, .idle])
        XCTAssertEqual(AmberPersonaMotionSlot.working.fallbackChain, [.working, .idle])
        XCTAssertEqual(AmberPersonaMotionSlot.idle.fallbackChain, [.idle])
        XCTAssertEqual(AmberPersonaMotionSlot.fallbackChain(for: .needsInput), [.idle, .working])
        XCTAssertEqual(AmberPersonaMotionSlot.fallbackChain(for: .blocked), [.idle, .working])
    }

    func testLocalMotionSlotPersistenceCrudFallbackAndNoCloudSoulSync() throws {
        let suite = "AmberPersonaMotionStorage.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = AmberPersonaStore(defaults: defaults, storageDirectory: tempDir)
        XCTAssertEqual(store.preset, .amberFox)
        XCTAssertFalse(store.hasCustomMotionSlots)
        XCTAssertNil(store.resolvedMotionSlot(for: .idle))

        // 1. Import idle GIF -> activates customPortrait locally without cloud sync preset ID.
        let idleGIF = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.05, 0.25])
        XCTAssertTrue(store.saveMotionSlot(.idle, data: idleGIF, originalFileName: "01-idle.gif"))
        XCTAssertEqual(store.preset, .customPortrait)
        XCTAssertNil(AgentSoulStore.syncableAvatarPresetId(for: store.preset), "Custom motion avatars must never sync to /v2/soul")
        XCTAssertEqual(store.configuredMotionSlotCount, 1)
        XCTAssertEqual(store.motionSlots[.idle]?.frameCount, 2)
        XCTAssertEqual(store.motionSlots[.idle]?.totalDurationMs, 300)
        let idleURL = try XCTUnwrap(store.resolvedMotionSlot(for: .idle)?.url)
        XCTAssertFalse(store.saveMotionSlot(.idle, data: Data(idleGIF.prefix(35))))
        XCTAssertEqual(try Data(contentsOf: idleURL), idleGIF)
        XCTAssertEqual(store.resolvedMotionSlot(for: .idle)?.url, idleURL)

        let manifestURL = idleURL.deletingLastPathComponent().appendingPathComponent("motion_slots_manifest.json")
        let manifest = try Data(contentsOf: manifestURL)
        try FileManager.default.removeItem(at: manifestURL)
        try FileManager.default.createDirectory(at: manifestURL, withIntermediateDirectories: false)
        XCTAssertFalse(store.saveMotionSlot(.idle, data: idleGIF))
        XCTAssertEqual(store.resolvedMotionSlot(for: .idle)?.url, idleURL)
        XCTAssertEqual(try Data(contentsOf: idleURL), idleGIF)
        try FileManager.default.removeItem(at: manifestURL)
        try manifest.write(to: manifestURL)

        // Unconfigured working / handoff / searching fall back cleanly to idle.
        XCTAssertEqual(store.resolvedMotionSlot(for: .running, requestedSlot: .working)?.slot, .idle)
        XCTAssertEqual(store.resolvedMotionSlot(for: .running, requestedSlot: .handoff)?.slot, .idle)
        XCTAssertEqual(store.resolvedMotionSlot(for: .running, requestedSlot: .searching)?.slot, .idle)

        // 2. Import working GIF -> handoff & searching now fall back to working (not idle).
        let workingGIF = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.06, 0.06, 0.20])
        XCTAssertTrue(store.saveMotionSlot(.working, data: workingGIF, originalFileName: "02-working.gif"))
        XCTAssertEqual(store.resolvedMotionSlot(for: .running, requestedSlot: .working)?.slot, .working)
        XCTAssertEqual(store.resolvedMotionSlot(for: .running, requestedSlot: .handoff)?.slot, .working)
        XCTAssertEqual(store.resolvedMotionSlot(for: .running, requestedSlot: .searching)?.slot, .working)
        // Legacy needsInput / blocked fall back to idle first.
        XCTAssertEqual(store.resolvedMotionSlot(for: .needsInput)?.slot, .idle)
        XCTAssertEqual(store.resolvedMotionSlot(for: .blocked)?.slot, .idle)

        // 3. Import handoff & searching -> direct hits, survive store reload.
        let handoffGIF = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.07, 0.40])
        let searchingGIF = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.07, 0.07])
        XCTAssertTrue(store.saveMotionSlot(.handoff, data: handoffGIF, originalFileName: "03-handoff.gif"))
        XCTAssertTrue(store.saveMotionSlot(.searching, data: searchingGIF, originalFileName: "04-searching.gif"))
        XCTAssertEqual(store.configuredMotionSlotCount, 4)

        store.saveCustomAvatar(try XCTUnwrap(store.motionSlotThumbnail(for: .idle)))
        XCTAssertFalse(store.hasActiveCustomMotionAvatar)
        let reloaded = AmberPersonaStore(defaults: defaults, storageDirectory: tempDir)
        XCTAssertEqual(reloaded.preset, .customPortrait)
        XCTAssertEqual(reloaded.configuredMotionSlotCount, 4)
        XCTAssertFalse(reloaded.hasActiveCustomMotionAvatar)
        reloaded.activateMotionAvatar()
        XCTAssertTrue(reloaded.hasActiveCustomMotionAvatar)
        XCTAssertEqual(reloaded.resolvedMotionSlot(for: .running, requestedSlot: .handoff)?.slot, .handoff)
        XCTAssertEqual(reloaded.resolvedMotionSlot(for: .running, requestedSlot: .searching)?.slot, .searching)
        XCTAssertNotNil(reloaded.motionSlotThumbnail(for: .idle))

        // 4. Clear single slot -> falls back to working; resetToDefault clears all slots and restores amberFox.
        reloaded.clearMotionSlot(.handoff)
        XCTAssertEqual(reloaded.configuredMotionSlotCount, 3)
        XCTAssertNil(reloaded.motionSlots[.handoff])
        XCTAssertEqual(reloaded.resolvedMotionSlot(for: .running, requestedSlot: .handoff)?.slot, .working)

        reloaded.resetToDefault()
        XCTAssertEqual(reloaded.preset, .amberFox)
        XCTAssertFalse(reloaded.hasCustomMotionSlots)
        XCTAssertNil(reloaded.resolvedMotionSlot(for: .idle))

        let afterReset = AmberPersonaStore(defaults: defaults, storageDirectory: tempDir)
        XCTAssertEqual(afterReset.preset, .amberFox)
        XCTAssertFalse(afterReset.hasCustomMotionSlots)
    }

    func testPriorityRoutingAndMotionStabilizerPreventsPingPong() {
        // Priority: handoff > searching > working regardless of tool order
        XCTAssertEqual(
            AmberPersonaMotionSlot.highestPriorityActiveSlot(for: ["write_file", "web_search", "send_to_device"]),
            .handoff
        )
        XCTAssertEqual(
            AmberPersonaMotionSlot.highestPriorityActiveSlot(for: ["device_wake", "write_file"]),
            .handoff
        )
        XCTAssertEqual(
            AmberPersonaMotionSlot.highestPriorityActiveSlot(for: ["write_file", "grep"]),
            .searching
        )
        XCTAssertEqual(
            AmberPersonaMotionSlot.highestPriorityActiveSlot(for: ["write_file"]),
            .working
        )

        var stabilizer = AmberPersonaMotionStabilizer(initialSlot: .idle, now: 10.0)
        // 1. `.idle -> .working` transitions immediately
        XCTAssertNil(stabilizer.update(raw: .working, now: 10.0))
        XCTAssertEqual(stabilizer.displayedSlot, .working)

        // 2. Transient tool (< 400ms) does not switch GIF
        let handoffDue = stabilizer.update(raw: .handoff, now: 10.10)
        XCTAssertNotNil(handoffDue)
        XCTAssertEqual(stabilizer.displayedSlot, .working)
        XCTAssertNil(stabilizer.update(raw: .working, now: 10.35))
        XCTAssertEqual(stabilizer.displayedSlot, .working)

        // 3. Sustained `.working -> .handoff` switches after 400ms debounce
        let sustainedDue = stabilizer.update(raw: .handoff, now: 10.40)
        XCTAssertEqual(sustainedDue ?? 0, 10.80, accuracy: 0.001)
        stabilizer.tick(now: 10.80)
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)

        // 4. Brief inter-tool gap (`.handoff -> .working`) stays sticky for 1.6s and cancels if handoff resumes
        let gapDue = stabilizer.update(raw: .working, now: 11.00)
        XCTAssertEqual(gapDue ?? 0, 12.60, accuracy: 0.001)
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)
        XCTAssertNil(stabilizer.update(raw: .handoff, now: 11.40))
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)

        // 5. Minimum dwell (1.6s) holds `.handoff` before switching to `.searching`
        let searchDue = stabilizer.update(raw: .searching, now: 11.50)
        XCTAssertEqual(searchDue ?? 0, 12.40, accuracy: 0.001)
        stabilizer.tick(now: 12.10)
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)
        stabilizer.tick(now: 12.40)
        XCTAssertEqual(stabilizer.displayedSlot, .searching)

        // 6. Run completion -> `.idle` skips 1.6s dwell and settles cleanly at 300ms
        let idleDue = stabilizer.update(raw: .idle, now: 12.50)
        XCTAssertEqual(idleDue ?? 0, 12.80, accuracy: 0.001)
        stabilizer.tick(now: 12.80)
        XCTAssertEqual(stabilizer.displayedSlot, .idle)

        // 7. Explicit cross-device launch switches immediately even from `.working`
        stabilizer.update(raw: .working, now: 13.0)
        XCTAssertNil(stabilizer.update(raw: .handoff, isExplicitHandoff: true, now: 13.05))
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)
    }

    func testFourSlotFrameCacheReusesDecodedFramesAndRespectsBounds() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmberPersonaCacheTests.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let gifData = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.05, 0.12], side: 120)
        let cache = AmberPersonaMotionFrameCache(installSystemObservers: false)
        var urls: [URL] = []
        for idx in 0..<5 {
            let url = tempDir.appendingPathComponent("slot-\(idx).gif")
            try gifData.write(to: url)
            urls.append(url)
        }

        // First loop decodes once per frame; second loop hits memory cache (zero extra decodes).
        let meta = await cache.metadata(for: urls[0], maxPixelSize: 192)
        XCTAssertEqual(meta?.frameCount, 2)
        _ = await cache.frame(for: urls[0], at: 0, maxPixelSize: 192)
        _ = await cache.frame(for: urls[0], at: 1, maxPixelSize: 192)
        let firstPassDecodes = await cache.decodeCount(for: urls[0])
        XCTAssertEqual(firstPassDecodes, 2)
        _ = await cache.frame(for: urls[0], at: 0, maxPixelSize: 192)
        _ = await cache.frame(for: urls[0], at: 1, maxPixelSize: 192)
        let secondPassDecodes = await cache.decodeCount(for: urls[0])
        XCTAssertEqual(secondPassDecodes, 2, "Second loop must hit memory cache without re-decoding")

        // Bounded to 4 slots max
        for url in urls {
            _ = await cache.metadata(for: url, maxPixelSize: 192)
        }
        let slotCount = await cache.cachedSlotCount()
        XCTAssertEqual(slotCount, AmberPersonaMotionFrameCache.maxSlotEntries)

        await cache.clearAll()
        let clearedCount = await cache.cachedSlotCount()
        XCTAssertEqual(clearedCount, 0)
    }
}

extension AmberPersonaMotionAvatarTests {
    func testSpecialistPortraitRejectsExcessFramesAndOversizedInput() throws {
        let frames = try makeSyntheticVariableDelayGIF(delaysSeconds: Array(repeating: 0.12, count: 201), side: 4)
        XCTAssertThrowsError(try SpecialistBotPortrait(frames))
        var oversized = try makeSyntheticVariableDelayGIF(delaysSeconds: [0.12], side: 4)
        oversized.append(Data(count: 16 * 1024 * 1024))
        XCTAssertThrowsError(try SpecialistBotPortrait(oversized))
    }
}
