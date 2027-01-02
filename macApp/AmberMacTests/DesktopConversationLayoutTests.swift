import AppKit
import SwiftUI
import XCTest
@testable import AmberMac

/// Window-level layout checks: they need the SwiftUI view tree and AppKit hosting, so they run in the
/// Xcode test target instead of the platform-independent runtime harness.
final class DesktopConversationLayoutTests: XCTestCase {
    @MainActor func testGlideDoesNotSnapItsLastLineOrInheritQueuedSnap() async throws {
        let follower = DesktopScrollFollower()
        var writes = [CGFloat]()
        func update(_ target: CGFloat) {
            follower.update(target: target, actual: writes.last ?? 0, following: true,
                            reduceMotion: false, refreshRate: 60) { writes.append($0) }
        }
        update(20)
        update(100)
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertLessThan(writes.last ?? 0, 44)
        let start = ContinuousClock.now
        for index in 1...50 {
            follower.tick(now: start + .seconds(Double(index) / 60))
            update(100)
            if (writes.last ?? 0) >= 99 { break }
        }
        follower.stop()
        XCTAssertGreaterThanOrEqual(writes.last ?? 0, 99)
        XCTAssertTrue(writes.contains { (70...95).contains($0) })
        for (a, b) in zip(writes, writes.dropFirst()) {
            XCTAssertGreaterThanOrEqual(b, a)
            XCTAssertLessThan(b - a, 28)
        }
    }

    @MainActor func testDragAndMomentumCancelWritesAndRespectShortHistoryDrag() async {
        let box = DesktopTranscriptScrollBox()
        var writes = 0
        box.geometry = .init(offset: 80, bottom: 100)
        box.follower.update(target: 100, actual: 80, following: true, reduceMotion: false, refreshRate: 120) { _ in writes += 1 }
        for phase in [ScrollPhase.tracking, .interacting, .decelerating, .idle] {
            box.phaseChanged(phase, enabled: true)
            XCTAssertFalse(box.followsBottom)
        }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(writes, 0)
        box.geometry = .init(offset: 42, bottom: 100)
        XCTAssertTrue(box.showsReturnButton(previous: true))
        XCTAssertFalse(box.showsReturnButton(previous: false))
        box.phaseChanged(.interacting, enabled: true)
        box.geometry = .init(offset: 100, bottom: 100)
        box.phaseChanged(.idle, enabled: true)
        XCTAssertTrue(box.followsBottom)
    }

    @MainActor func testReturnFromHistoryFollowsStreamingGrowth() async throws {
        try await checkSendFromHistory(follow: true)
    }

    @MainActor func testSendReturnsFromHistoryEvenWithGenerationFollowingDisabled() async throws {
        try await checkSendFromHistory(follow: false)
    }

    @MainActor private func findScroll(_ view: NSView) -> NSScrollView? {
        if let scroll = view as? NSScrollView { return scroll }
        for child in view.subviews {
            if let scroll = findScroll(child) { return scroll }
        }
        return nil
    }

