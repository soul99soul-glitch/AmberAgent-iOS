import Foundation

@MainActor final class DesktopThermalPowerPolicy {
    static let shared = DesktopThermalPowerPolicy()

    private var constrained = false
    var coalescingMilliseconds: Int { constrained ? 50 : 33 }
    var backgroundMultiplier: Double { constrained ? 2 : 1 }

    private init() {
        refresh()
        for name in [ProcessInfo.thermalStateDidChangeNotification, .NSProcessInfoPowerStateDidChange] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refresh() }
            }
        }
    }

    private func refresh() {
        let info = ProcessInfo.processInfo
        constrained = info.isLowPowerModeEnabled || info.thermalState == .serious || info.thermalState == .critical
    }
}

enum DesktopProviderEvent: Sendable {
    case snapshot(text: String, reasoning: String, canonicalJSON: String? = nil, unsupportedPartCount: Int = 0,
        tools: [DesktopToolCall] = [])
    case transcript([DesktopMessage])
    case complete
    case failed(String)
    case cancelled
}

enum DesktopModelWaitState: Equatable, Sendable {
    case idle
    case waiting
    case retrying(attempt: Int, exhausted: Bool)
    case responded
}

// The queue owns accepted events until the main actor claims them, including at Stop.
struct DesktopPreflightCredentialError: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

final class DesktopGeneration: @unchecked Sendable {
    @MainActor var requiresAgentJournal = false
    @MainActor var prepareAutonomyContext: (@MainActor () async -> String?)?
    @MainActor var autonomyContinuationHasWebLinks = false
    @MainActor var autonomyContinuationIncludesLocalNote = false
    // The run survives a transfer to background. Keep the live permission
    // check with it, without putting the note or its sources in the journal.
    @MainActor var permitsAutonomyOutput: (@MainActor (String) -> Bool)?

    @MainActor func permitsOutput(_ events: [DesktopProviderEvent]) -> Bool {
        guard let check = permitsAutonomyOutput else { return true }
        let text = events.compactMap { event -> String? in
            switch event {
            case .snapshot(let body, _, _, _, _): return body
            case .transcript(let turns): return turns.filter { $0.role == .assistant }.map(\.text).joined()
            default: return nil
            }
        }.joined()
        return check(text)
    }

    @MainActor var silentWatchHandoff = false
    @MainActor var previousAssistant: DesktopMessage?
    @MainActor var submittedText: String?
    @MainActor var handoffCallIDs: Set<String> = []
    @MainActor var shownBeforeHandoff: [UUID: DesktopMessage] = [:]
    @MainActor var moveToBackground: ((UUID) throws -> Void)?
    @MainActor var onSupplement: (() -> Void)?
    @MainActor var onModelWaitStateChanged: ((DesktopModelWaitState) -> Void)?
    let signals: AsyncStream<Void>
    private let signal: AsyncStream<Void>.Continuation
    private let lock = NSLock()
    private var pending: [DesktopProviderEvent] = []
    private var minimumSignalInterval: Duration?
    private var lastSignal: ContinuousClock.Instant?
    private var deferredSignal: Task<Void, Never>?
    private var retryableFailure: DesktopProviderFailure?
    var retryableProviderFailure: DesktopProviderFailure? { lock.withLock { retryableFailure } }
    private var tracksRequests = false
    private var modelRequestEpoch = 0
    private var activeModelRequestMessageID: UUID?
    var tracksModelRequests: Bool { lock.withLock { tracksRequests } }
    var currentModelRequestMessageID: UUID? { lock.withLock { activeModelRequestMessageID } }

    @discardableResult
    func beginModelRequest(trackMessageID: Bool = true) -> Int {
        let epoch = lock.withLock { () -> Int in
            if trackMessageID { tracksRequests = true }
            modelRequestEpoch &+= 1
            activeModelRequestMessageID = nil
            return modelRequestEpoch
        }
        publishModelWaitState(.waiting, epoch: epoch)
        return epoch
    }

    func noteModelRequestMessageID(_ id: UUID, epoch: Int) {
        lock.withLock {
            guard modelRequestEpoch == epoch else { return }
            activeModelRequestMessageID = id
        }
    }

    func noteModelRequestResponseReceived(epoch: Int) {
        let matches = lock.withLock { modelRequestEpoch == epoch }
        guard matches else { return }
        publishModelWaitState(.responded, epoch: epoch)
    }

