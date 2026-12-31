import XCTest
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ScheduledCardTests: XCTestCase {
    private let first = #"{"nodes":[{"id":"root","type":"Stack","children":["headline","plan","weather"]},{"id":"headline","type":"Text","style":"title","bind":"/data/focus"},{"id":"plan","type":"Timeline","label":"日程","bind":"/data/events"},{"id":"weather","type":"Metric","label":"天气","bind":"/data/weather"}],"data":{"focus":"今天休假","weather":"北京 −3°C，午后转晴","events":[{"title":"项目例会（已交接）","start_at":"11:00","end_at":"12:00"}]},"fallback":"**今天休假**"}"#
    private let owner = UUID().uuidString
    private func plan(_ store: IOSWakeTaskStore) throws -> IOSWakeTask {
        try store.schedule(conversationID: owner, sourceRunID: "src",
            origin: .init(userMessageID: "user", userText: "每天提醒我"), title: "晨间安排", prompt: "今天日程",
            fireAt: Date().addingTimeInterval(-60), event: nil, requiresForeground: false,
            requestID: UUID().uuidString, intervalMinutes: 60, watchCondition: "到时间", stopWhenTriggered: false)
    }

    private func makeStore() -> IOSWakeTaskStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return IOSWakeTaskStore(fileURL: dir.appendingPathComponent("tasks.json"))
    }

    func testToolToProjectionThenFillFrozenFieldsOnly() throws {
        let store = makeStore()
        let a = try plan(store), b = try plan(store)
        let claimed = try store.claim(id: a.id, runID: "first")
        let run = ScheduledCardRun(taskID: a.id, runID: "first", owner: claimed, enabled: true)
        let result = IOSGenUIWave2Runtime.executeRenderNativeUITool(arguments: first, toolCallID: "call", sourceMessageID: "",
            setting: GenerativeUiSetting(enabled: true, maxWidgetCodeChars: 12000, maxWidgetHeightDp: 720,
                enableActions: true, enableStructuredRenderers: true, enableInteractiveCharts: true,
                slidesMagazineFontPack: "serif", slidesSwissFontPack: "sans", enableSemanticGeneration: true,
                enableToolDirectBinding: true, enableLiveWidgets: true), arbiter: nil, scheduled: run)
        guard case let .filledParts(parts) = result else { return XCTFail("no sealed receipt") }
        let tool = UIMessagePart.Tool(toolCallId: "call", toolName: "render_native_ui", input: first,
            output: parts, approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let candidate = IOSChatForegroundFixtures.assistantMessage(parts: [tool])
        XCTAssertNil(IOSWakeTaskOutput.card(in: [candidate], taskID: a.id, runID: run.runID))
        let messages = [try XCTUnwrap(ScheduledCardReceipt.terminalTurn(candidate)).message]
        let receipt = try XCTUnwrap(IOSWakeTaskOutput.card(in: messages, taskID: a.id, runID: run.runID))
        XCTAssertNil(IOSWakeTaskOutput.card(in: messages, taskID: b.id, runID: run.runID))
        let saved = try XCTUnwrap(store.finish(runID: run.runID, status: .completed, message: nil,
            result: "[WATCH_TRIGGERED] 今天休假", card: receipt))
        XCTAssertEqual(saved.uiTemplateRevision, 1)
        XCTAssertNil(store.task(id: b.id)?.uiTemplate)
        XCTAssertNil(try store.finish(runID: run.runID, status: .completed, message: nil, card: receipt))
        let summary = try IOSWakeToolExecutor.listItem(saved)
        for key in ["uiTemplate", "origin", "prompt", "resultText", "lastCheckSummary", "lastMessage", "eventContent"] {
            XCTAssertNil(summary[key], key)
        }
        XCTAssertEqual(summary["has_ui_template"] as? Bool, true)
        XCTAssertNotNil(try saved.styleInfo(detail: true)["ui_template"] as? [String: Any])
        XCTAssertFalse(try ChatViewModel.scheduledWakeMessage(saved).toText().contains("今天休假"))
        let next = ScheduledCardRun(taskID: a.id, runID: "next", owner: saved, enabled: true)
        XCTAssertTrue(next.guidance.contains("weather"))
        XCTAssertFalse(next.guidance.contains("今天休假"))
        XCTAssertFalse(next.guidance.contains("headline"))
        XCTAssertFalse(next.schema.contains("nodes"))
        XCTAssertNil(next.seal(first, messageID: "next", callID: "other"))
        XCTAssertNil(next.seal(#"{"data":{"focus":"今天上班"},"fallback":"上班"}"#, messageID: "next", callID: "call"))
        let edited = try store.revise(id: a.id, conversationID: owner, style: .reset)
        XCTAssertEqual(saved.fireAt, edited.fireAt)
        XCTAssertEqual(saved.checkCount, edited.checkCount)
        let second = try XCTUnwrap(next.seal(#"{"data":{"focus":"今天上班","events":[],"weather":"晴"},"fallback":"上班"}"#,
                                            messageID: "next", callID: "new"))
        XCTAssertEqual(second.data["focus"], .string("今天上班"))
        let id = IOSWakeTaskOutput.conclusionCardMessageID(taskID: a.id, runID: run.runID)
        let payload = ChatExecutionCardPayload(taskId: a.id, executionConversationId: "line", runId: run.runID,
            status: "triggered", title: a.title, pixelHelperName: "独眼巨人")
        for raw in [receipt.snapshotJSON(messageID: id.toHexDashString()), "{}", nil] {
            let message = ChatExecutionCardMetadata.makeMessage(id: id, payload: payload, conclusionText: receipt.surface.fallback, snapshot: raw)
            let projection = NativeTimelineProjector.build(messages: [message], event: .conversationLoaded)
            let entry = try XCTUnwrap(projection.messageEntry(for: id.toHexDashString()))
            XCTAssertEqual(entry.executionCard, payload)
            XCTAssertEqual(entry.executionCardConclusionText, "**今天休假**")
            if raw == nil || raw == "{}" { XCTAssertNil(entry.executionSnapshot); continue }
            let surface = try XCTUnwrap(entry.executionSnapshot?.surface)
            XCTAssertEqual(surface.data["focus"], .string("今天休假"))
            let renderer = ImageRenderer(content: ChatExecutionCardView(card: payload, conclusionText: surface.fallback,
                surface: surface).frame(width: 340).padding().background(AmberTheme.background))
            renderer.scale = 2
            let attachment = XCTAttachment(image: try XCTUnwrap(renderer.uiImage))
            attachment.name = "ScheduledMorning"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    func testConcurrentResetSilentFailureAndReminders() throws {
        let store = makeStore()
        for mode in ["reset", "silent", "failed"] {
            let a = try plan(store)
            try store.markReminderRequested(id: a.id)
            let before = try XCTUnwrap(store.task(id: a.id))
            let updated = try store.revise(id: a.id, conversationID: owner, style: .reset)
            XCTAssertEqual(updated.reminderRequestedAt, before.reminderRequestedAt)
            XCTAssertEqual(updated.fireAt, before.fireAt)
            let task = try store.claim(id: a.id, runID: mode)
            let run = ScheduledCardRun(taskID: a.id, runID: mode, owner: task, enabled: true)
            let receipt = ScheduledCardReceipt(run: run, surface: try XCTUnwrap(run.seal(first, messageID: mode, callID: "call")))
            if mode == "reset" { _ = try store.revise(id: a.id, conversationID: owner, style: .reset) }
            let saved = try XCTUnwrap(store.finish(runID: mode, status: mode == "failed" ? .failed : .completed,
                message: nil, result: mode == "silent" ? "[WATCH_SILENT] no" : "[WATCH_TRIGGERED] yes", card: receipt))
            XCTAssertNil(saved.uiTemplate)
            XCTAssertEqual(saved.uiTemplateRevision, mode == "reset" ? 2 : 1)
        }
    }

    func testCloudDetailSnapshotIsIsolatedAndRevalidated() throws {
        let task = try plan(makeStore())
        let run = ScheduledCardRun(taskID: task.id, runID: "cloud", owner: task, enabled: true)
        let raw = try XCTUnwrap(run.seal(first, messageID: "work", callID: "call")?.toJSONString())
        let item = MacGatewayCloudWorkItem(id: "work", agentId: "owner", title: "日程", state: .completed, updatedAtMs: 1)
        let detail = MacGatewayCloudWorkDetail(workItem: item, brief: "结果", sessionArchived: true, resultMarkdown: "**日程**")
        var obj = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(detail)) as? [String: Any])
        for payload in [raw, raw.replacingOccurrences(of: "Text", with: "Button"), "[]", "{}"] {
            obj["uiSnapshot"] = try JSONSerialization.jsonObject(with: Data(payload.utf8))
            let decoded = try JSONDecoder().decode(MacGatewayCloudWorkDetail.self, from: JSONSerialization.data(withJSONObject: obj))
            XCTAssertEqual(decoded.resultMarkdown, "**日程**")
            XCTAssertEqual(decoded.uiSnapshot?.surface != nil, payload == raw)
        }
    }

    func testCloudSealWireSample() throws {
        // Captured from ScheduledUiContractTest.appleWireSampleUsesCommonComponentsAndSafeLinks.
        let raw = #"{"v":2,"mode":"native","root":"root","sourceMessageId":"work:test","surfaceId":"schedule-76027e0658d454721be5a41196905754","revision":1,"nodes":{"root":{"type":"Card","title":"晨报","children":["badges","plan","link"]},"badges":{"type":"BadgeRow","bind":"/data/tags"},"plan":{"type":"Timeline","bind":"/data/events"},"link":{"type":"Text","bind":"/data/link"}},"computed":{},"data":{"tags":["晴",{"label":"提醒"}],"events":[{"title":"会议","start_at":"09:00"}],"link":"http://example.org"},"fallback":"[查看](https://example.org)"}"#
        let decoded = try JSONDecoder().decode(CloudScheduledCard.self, from: Data(raw.utf8))
        let surface = try XCTUnwrap(decoded.surface)
        XCTAssertEqual(surface.sourceMessageId, "work:test")
        XCTAssertEqual(surface.data["tags"]?.arrayValue?.first, .string("晴"))
        XCTAssertEqual(surface.fallback, "[查看](https://example.org)")
        for bad in ["file://secret", "ftp://host", "smb://host", "vbscript:x", "javascript:x", "data: text/plain,old"] {
            XCTAssertNil(ScheduledCardTemplate.snapshot(raw.replacingOccurrences(of: "http://example.org", with: bad)))
        }
        XCTAssertNotNil(ScheduledCardTemplate.fromSurface(surface))
        for title in ["昨日天气 28 度", "这是一段不应跨日复用的正文内容"] {
            let current = try XCTUnwrap(ScheduledCardTemplate.snapshot(raw.replacingOccurrences(of: "晨报", with: title)))
            XCTAssertNil(ScheduledCardTemplate.fromSurface(current))
        }
        XCTAssertThrowsError(try ScheduledCardEdit.parse(["ui_template": ["nodes": [
            ["id":"root","type":"Callout","bind":"/data/today"]]]]))
    }

    func testRejectUnsafeAndOversizedCardsAndLegacyDefaults() throws {
        let task = try plan(makeStore())
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(task)) as? [String: Any])
        legacy["uiTemplateRevision"] = nil
        legacy["uiTemplateDisabled"] = nil
        let old = try JSONDecoder().decode(IOSWakeTask.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertEqual(old.uiTemplateRevision, 0)
        XCTAssertFalse(old.uiTemplateDisabled)
        let run = ScheduledCardRun(taskID: task.id, runID: "test", owner: old, enabled: true)
        for type in ["Button","Input","Body","Form","Live","MediaImage","Toggle","WebView","Script"] {
            XCTAssertNil(run.seal(first.replacingOccurrences(of: "Text", with: type), messageID: "m", callID: "c"))
        }
        for extra in [#""text":"昨天","bind""#, #""action":"ask","bind""#, #""url":"https://example.com","bind""#] {
            XCTAssertNil(run.seal(first.replacingOccurrences(of: #""bind""#, with: extra), messageID: "m", callID: "c"))
        }
        XCTAssertNil(run.seal(first.replacingOccurrences(of: "今天休假", with: String(repeating: "a", count: 66000)), messageID: "m", callID: "c"))
        XCTAssertThrowsError(try ScheduledCardEdit.parse(["ui_template": [:]]))
        XCTAssertThrowsError(try ScheduledCardEdit.parse(["reset_ui_template": true, "ui_template_disabled": false]))
    }
}
