import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import AmberMac

final class DesktopDynamicAvatarTests: XCTestCase {
    func testVariableFrameTimingAndThumbnailSize() throws {
        let frames = try XCTUnwrap(DesktopAvatarFrames(data: gif()))
        XCTAssertEqual(frames.count, 2)
        XCTAssertEqual(frames.delay(at: 0), 0.04, accuracy: 0.001)
        XCTAssertEqual(frames.delay(at: 1), 0.5, accuracy: 0.001)
        let frame = try XCTUnwrap(frames.image(at: 1))
        XCTAssertEqual(max(frame.width, frame.height), 200)
    }

    func testToolRoutingAndIdlePlaybackPolicy() {
        XCTAssertNil(DesktopAvatarSlot.toolActivity(["terminal_exec"]))
        XCTAssertNil(DesktopAvatarSlot.toolActivity(["tool_search"]), "Internal tool_search must fall back to .working, not .searching")
        XCTAssertEqual(DesktopAvatarSlot.toolActivity(["mcp__files__read_file"]), .searching)
        XCTAssertEqual(DesktopAvatarSlot.toolActivity(["web_search", "device_screen_record"]), .handoff)
        XCTAssertEqual(DesktopAvatarSlot.toolActivity(["send_to_device"]), .handoff)
        XCTAssertEqual(DesktopAvatarSlot.toolActivity(["device_wake"]), .handoff)
        XCTAssertEqual(DesktopAvatarSlot.toolActivity(["device_list"]), .handoff)
        XCTAssertEqual(DesktopAvatarSlot.working.fallback, [.working, .idle])
        XCTAssertEqual(DesktopAvatarSlot.searching.fallback, [.searching, .working, .idle])
        XCTAssertEqual(DesktopAvatarSlot.handoff.fallback, [.handoff, .working, .idle])
        XCTAssertEqual(DesktopAvatarPlayback.idleInterval, 6...12)
        XCTAssertEqual(DesktopAvatarPlayback.resolve(slot: .idle, canAnimate: true, preview: false), .idle)
        XCTAssertEqual(DesktopAvatarPlayback.resolve(slot: .idle, canAnimate: true, preview: true), .loop)
        XCTAssertEqual(DesktopAvatarPlayback.resolve(slot: .working, canAnimate: true, preview: false), .loop)
        XCTAssertEqual(DesktopAvatarPlayback.resolve(slot: .handoff, canAnimate: false, preview: false), .poster)
    }

    @MainActor func testLocalImportReplacementAndClear() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source.gif")
        try gif().write(to: source)
        let directory = root.appendingPathComponent("avatars")
        let store = DesktopAvatarStore(directory: directory)