    func noteModelRequestRetrying(attempt: Int, maxRetries: Int, epoch: Int) {
        let matches = lock.withLock { () -> Bool in
            guard modelRequestEpoch == epoch else { return false }
            activeModelRequestMessageID = nil
            return true
        }
        guard matches else { return }
        publishModelWaitState(.retrying(attempt: attempt, exhausted: attempt >= maxRetries), epoch: epoch)
    }

    func endModelRequest(epoch: Int) {
        let matches = lock.withLock { () -> Bool in
            guard modelRequestEpoch == epoch else { return false }
            activeModelRequestMessageID = nil
            return true
        }
        guard matches else { return }
        publishModelWaitState(.idle, epoch: epoch)
    }

    private func publishModelWaitState(_ state: DesktopModelWaitState, epoch: Int) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stillCurrent = self.lock.withLock { self.modelRequestEpoch == epoch && !self.terminal }
            guard stillCurrent || state == .idle else { return }
            self.onModelWaitStateChanged?(state)
        }
    }

    func failWithProviderFailure(_ failure: DesktopProviderFailure, allowRetry: Bool = true) {
        publish(.failed(failure.message), retryableFailure: allowRetry && failure != .invalidImageURL ? failure : nil)
    }

    private var unknownToolOutcome = false
    private var preflightCredentialFailure = false
    var isStoppingOrFinished: Bool { lock.withLock { terminal || cancellationRequested } }
    var hasUnknownToolOutcome: Bool { lock.withLock { unknownToolOutcome } }
    var hasPreflightCredentialFailure: Bool { lock.withLock { preflightCredentialFailure } }

    func failWithUnknownToolOutcome(_ reason: String) {
        lock.withLock { unknownToolOutcome = true }
        yield(.failed(reason))
    }

    func failWithPreflightCredential(_ reason: String) {
        lock.withLock { preflightCredentialFailure = true }
        yield(.failed(reason))
    }

    private var terminal = false
    private var cancellationRequested = false
    private let cancellationCompletesAsynchronously: Bool
    private var cancellation: (@Sendable () -> Void)?
    private var cancellationFlush: (@Sendable () -> Void)?

    init(cancellationCompletesAsynchronously: Bool = false) {
        self.cancellationCompletesAsynchronously = cancellationCompletesAsynchronously
        // One pending wake-up is enough: drain() always takes every queued event.
        let stream = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        signals = stream.stream
        signal = stream.continuation
    }

    func installCancellation(_ action: @escaping @Sendable () -> Void,
                             flushBeforeCancellation: (@Sendable () -> Void)? = nil) {
        lock.lock()
        if !terminal && !cancellationRequested {
            cancellation = action
            cancellationFlush = flushBeforeCancellation
        }
        let didFinish = terminal || cancellationRequested
        lock.unlock()
        if didFinish { action() }
    }

    func yield(_ event: DesktopProviderEvent) {
        publish(event, retryableFailure: nil)
    }

    func spaceIntermediateSignals(by interval: Duration) {
        lock.withLock { minimumSignalInterval = interval }
    }

    private func publish(_ event: DesktopProviderEvent, retryableFailure: DesktopProviderFailure?) {
        lock.lock()
        defer { lock.unlock() }
        guard !terminal else { return }
        let accepted: DesktopProviderEvent
        if cancellationRequested {
            switch event {
            case .complete, .failed: accepted = .cancelled
            default: accepted = event
            }
        } else { accepted = event }
        if case .failed = accepted { self.retryableFailure = retryableFailure }
        switch (pending.last, accepted) {
        case (.snapshot?, .snapshot), (.transcript?, .transcript):
            pending[pending.count - 1] = accepted
        default:
            pending.append(accepted)
        }
        switch accepted {
        case .snapshot, .transcript: break
        case .complete, .failed, .cancelled:
            terminal = true
            cancellation = nil
            cancellationFlush = nil
        }
        if terminal {
            deferredSignal?.cancel()
            deferredSignal = nil
            signal.yield(())
            signal.finish()
        } else {
            let now = ContinuousClock.now
            if let interval = minimumSignalInterval, let lastSignal, now < lastSignal + interval {
                if deferredSignal == nil {
                    let target = lastSignal + interval
                    deferredSignal = Task { [weak self] in
                        do { try await Task.sleep(until: target, clock: .continuous) } catch { return }
                        self?.flushIntermediateSignal()
                    }
                }
            } else {
                self.lastSignal = now
                signal.yield(())
            }
        }
    }

    private func flushIntermediateSignal() {
        lock.withLock {
            deferredSignal = nil
            guard !terminal, !pending.isEmpty else { return }
            lastSignal = .now
            signal.yield(())
        }
    }

    func drain() -> [DesktopProviderEvent] {
        lock.lock()
        defer { lock.unlock() }
        let result = pending
        pending.removeAll(keepingCapacity: true)
        return result
    }

    func cancel() {
        lock.lock()
        guard !terminal, !cancellationRequested else { lock.unlock(); return }
        cancellationRequested = true
        let action = cancellation
        let flush = cancellationFlush
        cancellation = nil
        cancellationFlush = nil
        lock.unlock()
        flush?()
        if !cancellationCompletesAsynchronously { yield(.cancelled) }
        action?()
    }
}

