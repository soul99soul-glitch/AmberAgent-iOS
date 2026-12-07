@preconcurrency import BackgroundTasks
import Foundation
import OSLog
import UIKit
@preconcurrency import Shared

/// Serial background actor that encodes and atomically writes durable chat handoff payloads
/// completely off `@MainActor`, with per-request generation fencing and latest-wins coalescing.
actor IOSChatBackgroundPayloadWriter {
    struct EncodableSnapshot: @unchecked Sendable {
        let runId: String
        let startedAt: Int64
        let inputDigest: String
        let conversationId: KotlinUuid
        let providerSetting: ProviderSetting
        let params: TextGenerationParams
        let uploadMessages: [UIMessage]
        let displayMessages: [UIMessage]
        let modeRawValue: String
        let responseId: String?
        let responseSequenceNumber: Int64?
        let generativeUiRequired: Bool
        let generativeUiExpectSlides: Bool
        let generativeUiExpectFullHtmlDeck: Bool
        let generativeUiFallbackAttempted: Bool
        let fullToolNames: [String]
        let executionPolicyJson: String?
        let subAgentTimeoutSeconds: Double?
        let runDisplayBaseline: [UIMessage]?

        @MainActor
        init(handoff: IOSChatBackgroundHandoff) {
            self.runId = handoff.runId
            self.startedAt = handoff.startedAt
            self.inputDigest = handoff.inputDigest
            self.conversationId = handoff.conversationId
            self.providerSetting = handoff.providerSetting
            self.params = handoff.params
            self.uploadMessages = handoff.uploadMessages
            self.displayMessages = handoff.displayMessages
            self.modeRawValue = handoff.mode.rawValue
            self.responseId = handoff.responseId
            self.responseSequenceNumber = handoff.responseSequenceNumber
            self.generativeUiRequired = handoff.generativeUiRequirement.required
            self.generativeUiExpectSlides = handoff.generativeUiRequirement.expectSlides
            self.generativeUiExpectFullHtmlDeck = handoff.generativeUiRequirement.expectFullHtmlDeck
            self.generativeUiFallbackAttempted = handoff.generativeUiFallbackAttempted
            self.fullToolNames = handoff.fullToolNames
            self.executionPolicyJson = handoff.executionPolicy?.encodedJSON
            self.subAgentTimeoutSeconds = handoff.subAgentTimeoutSeconds
            self.runDisplayBaseline = Self.deduplicatedBaseline(
                baseline: handoff.runDisplayBaseline,
                displayMessages: handoff.displayMessages
            )
        }

        static func deduplicatedBaseline(
            baseline: [UIMessage]?,
            displayMessages: [UIMessage]
        ) -> [UIMessage]? {
            guard let baseline else { return nil }
            guard baseline.count == displayMessages.count else { return baseline }
            for (lhs, rhs) in zip(baseline, displayMessages) {
                if lhs !== rhs && lhs != rhs {
                    return baseline
                }
            }
            // Identical to displayMessages: omit redundant copy on disk; loadHandoff restores from displayMessages.
            return nil
        }

        func encodeJSON() -> String {
            IosChatBackgroundPayloadJsonBridge.shared.encode(
                runId: runId,
                startedAt: startedAt,
                inputDigest: inputDigest,
                conversationId: conversationId,
                providerSetting: providerSetting,
                params: params,
                uploadMessages: uploadMessages,
                displayMessages: displayMessages,
                mode: modeRawValue,
                responseId: responseId,
                responseSequenceNumber: responseSequenceNumber.map { KotlinLong(value: $0) },
                generativeUiRequired: generativeUiRequired,
                generativeUiExpectSlides: generativeUiExpectSlides,
                generativeUiExpectFullHtmlDeck: generativeUiExpectFullHtmlDeck,
                generativeUiFallbackAttempted: generativeUiFallbackAttempted,
                fullToolNames: fullToolNames,
                executionPolicyJson: executionPolicyJson,
                subAgentTimeoutSeconds: subAgentTimeoutSeconds.map { KotlinDouble(value: $0) },
                runDisplayBaseline: runDisplayBaseline
            )
        }
    }

    private var latestGenerationByRequestId: [String: UInt64] = [:]
    private var scheduledTasksByRequestId: [String: Task<Void, Never>] = [:]
    private(set) var completedWriteCount: Int = 0
    private(set) var coalescedSkipCount: Int = 0
    private(set) var lastWriteRanOnMainThread: Bool?

    func persistNow(
        snapshot: EncodableSnapshot,
        requestId: String,
        generation: UInt64,
        directory: URL,
        url: URL
    ) throws {
        scheduledTasksByRequestId.removeValue(forKey: requestId)?.cancel()
        latestGenerationByRequestId[requestId] = max(latestGenerationByRequestId[requestId] ?? 0, generation)
        guard latestGenerationByRequestId[requestId] == generation else {
            coalescedSkipCount += 1
            return
        }
        lastWriteRanOnMainThread = Thread.isMainThread
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let json = snapshot.encodeJSON()
        guard latestGenerationByRequestId[requestId] == generation else {
            coalescedSkipCount += 1
            return
        }
        try Data(json.utf8).write(to: url, options: [.atomic])
        completedWriteCount += 1
    }

    func enqueueCoalesced(
        snapshot: EncodableSnapshot,
        requestId: String,
        generation: UInt64,
        directory: URL,
        url: URL,
        debounceMs: UInt64,
        onFinished: @escaping @Sendable (UInt64, Error?) -> Void
    ) {
        if let existing = scheduledTasksByRequestId.removeValue(forKey: requestId) {
            existing.cancel()
            coalescedSkipCount += 1
        }
        latestGenerationByRequestId[requestId] = max(latestGenerationByRequestId[requestId] ?? 0, generation)
        let expectedGen = latestGenerationByRequestId[requestId] ?? generation
        guard expectedGen == generation else {
            coalescedSkipCount += 1
            onFinished(generation, nil)
            return
        }
        scheduledTasksByRequestId[requestId] = Task(priority: .utility) { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(for: .milliseconds(debounceMs))
            }
            guard !Task.isCancelled, let self else { return }
            await self.performCoalescedWrite(
                snapshot: snapshot,
                requestId: requestId,
                generation: generation,
                directory: directory,
                url: url,
                onFinished: onFinished
            )
        }
    }

    private func performCoalescedWrite(
        snapshot: EncodableSnapshot,
        requestId: String,
        generation: UInt64,
        directory: URL,
        url: URL,
        onFinished: @escaping @Sendable (UInt64, Error?) -> Void
    ) {
        guard latestGenerationByRequestId[requestId] == generation else {
            coalescedSkipCount += 1
            return
        }
        do {
            lastWriteRanOnMainThread = Thread.isMainThread
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let json = snapshot.encodeJSON()
            guard latestGenerationByRequestId[requestId] == generation else {
                coalescedSkipCount += 1
                return
            }
            try Data(json.utf8).write(to: url, options: [.atomic])
            completedWriteCount += 1
            scheduledTasksByRequestId.removeValue(forKey: requestId)
            onFinished(generation, nil)
        } catch {
            scheduledTasksByRequestId.removeValue(forKey: requestId)
            onFinished(generation, error)
        }
    }

    func cancelAndRemove(requestId: String, generation: UInt64, url: URL?) {
        scheduledTasksByRequestId.removeValue(forKey: requestId)?.cancel()
        latestGenerationByRequestId[requestId] = max(latestGenerationByRequestId[requestId] ?? 0, generation)
        if let url {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func flush(requestId: String) async {
        if let task = scheduledTasksByRequestId[requestId] {
            await task.value
        }
    }
}

@MainActor
extension IOSChatBackgroundGenerationCoordinator {
    func persist(handoff: IOSChatBackgroundHandoff, requestId: String) throws {
#if DEBUG
        if let override = persistHandoffOverrideForTesting { try override(handoff, requestId); return }
#endif
        let snapshot = IOSChatBackgroundPayloadWriter.EncodableSnapshot(handoff: handoff)
        let json = snapshot.encodeJSON()
        let directory = try jobsDirectory()
        let url = payloadURL(for: requestId, in: directory)
        pendingPayloadGeneration &+= 1
        let gen = pendingPayloadGeneration
        pendingPayloadSnapshots.removeValue(forKey: requestId)
        try Data(json.utf8).write(to: url, options: [.atomic])
        Task(priority: .utility) { [payloadWriter] in
            await payloadWriter.cancelAndRemove(requestId: requestId, generation: gen, url: nil)
        }
    }

    /// Encodes and atomically writes the durable handoff payload completely off `@MainActor`.
    func persistAsync(handoff: IOSChatBackgroundHandoff, requestId: String) async throws {
#if DEBUG
        if let override = persistHandoffOverrideForTesting { try override(handoff, requestId); return }
#endif
        let directory = resolvedJobsDirectoryURL()
        let url = payloadURL(for: requestId, in: directory)
        pendingPayloadGeneration &+= 1
        let generation = pendingPayloadGeneration
        pendingPayloadSnapshots[requestId] = (generation: generation, handoff: handoff)
        let snapshot = IOSChatBackgroundPayloadWriter.EncodableSnapshot(handoff: handoff)
        do {
            try await payloadWriter.persistNow(
                snapshot: snapshot,
                requestId: requestId,
                generation: generation,
                directory: directory,
                url: url
            )
            if pendingPayloadSnapshots[requestId]?.generation == generation {
                pendingPayloadSnapshots.removeValue(forKey: requestId)
            }
        } catch {
            if pendingPayloadSnapshots[requestId]?.generation == generation {
                pendingPayloadSnapshots.removeValue(forKey: requestId)
            }
            throw error
        }
    }

    /// Schedules a coalesced off-`@MainActor` encode & atomic write, preserving immediate
    /// in-memory visibility for `loadHandoff(requestId:)` until the background write completes.
    func enqueueOffMainActorPersist(
        handoff: IOSChatBackgroundHandoff,
        requestId: String,
        debounceMs: UInt64 = 40,
        onFailure: (@MainActor (Error) -> Void)? = nil
    ) {
        let directory = resolvedJobsDirectoryURL()
        let url = payloadURL(for: requestId, in: directory)
        pendingPayloadGeneration &+= 1
        let generation = pendingPayloadGeneration
        pendingPayloadSnapshots[requestId] = (generation: generation, handoff: handoff)
        let snapshot = IOSChatBackgroundPayloadWriter.EncodableSnapshot(handoff: handoff)
        let writer = payloadWriter
        Task(priority: .utility) { [weak self] in
            await writer.enqueueCoalesced(
                snapshot: snapshot,
                requestId: requestId,
                generation: generation,
                directory: directory,
                url: url,
                debounceMs: debounceMs
            ) { [weak self] completedGen, error in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.pendingPayloadSnapshots[requestId]?.generation == completedGen {
                        self.pendingPayloadSnapshots.removeValue(forKey: requestId)
                    }
                    if let error {
                        NSLog("[AmberChatBG] Off-MainActor checkpoint persist failed for \(requestId): \(error)")
                        onFailure?(error)
                    }
                }
            }
        }
    }

    func persistGenerativeUiRetryCheckpoint(
        for job: IOSChatBackgroundRuntimeJob,
        requestId: String,
        uploadMessages: [UIMessage],
        displayMessages: [UIMessage],
        params: TextGenerationParams
    ) -> Bool {
        let handoff = IOSChatBackgroundHandoff(
            runId: job.runId,
            startedAt: job.startedAt,
            inputDigest: job.inputDigest,
            conversationId: job.conversationId,
            providerId: job.providerSetting.id.toHexDashString(),
            providerSetting: job.providerSetting,
            params: params,
            uploadMessages: uploadMessages,
            displayMessages: displayMessages,
            mode: job.mode,
            generativeUiRequirement: job.generativeUiRequirement,
            generativeUiFallbackAttempted: true,
            fullToolNames: job.toolExposureBridge.fullToolDeclarations().map(\.name),
            dynamicToolSnapshot: job.dynamicToolSnapshot,
            executionPolicy: job.executionPolicy,
            subAgentTimeoutSeconds: job.subAgentTimeoutSeconds,
            phoneAutomaticReasoning: job.phoneAutomaticReasoning,
            canClaimPhoneControl: job.canClaimPhoneControl,
            runDisplayBaseline: job.runDisplayBaseline
        )
        do {
            try persist(handoff: handoff, requestId: requestId)
            return true
        } catch {
            NSLog("[AmberChatBG] Failed to persist generative UI retry checkpoint: \(error)")
            return false
        }
    }

    func loadHandoff(requestId: String) -> IOSChatBackgroundHandoff? {
        if let staged = pendingPayloadSnapshots[requestId]?.handoff {
            return staged
        }
        do {
            let url = payloadURL(for: requestId, in: try jobsDirectory())
            let data = try Data(contentsOf: url)
            guard let json = String(data: data, encoding: .utf8) else { return nil }
            let payload = try IosChatBackgroundPayloadJsonBridge.shared.decode(json: json)
            guard let providerSetting = providerSetting(for: payload.providerId) else {
                NSLog("[AmberChatBG] Missing background provider \(payload.providerId) for \(requestId)")
                return nil
            }
            guard let dependencies,
                  let persistedParams = Self.rehydratedParams(
                    persistedParams: payload.params,
                    providerSetting: providerSetting,
                    assistantHeaders: dependencies.sharedSettings.snapshot.getCurrentAssistant().customHeaders,
                    assistantBodies: dependencies.sharedSettings.snapshot.getCurrentAssistant().customBodies,
                    conversationId: payload.conversationId.toHexDashString()
                  ) else {
                NSLog("[AmberChatBG] Missing current background model for \(requestId)")
                return nil
            }
            let visibleTools = Self.rehydratedVisibleTools(
                names: payload.visibleToolNames,
                legacyTools: payload.params.tools,
                additionalDeclarations: dependencies.toolRuntime.mcpExpandedDeclarations()
            )
            let params = persistedParams.replacingTools(visibleTools)
            let executionPolicy: IOSExecutionPolicySnapshot?
            if let policyJSON = payload.executionPolicyJson {
                guard let decodedPolicy = IOSExecutionPolicySnapshot.decode(json: policyJSON) else {
                    NSLog("[AmberChatBG] Invalid execution policy for \(requestId)")
                    return nil
                }
                executionPolicy = decodedPolicy
            } else {
                executionPolicy = nil
            }
            guard let mode = Self.rehydratedMode(payload.mode) else {
                NSLog("[AmberChatBG] Invalid background mode \(payload.mode) for \(requestId)")
                return nil
            }
            return IOSChatBackgroundHandoff(
                runId: payload.runId,
                startedAt: payload.startedAt,
                inputDigest: payload.inputDigest,
                conversationId: payload.conversationId,
                providerId: payload.providerId,
                providerSetting: providerSetting,
                params: params,
                uploadMessages: payload.uploadMessages,
                displayMessages: payload.displayMessages,
                mode: mode,
                responseId: payload.responseId,
                responseSequenceNumber: payload.responseSequenceNumber?.int64Value,
                generativeUiRequirement: IOSGenerativeUiRequirement(
                    required: payload.generativeUiRequired,
                    expectSlides: payload.generativeUiExpectSlides,
                    expectFullHtmlDeck: payload.generativeUiExpectFullHtmlDeck
                ),
                generativeUiFallbackAttempted: payload.generativeUiFallbackAttempted,
                fullToolNames: payload.fullToolNames,
                dynamicToolSnapshot: nil,
                executionPolicy: executionPolicy,
                subAgentTimeoutSeconds: payload.subAgentTimeoutSeconds?.doubleValue,
                runDisplayBaseline: payload.runDisplayBaseline ?? payload.displayMessages
            )
        } catch {
            NSLog("[AmberChatBG] Failed to load background payload \(requestId): \(error)")
            return nil
        }
    }

    func removePayload(requestId: String) {
        pendingPayloadGeneration &+= 1
        let generation = pendingPayloadGeneration
        pendingPayloadSnapshots.removeValue(forKey: requestId)
        let url = payloadURL(for: requestId, in: resolvedJobsDirectoryURL())
        try? FileManager.default.removeItem(at: url)
        Task(priority: .utility) { [payloadWriter] in
            await payloadWriter.cancelAndRemove(requestId: requestId, generation: generation, url: url)
        }
    }

    /// Persisted values are untrusted after a crash or version change. An
    /// unknown mode must not widen into a model/tool continuation.
    static func rehydratedMode(_ rawValue: String) -> IOSChatBackgroundHandoffMode? {
        IOSChatBackgroundHandoffMode(rawValue: rawValue)
    }

    private func resolvedJobsDirectoryURL() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("ChatBackgroundJobs", isDirectory: true)
    }

    private func jobsDirectory() throws -> URL {
        let directory = resolvedJobsDirectoryURL()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func payloadURL(for requestId: String, in directory: URL) -> URL {
        directory
            .appendingPathComponent(IOSChatBackgroundJobFileNaming.sanitized(requestId))
            .appendingPathExtension("json")
    }

    static func rehydratedParams(
        persistedParams: TextGenerationParams,
        providerSetting: ProviderSetting,
        assistantHeaders: [CustomHeader],
        assistantBodies: [CustomBody],
        conversationId: String? = nil
    ) -> TextGenerationParams? {
        let persistedModel = persistedParams.model
        let configuredModel = providerSetting.models.first { candidate in
            candidate.id == persistedModel.id
                || (candidate.type == persistedModel.type && candidate.modelId == persistedModel.modelId)
        }
        guard let configuredModel else { return nil }

        let runtimeHeaders = ChatProviderConfiguration.requestHeaders(
            for: providerSetting,
            assistant: assistantHeaders,
            model: configuredModel.customHeaders,
            conversationId: conversationId
        )
        let runtimeBodies = assistantBodies + configuredModel.customBodies
        let runtimeModel = Model(
            modelId: configuredModel.modelId,
            displayName: configuredModel.displayName,
            id: configuredModel.id,
            type: configuredModel.type,
            customHeaders: configuredModel.customHeaders,
            customBodies: configuredModel.customBodies,
            inputModalities: configuredModel.inputModalities,
            outputModalities: configuredModel.outputModalities,
            abilities: configuredModel.abilities,
            tools: configuredModel.tools,
            contextWindowTokens: configuredModel.contextWindowTokens,
            providerOverwrite: configuredModel.providerOverwrite
        )
        return TextGenerationParams(
            model: runtimeModel,
            temperature: persistedParams.temperature,
            topP: persistedParams.topP,
            maxTokens: persistedParams.maxTokens,
            tools: persistedParams.tools,
            reasoningLevel: persistedParams.reasoningLevel,
            customHeaders: runtimeHeaders,
            customBody: runtimeBodies
        )
    }

    static func rehydratedVisibleTools(
        names: [String],
        legacyTools: [Tool],
        additionalDeclarations: [Tool]
    ) -> [Tool] {
        guard !names.isEmpty else { return legacyTools }
        let declarations = ToolKt.iosToolDeclarations(names: names)
            + IOSWakeToolCatalog.declarations.filter { names.contains($0.name) }
            + IOSShortcutAuthoringToolCatalog.declarations.filter { names.contains($0.name) }
            + AgentSoulToolDeclarationsKt.createAgentSoulToolDeclarations().filter { names.contains($0.name) }
            + BotCollaborationToolCatalog.declarations.filter { names.contains($0.name) }
            + ([IOSMessageReactionToolCatalog.declaration].filter { names.contains($0.name) })
            + IOSCurrentTimeToolCatalog.declarations.filter { names.contains($0.name) }
            + PersonalTodoToolCatalog.declarations.filter { names.contains($0.name) }
            + ([LeaveNoteToolCatalog.declaration].filter { names.contains($0.name) })
            + IOSRelayToolCatalog.declarations.filter { names.contains($0.name) }
            + ([VoiceCallSession.toolDeclaration].filter { names.contains($0.name) })
            + additionalDeclarations
        let byName = Dictionary(declarations.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return names.compactMap { byName[$0] }
    }

}