    @MainActor private func checkSendFromHistory(follow: Bool) async throws {
        let workspace = DesktopWorkspace.uiFixture()
        workspace.settings.automaticallyFollowGeneration = follow
        let owner = try XCTUnwrap(workspace.selectedID)
        workspace.conversations[0].messages = (0..<24).map { DesktopMessage(role: .user, text: "早先的消息 \($0)") }
        let focus = DesktopTranscriptFocus(conversationID: owner, messageID: workspace.conversations[0].messages[3].id)
        let host = NSHostingView(rootView: DesktopSelectedTranscript(workspace: workspace, focusRequest: focus, findRequest: 0)
            .frame(width: 660, height: 270))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 660, height: 270),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; workspace.stop() }
        try await Task.sleep(for: .milliseconds(350))
        let scroll = try XCTUnwrap(findScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        func distance() -> CGFloat { document.bounds.height - scroll.documentVisibleRect.maxY }
        XCTAssertGreaterThan(distance(), 80)
        workspace.draft = "从历史发出\n一条新的消息"
        _ = DesktopSendShortcut.returnKey.handleReturn(in: NSTextView(), modifiers: []) { workspace.send() }
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(workspace.draft.isEmpty)
        XCTAssertEqual(workspace.lastLocalSendID, workspace.selectedConversation?.messages.last(where: { $0.role == .user })?.id)
        XCTAssertLessThanOrEqual(abs(distance()), 2)
        let settled = scroll.documentVisibleRect.minY
        let sentHeight = document.bounds.height
        workspace.apply([.snapshot(text: String(repeating: "流式回复\n", count: 25) + "<amber-split/>继续", reasoning: "")], for: owner)
        try await Task.sleep(for: .milliseconds(550))
        XCTAssertGreaterThan(document.bounds.height, sentHeight + 80)
        if follow {
            XCTAssertLessThanOrEqual(abs(distance()), 2)
        } else {
            XCTAssertEqual(scroll.documentVisibleRect.minY, settled, accuracy: 2)
        }
    }

    @MainActor func testSendWhileFollowingKeepsThePendingHeightCorrection() async {
        let box = DesktopTranscriptScrollBox()
        box.geometry = .init(offset: 100, bottom: 100)
        var writes = [CGFloat]()
        box.follower.update(target: 120, actual: 100, following: true, reduceMotion: false,
                            refreshRate: 60) { writes.append($0) }
        box.jumpAfterSend(enabled: true) { XCTFail("贴底发送不应额外跳转") }
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(writes, [120])
    }

    @MainActor func testSendFromHistoryResumesFollowingOnlyAfterOneJump() async {
        let box = DesktopTranscriptScrollBox()
        box.pause()
        var jumps = 0
        box.jumpAfterSend(enabled: true) { jumps += 1 }
        XCTAssertFalse(box.followsBottom)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertEqual(jumps, 1)
        XCTAssertTrue(box.followsBottom)
    }

    @MainActor func testUserScrollCancelsDeferredSendJump() async {
        let box = DesktopTranscriptScrollBox()
        box.geometry = .init(offset: 100, bottom: 410)
        box.pause()
        box.jumpAfterSend(enabled: true) { XCTFail("上滑后不能再执行待处理的滚底") }
        box.phaseChanged(.interacting, enabled: true)
        box.phaseChanged(.idle, enabled: true)
        await withCheckedContinuation { continuation in DispatchQueue.main.async { continuation.resume() } }
        XCTAssertFalse(box.followsBottom)
    }

    @MainActor func testScrollPositionWithContentMarginsAndHeightGrowth() {
        func measure(_ height: CGFloat, _ y: CGFloat) -> DesktopScrollFollower.Geometry {
            .measure(ScrollGeometry(contentOffset: CGPoint(x: 0, y: y), contentSize: CGSize(width: 660, height: height),
                contentInsets: EdgeInsets(top: 30, leading: 0, bottom: 50, trailing: 0),
                containerSize: CGSize(width: 660, height: 190)))
        }
        XCTAssertEqual(measure(600, 70), .init(offset: 100, bottom: 410))
        XCTAssertTrue(measure(600, 379.5).atBottom)
        XCTAssertFalse(measure(650, 380).atBottom)
        XCTAssertEqual(measure(650, 430), .init(offset: 460, bottom: 460))
    }

    private final class DelayedProvider: DesktopTextProvider {
        let run = DesktopGeneration()

        func start(configuration: DesktopProviderConfiguration, apiKey: String,
                   messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration { run }
    }

    @MainActor private func sendWorkspace(_ conversation: DesktopConversation,
                                          provider: DelayedProvider = DelayedProvider()) -> DesktopWorkspace {
        let fixture = DesktopWorkspace.uiFixture()
        let workspace = DesktopWorkspace(settings: fixture.settings, storage: DesktopMemoryConversationStorage([conversation]),
            provider: provider, initialConversations: [conversation], agentTasks: fixture.agentTasks)
        workspace.settings.automaticallyFollowGeneration = true
        workspace.settings.replyDeliveryMode = .segmentedBlocks
        return workspace
    }

    // Count separated bands of rendered text on the assistant and user sides. An
    // accessibility frame alone doesn't tell us if the bubble is transparent.
    @MainActor private func visibleGroups(in host: NSView, scroll: NSScrollView,
                                          firstFrame: Bool = false) throws -> (left: Int, right: Int) {
        host.layoutSubtreeIfNeeded()
        let area = host.convert(scroll.bounds, from: scroll)
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: area))
        host.cacheDisplay(in: area, to: rep)
        if firstFrame {
            let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(rep.cgImage), size: area.size))
            attachment.name = "DesktopTranscriptFirstFrame"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        let pixels = try XCTUnwrap(rep.bitsPerPixel == 32 ? rep.bitmapData : nil)
        let scale = max(1, rep.pixelsWide / max(1, Int(area.width)))
        let rowBytes = rep.bytesPerRow
        func groups(_ columns: Range<Int>) -> Int {
            var count = 0
            var lastInk = -rep.pixelsHigh
            for y in stride(from: 0, to: rep.pixelsHigh, by: 2 * scale) {
                let row = pixels + y * rowBytes
                var x = columns.lowerBound
                while x < columns.upperBound {
                    if row[x * 4 + 1] < 184 && row[x * 4 + 2] < 184 {
                        if y - lastInk > 12 * scale { count += 1 }
                        lastInk = y
                        break
                    }
                    x += 3 * scale
                }
            }
            return count
        }
        let third = rep.pixelsWide / 3
        return (groups(0..<third), groups(2 * third..<rep.pixelsWide))
    }

    @MainActor func testOpeningLongRepliesDuringGenerationShowsLatestMessage() async throws {
        let messages = (0..<8).flatMap { index in [
            DesktopMessage(role: .user, text: "上一轮问题 \(index)"),
            DesktopMessage(role: .assistant, text: String(repeating: "长", count: 2000))
        ] }
        let workspace = sendWorkspace(DesktopConversation(title: "长回复", messages: messages))
        let prompt = "最新问题"
        workspace.draft = prompt
        workspace.send()

        let host = NSHostingView(rootView: DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
            .frame(width: 1008, height: 668)
            .background(DesktopTheme.paper).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 1008, height: 668),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; workspace.stop() }
        try await Task.sleep(for: .milliseconds(500))

        let scroll = try XCTUnwrap(findScroll(host))
        // The estimated document bottom can coincide with the viewport even when every row is offscreen.
        let rows = (scroll.accessibilityChildren() ?? []).compactMap { $0 as? NSView }
        XCTAssertTrue(rows.contains { view in
            (view.accessibilityValue() as? String) == prompt && !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty
        })
        XCTAssertGreaterThan(try visibleGroups(in: host, scroll: scroll).right, 0)
    }

    @MainActor func testLongTranscriptStaysVisibleWhileMultilineComposerClears() async throws {
        let history = DesktopConversation(title: "多行发送", messages: (0..<36).map {
            DesktopMessage(role: .user, text: "之前的消息 \($0)")
        })
        let workspace = sendWorkspace(history)
        workspace.draft = "第一行\n第二行\n第三行\n第四行\n第五行"
        var topInset: CGFloat = 0
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
                .contentMargins(.top, 36, for: .scrollContent)
                .onScrollGeometryChange(for: CGFloat.self) { $0.contentInsets.top } action: { _, value in
                    topInset = value
                }
            DesktopComposer(workspace: workspace)
        }.background(DesktopTheme.paper).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 780, height: 740),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; workspace.stop() }
        try await Task.sleep(for: .milliseconds(400))
        let scroll = try XCTUnwrap(findScroll(host))
        let document = try XCTUnwrap(scroll.documentView)
        XCTAssertGreaterThan(topInset, 0)
        XCTAssertGreaterThan(try visibleGroups(in: host, scroll: scroll).right, 1)
        let before = scroll.documentVisibleRect
        XCTAssertEqual(before.maxY, document.bounds.maxY, accuracy: 2)
        _ = DesktopSendShortcut.returnKey.handleReturn(in: NSTextView(), modifiers: []) { workspace.send() }
        // Rendering a full bitmap can itself block the main thread for longer than
        // the animation. Sample the mounted selectable text views between snapshots.
        host.layoutSubtreeIfNeeded()
        let start = ContinuousClock.now
        let height = scroll.documentVisibleRect.height
        XCTAssertGreaterThan(height, before.height + 30)
        var samples = 0
        repeat {
            if samples > 0 { try await Task.sleep(for: .milliseconds(16)) }
            let rect = scroll.documentVisibleRect
            XCTAssertEqual(workspace.selectedID, history.id)
            XCTAssertGreaterThan(rect.minY, 0)
            XCTAssertFalse(rect.intersection(document.bounds).isEmpty)
            XCTAssertEqual(rect.height, height, accuracy: 1)
            let rows = (scroll.accessibilityChildren() ?? []).compactMap { $0 as? NSView }.filter { view in
                guard let text = view.accessibilityValue() as? String, text.hasPrefix("之前的消息") else { return false }
                return !view.isHiddenOrHasHiddenAncestor && !view.visibleRect.isEmpty && view.alphaValue > 0
            }
            XCTAssertFalse(rows.isEmpty, "历史行闪空，采样 \(samples)")
            samples += 1
        } while ContinuousClock.now - start < .milliseconds(300)
        XCTAssertGreaterThan(samples, 3)
        XCTAssertEqual(scroll.documentVisibleRect.maxY, document.bounds.maxY, accuracy: 2)
        XCTAssertGreaterThan(try visibleGroups(in: host, scroll: scroll).right, 1)
    }

    @MainActor func testFirstSendShowsTranscriptImmediately() async throws {
        let empty = DesktopConversation(title: "空会话", messages: [])
        let workspace = sendWorkspace(empty)
        workspace.draft = "第一条消息"
        let host = NSHostingView(rootView: DesktopWorkspaceView(workspace: workspace, searchRequest: 0)
            .frame(width: 900, height: 720).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 900, height: 720),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; workspace.stop() }
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertFalse(workspace.selectedConversationHasMessages)
        _ = withObservationTracking { workspace.lastLocalSendID } onChange: {
            MainActor.assumeIsolated { XCTAssertTrue(workspace.selectedConversationHasMessages) }
        }
        _ = DesktopSendShortcut.returnKey.handleReturn(in: NSTextView(), modifiers: []) { workspace.send() }
        XCTAssertEqual(workspace.selectedID, empty.id)
        XCTAssertTrue(workspace.selectedConversationHasMessages)
        host.layoutSubtreeIfNeeded()
        // Allow the unified entrance fade-in (0 -> 1 over 0.28s) to render its first visible ink.
        try await Task.sleep(for: .milliseconds(160))
        let scroll = try XCTUnwrap(findScroll(host))
        let groups = try visibleGroups(in: host, scroll: scroll, firstFrame: true)
        XCTAssertEqual(groups.right, 1)
        XCTAssertEqual(groups.left, 2)
    }

    @MainActor func testSendAndFinalBubbleAppearOnceInHostedTranscript() async throws {
        let provider = DelayedProvider()
        let history = DesktopConversation(title: "回车发送", messages: [DesktopMessage(role: .user, text: "之前的消息")])
        let workspace = sendWorkspace(history, provider: provider)
        let owner = try XCTUnwrap(workspace.selectedID)
        let original = try XCTUnwrap(workspace.selectedConversation?.messages.first)
        XCTAssertNil(workspace.bubbleArrivals[.local(owner, original.id)])
        workspace.draft = "帮我写两句话。\n第一句短一些，\n第二句也短一些。"
        let host = NSHostingView(rootView: VStack(spacing: 0) {
            DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0)
            DesktopComposer(workspace: workspace)
        }.background(DesktopTheme.paper).environment(\.colorScheme, .light))
        let window = NSWindow(contentRect: .init(x: -20000, y: 0, width: 780, height: 620),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil; workspace.stop() }
        try await Task.sleep(for: .milliseconds(200))
        let scroll = try XCTUnwrap(findScroll(host))
        XCTAssertEqual(try visibleGroups(in: host, scroll: scroll).right, 1)
        _ = DesktopSendShortcut.returnKey.handleReturn(in: NSTextView(), modifiers: []) { workspace.send() }
        XCTAssertTrue(workspace.draft.isEmpty)
        let messages = try XCTUnwrap(workspace.selectedConversation?.messages)
        let user = try XCTUnwrap(messages.dropLast().last)
        let reply = try XCTUnwrap(messages.last)
        let sent = try XCTUnwrap(workspace.bubbleArrivals[.local(owner, user.id)])
        let answer = try XCTUnwrap(workspace.bubbleArrivals[.local(owner, reply.id)])
        XCTAssertTrue(sent.localSend)
        XCTAssertEqual(DesktopBubbleEntrance.initialOffset(for: .text(0, 0), reduceMotion: false), DesktopBubbleEntrance.Style.offsetY)
        XCTAssertEqual(DesktopBubbleEntrance.initialOffset(for: .text(0, 1), reduceMotion: true), 0)
        XCTAssertEqual(DesktopBubbleEntrance.initialOffset(for: .status, reduceMotion: false), DesktopBubbleEntrance.Style.offsetY)
        XCTAssertEqual(DesktopBubbleEntrance.initialOffset(for: .header, reduceMotion: false), DesktopBubbleEntrance.Style.offsetY)
        XCTAssertEqual(DesktopBubbleEntrance.initialOffset(for: .status, reduceMotion: true), 0)
        XCTAssertNil(workspace.bubbleArrivals[.local(owner, original.rowIdentity)])
        // Withhold the first provider event until the unified entrance completes and verify every sample stays steady.
        try await Task.sleep(for: .milliseconds(160))
        let start = ContinuousClock.now
        var samples = 0
        repeat {
            if samples > 0 { try await Task.sleep(for: .milliseconds(16)) }
            let groups = try visibleGroups(in: host, scroll: scroll, firstFrame: samples == 0)
            XCTAssertEqual(workspace.selectedID, owner)
            XCTAssertEqual(groups.right, 2, "历史和本次发送的气泡应同时可见，采样 \(samples)")
            XCTAssertEqual(groups.left, 2, "助手名和状态行应同时可见，采样 \(samples)")
            samples += 1
        } while samples < 5 || ContinuousClock.now - start < .milliseconds(280)
        XCTAssertFalse(sent.claim(.row))
        let first = "先写第一句。<amber-split/>"
        for tail in ["下一句", "下一句也写"] {
            provider.run.yield(.snapshot(text: first + tail, reasoning: ""))
            try await Task.sleep(for: .milliseconds(260))
            let current = try XCTUnwrap(workspace.selectedConversation?.messages.last)
            XCTAssertEqual(current.text, first + tail)
            XCTAssertEqual(DesktopFinalBubbles.visible(current.text, streaming: current.state == .streaming), ["先写第一句。"])
            XCTAssertEqual(try visibleGroups(in: host, scroll: scroll).left, 3, "助手名、第一段和状态行应同时可见")
        }
        XCTAssertFalse(answer.claim(.text(0, 0)))
        XCTAssertTrue(answer.pending(.text(0, 1)))
        provider.run.yield(.snapshot(text: first + "下一句也写好了。", reasoning: ""))
        provider.run.yield(.complete)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(answer.claim(.text(0, 1)))
        XCTAssertEqual(try visibleGroups(in: host, scroll: scroll).left, 3, "第二段完成后应收起状态行")
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let image = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let attachment = XCTAttachment(data: image, uniformTypeIdentifier: "public.png")
        attachment.name = "DesktopTranscript"
        attachment.lifetime = .keepAlways
        add(attachment)
        workspace.selectedID = nil
        workspace.selectedID = owner
        // Reopen within the arrival window. Neither the send nor either completed
        // segment should animate again when the lazy stack recreates their views.
        for message in [original, user, reply] {
            XCTAssertNil(workspace.bubbleArrivals[.local(owner, message.rowIdentity)])
        }
    }

    @MainActor func testVoiceCaptionStaysOpenWhenArrivalWrapperIsRemoved() async throws {
        try await checkVoiceCaption(switchConversation: false)
    }

    @MainActor func testSwitchingConversationClearsVoiceCaptionForSharedClip() async throws {
        try await checkVoiceCaption(switchConversation: true)
    }

    @MainActor private func checkVoiceCaption(switchConversation: Bool) async throws {
        let clip = VoiceClip(url: URL.temporaryDirectory.appendingPathComponent("\(UUID()).wav"),
                             seconds: 11, transcript: "这是合成语音的完整原文。")
        let box = DesktopTranscriptScrollBox()
        var frame = CGRect.zero
        let original = UUID()
        func list(_ scopeID: UUID, _ ticket: DesktopBubbleArrivals.Ticket?) -> some View {
            ScrollView {
                LazyVStack(alignment: .leading) {
                    DesktopVoiceBubble(clip: clip) {
                        Text(clip.transcript).frame(height: 80)
                    }
                    .fixedSize()
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame = $0 }
                    .modifier(DesktopBubbleEntrance(ticket, part: .media(0)))
                }
            }
            .modifier(DesktopTranscriptScrollPositionModifier(box: box, enabled: false, scopeID: scopeID))
        }
        let ticket = DesktopBubbleArrivals.Ticket(localSend: false, now: .now)
        let host = NSHostingView(rootView: list(original, ticket))
        let window = NSPanel(contentRect: NSRect(x: -20000, y: -20000, width: 480, height: 240),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await Task.sleep(for: .milliseconds(450))
        let collapsed = frame
        XCTAssertGreaterThan(collapsed.width, 0)
        // The caption button occupies the trailing 36 points of the collapsed bar.
        let point = NSPoint(x: collapsed.maxX - 18, y: host.bounds.height - collapsed.midY)
        func clickCaption() throws {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0)))
            }
        }
        try clickCaption()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(frame.height, collapsed.height + 70)
        XCTAssertFalse(DesktopAudioPlayerController.voice.owns(clip))
        if switchConversation {
            // An imported copy has a new conversation ID but retains the original clip URL.
            for id in [UUID(), original] {
                host.rootView = list(id, ticket)
                try await Task.sleep(for: .milliseconds(300))
                XCTAssertEqual(frame.height, collapsed.height, accuracy: 1, "切换会话应清空展开选择")
            }
            return
        }
        // New arrivals evict the old ticket, rebuilding the bubble in the same list.
        host.rootView = list(original, nil)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertGreaterThan(frame.height, collapsed.height + 70, "同一语音重挂后原文应保持展开")
        try clickCaption()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(frame.height, collapsed.height, accuracy: 1)
    }

    @MainActor func testTerminalInsertionDoesNotRearmOnReplayOrAfterExpiry() throws {
        let arrivals = DesktopBubbleArrivals()
        let slot = DesktopBubbleArrivals.Slot.local(UUID(), UUID())
        arrivals.insert(slot)
        let ticket = try XCTUnwrap(arrivals[slot])
        XCTAssertTrue(ticket.claim(.text(0, 0)))
        arrivals.insert(slot)
        XCTAssertFalse(try XCTUnwrap(arrivals[slot]).claim(.text(0, 0)))
        XCTAssertTrue(ticket.claim(.text(0, 1)))
        XCTAssertFalse(ticket.pending(.text(1, 0), now: .now + .seconds(2)))
    }

    @MainActor func testTranscriptContentWidthClampsRailAndInspectorAndPreservesOffWindowRowHeights() {
        // The fixed rail and optional 324pt inspector leave room for the 680pt transcript at the default window size.
        let detailWidth = 1180 - DesktopWorkspaceView.railWidth
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: detailWidth), 680)
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: detailWidth - 324), 680)
        // Narrow container subtracts horizontal padding (48pt) and clamps at 0.
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: 572), 524)
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: 24), 0)

        let rowHeights = DesktopRowHeights()
        let ids = (0..<10).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            let message = DesktopMessage(id: id, role: .assistant, text: "Row \(index)")
            let layout = DesktopRowHeights.Layout(
                message: message, width: 680, fontFamily: .system, fontSize: 15,
                reasoningExpanded: nil, autoExpandThinking: false, reasoningExpandedByDefault: false,
                hidesToolCalls: false, expandedTools: []
            )
            let y = CGFloat(index) * 300
            XCTAssertTrue(rowHeights.record(id, .init(layout: layout, frame: CGRect(x: 0, y: y, width: 680, height: 280))))
            XCTAssertEqual(rowHeights.height(id, layout: layout), 280)

            let resizedLayout = DesktopRowHeights.Layout(
                message: message, width: 524, fontFamily: .system, fontSize: 15,
                reasoningExpanded: nil, autoExpandThinking: false, reasoningExpandedByDefault: false,
                hidesToolCalls: false, expandedTools: []
            )
            XCTAssertNil(rowHeights.height(id, layout: resizedLayout))
            XCTAssertEqual(rowHeights.anyHeight(id), 280)
        }

        let bottomViewport = CGRect(x: 0, y: 2400, width: 680, height: 600)
        let liveRows = DesktopLiveRows(visible: bottomViewport, rowIDs: ids, heights: rowHeights)
        // Rows near the bottom viewport (y >= 1500) are live; earlier history rows stay virtualized placeholders.
        XCTAssertFalse(liveRows.contains(0))
        XCTAssertFalse(liveRows.contains(3))
        XCTAssertTrue(liveRows.contains(8))
        XCTAssertTrue(liveRows.contains(9))
    }

    @MainActor func testShortUserBubbleKeepsControlsCloseAndOnlyAssistantOffersReactions() {
        let visible = NSHostingView(rootView: DesktopUserBubbleRow {
            Color.clear.frame(width: 50, height: 24)
        } bubble: { Color.clear.frame(width: 80, height: 38) })
        let hidden = NSHostingView(rootView: DesktopUserBubbleRow {
            EmptyView()
        } bubble: { Color.clear.frame(width: 80, height: 38) })
        XCTAssertEqual(visible.fittingSize.width, 50 + 8 + 80, accuracy: 1)
        XCTAssertEqual(hidden.fittingSize, visible.fittingSize)
        let workspace = DesktopWorkspace.uiFixture()
        func menu(_ message: DesktopMessage) -> DesktopMessageActionItems {
            DesktopMessageActionItems(message: message, speech: workspace.speech, mutationsDisabled: false,
                isPinned: false, onTogglePin: {}, onReply: {}, onToggleReaction: { _ in }, onExport: {},
                onShare: {}, onEdit: {}, onRegenerate: {}, onDelete: {}, onSpeechError: { _ in })
        }
        let own = menu(DesktopMessage(role: .user, text: "可以了？"))
        XCTAssertNil(own.onToggleReaction)
        XCTAssertNotNil(own.onReply)
        XCTAssertNotNil(menu(DesktopMessage(role: .assistant, text: "可以了。")).onToggleReaction)
    }

    @MainActor func testCallGlowReachesBottomWithAndWithoutMessages() throws {
        for hasMessages in [false, true] {
            let conversation = DesktopConversation(title: "Glow", messages: hasMessages ? [.init(role: .user, text: "Hi")] : [])
            let workspace = sendWorkspace(conversation)
            XCTAssertEqual(workspace.selectedConversationHasMessages, hasMessages)
            workspace.voiceCall.phase = .hearing
            let root = DesktopWorkspaceView(workspace: workspace, searchRequest: 0)
                .frame(width: 1200, height: 720).environment(\.colorScheme, .light)
            let controller = NSHostingController(rootView: root)
            let window = NSWindow(contentViewController: controller)
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.35))
            let host = controller.view
            host.layoutSubtreeIfNeeded()
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let attachment = XCTAttachment(image: NSImage(cgImage: try XCTUnwrap(rep.cgImage), size: host.bounds.size))
            attachment.name = hasMessages ? "Glow-chat" : "Glow-welcome"
            attachment.lifetime = .keepAlways
            add(attachment)
            // Sample beneath the capsule, where the old transcript-only gradient was absent.
            let color = try XCTUnwrap(rep.colorAt(x: rep.pixelsWide / 2, y: rep.pixelsHigh - 6)?.usingColorSpace(.sRGB))
            XCTAssertGreaterThan(color.greenComponent - color.redComponent, 0.05)
        }
    }

    @MainActor func testSettingsPagesFitResizableWindow() throws {
        let workspace = DesktopWorkspace.uiFixture()
        let suite = "mac.settings.test.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let tokens = DesktopCloudSelfTests.MemoryTokens()
        let connection = DesktopCloudConnection(gatewayId: "test", name: "Amber Cloud", addrs: ["127.0.0.1"],
            port: 47821, fingerprint: "test", deviceId: "local")
        defaults.set(try JSONEncoder().encode(connection), forKey: "desktop.cloudSelf.connection.v1")
        tokens.store(key: "cloudSelf.deviceToken", value: "test")
        let cloud = DesktopCloudSelfStore(settings: workspace.settings,
            searchSettings: DesktopSearchSettings(defaults: defaults), defaults: defaults, tokens: tokens)
        cloud.client = nil
        cloud.deviceListState = .loaded
        cloud.pairedDevicesCapabilities = ["iPhone", "Mac mini", "Android", "MacBook Pro"].enumerated().map { index, name in
            .init(deviceId: index == 3 ? "local" : String(index), deviceName: name,
                  platform: ["ios", "macos", "android", "macos"][index], protocol: "device-tool/1",
                  appVersion: "", tools: [], consent: [:], live: index == 1, pushReachable: index == 0, updatedAtMs: 0)
        }
        workspace.cloudSelf = cloud
        let pages = [1, 7, 0, 2, 5, 6, 3]
        XCTAssertEqual(pages.map { DesktopSettingsView.pageTitle($0) },
            ["通用", "语音与朗读", "服务商与模型", "MCP", "插件", "连接与权限", "同步与备份"])
        for page in pages {
            let root = DesktopSettingsView(settings: workspace.settings, catalog: DesktopKMPModelCatalog(),
                oauth: DesktopMacCodexAuthorizer(), onOpenBackup: {}, mcp: workspace.mcp, syncWorkspace: workspace,
                speech: workspace.speech, cloudSelf: cloud, initialTab: page)
            let controller = NSHostingController(rootView: root)
            controller.sceneBridgingOptions = [.toolbars, .title]
            let window = NSWindow(contentViewController: controller)
            window.setContentSize(NSSize(width: 860, height: 640))
            window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
            window.orderFront(nil)
            defer { window.orderOut(nil) }
            RunLoop.main.run(until: Date().addingTimeInterval(0.15))
            let host = controller.view
            host.layoutSubtreeIfNeeded()
            XCTAssertFalse(window.toolbar?.items.contains { $0.itemIdentifier == .toggleSidebar } == true)
            XCTAssertLessThanOrEqual(host.bounds.width, 861, "page \(page)")
            XCTAssertGreaterThan(host.bounds.height, 500)
            let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: rep)
            let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            let artifact = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            artifact.name = "Settings-\(page)"
            artifact.lifetime = .keepAlways
            add(artifact)
        }
    }

    @MainActor func testRightInspectorToolbarToggleRemainsStationaryAcrossExpandAndCollapse() throws {
        let defaults = UserDefaults.standard
        let previousInspectorVisible = defaults.object(forKey: "desktop.inspector.visible")
        defer {
            if let previousInspectorVisible {
                defaults.set(previousInspectorVisible, forKey: "desktop.inspector.visible")
            } else {
                defaults.removeObject(forKey: "desktop.inspector.visible")
            }
        }
        defaults.set(true, forKey: "desktop.inspector.visible")

        let workspace = DesktopWorkspace.uiFixture()
        let root = DesktopWorkspaceView(workspace: workspace, searchRequest: 0)
            .frame(width: 1440, height: 860)
            .environment(\.colorScheme, .light)
            .tint(DesktopTheme.accent)
        let controller = NSHostingController(rootView: root)
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1440, height: 860))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))

        func findSubprobe(_ id: String) throws -> (view: NSView, frameInWindow: NSRect) {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            let toolbar = try XCTUnwrap(window.toolbar)
            func search(_ root: NSView) -> NSView? {
                if root.identifier?.rawValue == id { return root }
                for child in root.subviews {
                    if let found = search(child) { return found }
                }
                return nil
            }
            for item in toolbar.items {
                guard let itemView = item.view else { continue }
                itemView.layoutSubtreeIfNeeded()
                if let probe = search(itemView) {
                    return (probe, probe.convert(probe.bounds, to: nil))
                }
            }
            XCTFail("Toolbar probe \(id) not found")
            throw CancellationError()
        }

        func findInspectorItem() throws -> (view: NSView, frameInWindow: NSRect) {
            try findSubprobe("amber.toolbar.inspectorToggle")
        }

        func findToolbarActions() throws -> (view: NSView, frameInWindow: NSRect) {
            try findSubprobe("amber.toolbar.actions")
        }

        func clickWindow(at point: NSPoint) {
            if let down = NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0
            ), let up = NSEvent.mouseEvent(
                with: .leftMouseUp, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
                context: nil, eventNumber: 2, clickCount: 1, pressure: 0.0
            ) {
                window.sendEvent(down)
                window.sendEvent(up)
            }
        }

        // The inspector starts docked. The two toolbar actions stay in place while the panel animates.
        let initial = try findInspectorItem()
        let initialActions = try findToolbarActions()
        if let frame = window.contentView?.superview {
            let area = NSRect(x: 0, y: frame.bounds.height - 66, width: frame.bounds.width, height: 66)
            if let rep = frame.bitmapImageRepForCachingDisplay(in: area) {
                frame.cacheDisplay(in: area, to: rep)
                let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                let attachment = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
                attachment.name = "Toolbar"
                attachment.lifetime = .keepAlways
                add(attachment)
            }
        }
        XCTAssertEqual(initial.view.toolTip, "隐藏右侧面板")
        XCTAssertEqual(initialActions.frameInWindow.width, 67, accuracy: 1)
        let anchorPoint = NSPoint(x: initial.frameInWindow.midX, y: initial.frameInWindow.midY)

        // Collapse using the original hit point.
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        let collapsed = try findInspectorItem()
        let collapsedActions = try findToolbarActions()
        XCTAssertEqual(collapsed.view.toolTip, "显示右侧面板")
        XCTAssertTrue(collapsed.frameInWindow.contains(anchorPoint),
                      "Expected collapsed item frame \(collapsed.frameInWindow) to contain fixed cursor point \(anchorPoint)")
        XCTAssertEqual(collapsed.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(collapsedActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
        XCTAssertEqual(collapsedActions.frameInWindow.maxX, initialActions.frameInWindow.maxX, accuracy: 1.0)

        // Open again from the same point.
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        let reexpanded = try findInspectorItem()
        let reexpandedActions = try findToolbarActions()
        XCTAssertEqual(reexpanded.view.toolTip, "隐藏右侧面板")
        XCTAssertTrue(reexpanded.frameInWindow.contains(anchorPoint))
        XCTAssertEqual(reexpanded.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(reexpandedActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
        XCTAssertEqual(reexpandedActions.frameInWindow.maxX, initialActions.frameInWindow.maxX, accuracy: 1.0)

        // Rapid mid-animation reversal (click to collapse, then reverse 90ms into the spring at the same anchorPoint).
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.09))
        let midTransition = try findInspectorItem()
        let midActions = try findToolbarActions()
        XCTAssertTrue(midTransition.frameInWindow.contains(anchorPoint))
        XCTAssertEqual(midTransition.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(midActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        let reversed = try findInspectorItem()
        let reversedActions = try findToolbarActions()
        XCTAssertEqual(reversed.view.toolTip, "隐藏右侧面板")
        XCTAssertTrue(reversed.frameInWindow.contains(anchorPoint))
        XCTAssertEqual(reversed.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(reversedActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
    }

}

extension DesktopConversationLayoutTests {
    @MainActor @Observable fileprivate final class ModelDisclosure {
        var expanded = false
    }

    @MainActor func testDefaultModelsHeaderTogglesAcrossTheRowAfterSettingsRefresh() throws {
        try exerciseModelDisclosure(longNames: false)
    }

    @MainActor func testAuxiliaryModelsCollapseAfterSelectingLongProviderAndModel() throws {
        try exerciseModelDisclosure(longNames: true)
    }

    @MainActor private func exerciseModelDisclosure(longNames: Bool) throws {
        let suite = "amber.model.controls.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        let chat = DesktopModelConfiguration(modelID: "gpt-6.3-astra", name: "GPT-6.3-Astra",
            supportedReasoningLevels: [.low, .medium, .high, .xhigh])
        let long = DesktopModelConfiguration(modelID: "long-model", name: "Extended Context Reasoning Model for Research and Planning",
            supportedReasoningLevels: [.low, .medium, .high, .xhigh])
        let config = DesktopProviderConfiguration(name: longNames ? "企业服务商 · International Research Provider" : "OpenAI",
            kind: .openAI, baseURL: "https://example.invalid/v1",
            models: [chat, long], selectedModelID: chat.id)
        try settings.saveProvider(config, apiKey: "")
        settings.selectModel(chat.id)
        settings.setAuxiliaryLevel(.low, for: .compaction)

        @Bindable var disclosure = ModelDisclosure()
        var bounds = CGRect.zero
        let root = Form {
            Section("默认模型") {
                DesktopDefaultModelRows(settings: settings, isExpanded: $disclosure.expanded)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bounds = $0 }
            }
        }.formStyle(.grouped).scrollContentBackground(.hidden).background(DesktopTheme.paper)
        let host = NSHostingView(rootView: root)
        let window = NSPanel(contentRect: NSRect(x: -20000, y: -20000, width: 625, height: 560),
                             styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        func settle() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.08))
            host.layoutSubtreeIfNeeded()
        }
        func capture(_ name: String) throws {
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = name
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        settle()
        let collapsed = bounds
        XCTAssertGreaterThan(collapsed.width, 500)
        try capture("Models-collapsed")
        // The header is the third row. Hit the title, trailing count, chevron and open space.
        let y = window.contentLayoutRect.height - (collapsed.maxY - 22)
        let locations = [collapsed.minX + 42, collapsed.maxX - 12, collapsed.minX + 5, collapsed.midX]
        for (index, x) in (locations + locations.reversed()).enumerated() {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: y),
                    modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: index, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                window.sendEvent(event)
            }
            settle()
            let expected = index.isMultiple(of: 2)
            XCTAssertEqual(disclosure.expanded, expected, "Click \(index) at \(x), \(y)")
            if expected {
                XCTAssertGreaterThan(bounds.height - collapsed.height, 7 * 40)
                if longNames && index == 0 {
                    let rows = DesktopDefaultModelRows(settings: settings, isExpanded: $disclosure.expanded)
                    rows.selection(for: .compaction).wrappedValue = long.id
                    settle()
                    XCTAssertEqual(rows.selection(for: .compaction).wrappedValue, long.id)
                    try capture("Models-long-selection")
                } else if index == 0 { try capture("Models-expanded") }
                settings.setAuxiliaryLevel(index == 0 ? .high : .low, for: .compaction)
                settle()
                XCTAssertTrue(disclosure.expanded)
            } else {
                XCTAssertEqual(bounds.height, collapsed.height, accuracy: 1)
            }
        }
    }

    @MainActor func testDefaultModelBindingsKeepAllSlotsAndIndependentEffort() throws {
        let suite = "amber.model.bindings.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let models = (0..<9).map { DesktopModelConfiguration(modelID: "model-\($0)",
            supportedReasoningLevels: [.low, .high], supportsToolCall: true) }
        try settings.saveProvider(DesktopProviderConfiguration(name: "Models", kind: .openAI,
            baseURL: "https://example.invalid/v1", models: models, selectedModelID: models.last?.id), apiKey: "")
        let rows = DesktopDefaultModelRows(settings: settings, isExpanded: .constant(true))
        XCTAssertEqual(DesktopDefaultModelRows.auxiliaryTasks, [.recap, .suggestions, .compaction, .vision, .automation, .title, .imageGeneration])
        rows.selection(for: nil).wrappedValue = models[0].id
        for (task, model) in zip(DesktopAuxiliaryModelTask.allCases, models.dropFirst()) {
            rows.selection(for: task).wrappedValue = model.id
        }
        rows.effort(for: .voice).wrappedValue = .high
        rows.effort(for: .compaction).wrappedValue = .low
        rows.effort(for: .automation).wrappedValue = .high
        rows.effort(for: .vision).wrappedValue = nil

        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        let reopened = DesktopDefaultModelRows(settings: restored, isExpanded: .constant(false))
        XCTAssertEqual(reopened.selection(for: nil).wrappedValue, models[0].id)
        for (task, model) in zip(DesktopAuxiliaryModelTask.allCases, models.dropFirst()) {
            XCTAssertEqual(reopened.selection(for: task).wrappedValue, model.id)
        }
        XCTAssertEqual(reopened.effort(for: .voice).wrappedValue, .high)
        XCTAssertEqual(reopened.effort(for: .compaction).wrappedValue, .low)
        XCTAssertEqual(reopened.effort(for: .automation).wrappedValue, .high)
        XCTAssertNil(reopened.effort(for: .vision).wrappedValue)
        reopened.selection(for: .automation).wrappedValue = nil
        XCTAssertNil(restored.configuredAuxiliaryModel(for: .automation))
        XCTAssertNil(restored.auxiliaryLevel(for: .automation))
        XCTAssertEqual(restored.selectedModelID, models[0].id)
    }
}