        try await store.importImage(source, into: .idle)
        let idle = try XCTUnwrap(store.assets[.idle])
        XCTAssertEqual(store.asset(for: .searching), idle)
        try await store.importImage(source, into: .working)
        let working = try XCTUnwrap(store.assets[.working])
        XCTAssertEqual(store.asset(for: .handoff), working)
        try await store.importImage(source, into: .working)
        XCTAssertNotEqual(store.assets[.working], working)
        XCTAssertNotNil(DesktopAvatarStore(directory: directory).assets[.working])
        try store.clear(.working)
        XCTAssertEqual(store.asset(for: .handoff), idle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: working.url.path))
    }

    @MainActor func testReactionAvatarUsesIdleGIFPoster() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DesktopAvatarStore(directory: root)
        let source = root.appendingPathComponent("poster.gif")
        try gif().write(to: source)
        try await store.importImage(source, into: .idle)
        let view = NSHostingView(rootView: DesktopAgentReactionMiniAvatar(size: 16, avatarStore: store))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 16, height: 16),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let center = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh / 2)?.usingColorSpace(.deviceRGB))
        XCTAssertEqual(center.redComponent, 0.2, accuracy: 0.1)
        XCTAssertEqual(center.alphaComponent, 1, accuracy: 0.01)
    }

    func testStabilizerPreventsRapidPingPongAndDecoderCachesFourSlots() async throws {
        var stabilizer = DesktopAvatarStateStabilizer(initialSlot: .idle, now: 0)
        XCTAssertNil(stabilizer.update(raw: .working, now: 0))
        XCTAssertEqual(stabilizer.displayedSlot, .working)
        // Transient tool < 400ms ignored
        _ = stabilizer.update(raw: .handoff, now: 0.1)
        XCTAssertEqual(stabilizer.displayedSlot, .working)
        _ = stabilizer.update(raw: .working, now: 0.35)
        XCTAssertEqual(stabilizer.displayedSlot, .working)
        // Sustained tool switches after 400ms
        let due = stabilizer.update(raw: .handoff, now: 0.4)
        XCTAssertEqual(due ?? 0, 0.80, accuracy: 0.001)
        stabilizer.tick(now: 0.80)
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)
        // Inter-tool gap holds sticky for 1.6s
        let gapDue = stabilizer.update(raw: .working, now: 1.0)
        XCTAssertEqual(gapDue ?? 0, 2.6, accuracy: 0.001)
        XCTAssertEqual(stabilizer.displayedSlot, .handoff)
        // Run completion exits to idle in 300ms (bypassing dwell)
        let idleDue = stabilizer.update(raw: .idle, now: 1.1)
        XCTAssertEqual(idleDue ?? 0, 1.4, accuracy: 0.001)
        stabilizer.tick(now: 1.4)
        XCTAssertEqual(stabilizer.displayedSlot, .idle)

        // 4-slot decoder cache reuses decoded frames across state switches without re-reading disk
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let gifData = try gif()
        let decoder = DesktopAvatarDecoder()
        var assets: [DesktopAvatarAsset] = []
        for idx in 0..<5 {
            let url = root.appendingPathComponent("slot-\(idx).gif")
            try gifData.write(to: url)
            assets.append(DesktopAvatarAsset(url: url))
        }
        let firstPrep = await decoder.prepare(assets[0], animate: true)
        XCTAssertEqual(firstPrep?.count, 2)
        _ = await decoder.frame(at: 0, for: assets[0])
        _ = await decoder.frame(at: 1, for: assets[0])
        _ = await decoder.prepare(assets[1], animate: true)
        _ = await decoder.prepare(assets[0], animate: true)
        let loadCount = await decoder.diskLoadCount(for: assets[0].id)
        XCTAssertEqual(loadCount, 1, "Switching back to a cached slot must reuse decoded frames without re-reading disk")

        for asset in assets {
            _ = await decoder.prepare(asset, animate: true)
        }
        let cachedCount = await decoder.cachedAssetCount()
        XCTAssertEqual(cachedCount, DesktopAvatarDecoder.maxCachedAssets)
    }

    @MainActor func testBotAvatarPreservesAnimationAndRollsBackFailedReplacement() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("bots.json")
        let store = DesktopSpecialistBotStore(storageFile: url)
        let source = try DesktopAvatarImport(data: gif())
        let bot = try store.create(name: "助手", rolePrompt: "负责整理", avatar: .replace(source))
        let original = try XCTUnwrap(bot.avatarAsset)
        let restored = DesktopSpecialistBotStore(storageFile: url)
        XCTAssertEqual(restored.find(id: bot.id)?.avatarAsset, original)
        let data = try Data(contentsOf: original.url)
        XCTAssertEqual(DesktopAvatarFrames(data: data)?.count, 2)
        XCTAssertThrowsError(try DesktopAvatarImport(data: Data("not an image".utf8)))

        // Break just the index write after the new image has been staged.
        let fm = FileManager.default
        try fm.moveItem(at: url, to: root.appendingPathComponent("saved.json"))
        try fm.createDirectory(at: url, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.update(id: bot.id, avatar: .replace(source)))
        XCTAssertEqual(store.find(id: bot.id), bot)
        let files = try fm.contentsOfDirectory(atPath: original.url.deletingLastPathComponent().path)
        XCTAssertEqual(files, [original.url.lastPathComponent])
        XCTAssertEqual(try Data(contentsOf: original.url), data)
    }

    private func gif() throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        let context = try XCTUnwrap(CGContext(
            data: nil, width: 240, height: 220, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        for (delay, gray) in [(0.04, 0.2), (0.5, 0.8)] {
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 240, height: 220))
            let frame = try XCTUnwrap(context.makeImage())
            CGImageDestinationAddImage(destination, frame, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: delay],
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }
}
