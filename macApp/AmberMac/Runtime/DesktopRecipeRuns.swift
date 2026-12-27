import Foundation
import Observation

typealias DesktopRecipeToolExecution = @MainActor @Sendable (_ runID: UUID, _ owner: UUID, _ name: String, _ argumentsJSON: String) async throws -> String

struct DesktopRecipeOperation: Identifiable, Equatable, Sendable {
    let id: UUID
    let owner: UUID
    let name: String
    var result: DesktopRecipeRunResult?
    var error: String?
    var isRunning = true
}

@MainActor @Observable
final class DesktopRecipeRuns {
    let store: DesktopRecipeStore
    private(set) var operations: [DesktopRecipeOperation] = []
    private(set) var errorMessage: String?
    @ObservationIgnored private let tasks: DesktopAgentTasks
    @ObservationIgnored private let execute: DesktopRecipeToolExecution
    @ObservationIgnored private var running: [UUID: Task<Void, Never>] = [:]

    init(store: DesktopRecipeStore, tasks: DesktopAgentTasks, execute: @escaping DesktopRecipeToolExecution = { _, _, _, _ in
        throw DesktopRuntimeError.message("当前界面预览未接入原生工具执行。")
    }) {
        self.store = store; self.tasks = tasks; self.execute = execute
    }

    @discardableResult
    func start(name: String, inputs: [String: DesktopRecipeJSONValue], conversationID: UUID) -> UUID {
        let id = UUID()
        let selected = store.recipes.first { $0.id == name }
        operations.insert(DesktopRecipeOperation(id: id, owner: conversationID, name: name), at: 0)
        running[id] = Task { [weak self] in
            guard let self else { return }
            defer {
                self.running[id] = nil
                if let index = self.operations.firstIndex(where: { $0.id == id }) { self.operations[index].isRunning = false }
            }
            do {
                _ = try await self.tasks.begin(id: id, conversationID: conversationID, title: "Recipe · \(name)", source: .recipe, cancel: { [weak self] in self?.cancel(id) })
                try Task.checkCancellation()
                guard let selected, selected.enabled, self.store.recipes.contains(selected) else {
                    throw DesktopBlockFailure("Recipe 已变更或停用，请重新确认。")
                }
                let hash = DesktopBlockStack.hash(selected.json)
                let result = try await DesktopBlockStack.withBlock("recipe__" + name, hash: hash) {
                    await self.store.run(name: name, inputs: inputs) { [execute = self.execute] tool, arguments in
                        try await execute(id, conversationID, tool, arguments)
                    }
                }
                if let index = self.operations.firstIndex(where: { $0.id == id }) { self.operations[index].result = result }
                let resultData = try JSONEncoder().encode(result.jsonValue)
                let resultText = String(decoding: resultData, as: UTF8.self)
                let stored = try await self.tasks.journal.change(id) { $0.resultText = resultText }
                self.tasks.publish(stored)
                let unknown = result.failure?.kind == .unknown || stored.transactions.contains { ["started", "outcome_unknown"].contains($0.state) }
                await self.tasks.finish(id, status: unknown ? .outcomeUnknown : Task.isCancelled ? .cancelled : result.succeeded ? .completed : .failed,
                    error: result.error)
            } catch {
                self.errorMessage = (error is DesktopRuntimeError || error is DesktopBlockFailure)
                    ? error.localizedDescription : "Recipe 任务无法启动或保存，请检查配置与存储权限。"
                if let index = self.operations.firstIndex(where: { $0.id == id }) { self.operations[index].error = self.errorMessage }
                if let record = self.tasks.records.first(where: { $0.id == id }) {
                    let unknown = record.transactions.contains { ["started", "outcome_unknown"].contains($0.state) }
                    await self.tasks.finish(id, status: unknown ? .outcomeUnknown : Task.isCancelled ? .cancelled : .failed, error: self.errorMessage)
                }
            }
        }
        return id
    }

    func cancel(_ id: UUID) { running[id]?.cancel() }
    func cancel(conversationID: UUID) {
        for operation in operations where operation.owner == conversationID && operation.isRunning { cancel(operation.id) }
    }
    func cancelAll() { for task in running.values { task.cancel() } }
    func waitUntilFinished(_ id: UUID) async { await running[id]?.value }
    func flush() async { for task in Array(running.values) { await task.value } }
}
