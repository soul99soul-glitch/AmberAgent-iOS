import XCTest
import SwiftUI
@testable import iosApp

@MainActor
final class AmberIntentInboxTests: XCTestCase {

    func testExtractCandidatesClassifiesKindRefinesTitleAndFlagsApprovalRisk() {
        let researchAndWatchInput = "今天先把主线需求过一遍，对了，回头得摸一下海外潜在客户公开联系方式的底；另外顺便留意下下周国内油价调价窗口。"
        let candidates = AmberIntentCandidateExtractor.extractCandidates(
            from: researchAndWatchInput,
            conversationId: "conv-1",
            sourceMessageId: "msg-1"
        )

        XCTAssertEqual(candidates.count, 2)

        let research = candidates[0]
        XCTAssertEqual(research.title, "摸排海外潜在客户公开联系方式")
        XCTAssertEqual(research.suggestedKind, .backgroundResearch)
        XCTAssertEqual(research.riskLevel, .low)
        XCTAssertEqual(research.status, .pending)
        XCTAssertTrue(research.suggestedPrompt.contains("摸排海外潜在客户公开联系方式"))

        let watch = candidates[1]
        XCTAssertEqual(watch.title, "跟进下周国内油价调价窗口")
        XCTAssertEqual(watch.suggestedKind, .scheduledWatch)
        XCTAssertEqual(watch.riskLevel, .low)
        XCTAssertEqual(watch.suggestedKind.primaryActionTitle, "设为盯梢")

        // 涉及外发邮件 / 修改配置 / 支付等高风险副作用必须标记为 .requiresApproval，且 Jev 不可将其降级为 .low
        let highRiskInput = "晚点得整理一份季度复盘草稿，回头帮我给全体客户群发邮件通知续费并修改线上配置。"
        let riskCandidates = AmberIntentCandidateExtractor.extractCandidates(
            from: highRiskInput,
            conversationId: "conv-1",
            sourceMessageId: "msg-2"
        )
        XCTAssertEqual(riskCandidates.count, 2)
        XCTAssertEqual(riskCandidates[0].suggestedKind, .actionTodo)
        XCTAssertEqual(riskCandidates[0].riskLevel, .low)

        let highRisk = riskCandidates[1]
        XCTAssertEqual(highRisk.riskLevel, .requiresApproval)
        XCTAssertEqual(highRisk.riskLevel.badgeTitle, "需人工确认")
        XCTAssertTrue(highRisk.suggestedPrompt.contains("高风险保护"))

        let downgradeAttemptDecision = IOSJevDecision(
            answers: [
                IOSJevAnswer(
                    id: "intent_kind",
                    type: "choice",
                    noul: nil,
                    choice: AmberIntentCandidate.Kind.actionTodo.rawValue,
                    confidence: 0.92,
                    score: nil,
                    box: nil
                ),
                IOSJevAnswer(
                    id: "requires_approval",
                    type: "noul",
                    noul: 0.10,
                    choice: nil,
                    confidence: nil,
                    score: nil,
                    box: nil
                ),
            ],
            usage: nil,
            modelVersion: "jev-test",
            latencyMs: 12,
            requestBytes: 128,
            responseBytes: 64
        )
        let merged = AmberIntentCandidateExtractor.applyJevDecision(downgradeAttemptDecision, to: highRisk)
        XCTAssertEqual(merged?.riskLevel, AmberIntentCandidate.RiskLevel.requiresApproval, "本地已判定高风险需审批的候选不得被 Jev 降级")
    }

    func testStoreDeduplicatesByConversationAndSkipsExplicitDelegationTurns() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmberIntentInboxTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("inbox.json")
        let todoStore = PersonalTodoStore(storageFileURL: tempDir.appendingPathComponent("todos.json"))

        let store = AmberIntentInboxStore(userDefaults: nil, fileURL: fileURL, todoStore: todoStore)

        // 1. 当轮若已显式触发 spawn_agent / wake_schedule / todo_add，严禁重复生成随口候选
        let skipped = store.captureFromUserMessage(
            "有空帮我看看竞品定价策略",
            conversationId: "conv-a",
            sourceMessageId: "m-explicit",
            triggeredToolNames: ["spawn_agent"]
        )
        XCTAssertTrue(skipped.isEmpty)
        XCTAssertTrue(store.pendingCandidates.isEmpty)