@MainActor protocol DesktopTextProvider {
    var supportsDeferredCredentialLoading: Bool { get }
    func userMessage(id: UUID, text: String, attachments: [DesktopMessageAttachment]) throws -> DesktopMessage
    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID) throws -> DesktopGeneration
    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration
}

enum RunOrigin: String, Codable, Sendable { case autonomous }
enum RunResult: String, Codable, Sendable {
    case idle, internalUpdate = "internal_update", deferred, blocked
    case note, later, contact, proposal, delegate
}

struct AutonomousRun: Codable, Equatable, Sendable {
    var origin: RunOrigin = .autonomous
    // A review's event ID includes its revision. The work key must not.
    var sharedID: UUID? { UUID(uuidString: intentId ?? eventId) }
    let identityId: String
    let runId: String
    let eventId: String
    let intentId: String?
    let expectedRevision: Int64?
    let policyVersion: Int64
    let contextVersion: String
}

struct AutonomousDecision: Decodable, Sendable {
    let result: RunResult
    let operation: String?
    let summary: String?
    let revisitAfter: Int64?
    let sourceRefs: [String]?
    let budgetChange: [String: Int]?
    let nextOpportunityAt: Int64?
    let reason: String?
    let topic: String?
    let target: String?
    let url: String?
    let expected: String?
    let keepDays: Int?
    let privateNote: Bool?
    let verified: Bool?
    let links: [String]?
    struct WorkFields: Decodable, Sendable {
        let goal: String?
        let progress: String?
        let blocker: String?
        let nextStep: String?
        let acceptance: String?
    }
    let workFields: WorkFields?
    struct Trial: Decodable, Sendable {
        let scene: String
        let suggestion: String
        let sourceRefs: [String]
        let resources: [String:Int]?
        let measureSearch: Bool?
    }
    let trial: Trial?
    let appliedTrial: String?

    private enum CodingKeys: String, CodingKey {
        case result, operation, summary, revisitAfter, sourceRefs, budgetChange, nextOpportunityAt
        case reason, topic, target, url, expected, keepDays, verified, links, workFields, trial, appliedTrial
        case privateNote = "private"
    }

    @MainActor var contactDecision: DesktopAutonomyContactGate.Decision {
        get throws {
            guard result == .contact else { return .forLater }
            let line = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let line {
                guard !line.contains(where: \.isNewline), DesktopAutonomyNotes.safe(line) else {
                    throw CocoaError(.coderInvalidValue)
                }
            }
            return .send(reason: line)
        }
    }

