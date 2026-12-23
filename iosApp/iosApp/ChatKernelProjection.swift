import Foundation
import Observation
@preconcurrency import Shared

/// 同一会话的不同 run 可以同时等审批。工具调用 ID 在不同 run 之间可能重复。
@MainActor @Observable
final class ChatApprovalCards {
    final class Card: Identifiable {
        let runId: String
        let prompt: ChatToolApprovalPrompt
        let category: ChatRunApprovalSession.Category

        @MainActor
        init(runId: String, prompt: ChatToolApprovalPrompt) {
            self.runId = runId
            self.prompt = prompt
            self.category = ChatRunApprovalSession.category(of: prompt)
        }
    }

    nonisolated init() {}
    // Each run gets a fresh tool runtime, but approval cards share the live conversation.
    let terminalSessionGrants = ChatToolRuntime.TerminalSessionGrants()
    private var cards: [Card] = []

    func visible(_ category: ChatRunApprovalSession.Category) -> Card? {
        cards.last { $0.category == category }
    }

    func publish(_ card: Card) {
        cards.append(card)
    }

    func remove(_ card: Card) -> Bool {
        let wasVisible = visible(card.category) === card
        cards.removeAll { $0 === card }
        return wasVisible
    }
}

/// 前台 Kernel 的可见投影边界。只负责消息、流式气泡和审批卡，不拥有
/// provider、工具执行、持久化或 run 生命周期。
@MainActor
final class ChatKernelProjection {
    private let bindings: ChatGenerationBindings
    private var provisionalAssistant: UIMessage?
    private var publishedCard: ChatApprovalCards.Card?

    init(bindings: ChatGenerationBindings) {
        self.bindings = bindings
    }

    private struct UncheckedSendableMessages: @unchecked Sendable {
        let messages: [UIMessage]
    }

    /// Background pre-warm entry point: precomputes immutable tool `Facts` (media detection,
    /// GenUI/screenshot checks, part hashes, and turn group hashes) off the main thread before
    /// hopping onto `@MainActor` to publish tool results.
    nonisolated static func warmToolFacts(in messages: [UIMessage]) {
        NativeTimelineToolFactsCache.warm(messages)
    }

    nonisolated static func warmToolFacts(in message: UIMessage) {
        NativeTimelineToolFactsCache.warm(message: message)
    }

    private var warmTask: Task<Void, Never>?

    deinit { warmTask?.cancel() }

    private func prewarm(_ messages: [UIMessage]) {
        warmTask?.cancel()
        let box = UncheckedSendableMessages(messages: messages)
        warmTask = Task.detached(priority: .userInitiated) {
            guard !Task.isCancelled else { return }
            NativeTimelineToolFactsCache.warm(box.messages)
        }
    }

    func publishAuthoritativeMessages(_ messages: [UIMessage]) {
        provisionalAssistant = nil
        prewarm(Array(messages.suffix(4)))
        bindings.setMessages(messages)
        bindings.bumpMessageRevision(.toolResultAppended, 1)
    }

    func publishClosedAssistantMessages(_ messages: [UIMessage]) {
        provisionalAssistant = nil
        prewarm(Array(messages.suffix(1)))
        bindings.setMessages(messages)
        bindings.bumpMessageRevision(.assistantStreamClosed, 1)
    }

    func publishProvisionalAssistant(_ message: UIMessage) {
        provisionalAssistant = message
        if bindings.setProvisionalAssistant(message) {
            bindings.bumpMessageRevision(.streamDelta, 1)
            return
        }
        var messages = bindings.getMessages()
        if messages.last?.id == message.id {
            messages[messages.count - 1] = message
        } else if let index = messages.firstIndex(where: { $0.id == message.id }) {
            messages[index] = message
        } else {
            messages.append(message)
        }
        bindings.setMessages(messages)
        bindings.bumpMessageRevision(.streamDelta, 1)
    }

    /// 权威快照、换轮和终态都先丢弃 provisional，避免迟到节流快照覆盖终态。
    func discardProvisionalAssistant() {
        provisionalAssistant = nil
    }

    func publishApproval(_ prompt: ChatToolApprovalPrompt, runId: String) {
        let card = ChatApprovalCards.Card(runId: runId, prompt: prompt)
        publishedCard = card
        bindings.approvalCards.publish(card)
        present(prompt)
    }

    private func present(_ prompt: ChatToolApprovalPrompt) {
        switch prompt {
        case .memory(let request): bindings.setPendingMemoryApproval(request)
        case .search(let request): bindings.setPendingSearchApproval(request)
        case .webMount(let request): bindings.setPendingWebMountApproval(request)
        case .workspace(let request): bindings.setPendingWorkspaceApproval(request)
        case .ish(let request): bindings.setPendingIshHandoffApproval(request)
        case .mcp(let request): bindings.setPendingMcpApproval(request)
        case .recipe(let request): bindings.setPendingRecipeApproval(request)
        case .council(let request): bindings.setPendingCouncilApproval(request)
        case .askUser(let request): bindings.setPendingAskUser(request)
        }
    }

    /// 一个 Host 同时最多有一张待批卡，终态和领取都只能摘掉它自己的那张。
    func clearAllApprovals() {
        guard let card = publishedCard else { return }
        publishedCard = nil
        guard bindings.approvalCards.remove(card) else { return }
        if let previous = bindings.approvalCards.visible(card.category) {
            present(previous.prompt)
            return
        }
        switch card.prompt {
        case .memory: bindings.setPendingMemoryApproval(nil)
        case .search: bindings.setPendingSearchApproval(nil)
        case .webMount: bindings.setPendingWebMountApproval(nil)
        case .workspace: bindings.setPendingWorkspaceApproval(nil)
        case .ish: bindings.setPendingIshHandoffApproval(nil)
        case .mcp: bindings.setPendingMcpApproval(nil)
        case .recipe: bindings.setPendingRecipeApproval(nil)
        case .council: bindings.setPendingCouncilApproval(nil)
        case .askUser: bindings.setPendingAskUser(nil)
        }
    }
}