        let skippedByTodoAdd = store.captureFromUserMessage(
            "有空帮我看看竞品定价策略",
            conversationId: "conv-a",
            sourceMessageId: "m-todo-add",
            triggeredToolNames: ["todo_add"]
        )
        XCTAssertTrue(skippedByTodoAdd.isEmpty)
        XCTAssertTrue(store.pendingCandidates.isEmpty)

        // 2. 正常闲聊随口提及：成功捕捉入库
        let firstCapture = store.captureFromUserMessage(
            "有空帮我看看海外主流竞品定价策略吧！",
            conversationId: "conv-a",
            sourceMessageId: "m-1"
        )
        XCTAssertEqual(firstCapture.count, 1)
        XCTAssertEqual(store.pendingCandidates.count, 1)

        // 3. 同一会话内重复发送相同原话或产生相同意图标题（仅标点/语气差异）：自动去重
        let duplicateCapture = store.captureFromUserMessage(
            "对了，有空帮我看看海外主流竞品定价策略",
            conversationId: "conv-a",
            sourceMessageId: "m-2"
        )
        XCTAssertTrue(duplicateCapture.isEmpty)
        XCTAssertEqual(store.pendingCandidates.count, 1)

        // 4. P1-6: 跨会话按指纹和已有 pending 候选去重；不同内容在其他会话照常入库
        let crossConvDuplicate = store.captureFromUserMessage(
            "有空帮我看看海外主流竞品定价策略",
            conversationId: "conv-b",
            sourceMessageId: "m-3"
        )
        XCTAssertTrue(crossConvDuplicate.isEmpty)
        let otherConversationCapture = store.captureFromUserMessage(
            "顺便留意下下周国内油价调价窗口",
            conversationId: "conv-b",
            sourceMessageId: "m-4"
        )
        XCTAssertEqual(otherConversationCapture.count, 1)
        XCTAssertEqual(store.pendingCandidates(forConversationId: "conv-a").count, 1)
        XCTAssertEqual(store.pendingCandidates(forConversationId: "conv-b").count, 1)
    }

    func testAcceptDismissClearDismissedAndPersistenceRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmberIntentInboxTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let fileURL = tempDir.appendingPathComponent("inbox.json")
        let todoStore = PersonalTodoStore(storageFileURL: tempDir.appendingPathComponent("todos.json"))

        let store = AmberIntentInboxStore(userDefaults: nil, fileURL: fileURL, todoStore: todoStore)
        let added = store.captureFromUserMessage(
            "回头得查下欧洲市场合规要求；顺便留意下下周国内油价调价窗口。",
            conversationId: "conv-main",
            sourceMessageId: "msg-10"
        )
        XCTAssertEqual(added.count, 2)

        let firstId = added[0].id
        let secondId = added[1].id

        // 确认交办第一条：状态转为 .accepted 并返回完整派发载荷
        let payload = store.accept(id: firstId)
        XCTAssertNotNil(payload)
        XCTAssertEqual(payload?.candidateId, firstId)
        XCTAssertEqual(payload?.kind, .backgroundResearch)
        XCTAssertEqual(store.candidates.first(where: { $0.id == firstId })?.status, .accepted)
        XCTAssertEqual(store.pendingCandidates.map(\.id), [secondId])

        // 忽略第二条：状态转为 .dismissed，待确认列表清空
        XCTAssertTrue(store.dismiss(id: secondId))
        XCTAssertTrue(store.pendingCandidates.isEmpty)
        XCTAssertEqual(store.candidates.first(where: { $0.id == secondId })?.status, .dismissed)

        // 重新从磁盘加载，验证持久化一致
        let reloadedStore = AmberIntentInboxStore(userDefaults: nil, fileURL: fileURL, todoStore: todoStore)
        XCTAssertEqual(reloadedStore.candidates.count, 2)
        XCTAssertEqual(reloadedStore.candidates.first(where: { $0.id == firstId })?.status, .accepted)
        XCTAssertEqual(reloadedStore.candidates.first(where: { $0.id == secondId })?.status, .dismissed)

        // 清理已忽略项：仅移除 .dismissed，保留 .accepted
        reloadedStore.clearDismissed()
        XCTAssertEqual(reloadedStore.candidates.map(\.id), [firstId])

        // 验证收件箱视图可正常构造
        let sectionView = AmberIntentInboxSectionView(
            store: reloadedStore,
            conversationId: "conv-main",
            hidesWhenEmpty: false
        )
        XCTAssertNotNil(sectionView.body)
    }

    func testTodoAddRemovesCandidateCapturedBeforeTheToolCall() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AmberIntentInboxStore(userDefaults: nil, fileURL: dir.appendingPathComponent("inbox.json"),
                                          todoStore: PersonalTodoStore(storageFileURL: dir.appendingPathComponent("todos.json")))
        let text = "有空帮我看看海外主流竞品定价策略"
        XCTAssertEqual(store.captureFromUserMessage(text, conversationId: "conv-a", sourceMessageId: "m-1").count, 1)
        XCTAssertEqual(store.captureFromUserMessage("顺便留意下下周国内油价调价窗口",
                                                    conversationId: "conv-a", sourceMessageId: "m-2").count, 1)

        XCTAssertTrue(store.captureFromUserMessage(text, conversationId: "conv-a", sourceMessageId: "m-1",
                                                   triggeredToolNames: ["todo_add"]).isEmpty)
        XCTAssertEqual(store.pendingCandidates.map(\.sourceMessageId), ["m-2"])
    }

    func testUnifiedCaptureFiltersQuestionsEnforces30DayCrossSessionSuppressionAndPrunesOldPending() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmberIntentInboxP1-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let daySeconds: TimeInterval = 86_400
        var now = Date(timeIntervalSince1970: 1_796_436_000)
        let todoStore = PersonalTodoStore(
            storageFileURL: tempDir.appendingPathComponent("todos.json"),
            clock: { Int64((now.timeIntervalSince1970 * 1_000).rounded()) }
        )
        let store = AmberIntentInboxStore(
            userDefaults: nil,
            fileURL: tempDir.appendingPathComponent("inbox.json"),
            todoStore: todoStore,
            clock: { now }
        )

        // ① 问句得到 0 条（含带问号无语气词、带“吗？”，以及无问号疑问后缀）
        let questionResult = store.captureFromUserMessage(
            "有空帮我看看竞品定价策略吗？回头帮我查一下方案？顺便留意下下周油价是什么",
            conversationId: "conv-q",
            sourceMessageId: "m-q",
            now: now
        )
        XCTAssertTrue(questionResult.isEmpty)

        // ② 被忽略的指纹 30 天内在别的会话出现得到 0 条，第 31 天得到 1 条
        let captured = store.captureFromUserMessage(
            "回头得查下欧洲市场合规要求",
            conversationId: "conv-1",
            sourceMessageId: "m-1",
            now: now
        )
        XCTAssertEqual(captured.count, 1)
        XCTAssertTrue(store.dismiss(id: captured[0].id))

        now = now.addingTimeInterval(15 * daySeconds)
        let suppressedWithin30 = store.captureFromUserMessage(
            "回头得查下欧洲市场合规要求",
            conversationId: "conv-2",
            sourceMessageId: "m-2",
            now: now
        )
        XCTAssertTrue(suppressedWithin30.isEmpty)

        now = now.addingTimeInterval(16 * daySeconds) // day 31
        let resurfacedDay31 = store.captureFromUserMessage(
            "回头得查下欧洲市场合规要求",
            conversationId: "conv-3",
            sourceMessageId: "m-3",
            now: now
        )
        XCTAssertEqual(resurfacedDay31.count, 1)

        // ③ 8 天前的 pending 在下次新增时被移除（不记为忽略）
        let oldCandidateId = resurfacedDay31[0].id
        now = now.addingTimeInterval(8 * daySeconds)
        let freshCapture = store.captureFromUserMessage(
            "顺便留意下下周国内油价调价窗口",
            conversationId: "conv-4",
            sourceMessageId: "m-4",
            now: now
        )
        XCTAssertEqual(freshCapture.count, 1)
        XCTAssertFalse(store.pendingCandidates.contains { $0.id == oldCandidateId })
        XCTAssertFalse(todoStore.isSuppressed(TaskCaptureContract.fingerprint(resurfacedDay31[0].title)))
    }
}