    static func parse(_ output: String, review: Bool, now: Int64) throws -> Self {
        var text = output.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            var lines = text.components(separatedBy: "\n")
            guard lines.count >= 3, ["```", "```json"].contains(lines.removeFirst().trimmingCharacters(in: .whitespacesAndNewlines)),
                  lines.removeLast() == "```" else { throw CocoaError(.coderInvalidValue) }
            text = lines.joined(separator: "\n")
        }
        let data = Data(text.utf8)
        let d = try JSONDecoder().decode(Self.self, from: data)
        var keys: Set<String> = ["result"]
        if d.result != .blocked { keys.formUnion(["budgetChange", "nextOpportunityAt", "reason"]) }
        // A suggestion is local data. It cannot accompany an outward action,
        // a permanent resource change, or a claim of success by the model.
        if d.result == .idle, d.budgetChange == nil {
            keys.insert("trial")
            keys.insert("appliedTrial")
        }
        if let proposal = d.trial {
            guard d.appliedTrial == nil, DesktopHistoryTools.safeAutonomyText(proposal.scene),
                  DesktopHistoryTools.safeAutonomyText(proposal.suggestion),
                  Set(proposal.sourceRefs).count == proposal.sourceRefs.count, proposal.sourceRefs.count > 1,
                  let object = try JSONSerialization.jsonObject(with: data) as? [String:Any],
                  let trial = object["trial"] as? [String:Any],
                  Set(trial.keys).isSubset(of: ["scene", "suggestion", "sourceRefs", "resources", "measureSearch"])
            else { throw CocoaError(.coderInvalidValue) }
        }
        if let next = d.nextOpportunityAt, next <= now || next > 9_007_199_254_740_991 {
            throw CocoaError(.coderInvalidValue)
        }
        if let reason = d.reason, !DesktopHistoryTools.safeAutonomyText(reason) { throw CocoaError(.coderInvalidValue) }
        switch (review, d.result, d.operation) {
        case (_, .idle, nil), (_, .blocked, nil): break
        case (_, .note, nil), (_, .later, nil), (_, .contact, nil):
            keys.formUnion(["summary", "topic", "sourceRefs", "keepDays", "private", "verified", "links", "workFields"])
            guard let body = d.summary, DesktopHistoryTools.safeAutonomyText(body),
                  d.topic.map(DesktopHistoryTools.safeAutonomyText) ?? true,
                  d.keepDays.map({ (1...Int(Int32.max)).contains($0) }) ?? true else { throw CocoaError(.coderInvalidValue) }
            if let links = d.links {
                guard Set(links).count == links.count,
                      links.allSatisfy({ $0.hasPrefix("w") && Int($0.dropFirst()).map({ $0 > 0 }) == true })
                else { throw CocoaError(.coderInvalidValue) }
            }
            if let wf = d.workFields {
                guard [wf.goal, wf.progress, wf.blocker, wf.nextStep, wf.acceptance]
                    .compactMap({ $0 }).allSatisfy(DesktopHistoryTools.safeAutonomyText)
                else { throw CocoaError(.coderInvalidValue) }
            }
        case (_, .proposal, nil), (_, .proposal, "submit"):
            keys.formUnion(["operation", "topic", "summary", "expected"])
            guard [d.topic, d.summary, d.expected].allSatisfy({ $0.map(DesktopHistoryTools.safeAutonomyText) == true })
            else { throw CocoaError(.coderInvalidValue) }
        case (_, .delegate, "device_status"), (_, .delegate, "video.watch"):
            keys.formUnion(["target", "operation", "url", "sourceRefs"])
            guard d.target != nil, (d.operation == "video.watch") == (d.url != nil) else { throw CocoaError(.coderInvalidValue) }
        case (true, .internalUpdate, "complete"), (true, .internalUpdate, "abandon"):
            keys.insert("operation")
        case (false, .internalUpdate, "create"), (true, .deferred, "defer"):
            keys.formUnion(["operation", "summary", "revisitAfter", "sourceRefs"])
            guard let next = d.revisitAfter, next > now, next <= 9_007_199_254_740_991,
                  review || d.summary != nil else { throw CocoaError(.coderInvalidValue) }
            if let summary = d.summary {
                guard DesktopHistoryTools.safeAutonomyText(summary) else { throw CocoaError(.coderInvalidValue) }
            }
        default: throw CocoaError(.coderInvalidValue)
        }
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: keys), !object.values.contains(where: { $0 is NSNull }) else {
            throw CocoaError(.coderInvalidValue)
        }
        return d
    }
}

