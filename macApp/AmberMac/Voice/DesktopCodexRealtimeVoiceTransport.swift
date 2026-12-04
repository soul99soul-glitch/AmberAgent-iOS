import Foundation

// Shared WebRTC peer engine, delegation seam, and CodexRealtimeVoiceTransport live in
// `iosApp/iosApp/Voice/CodexRealtimeVoiceTransport.swift` (shared via macApp/project.yml).
typealias DesktopWebRTCPeerConnectionEngine = WebRTCPeerConnectionEngine
typealias DesktopCodexRealtimeVoiceTransport = CodexRealtimeVoiceTransport

/// Bridges `delegation.created` back into Amber macOS main brain (`DesktopWorkspace`)
/// by reusing `DesktopCascadedVoiceCallTransport` with hidden triggers and voice-bubble isolation.
@MainActor
final class DesktopMainBrainDelegationExecutor: CodexRealtimeDelegationExecuting {
    private let cascadedTransport: DesktopCascadedVoiceCallTransport
    private var activeContinuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>?
    private var submissionTask: Task<Void, Never>?
    private var requestID: UUID?
    private var accumulatedText = ""
    private var statusHandler: (@MainActor (String?) -> Void)?

    init(workspace: DesktopWorkspace) {
        self.cascadedTransport = DesktopCascadedVoiceCallTransport(workspace: workspace)
    }

    func executeDelegation(
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> String {
        try await executeDelegationWithOutcome(itemId: "delegation", prompt: prompt, onStatus: onStatus).text
    }

    func executeDelegationWithOutcome(
        itemId: String,
        prompt: String,
        onStatus: @escaping @MainActor (String?) -> Void
    ) async throws -> CodexRealtimeDelegationOutcome {
        try Task.checkCancellation()
        cancelActiveDelegation()
        let requestID = UUID()
        self.requestID = requestID
        defer {
            if self.requestID == requestID {
                self.requestID = nil
                submissionTask = nil
            }
        }
        accumulatedText = ""
        statusHandler = onStatus

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<CodexRealtimeDelegationOutcome, Error>) in
                self.activeContinuation = continuation
                self.cascadedTransport.attach(callbacks: VoiceCallTransportCallbacks(
                    onAssistantTextDelta: { [weak self] delta in
                        self?.accumulatedText.append(delta)
                    },
                    onAssistantTurnCompleted: { [weak self] in
                        guard let self, let cont = self.activeContinuation else { return }
                        self.activeContinuation = nil
                        self.statusHandler = nil
                        let final = stripAssistantBubbleSplitMarkers(text: self.cascadedTransport.finalLocalReply ?? self.accumulatedText)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                        let outcome = CodexRealtimeDelegationOutcome(
                            text: final.isEmpty ? "已完成处理。" : final,
                            producedVisibleTimelineReply: !final.isEmpty
                        )
                        cont.resume(returning: outcome)
                    },
                    onAssistantTurnFailed: { [weak self] message in
                        guard let self, let cont = self.activeContinuation else { return }
                        self.activeContinuation = nil
                        self.statusHandler = nil
                        cont.resume(throwing: CodexRealtimeError.serverError(code: "delegation_failed", message: message))
                    },
                    onStatusChanged: { [weak self] line, _ in
                        self?.statusHandler?(line)
                    }
                ))

                submissionTask = Task { @MainActor [weak self] in
                    guard let self, !Task.isCancelled, self.requestID == requestID else { return }
                    do {
                        try await self.cascadedTransport.submitDelegationUtterance(prompt, itemId: itemId)
                    } catch {
                        if self.requestID == requestID, let cont = self.activeContinuation {
                            self.activeContinuation = nil
                            self.statusHandler = nil
                            cont.resume(throwing: error)
                        }
                    }
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                if self?.requestID == requestID { self?.cancelActiveDelegation() }
            }
        }
    }

    func cancelActiveDelegation() {
        requestID = nil
        submissionTask?.cancel()
        submissionTask = nil
        cascadedTransport.cancelCurrentTurn()
        statusHandler = nil
        if let cont = activeContinuation {
            activeContinuation = nil
            cont.resume(throwing: CancellationError())
        }
    }
}
