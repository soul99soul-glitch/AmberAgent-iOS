@preconcurrency import BackgroundTasks
import Darwin
import Foundation
import OSLog
import UIKit
@preconcurrency import Shared

/// Encodes and writes a durable handoff to a staging file off `@MainActor`.
/// The coordinator decides whether the staged payload still owns the final file.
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
        let generativeUiAllowsNativeFence: Bool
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
            self.generativeUiAllowsNativeFence = handoff.generativeUiRequirement.allowsNativeFence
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
                generativeUiAllowsNativeFence: generativeUiAllowsNativeFence,
                generativeUiFallbackAttempted: generativeUiFallbackAttempted,
                fullToolNames: fullToolNames,
                executionPolicyJson: executionPolicyJson,
                subAgentTimeoutSeconds: subAgentTimeoutSeconds.map { KotlinDouble(value: $0) },
                runDisplayBaseline: runDisplayBaseline
            )
        }
    }

#if DEBUG
    private(set) var completedWriteCount = 0
    private(set) var lastWriteRanOnMainThread: Bool?
#endif

    func stage(snapshot: EncodableSnapshot, at stagedURL: URL) throws {
#if DEBUG
        lastWriteRanOnMainThread = Thread.isMainThread
#endif
        try FileManager.default.createDirectory(
            at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data(snapshot.encodeJSON().utf8).write(to: stagedURL, options: [.atomic])
#if DEBUG
        completedWriteCount += 1
#endif
    }
}

@MainActor
extension IOSChatBackgroundGenerationCoordinator {
    func persist(handoff: IOSChatBackgroundHandoff, requestId: String) throws {
#if DEBUG
        if let override = persistHandoffOverrideForTesting { try override(handoff, requestId); return }
#endif
        let snapshot = IOSChatBackgroundPayloadWriter.EncodableSnapshot(handoff: handoff)
        let url = payloadURL(for: requestId, in: try jobsDirectory())
        try Data(snapshot.encodeJSON().utf8).write(to: url, options: [.atomic])
        pendingPayloadWrites.removeValue(forKey: requestId)
    }

    func persistAsync(handoff: IOSChatBackgroundHandoff, requestId: String) async throws {
        let directory = resolvedJobsDirectoryURL()
        let url = payloadURL(for: requestId, in: directory)
        let writeID = UUID()
        let stagedURL = directory.appendingPathComponent(".\(writeID.uuidString).tmp")
        pendingPayloadWrites[requestId] = writeID
        defer {
            if pendingPayloadWrites[requestId] == writeID {
                pendingPayloadWrites.removeValue(forKey: requestId)
            }
            try? FileManager.default.removeItem(at: stagedURL)
        }
        let snapshot = IOSChatBackgroundPayloadWriter.EncodableSnapshot(handoff: handoff)
        try Task.checkCancellation()
#if DEBUG
        if let override = persistHandoffOverrideForTesting { try override(handoff, requestId); return }
#endif
        try await payloadWriter.stage(snapshot: snapshot, at: stagedURL)
#if DEBUG
        try await beforePayloadCommitForTesting?(handoff)
#endif
        try Task.checkCancellation()
        // Publish on the owner so terminal cleanup or a newer write can invalidate the stage.
        guard pendingPayloadWrites[requestId] == writeID else { throw CancellationError() }
        guard rename(stagedURL.path, url.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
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
            // A persisted run may outlive its cloud pairing.
            let removeStoryline = (payload.visibleToolNames.contains(CloudStorylineTool.name)
                || payload.fullToolNames.contains(CloudStorylineTool.name))
                && (MacGatewayStore.shared.slot(for: .cloud).connection == nil
                    || SpecialistBotStore.shared.isSpecialistBotConversation(payload.conversationId.toHexDashString()))
            // Orchestrated launches persist a non-nil child timeout. Validate the
            // live edge again at invocation, including for legacy checkpoints.
            let allowEditable = IOSEditableTool.allowed(in: payload.conversationId.toHexDashString(),
                                                       isOrchestratedChild: payload.subAgentTimeoutSeconds != nil)
            func permitted(_ name: String) -> Bool {
                if removeStoryline && name == CloudStorylineTool.name { return false }
                return !IOSEditableTool.names.contains(name)
                    || (allowEditable && dependencies.toolRuntime.isToolCapabilityEnabledNow(name))
            }
            let visibleTools = Self.rehydratedVisibleTools(
                names: payload.visibleToolNames,
                legacyTools: payload.params.tools,
                additionalDeclarations: dependencies.toolRuntime.mcpExpandedDeclarations()
            )
            let params = persistedParams.replacingTools(visibleTools.filter { permitted($0.name) })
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
                    expectFullHtmlDeck: payload.generativeUiExpectFullHtmlDeck,
                    allowsNativeFence: payload.generativeUiAllowsNativeFence
                ),
                generativeUiFallbackAttempted: payload.generativeUiFallbackAttempted,
                fullToolNames: payload.fullToolNames.filter(permitted),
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
        pendingPayloadWrites.removeValue(forKey: requestId)
        let url = payloadURL(for: requestId, in: resolvedJobsDirectoryURL())
        try? FileManager.default.removeItem(at: url)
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
            abilities: configuredModel.resolvingTaskAbilities.abilities,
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
        let declarations = IOSPluginToolCatalog.backgroundDeclarations(names: names)
            + IOSWakeToolCatalog.declarations.filter { names.contains($0.name) }
            + IOSShortcutAuthoringToolCatalog.declarations.filter { names.contains($0.name) }
            + IOSShortcutRunnerToolCatalog.declarations.filter { names.contains($0.name) }
            + AgentSoulToolDeclarationsKt.createAgentSoulToolDeclarations().filter { names.contains($0.name) }
            + BotCollaborationToolCatalog.declarations.filter { names.contains($0.name) }
            + ([IOSMessageReactionToolCatalog.declaration].filter { names.contains($0.name) })
            + IOSCurrentTimeToolCatalog.declarations.filter { names.contains($0.name) }
            + PersonalTodoToolCatalog.declarations.filter { names.contains($0.name) }
            + ([LeaveNoteToolCatalog.declaration, CloudStorylineTool.declaration].filter { names.contains($0.name) })
            + IOSRelayToolCatalog.declarations.filter { names.contains($0.name) }
            + ([VoiceCallSession.toolDeclaration, VoiceMessageTool.declaration, MediaPlaybackTool.declaration, IOSWatchVideo.declaration].filter { names.contains($0.name) })
            + VoiceCallSession.activeCallToolDeclarations.filter { names.contains($0.name) }
            + additionalDeclarations
        let byName = Dictionary(declarations.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        return names.compactMap { byName[$0] }
    }

}