struct DesktopRunContext: Sendable {
    let autonomous: AutonomousRun?
    var autonomousWebRead = false
    let localChat: Bool
    let conversationID: UUID
    let toolsEnabled: Bool
    let genUIPolicy: DesktopGenUIRunPolicy
    let subagentsEnabled: Bool
    var engineEnabled: Bool { toolsEnabled || subagentsEnabled || executeVoiceCall != nil }
    /// nil = the global auto-approve switches; scheduled/unattended runs pass their own.
    let approvalPolicy: DesktopApprovalPolicy?
    /// Non-nil for unattended scheduled runs with valid user-confirmed「代我审批」.
    var delegatedApproval: DesktopDelegatedApprovalRunContext? = nil
    let deviceCallId: String?
    let macUIAccess: MacUIAccess?
    let isDeviceToolTask: Bool
    var canManageWatches = false
    var restoringBackgroundID: UUID?
    var isBackgroundTask: Bool { restoringBackgroundID != nil }
    var mediaSource: (id: String, positions: [Int])?
    /// 长程任务的轮数上限（设置里的「工具轮数」）；nil 用默认值。
    let toolRounds: Int?
    /// 单次任务的实际运行时长上限（分钟）；nil 用默认值。
    let runMinutes: Int?
    let isSpecialistBot: Bool
    let relayHop: Int
    let taskTitle: String?
    let persistTurns: (@MainActor @Sendable ([DesktopMessage]) async -> Bool)?
    let drainSteer: (@MainActor @Sendable () async -> [DesktopMessage])?
    let liveInterjections: Bool
    /// Stored transcript plus the ids the active summary covers, for the read-only history tools.
    let historySnapshot: DesktopHistorySnapshotProvider?
    let executeBotTool: (@MainActor @Sendable (String, String, UUID, Int) async -> String)?
    let replyTools: DesktopReplyTools?
    let applyLocalReaction: (@MainActor @Sendable (UUID, String?, String?) async -> DesktopLocalMessageReactionResult)?
    let executeTodoTool: (@MainActor @Sendable (String, String, UUID) async -> String)?
    let executeNoteTool: (@MainActor @Sendable (String, UUID) async -> String)?
    let executeVoiceCall: (@MainActor @Sendable (String) async -> String)?
    let executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)?
    let storylineTool: DesktopStorylineTool?
    let executeHealthTool: (@MainActor @Sendable (String, String) async -> String)?
    let consumeEmittedImmediateAck: (@MainActor @Sendable () async -> String?)?
    let resolveEgressTarget: (@MainActor @Sendable (String, String) -> (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?))?
    let currentPairedDeviceIDs: (@MainActor @Sendable () -> Set<String>)?
    /// D-lite: snapshot of online paired devices with `toolSpecs` for augmenting `device_call` description.
    let onlineDevicesForToolSpecs: [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot]
    /// §4.1: Non-nil when this turn was triggered by an incoming cross-device roundtrip message.
    /// Keeps local tools enabled while hard-stripping `send_to_device` to prevent ping-pong loops.
    let roundtripId: String?
    /// Live credential loader evaluated off MainActor when the caller defers Keychain I/O out of the send frame.
    let loadAPIKey: (@Sendable () throws -> String)?

    init(conversationID: UUID, toolsEnabled: Bool, autonomous: AutonomousRun? = nil,
        localChat: Bool = false, subagentsEnabled: Bool = false, approvalPolicy: DesktopApprovalPolicy? = nil,
        isDeviceToolTask: Bool = false, deviceCallId: String? = nil,
        macUIAccess: MacUIAccess? = nil,
        genUIPolicy: DesktopGenUIRunPolicy = .disabled,
        toolRounds: Int? = nil, runMinutes: Int? = nil,
        isSpecialistBot: Bool = false, relayHop: Int = 0, taskTitle: String? = nil,
        persistTurns: (@MainActor @Sendable ([DesktopMessage]) async -> Bool)? = nil,
        drainSteer: (@MainActor @Sendable () async -> [DesktopMessage])? = nil,
        liveInterjections: Bool = false,
        historySnapshot: DesktopHistorySnapshotProvider? = nil,
        executeBotTool: (@MainActor @Sendable (String, String, UUID, Int) async -> String)? = nil,
        replyTools: DesktopReplyTools? = nil,
        applyLocalReaction: (@MainActor @Sendable (UUID, String?, String?) async -> DesktopLocalMessageReactionResult)? = nil,
        executeTodoTool: (@MainActor @Sendable (String, String, UUID) async -> String)? = nil,
        executeNoteTool: (@MainActor @Sendable (String, UUID) async -> String)? = nil,
        executeVoiceCall: (@MainActor @Sendable (String) async -> String)? = nil,
        executeRelayTool: (@MainActor @Sendable (String, String, CrossDeviceEgressAuthorization?) async -> String)? = nil,
        executeHealthTool: (@MainActor @Sendable (String, String) async -> String)? = nil,
        storylineTool: DesktopStorylineTool? = nil,
        consumeEmittedImmediateAck: (@MainActor @Sendable () async -> String?)? = nil,
        resolveEgressTarget: (@MainActor @Sendable (String, String) -> (deviceId: String?, displayName: String?, targetConversationId: String?, pairingDeviceId: String?))? = nil,
        currentPairedDeviceIDs: (@MainActor @Sendable () -> Set<String>)? = nil,
        onlineDevicesForToolSpecs: [DesktopCloudClient.PairedDeviceCapabilitiesSnapshot] = [],
        roundtripId: String? = nil,
        loadAPIKey: (@Sendable () throws -> String)? = nil) {
        self.autonomous = autonomous
        self.localChat = localChat
        self.conversationID = conversationID; self.toolsEnabled = toolsEnabled
        self.subagentsEnabled = subagentsEnabled; self.approvalPolicy = approvalPolicy
        self.isDeviceToolTask = isDeviceToolTask
        self.deviceCallId = deviceCallId
        self.macUIAccess = macUIAccess
        self.genUIPolicy = genUIPolicy
        self.toolRounds = toolRounds; self.runMinutes = runMinutes
        self.isSpecialistBot = isSpecialistBot; self.relayHop = relayHop
        self.taskTitle = taskTitle
        self.persistTurns = persistTurns
        self.drainSteer = drainSteer; self.historySnapshot = historySnapshot
        self.liveInterjections = liveInterjections
        self.replyTools = replyTools
        self.executeBotTool = executeBotTool; self.applyLocalReaction = applyLocalReaction
        self.executeTodoTool = executeTodoTool; self.executeNoteTool = executeNoteTool
        self.executeVoiceCall = executeVoiceCall; self.executeRelayTool = executeRelayTool
        self.storylineTool = storylineTool
        self.executeHealthTool = executeHealthTool
        self.consumeEmittedImmediateAck = consumeEmittedImmediateAck
        self.resolveEgressTarget = resolveEgressTarget
        self.currentPairedDeviceIDs = currentPairedDeviceIDs
        self.onlineDevicesForToolSpecs = onlineDevicesForToolSpecs
        self.roundtripId = roundtripId
        self.loadAPIKey = loadAPIKey
    }
}

