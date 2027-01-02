#if !AMBER_MAC_PREVIEW
import SwiftUI
import XCTest
@testable import AmberMac

@MainActor final class DesktopAutonomyPanelTests: XCTestCase {
    private typealias Snapshot = AutonomyPanelSnapshot

    private func sample() -> Snapshot {
        let run = Snapshot.Run(id: "sample", date: Date(timeIntervalSince1970: 1_800_000_000),
                               opportunity: "上次留下的疑问到了复查时间", result: "找到一条海獭趣闻",
                               source: "主聊 · 两条原话",
                               usage: [.init(unit: "Token", suggested: 64_000, actual: 65_200, userLock: 80_000),
                                       .init(unit: "耗时（秒）", suggested: 600, actual: 68)],
                               adjustment: .init(scope: .preference, reason: "多读了一段上下文来核对出处。", rollbackID: "change-1"),
                               blocker: nil, nextStep: "等下次聊到海獭再提")
        return .init(paused: false, runs: [run], intents: [.init(id: "i", summary: "看看海獭还有什么习惯", status: "待复查")])
    }

    func testExceededSuggestionCarriesActualReasonAndScopedRollback() throws {
        let snapshot = sample()
        let run = try XCTUnwrap(snapshot.runs.first)
        let usage = try XCTUnwrap(run.usage.first)
        XCTAssertEqual(usage.suggested, 64_000)
        XCTAssertEqual(usage.actual, 65_200)
        XCTAssertEqual(usage.userLock, 80_000)
        XCTAssertTrue(usage.exceeded)
        XCTAssertFalse(run.usage[1].exceeded)
        let adjustment = try XCTUnwrap(run.adjustment)
        XCTAssertEqual(adjustment.reason, "多读了一段上下文来核对出处。")
        XCTAssertEqual(adjustment.scope, .preference)
        var rolledBack: String?
        let view = DesktopAutonomyPanelView(snapshot: snapshot, onPause: { XCTFail() }, onClear: { XCTFail() },
                                            onForget: { _ in XCTFail() }, onRollback: { rolledBack = $0 })
        XCTAssertNil(rolledBack)
        view.onRollback(try XCTUnwrap(adjustment.rollbackID))
        XCTAssertEqual(rolledBack, "change-1")
    }

    func testTemporaryOverageHasNoPreferenceRollbackAndUnknownUsageStaysUnknown() {
        var snapshot = sample()
        snapshot.runs[0].adjustment = .init(scope: .temporary, reason: "这次需要再核对一次。")
        XCTAssertEqual(snapshot.runs[0].adjustment?.scope, .temporary)
        XCTAssertNil(snapshot.runs[0].adjustment?.rollbackID)
        let unknown = Snapshot.Usage(unit: "Token", suggested: 100, actual: nil)
        XCTAssertNil(unknown.actual)
        XCTAssertFalse(unknown.exceeded)
    }

    func testRenderingSnapshotDoesNotTriggerActions() throws {
        var snapshot = sample()
        snapshot.habits = [.init(id: "trial-1", scene: "整理", suggestion: "先核对出处",
                                   status: "按场景试用", source: "本人 #1、本人 #2", resources: "读取 16 → 22", canUndo: true)]
        snapshot.notes = [.init(id: UUID(), scope: .init(identityID: UUID(), owner: UUID()), kind: .share,
                                summary: "海獭有时会牵着手睡觉", uncertainty: .medium,
                                sources: [.init(role: .user, id: UUID().uuidString, version: String(repeating: "a", count: 64))],
                                createdAt: 1_800_000_000_000, expiresAt: 1_800_600_000_000, state: .forLater)]
        let view = DesktopAutonomyPanelView(snapshot: snapshot, onPause: { XCTFail() }, onClear: { XCTFail() },
                                            onForget: { _ in XCTFail() }, onRollback: { _ in XCTFail() })
        try capture(view, name: "AutonomyPanel", width: 540, height: 620)
    }

    #if canImport(Shared)
    func testDeliveredContactDetailOffersFeedbackWithoutSideEffects() async throws {
        let f = try await AutonomyFixture()
        defer { f.cleanup() }
        f.model.enqueue(.idle, .text(#"{"result":"contact","topic":"展讯","summary":"这周的海洋摄影展加开了周末场。"}"#))
        await f.enable()
        f.host.setGrant(.contact, allowed:true)
        f.now = try XCTUnwrap(f.host.nextDate)
        await f.tick()
        let w = f.workspace
        let entry = try XCTUnwrap(w.notesWallProjection().focusNote)
        XCTAssertTrue(f.host.canRespondToContact(entry.rawId))
        let view = DesktopNoteDetailSheet(entry: entry, workspace: w, session: nil,
            fontFamily: w.settings.messageFontFamily, fontSize: w.settings.messageFontSize,
            onContinueInChat: { XCTFail() }, onTogglePin: { XCTFail() }, onArchive: { XCTFail() }, onDismiss: { XCTFail() })
            .environment(w.specialistBots)
        try capture(view, name: "ContactFeedback", width: 600, height: 500)
        XCTAssertTrue(f.host.canRespondToContact(entry.rawId))
        XCTAssertEqual(w.agentNotes.unreadCount(), 1)
        XCTAssertEqual(w.agentNotes.listActive().count, 1)
        XCTAssertTrue(w.conversations[0].messages.isEmpty)
    }
    #endif

    private func capture(_ view: some View, name: String, width: CGFloat, height: CGFloat) throws {
        let host = NSHostingView(rootView: view.frame(width: width, height: height))
        host.frame = NSRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        XCTAssertFalse(png.isEmpty)
        let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
#endif