extension DesktopTextProvider {
    var supportsDeferredCredentialLoading: Bool { false }
    func start(configuration: DesktopProviderConfiguration, apiKey: String,
        messages: [DesktopMessage], responseID: UUID, context: DesktopRunContext) throws -> DesktopGeneration {
        guard context.autonomous == nil else { throw CancellationError() }
        return try start(configuration: configuration, apiKey: apiKey, messages: messages, responseID: responseID)
    }
}


extension DesktopGeneration {
    /// Read the final text of an auxiliary run. Cancellation propagates to its transport.
    func finalText() async -> String? {
        await withTaskCancellationHandler {
            var text = ""
            for await _ in signals {
                guard !Task.isCancelled else { return nil }
                for event in drain() {
                    switch event {
                    case .snapshot(let value, _, _, _, _): text = value
                    case .transcript(let turns): text = turns.last { $0.role == .assistant }?.text ?? text
                    case .complete: return text
                    case .failed, .cancelled: return nil
                    }
                }
            }
            return nil
        } onCancel: { self.cancel() }
    }

    /// Read the first non-empty status line (or up to 32 characters) and cancel the stream early.
    func firstStatusLine() async -> String? {
        await withTaskCancellationHandler {
            var text = ""
            for await _ in signals {
                guard !Task.isCancelled else { return nil }
                for event in drain() {
                    switch event {
                    case .snapshot(let value, _, _, _, _):
                        text = value
                        if let early = PersonaStatusOwner.earlyStopChunk(from: text) {
                            cancel()
                            return early
                        }
                    case .transcript(let turns):
                        text = turns.last { $0.role == .assistant }?.text ?? text
                        if let early = PersonaStatusOwner.earlyStopChunk(from: text) {
                            cancel()
                            return early
                        }
                    case .complete: return text
                    case .failed, .cancelled: return nil
                    }
                }
            }
            return nil
        } onCancel: { self.cancel() }
    }

    /// Read the first non-empty immediate-ack line (up to 96 chars) and cancel the stream early.
    func firstImmediateAckLine() async -> String? {
        await withTaskCancellationHandler {
            var text = ""
            for await _ in signals {
                guard !Task.isCancelled else { return nil }
                for event in drain() {
                    switch event {
                    case .snapshot(let value, _, _, _, _):
                        text = value
                        if let early = PersonaStatusOwner.earlyStopImmediateAckChunk(from: text) {
                            cancel()
                            return early
                        }
                    case .transcript(let turns):
                        text = turns.last { $0.role == .assistant }?.text ?? text
                        if let early = PersonaStatusOwner.earlyStopImmediateAckChunk(from: text) {
                            cancel()
                            return early
                        }
                    case .complete: return text
                    case .failed, .cancelled: return nil
                    }
                }
            }
            return nil
        } onCancel: { self.cancel() }
    }
}
