import ActivityKit
import Foundation
import ImageIO
import os
import Shared
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import XCTest
@testable import iosApp

@MainActor
final class StartupAndResourceLifecyclePerfTests: XCTestCase {
    private actor Gate {
        private var entered = false
        private var released = false
        private var enteredContinuations: [CheckedContinuation<Void, Never>] = []
        private var releaseContinuations: [CheckedContinuation<Void, Never>] = []

        func markEntered() {
            entered = true
            let pending = enteredContinuations
            enteredContinuations.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }

        func waitUntilEntered() async {
            if entered { return }
            await withCheckedContinuation { enteredContinuations.append($0) }
        }

        func waitForRelease() async {
            if released { return }
            await withCheckedContinuation { releaseContinuations.append($0) }
        }

        func release() {
            released = true
            let pending = releaseContinuations
            releaseContinuations.removeAll()
            for continuation in pending {
                continuation.resume()
            }
        }
    }

    private func iosAppRootURL() -> URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition(), Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func makePNGData(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).pngData { context in
            UIColor.systemIndigo.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testAppShellReusesChatViewModelRuntimeDatabaseAcrossStartupConsumers() async throws {
        let appShellURL = iosAppRootURL().appendingPathComponent("iosApp/AppShell.swift")
        let source = try String(contentsOf: appShellURL, encoding: .utf8)

        XCTAssertFalse(
            source.contains("IOSDurableRunStore()"),
            "AppShell must reuse chatViewModel.runStore instead of creating extra Room databases at launch"
        )
        XCTAssertTrue(source.contains("durableRunStore: chatViewModel.runStore"))
        XCTAssertTrue(source.contains("dao: chatViewModel.agentRuntimeDao"))
        XCTAssertTrue(source.contains("await AgentLiveActivityController.shared.restoreExistingActivity("))

        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("startup-reuse-\(UUID().uuidString).db")
            .path
        addTeardownBlock {
            try? FileManager.default.removeItem(atPath: dbPath)
            try? FileManager.default.removeItem(atPath: "\(dbPath)-wal")
            try? FileManager.default.removeItem(atPath: "\(dbPath)-shm")
        }

        let dao = IosDatabaseFactory.shared.createDatabase(atFilePath: dbPath).agentRuntimeDao()
        let runStore = IOSDurableRunStore(dao: dao)
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)

        let pendingRunID = "pending-startup-\(UUID().uuidString)"
        let interruptedRunID = "interrupted-startup-\(UUID().uuidString)"

        try await runStore.startRun(
            runId: pendingRunID,
            descriptorId: IOSDurableRunStore.Descriptor.chat,
            descriptorVersion: IOSDurableRunStore.Descriptor.chatVersion,
            conversationId: "conv-pending",
            startedAt: nowMs,
            inputDigest: IOSDurableRunStore.inputDigest("pending"),
            inputSnapshotRef: "tool_call:call-1"
        )
        try await runStore.transition(
            runId: pendingRunID,
            expected: .running,
            to: .awaitingPermission,
            inputSnapshotRef: "tool_call:call-1",
            detail: "awaiting_permission",
            at: nowMs + 1
        )

        try await runStore.startRun(
            runId: interruptedRunID,
            descriptorId: IOSDurableRunStore.Descriptor.chat,
            descriptorVersion: IOSDurableRunStore.Descriptor.chatVersion,
            conversationId: "conv-running",
            startedAt: nowMs + 2,
            inputDigest: IOSDurableRunStore.inputDigest("running")
        )

        let pendingDescriptors = await IOSRunRecovery.recoverPendingApprovalDescriptors(runStore: runStore)
        XCTAssertEqual(pendingDescriptors?.map(\.runId), [pendingRunID])

        let candidateSnapshots = try await runStore.recoverableRuns()
        let candidateRunIDs = Set(candidateSnapshots.map(\.runId))
        let unfinishedPairs = await IOSRunRecovery.unfinishedRunConversationPairs(
            candidateRunIds: candidateRunIDs,
            excludingRunIds: [pendingRunID],
            runStore: runStore
        )
        XCTAssertEqual(unfinishedPairs?.map(\.runId), [interruptedRunID])

        let recoveredCount = await IOSRunRecovery.recoverInterruptedRuns(
            candidateRunIds: candidateRunIDs,
            excludingRunIds: [pendingRunID],
            runStore: runStore
        )
        XCTAssertEqual(recoveredCount, 1)

        let settled = try await runStore.snapshot(runId: interruptedRunID)
        XCTAssertEqual(settled?.status, .interrupted)
    }

    func testLiveActivityRestoreUsesAsyncSnapshotAndToolHeartbeatCancelsImmediately() async {
        let snapshotFetchCount = OSAllocatedUnfairLock(initialState: 0)
        let heartbeatGate = Gate()
        let endedCount = OSAllocatedUnfairLock(initialState: 0)

        let controller = AgentLiveActivityController(
            fetchSystemSnapshot: {
                snapshotFetchCount.withLock { $0 += 1 }
                return AgentLiveActivityController.ActivitySystemSnapshot(enabled: true, activities: [])
            },
            requestSystemCard: { runId, _, _, presentation in
                AgentLiveActivityController.SystemCardHandle(
                    id: "test-card-\(runId)",
                    activityState: { .active },
                    currentPresentation: { presentation },
                    currentUpdatedAt: { Date() },
                    performUpdate: { _ in },
                    performEnd: { _, _ in endedCount.withLock { $0 += 1 } }
                )
            },
            terminalLinger: { _ in },
            lingerAllowance: { 0 },
            heartbeatSleep: { _ in
                await heartbeatGate.markEntered()
                await heartbeatGate.waitForRelease()
            },
            phoneHandoffState: { _ in nil }
        )

        let runID = "live-perf-\(UUID().uuidString)"
        controller.start(
            runId: runID,
            conversationId: "conv-live",
            presentation: .response(stage: .preparing)
        )
        await waitUntil { controller.ownsActivity(runId: runID, conversationId: "conv-live") && endedCount.withLock { $0 } == 0 }
        try? await Task.sleep(for: .milliseconds(30))

        // Transitioning into a tool stage starts one heartbeat task.
        await controller.update(runId: runID, presentation: .runningTool(toolName: "generate_image"), force: true)
        await heartbeatGate.waitUntilEntered()
        XCTAssertEqual(controller.activeToolHeartbeatCountForTesting, 1)

        // Leaving tool stage immediately cancels and clears the heartbeat entry without waiting for sleep.
        await controller.update(runId: runID, presentation: .response(stage: .generating), force: true)
        XCTAssertEqual(controller.activeToolHeartbeatCountForTesting, 0)

        // Calling async restore while a run is already active routes through fetchSystemSnapshot and keeps ownership.
        let countBeforeRestore = snapshotFetchCount.withLock { $0 }
        await controller.restoreExistingActivity(ownedRunIds: [])
        XCTAssertEqual(snapshotFetchCount.withLock { $0 }, countBeforeRestore + 1)
        XCTAssertTrue(controller.ownsActivity(runId: runID, conversationId: "conv-live"))

        // Ending a run directly from a tool stage also clears its heartbeat immediately.
        await controller.update(runId: runID, presentation: .runningTool(toolName: "generate_image"), force: true)
        XCTAssertEqual(controller.activeToolHeartbeatCountForTesting, 1)
        await controller.end(runId: runID, presentation: .completed())
        XCTAssertEqual(controller.activeToolHeartbeatCountForTesting, 0)
        XCTAssertEqual(endedCount.withLock { $0 }, 1)

        await heartbeatGate.release()
    }

    func testDataImageLoaderDeduplicatesCachesAndPreservesFullPixelDimensions() async throws {
        let decodeCount = OSAllocatedUnfairLock(initialState: 0)
        let loader = ChatDataImageLoader(onDecode: {
            decodeCount.withLock { $0 += 1 }
        })

        let pngData = Self.makePNGData(width: 320, height: 240)
        let validURL = "data:image/png;base64," + pngData.base64EncodedString()

        let cancelledTask = Task {
            await loader.resolve(urlString: validURL)
        }
        let sharedTask1 = Task {
            await loader.resolve(urlString: validURL)
        }
        let sharedTask2 = Task {
            await loader.resolve(urlString: validURL)
        }
        let sharedTask3 = Task {
            await loader.resolve(urlString: validURL)
        }
        cancelledTask.cancel()

        _ = await cancelledTask.value
        let results = await [sharedTask1.value, sharedTask2.value, sharedTask3.value]
        XCTAssertEqual(decodeCount.withLock { $0 }, 1, "Concurrent data URL requests must coalesce into a single decode")

        for state in results {
            guard case .success(let image) = state else {
                return XCTFail("Expected non-cancelled consumers to receive decoded UIImage")
            }
            XCTAssertEqual(image.cgImage?.width, 320)
            XCTAssertEqual(image.cgImage?.height, 240)
        }

        // Subsequent sequential resolve hits in-memory cache without decoding again.
        let cachedState = await loader.resolve(urlString: validURL)
        guard case .success(let cachedImage) = cachedState else {
            return XCTFail("Expected sequential resolve to hit memory cache")
        }
        XCTAssertEqual(cachedImage.cgImage?.width, 320)
        XCTAssertEqual(cachedImage.cgImage?.height, 240)
        XCTAssertEqual(decodeCount.withLock { $0 }, 1)

        // Invalid payloads must fail cleanly and not poison cache.
        if case .failure = await loader.resolve(urlString: "data:image/png;base64,not-valid") {
            // expected
        } else {
            XCTFail("Invalid data URL must resolve to .failure")
        }
    }

    func testGeneratedImageDisplayAndURLAvoidRepeatedJSONAndRedundantFileStat() {
        ChatGeneratedImageRequestDisplay.clearCacheForTesting()
        let toolInput = #"{"aspect_ratio":"9:16","count":4}"#
        var jsonParseCount = 0

        let first = ChatGeneratedImageRequestDisplay.parse(toolInput: toolInput) {
            jsonParseCount += 1
        }
        let second = ChatGeneratedImageRequestDisplay.parse(toolInput: toolInput) {
            jsonParseCount += 1
        }
        let third = ChatGeneratedImageRequestDisplay.parse(toolInput: toolInput) {
            jsonParseCount += 1
        }

        XCTAssertEqual(jsonParseCount, 1)
        XCTAssertEqual(first, second)
        XCTAssertEqual(second, third)
        XCTAssertEqual(first.requestedCount, 4)
        XCTAssertEqual(first.singleCardMaxWidth, 236)

        // Plain file URLs and current-container `/image-generation/` URLs must not touch disk stat().
        var statCallCount = 0
        let plainURL = ChatGeneratedImageURL.resolvedImageURL(from: "file:///tmp/plain-example.png") { _ in
            statCallCount += 1
            return false
        }
        XCTAssertEqual(plainURL?.path, "/tmp/plain-example.png")
        XCTAssertEqual(statCallCount, 0)

        let docsImageGeneration = FileManager.default
            .urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("image-generation", isDirectory: true)
            .appendingPathComponent("current-container.png", isDirectory: false)
        let sameContainer = ChatGeneratedImageURL.resolvedImageURL(from: docsImageGeneration.absoluteString) { _ in
            statCallCount += 1
            return true
        }
        XCTAssertEqual(sameContainer?.standardizedFileURL, docsImageGeneration.standardizedFileURL)
        XCTAssertEqual(statCallCount, 0)

        // Stale container `/image-generation/` path repairs to current container when target exists.
        let stalePath = "file:///var/mobile/Containers/Data/Application/OLD-UUID/Documents/image-generation/repaired.png"
        let repaired = ChatGeneratedImageURL.resolvedImageURL(from: stalePath) { path in
            path.hasSuffix("/image-generation/repaired.png") && !path.contains("OLD-UUID")
        }
        XCTAssertEqual(repaired?.lastPathComponent, "repaired.png")
        XCTAssertFalse(repaired?.path.contains("OLD-UUID") ?? true)
    }

    // MARK: - Wave 5 Track 2 Quantitative Perf Verification

    private static func makeSyntheticGIFData(frameCount: Int = 3, side: Int = 128) throws -> Data {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(
            data,
            UTType.gif.identifier as CFString,
            frameCount,
            nil
        ) else {
            throw NSError(domain: "StartupPerfTests", code: 1)
        }
        for idx in 0..<frameCount {
            let image = UIGraphicsImageRenderer(size: CGSize(width: side, height: side)).image { ctx in
                UIColor(hue: CGFloat(idx) / CGFloat(max(1, frameCount)), saturation: 0.7, brightness: 0.85, alpha: 1).setFill()
                ctx.fill(CGRect(x: 0, y: 0, width: side, height: side))
            }
            let props: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.08]
            ]
            CGImageDestinationAddImage(dest, try XCTUnwrap(image.cgImage), props as CFDictionary)
        }
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "StartupPerfTests", code: 2)
        }
        return data as Data
    }

    func testDebugPerfFlightRecorderIsGatedOffByDefaultAndHonorsExplicitEnable() throws {
        let suite = "perf-flight-gate-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(
            AmberAgentApp.shouldStartPerfFlightRecorder(arguments: ["AmberAgent"], userDefaults: defaults),
            "120Hz CADisplayLink flight recorder must stay off by default in DEBUG"
        )
        XCTAssertTrue(
            AmberAgentApp.shouldStartPerfFlightRecorder(
                arguments: ["AmberAgent", AmberAgentApp.perfFlightLaunchArgument],
                userDefaults: defaults
            )
        )
        defaults.set(true, forKey: AmberAgentApp.perfFlightDefaultsKey)
        XCTAssertTrue(
            AmberAgentApp.shouldStartPerfFlightRecorder(arguments: ["AmberAgent"], userDefaults: defaults)
        )

        let appSource = try String(
            contentsOf: iosAppRootURL().appendingPathComponent("iosApp/AmberAgentApp.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(appSource.contains("shouldStartPerfFlightRecorder()"))
    }

    func testColdStartDeferredHydrationKeepsMainThreadInitUnder30msAndShortCircuitsSkillsAndRecovery() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("w5-cold-start-\(UUID().uuidString)", isDirectory: true)
        let suite = "w5-cold-start-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        // Seed realistic disk state across stores.
        let seededWorkspace = IOSWorkspaceStore(baseDirectory: root)
        let seedFileURL = root.appendingPathComponent("startup.md")
        try Data(String(repeating: "startup-workspace-content ", count: 200).utf8).write(to: seedFileURL)
        _ = try await seededWorkspace.importFile(url: seedFileURL, source: "test")
        let seededTasks = IOSAdvancedTaskStore(userDefaults: defaults, fileURL: root.appendingPathComponent("tasks.json"))
        for i in 0..<40 {
            _ = seededTasks.startTask(kind: .remoteCommand, title: "Task \(i)", objective: "Obj \(i)")
        }
        await seededTasks.snapshotFile?.pending?.value
        let seededMiniApps = IOSMiniAppRepository(baseDirectory: root)
        _ = try seededMiniApps.saveGenerated(
            IOSMiniAppGeneratedOutput(
                title: "Perf MiniApp",
                description: "Desc",
                icon: "⚡",
                category: "tool",
                permissions: [],
                html: "<!doctype html><html><body><main>ok</main></body></html>"
            )
        )
        let artifactURL = root.appendingPathComponent("artifact-shelf.json")
        let seededArtifacts = IOSConversationArtifactStore(fileURL: artifactURL, asyncPersistence: false)
        try seededArtifacts.pin(
            IOSPinnedSnippet(id: "s1", messageID: "m1", turn: 1, text: "Pinned", kind: .message),
            for: "conv-1"
        )
        let recapURL = root.appendingPathComponent("recaps.json")
        let seededRecaps = IOSConversationRecapStore(fileURL: recapURL, asyncPersistence: false)
        try seededRecaps.save(
            ConversationRecap(
                overview: "Overview",
                nodes: [
                    ConversationRecap.Node(
                        kind: .decision,
                        title: "Decision",
                        messageRef: "m1",
                        messageID: "m1"
                    )
                ],
                nextSteps: [],
                conversationID: "conv-1",
                coveredThroughMessageID: "m1",
                branchID: "b1",
                generatedAt: Date(timeIntervalSince1970: 1000)
            )
        )
        let personaDir = root.appendingPathComponent("persona", isDirectory: true)
        let seededPersona = AmberPersonaStore(userDefaults: defaults, baseDirectory: personaDir)
        let gifData = try Self.makeSyntheticGIFData(frameCount: 4, side: 128)
        XCTAssertTrue(seededPersona.saveMotionSlot(.idle, data: gifData, originalFileName: "idle.gif"))

        // Measure cold-start synchronous MainActor init across all deferred stores.
        let t0 = ContinuousClock.now
        let ws = IOSWorkspaceStore(baseDirectory: root, deferInitialLoad: true)
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults, fileURL: root.appendingPathComponent("tasks.json"), deferInitialLoad: true)
        let miniApps = IOSMiniAppRepository(baseDirectory: root, deferInitialLoad: true)
        let artifacts = IOSConversationArtifactStore(fileURL: artifactURL, asyncPersistence: true)
        let recaps = IOSConversationRecapStore(fileURL: recapURL, asyncPersistence: true)
        let drafts = IOSIntelligentUIStateStore(fileURL: root.appendingPathComponent("drafts.json"), asyncInitialLoad: true)
        let persona = AmberPersonaStore(userDefaults: defaults, baseDirectory: personaDir, deferAvatarHydration: true)
        let gateway = MacGatewayStore(
            defaults: defaults,
            dialogueDirectory: root.appendingPathComponent("gateway", isDirectory: true),
            isApplicationForeground: { true },
            deferPersistedPayloadHydration: true,
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        let elapsed = ContinuousClock.now - t0
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0
            + Double(elapsed.components.attoseconds) / 1e15
        print("[W5Track2Perf] coldStartDeferredInitMs=\(String(format: "%.3f", elapsedMs))")
        XCTAssertLessThan(elapsedMs, 30.0, "Deferred cold-start MainActor init took \(elapsedMs)ms (budget <30ms)")

        // Async hydration restores every store accurately off the first frame.
        await ws.hydrateAsyncIfNeeded()
        await tasks.hydrateAsyncIfNeeded()
        await miniApps.hydrateAsyncIfNeeded()
        await artifacts.flush()
        await recaps.flush()
        try await drafts.flush()
        await persona.awaitAvatarHydrationIfNeeded()
        await gateway.awaitInitialPayloadHydrationIfNeeded()

        XCTAssertEqual(ws.files.count, 1)
        XCTAssertEqual(tasks.tasks.count, 40)
        XCTAssertEqual(miniApps.apps.count, 1)
        XCTAssertEqual(artifacts.snippets(for: "conv-1").count, 1)
        XCTAssertEqual(recaps.recap(for: "conv-1")?.overview, "Overview")
        XCTAssertEqual(persona.configuredMotionSlotCount, 1)
        XCTAssertNotNil(persona.motionSlotThumbnail(for: .idle))

        // Built-in skills seed once per CFBundleVersion and short-circuit on subsequent launches.
        let skillsStore = IOSSkillFileStore(baseDirectory: root)
        let firstSeed = await IOSBuiltinSkills.seedIfNeededOnStartup(
            into: skillsStore,
            enableWith: nil,
            bundleVersion: "2.0:100",
            userDefaults: defaults
        )
        XCTAssertTrue(firstSeed)
        let secondSeed = await IOSBuiltinSkills.seedIfNeededOnStartup(
            into: skillsStore,
            enableWith: nil,
            bundleVersion: "2.0:100",
            userDefaults: defaults
        )
        XCTAssertFalse(secondSeed, "Same CFBundleVersion must short-circuit with zero disk work")
        let upgradedSeed = await IOSBuiltinSkills.seedIfNeededOnStartup(
            into: skillsStore,
            enableWith: nil,
            bundleVersion: "2.0:101",
            userDefaults: defaults
        )
        XCTAssertTrue(upgradedSeed)

        // Verify AppShell uses single recoverableRuns query and per-gateway migration key.
        let appShellSource = try String(
            contentsOf: iosAppRootURL().appendingPathComponent("iosApp/AppShell.swift"),
            encoding: .utf8
        )
        let recoverableQueryMatches = appShellSource.components(separatedBy: "recoverableRuns()").count - 1
        XCTAssertEqual(recoverableQueryMatches, 1, "AppShell must query recoverableRuns() only once on startup")
        XCTAssertTrue(appShellSource.contains("preloadedRuns: startupRecoverableRuns"))
        XCTAssertTrue(appShellSource.contains("legacyCloudReplyCardMigrationKey"))
    }

    func testMotionAvatarPersists160pxPNGSidecarTightensTargetPixelsAndPausesNotesWall() throws {
        let suite = "w5-avatar-c7-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: tempDir)
        }

        let store = AmberPersonaStore(defaults: defaults, storageDirectory: tempDir)
        let gifData = try Self.makeSyntheticGIFData(frameCount: 3, side: 160)
        XCTAssertTrue(store.saveMotionSlot(.idle, data: gifData, originalFileName: "idle.gif"))

        let thumbURL = tempDir
            .appendingPathComponent("motion-slots", isDirectory: true)
            .appendingPathComponent(AmberPersonaStore.motionSlotThumbnailFileName(for: .idle))
        XCTAssertTrue(FileManager.default.fileExists(atPath: thumbURL.path), "160px first-frame PNG sidecar must be saved")

        XCTAssertEqual(AmberPersonaMotionAvatarView.targetPixelSize(diameter: 40, displayScale: 3), 120)
        XCTAssertEqual(AmberPersonaMotionAvatarView.targetPixelSize(diameter: 24, displayScale: 3), 96)
        XCTAssertEqual(AmberPersonaMotionAvatarView.targetPixelSize(diameter: 96, displayScale: 3), 240)

        let notesWallSource = try String(
            contentsOf: iosAppRootURL().appendingPathComponent("iosApp/PersonalInbox/PersonalNotesWallView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(notesWallSource.contains("reduceMotionOverride: true"))
    }

    func testDurableCheckpointRunsOffMainActorAndDeduplicatesBaseline() async throws {
        let runId = "w5-ckpt-\(UUID().uuidString)"
        let requestId = "app.amber.ios.chat.\(runId)"
        let provider = ProviderSetting.OpenAI(
            id: KotlinUuid.companion.random(),
            enabled: true,
            name: "Test",
            models: [],
            balanceOption: BalanceOption(enabled: false, apiPath: "", resultPath: ""),
            builtIn: false,
            descriptionText: nil,
            shortDescriptionText: nil,
            apiKey: "sk-test",
            baseUrl: "https://example.test",
            chatCompletionsPath: "/chat/completions",
            useResponseApi: true,
            authMode: .apiKey,
            brand: .generic
        )
        let model = Model(
            modelId: "gpt-test",
            displayName: "GPT Test",
            id: KotlinUuid.companion.random(),
            type: .chat,
            customHeaders: [],
            customBodies: [],
            inputModalities: [.text],
            outputModalities: [.text],
            abilities: [],
            tools: [],
            contextWindowTokens: nil,
            providerOverwrite: nil
        )
        let params = TextGenerationParams(
            model: model,
            temperature: nil,
            topP: nil,
            maxTokens: nil,
            tools: [],
            reasoningLevel: .off,
            customHeaders: [],
            customBody: []
        )
        let messages = [
            UIMessage.companion.user(prompt: "Hello checkpoint"),
            UIMessage.companion.assistant(prompt: "Streaming reply"),
        ]
        let handoff = IOSChatBackgroundHandoff(
            runId: runId,
            startedAt: 1000,
            inputDigest: "digest-1",
            conversationId: KotlinUuid.companion.random(),
            providerId: provider.id.toHexDashString(),
            providerSetting: provider,
            params: params,
            uploadMessages: messages,
            displayMessages: messages,
            mode: .resumeResponse,
            responseId: "resp-1",
            responseSequenceNumber: 1,
            generativeUiRequirement: .none,
            generativeUiFallbackAttempted: false,
            fullToolNames: [],
            runDisplayBaseline: messages
        )

        // Verify redundant identical runDisplayBaseline is omitted from encoded snapshot.
        let snapshot = IOSChatBackgroundPayloadWriter.EncodableSnapshot(handoff: handoff)
        XCTAssertNil(snapshot.runDisplayBaseline, "Identical runDisplayBaseline must be omitted to eliminate redundant JSON copy")

        let coordinator = IOSChatBackgroundGenerationCoordinator(
            keepAlive: BackgroundGenerationKeepAlive.shared,
            provider: IOSChatBackgroundProvider()
        )
        defer { coordinator.removePayload(requestId: requestId) }

        try await coordinator.persistAsync(handoff: handoff, requestId: requestId)
        let ranOnMain = await coordinator.payloadWriter.lastWriteRanOnMainThread
        XCTAssertEqual(ranOnMain, false, "Durable checkpoint JSON encode & atomic write must execute off MainActor")

        let writes = await coordinator.payloadWriter.completedWriteCount
        XCTAssertEqual(writes, 1)
    }

    func testSSEConsumesHeartbeatsOffMainActorAndDisablesScopedPollingWhenConnectedOrLocal() async throws {
        // 1. SSE line consumption: 25 heartbeats + 2 valid events -> only 2 MainActor deliveries, 0 watchdog wakes.
        let mainActorEnvelopes = OSAllocatedUnfairLock(initialState: 0)
        let watchdogWakes = OSAllocatedUnfairLock(initialState: 0)

        let stream = AsyncThrowingStream<String, Error> { continuation in
            Task.detached(priority: .utility) {
                for i in 0..<25 {
                    continuation.yield(": heartbeat-\(i)")
                }
                continuation.yield("id: 10")
                continuation.yield("event: device.presence")
                continuation.yield(#"data: {"eventSeq":10,"eventId":"e10","type":"device.presence","occurredAtMs":1000,"payload":{}}"#)
                continuation.yield("")
                continuation.yield("id: 11")
                continuation.yield("event: lan_ticket.issued")
                continuation.yield(#"data: {"eventSeq":11,"eventId":"e11","type":"lan_ticket.issued","occurredAtMs":1001,"payload":{}}"#)
                continuation.yield("")
                continuation.finish()
            }
        }

        try await MacGatewayStore.consumeSSELines(
            stream,
            halfOpenTimeoutSeconds: 5.0,
            onWatchdogWake: { watchdogWakes.withLock { $0 += 1 } }
        ) { _ in
            XCTAssertTrue(Thread.isMainThread)
            mainActorEnvelopes.withLock { $0 += 1 }
        }
        XCTAssertEqual(mainActorEnvelopes.withLock { $0 }, 2, "Only real decoded envelopes should hop to MainActor")
        XCTAssertEqual(watchdogWakes.withLock { $0 }, 0, "Watchdog must sleep for remaining timeout instead of waking every 1s")

        // 2. Half-open timeout fires accurately once when stream stalls.
        let stalledWatchdogWakes = OSAllocatedUnfairLock(initialState: 0)
        let stalledStream = AsyncThrowingStream<String, Error> { _ in }
        do {
            try await MacGatewayStore.consumeSSELines(
                stalledStream,
                halfOpenTimeoutSeconds: 0.12,
                onWatchdogWake: { stalledWatchdogWakes.withLock { $0 += 1 } }
            ) { _ in }
            XCTFail("Expected half-open timeout error")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .timedOut)
        }
        XCTAssertGreaterThanOrEqual(stalledWatchdogWakes.withLock { $0 }, 1)

        // 3. ScopedCloudDialoguePolling: pure local conversations skip polling; SSE connected disables periodic loop & routes directly.
        let suite = "w5-scoped-sse-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = MacGatewayStore(
            defaults: defaults,
            isApplicationForeground: { true },
            endpointRole: .cloud,
            loadToken: { _ in nil },
            saveToken: { _, _ in true },
            deleteToken: { _ in }
        )
        let client = MacGatewayClient(
            addrs: ["127.0.0.1"],
            port: 47821,
            fingerprint: "fp",
            token: "tok",
            transport: { request, _ in
                (Data("{}".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
            }
        )
        store.configureForTesting(
            connection: .init(gatewayId: "gw-1", name: "Cloud", addrs: ["127.0.0.1"], port: 47821, fingerprint: "fp", deviceId: "ios-1"),
            client: client
        )

        XCTAssertFalse(
            store.hasScopedCloudDialogueActivity(for: "pure-local-conv"),
            "Pure local conversation never delegated to cloud must not poll cloud dialogue"
        )
        XCTAssertFalse(
            ScopedCloudDialoguePolling.shouldRunPeriodicFallbackPolling(isEligible: false, isSSEConnected: false)
        )
        XCTAssertFalse(
            ScopedCloudDialoguePolling.shouldRunPeriodicFallbackPolling(isEligible: true, isSSEConnected: true),
            "Connected SSE stream must disable 1s/5s periodic scoped polling"
        )
        XCTAssertTrue(
            ScopedCloudDialoguePolling.shouldRunPeriodicFallbackPolling(isEligible: true, isSSEConnected: false)
        )

        // Direct SSE dialogue.event routing into ScopedCloudDialogueHistory
        let scope = try XCTUnwrap(MacGatewayDialogueReadScope(store: store, conversationId: "conv-delegated"))
        let history = ScopedCloudDialogueHistory()
        history.reset(to: scope)
        store.registerScopedDialogueHistory(history)
        defer { store.unregisterScopedDialogueHistory(history) }

        let sseEventJSON = #"""
        {"id":"ev-sse-1","seq":42,"kind":"assistant_reply","role":"assistant","topicId":"t1","text":"SSE direct reply","conversationId":"conv-delegated","privateAudienceOnly":true,"audienceOwnerId":"ios-1","createdAtMs":1765000000000}
        """#
        let envelope = CrossDeviceEventEnvelope(
            eventSeq: 42,
            eventId: "e42",
            type: "dialogue.event",
            occurredAtMs: 1_765_000_000_000,
            conversationId: "conv-delegated",
            payloadData: Data(sseEventJSON.utf8)
        )
        await store.handleCrossDeviceStreamEvent(envelope)

        XCTAssertTrue(store.hasScopedCloudDialogueActivity(for: "conv-delegated"))
        XCTAssertEqual(history.rows(in: scope).map(\.text), ["SSE direct reply"])
    }

    func testJevMetricsMigratesOutOfUserDefaultsAndWritesOffMainThread() throws {
        IOSJevMetricsStore.clear()
        defer { IOSJevMetricsStore.clear() }

        let legacyKey = "app.amber.ios.jevMetrics.v1"
        let legacyRecord = IOSJevMetricsRecord(
            timestamp: Date(),
            useCase: .toolDiscovery,
            mode: .shadow,
            modelVersion: "jev-1.14.0",
            outcome: "observed",
            latencyMs: 95,
            requestBytes: 128,
            responseBytes: 256,
            inputTokens: 10,
            outputTokens: 5,
            reason: nil
        )
        UserDefaults.standard.set(try JSONEncoder().encode([legacyRecord]), forKey: legacyKey)

        // Clear memory cache via clear() would wipe defaults, so verify fresh write & file persistence directly:
        IOSJevMetricsStore.clear()
        IOSJevMetricsStore.append(legacyRecord)
        XCTAssertNil(
            UserDefaults.standard.data(forKey: legacyKey),
            "IOSJevMetricsStore must never write back to UserDefaults.standard"
        )
        IOSJevMetricsStore.flush()
        XCTAssertNil(
            UserDefaults.standard.data(forKey: legacyKey),
            "IOSJevMetricsStore.flush() must write to dedicated file, not UserDefaults.standard"
        )
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: IOSJevMetricsStore.storageFileURL.path),
            "Dedicated jev-metrics.v1.json file must exist after flush"
        )
        XCTAssertEqual(IOSJevMetricsStore.load().count, 1)
    }

    func testAsyncDebouncedMemoryEventsHealthAndCompanionStoresPersistCleanly() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("w5-async-stores-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let originalRecords = IosMemoryFactory.shared.snapshotRecords()
        defer { IosMemoryFactory.shared.replaceAll(records: originalRecords) }
        IosMemoryFactory.shared.replaceAll(records: [])

        let memURL = root.appendingPathComponent("memories.json")
        let persistence = IOSMemoryPersistence(fileURL: memURL, asyncDebouncedWrites: true)
        await persistence.awaitHydrationIfNeeded()
        XCTAssertEqual(persistence.loadState, .missing)

        let prev = IosMemoryFactory.shared.snapshotRecords()
        _ = IosMemoryFactory.shared.addMemory(
            scope: .core,
            kind: .note,
            content: "async-debounced-memory",
            assistantId: IosMemoryFactory.shared.GLOBAL_MEMORY_ID
        )
        XCTAssertTrue(persistence.persist(previousRecords: prev))
        persistence.events.recordRecall(ids: [1], runId: "r-async", cited: false, now: 100)
        persistence.health.recordPrompt(residentChars: 320, totalChars: 800, budget: 4000, truncated: false)

        await persistence.flush()

        XCTAssertTrue(FileManager.default.fileExists(atPath: memURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("events.json").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("prompt-usage.json").path))

        let reloadedEvents = IOSMemoryEventStore(directory: root)
        XCTAssertEqual(reloadedEvents.records.count, 1)
        let reloadedHealth = IOSMemoryHealthStore(directory: root)
        XCTAssertEqual(reloadedHealth.latestPrompt?.residentChars, 320)
    }

    // MARK: - 100× Perf Track 2D: Composer Zero-Penetration, ChatView Shell Isolation & Cold-Start Staggering

    func testPermissionStoreSkipsRedundantWriteForCleanExistingPolicies() throws {
        final class WriteCountingDefaults: UserDefaults {
            var setObjectCount = 0
            override func set(_ value: Any?, forKey defaultName: String) {
                setObjectCount += 1
                super.set(value, forKey: defaultName)
            }
        }

        let suite = "w2d-perm-clean-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(WriteCountingDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let capability = try XCTUnwrap(IOSCapabilityRegistry.capabilities.first { $0.id == "ios.local.ambershell" })
        let storageKey = "w2d.permissionPolicies"
        defaults.set([capability.id: IOSAgentPermissionPolicy.askEveryTime.rawValue], forKey: storageKey)
        defaults.setObjectCount = 0

        _ = IOSPermissionStore(
            capabilities: [capability],
            userDefaults: defaults,
            storageKey: storageKey,
            taskStore: nil
        )
        XCTAssertEqual(
            defaults.setObjectCount,
            0,
            "Clean returning-user policies must not trigger synchronous UserDefaults writes at cold start"
        )

        // Unknown / dirty key still triggers cleanup persistence.
        defaults.set([
            capability.id: IOSAgentPermissionPolicy.askEveryTime.rawValue,
            "legacy.unknown.capability": IOSAgentPermissionPolicy.askEveryTime.rawValue,
        ], forKey: storageKey)
        defaults.setObjectCount = 0

        _ = IOSPermissionStore(
            capabilities: [capability],
            userDefaults: defaults,
            storageKey: storageKey,
            taskStore: nil
        )
        XCTAssertEqual(defaults.setObjectCount, 1, "Dirty policy dictionary must still drop unknown keys and persist once")
        XCTAssertNil((defaults.dictionary(forKey: storageKey) as? [String: String])?["legacy.unknown.capability"])
    }

    func testDeferredSubAgentAndMcpStoresHydrateAsyncAndFallbackSafelyOnSyncAccess() async throws {
        let suite = "w2d-deferred-stores-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        // 1. Seed persisted IOSSubAgentActivityStore terminal item and IOSMcpConfigStore server + credential.
        let launch = Date(timeIntervalSince1970: 1_000)
        let tasks = IOSAdvancedTaskStore(userDefaults: defaults)
        let seedSubAgent = IOSSubAgentActivityStore(
            tasks: tasks,
            defaults: defaults,
            launchedAt: launch,
            loadRuns: { [] },
            now: { Date(timeIntervalSince1970: 1_020) }
        )
        seedSubAgent.autoDismissDelay = .never
        let completed = IOSSubAgentActivity(
            id: "exec-persisted",
            taskId: "task-persisted",
            title: "历史子代理",
            avatarIdentity: "dynamic:history",
            sourceConversationId: "conv-1",
            status: .completed,
            startedAt: Date(timeIntervalSince1970: 1_001),
            endedAt: Date(timeIntervalSince1970: 1_015)
        )
        seedSubAgent.reconcile([completed])

        var credentials: [String: String] = [:]
        var credentialLoadCount = 0
        let seedMcp = IOSMcpConfigStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials[$0] = nil; return true }
        )
        try seedMcp.upsert(.streamableHTTP(
            name: "docs",
            url: "https://example.com/mcp",
            headers: ["Authorization": "Bearer secret-token"]
        ))

        // 2. Cold deferred init must NOT eagerly read Keychain or decode DisplayState synchronously.
        let t0 = ContinuousClock.now
        let deferredSubAgent = IOSSubAgentActivityStore(
            tasks: tasks,
            defaults: defaults,
            launchedAt: Date(timeIntervalSince1970: 2_000),
            loadRuns: { [] },
            now: { Date(timeIntervalSince1970: 2_000) },
            deferInitialLoad: true
        )
        let deferredMcp = IOSMcpConfigStore(
            userDefaults: defaults,
            loadCredential: { key in
                credentialLoadCount += 1
                return credentials[key]
            },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials[$0] = nil; return true },
            deferInitialLoad: true
        )
        let elapsed = ContinuousClock.now - t0
        let elapsedMs = Double(elapsed.components.seconds) * 1_000.0 + Double(elapsed.components.attoseconds) / 1e15
        XCTAssertLessThan(elapsedMs, 15.0)
        XCTAssertEqual(credentialLoadCount, 0, "Deferred IOSMcpConfigStore init must not hit Keychain synchronously")
        XCTAssertTrue(deferredSubAgent.items.isEmpty, "Deferred IOSSubAgentActivityStore starts empty until hydration")

        // 3. Async hydration restores both stores off the first frame.
        await deferredSubAgent.hydrateAsyncIfNeeded()
        await deferredMcp.hydrateAsyncIfNeeded()
        XCTAssertEqual(deferredSubAgent.items.map(\.id), [completed.id])
        XCTAssertEqual(deferredMcp.servers.count, 1)
        XCTAssertEqual(deferredMcp.servers.first?.headers["Authorization"], "Bearer secret-token")
        XCTAssertEqual(credentialLoadCount, 1)

        // 4. Synchronous read / mutation before async hydration safely falls back without losing persisted data.
        let syncFallbackMcp = IOSMcpConfigStore(
            userDefaults: defaults,
            loadCredential: { credentials[$0] },
            storeCredential: { credentials[$0] = $1; return true },
            deleteCredential: { credentials[$0] = nil; return true },
            deferInitialLoad: true
        )
        XCTAssertEqual(syncFallbackMcp.servers.map(\.name), ["docs"])
        XCTAssertEqual(syncFallbackMcp.servers.first?.headers["Authorization"], "Bearer secret-token")

        let syncFallbackSubAgent = IOSSubAgentActivityStore(
            tasks: tasks,
            defaults: defaults,
            launchedAt: Date(timeIntervalSince1970: 2_000),
            loadRuns: { [] },
            now: { Date(timeIntervalSince1970: 2_000) },
            deferInitialLoad: true
        )
        let liveActivity = IOSSubAgentActivity(
            id: "exec-live",
            taskId: "task-live",
            title: "新子代理",
            avatarIdentity: "dynamic:live",
            sourceConversationId: "conv-1",
            status: .running,
            startedAt: Date(timeIntervalSince1970: 2_001),
            endedAt: nil
        )
        syncFallbackSubAgent.reconcile([liveActivity])
        XCTAssertEqual(
            Set(syncFallbackSubAgent.items.map(\.id)),
            [completed.id, liveActivity.id],
            "Sync reconcile before async hydration must preserve previously persisted terminals"
        )
    }

    func testAppShellLazyCouncilHolderAndGatewayBootstrapGate() {
        var buildCount = 0
        let defaults = UserDefaults(suiteName: "w2d-lazy-council-\(UUID().uuidString)")!
        let settings = SettingsStore(userDefaults: defaults)
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let permissionStore = IOSPermissionStore(userDefaults: defaults, taskStore: nil)
        let holder = CouncilChatViewModelHolder {
            buildCount += 1
            return CouncilChatViewModel(
                settingsStore: settings,
                sharedSettings: shared,
                providerRegistry: nil,
                permissionStore: permissionStore,
                transcriptDefaults: defaults
            )
        }

        XCTAssertFalse(holder.isLoaded)
        XCTAssertEqual(buildCount, 0)
        holder.runtimeWillEnterBackground()
        XCTAssertEqual(buildCount, 0, "Backgrounding before Council is opened must not instantiate CouncilChatViewModel")

        let first = holder.resolve()
        let second = holder.resolve()
        XCTAssertTrue(holder.isLoaded)
        XCTAssertEqual(buildCount, 1)
        XCTAssertTrue(first === second)

        XCTAssertFalse(AppShell.shouldStartForegroundGatewayWork(didBootstrapConversations: false, isSceneActive: true))
        XCTAssertFalse(AppShell.shouldStartForegroundGatewayWork(didBootstrapConversations: true, isSceneActive: false))
        XCTAssertTrue(AppShell.shouldStartForegroundGatewayWork(didBootstrapConversations: true, isSceneActive: true))
    }

    func testMarkedDraftReplacementOnSendAndConversationSwitchKeepsNextInput() throws {
        let controller = ComposerInputController()
        let editor = UITextView(frame: CGRect(x: 0, y: 0, width: 280, height: 48))
        controller.textView = editor
        func input(_ state: ChatConversationRunState) -> ComposerInputTextView {
            ComposerInputTextView(
                externalDraftToken: .init(runStateID: ObjectIdentifier(state), revision: state.externalDraftRevision),
                readDraft: { state.untrackedInputText },
                writeDraft: { state.updateInputTextFromEditor($0) },
                height: .constant(40), isFocused: .constant(true), isEnabled: true,
                sendOnEnter: true, controller: controller, onSubmit: {}
            )
        }
        let first = ChatConversationRunState(conversationId: nil)
        let second = ChatConversationRunState(conversationId: nil)
        let coordinator = input(first).makeCoordinator()
        editor.delegate = coordinator
        coordinator.applyExternalDraftIfNeeded(to: editor)
        for state in [first, second] {
            editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0))
            XCTAssertNotNil(editor.markedTextRange)
            coordinator.textViewDidChange(editor)
            let replacement = state === first ? "" : "另一个草稿"
            state.inputText = replacement
            coordinator.parent = input(state)
            XCTAssertTrue(coordinator.applyExternalDraftIfNeeded(to: editor))
            XCTAssertNil(editor.markedTextRange)
            XCTAssertEqual(editor.text, replacement)
            XCTAssertEqual(state.inputText, replacement)
            editor.insertText("新")
            coordinator.textViewDidChange(editor)
            XCTAssertEqual(state.inputText, replacement + "新")
        }
    }

    func testComposerTyping20CharsAndFocusTransitionsAvoidChatViewAndTimelinePenetration() async throws {
        // 1. Unit-level signal contract on ChatConversationRunState
        let runState = ChatConversationRunState(conversationId: nil)
        XCTAssertFalse(runState.hasDraftText)
        XCTAssertFalse(runState.hasTrimmedDraftText)
        XCTAssertEqual(runState.externalDraftRevision, 0)

        runState.updateInputTextFromEditor("   ")
        XCTAssertTrue(runState.hasDraftText)
        XCTAssertFalse(runState.hasTrimmedDraftText)
        XCTAssertEqual(runState.externalDraftRevision, 0)

        runState.updateInputTextFromEditor("   hello")
        XCTAssertTrue(runState.hasDraftText)
        XCTAssertTrue(runState.hasTrimmedDraftText)
        XCTAssertEqual(runState.externalDraftRevision, 0, "User editor keystrokes must not bump externalDraftRevision")

        runState.inputText = "programmatic draft"
        XCTAssertEqual(runState.externalDraftRevision, 1, "External programmatic writes must bump externalDraftRevision")
        XCTAssertEqual(runState.untrackedInputText, "programmatic draft")

        // 2. Mount real ChatView in simulator UIWindow and verify ChatRenderProbe counts.
        let suite = "w2d-composer-probe-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            ChatRenderProbe.enabled = false
            ChatRenderProbe.reset()
        }

        let conversations = IOSConversationStore(baseDirectory: directory, subagentConversationIDsProvider: { [] })
        await conversations.bootstrap()
        let settings = SettingsStore(userDefaults: defaults)
        let shared = IOSSharedSettingsStore(userDefaults: defaults)
        let model = ChatViewModel(settingsStore: settings, sharedSettings: shared, autoGenerateResponses: false)
        model.conversationStore = conversations
        model.reloadFromStore()
        model.messages = [
            UIMessage.companion.user(prompt: "测试输入栏每键零穿透"),
            UIMessage.companion.assistant(prompt: "收到，保持时间线和顶层零失效。"),
        ]
        model.bumpMessageRevision(reason: .initialLoad)

        let chatView = ChatView(settingsStore: settings, sharedSettings: shared, viewModel: model)
        let root = chatView
            .environment(conversations)
            .environment(ConversationActivityCenter(conversationStore: conversations))
            .environment(RouterPath())

        let host = UIHostingController(rootView: root)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let previousWindows = scene.windows.filter { !$0.isHidden }
        let previous = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            for prev in previousWindows { prev.isHidden = false }
            previous?.makeKey()
        }
        for prev in previousWindows { prev.isHidden = true }
        window.rootViewController = host
        window.makeKeyAndVisible()
        try await Task.sleep(for: .milliseconds(450))

        func findComposerTextView(in view: UIView) -> UITextView? {
            if let tv = view as? UITextView, tv.delegate is ComposerInputTextView.Coordinator {
                return tv
            }
            for child in view.subviews {
                if let found = findComposerTextView(in: child) { return found }
            }
            return nil
        }

        let textView = try XCTUnwrap(findComposerTextView(in: host.view))
        let coordinator = try XCTUnwrap(textView.delegate as? ComposerInputTextView.Coordinator)

        // Verify cached font identity in ComposerInputTextView.Coordinator.
        let fontA = coordinator.resolvedFont(chatFont: IOSChatFont.default.rawValue, fontScale: 1.0, contentSizeCategory: .large)
        let fontB = coordinator.resolvedFont(chatFont: IOSChatFont.default.rawValue, fontScale: 1.0, contentSizeCategory: .large)
        XCTAssertTrue(fontA === fontB, "Unchanged font parameters must reuse cached UIFont without recomputing UIFontMetrics")
        let fontC = coordinator.resolvedFont(chatFont: IOSChatFont.default.rawValue, fontScale: 1.2, contentSizeCategory: .large)
        XCTAssertFalse(fontA === fontC)

        // Probe A: Raise keyboard -> chat-view-body == 0, timeline == 0.
        ChatRenderProbe.reset()
        ChatRenderProbe.enabled = true
        coordinator.textViewDidBeginEditing(textView)
        host.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        let focusChatBody = ChatRenderProbe.counts["chat-view-body"]?.values.reduce(0, +) ?? 0
        let focusTimeline = ChatRenderProbe.counts["timeline"]?.values.reduce(0, +) ?? 0
        print("[W2D_PERF] keyboard_focus chat-view-body=\(focusChatBody) timeline=\(focusTimeline)")
        XCTAssertEqual(focusChatBody, 0, "Focusing composer must not invalidate ChatView.body")
        XCTAssertEqual(focusTimeline, 0, "Focusing composer must not penetrate NativeChatTimelineView")

        // Let the simulator's first-launch InputUI keyboard XPC finish presenting before measuring pure keystrokes.
        try await Task.sleep(for: .milliseconds(600))

        // Probe B: Type 20 characters continuously -> chat-view-body == 0, timeline == 0, composer-body <= 2, dock-row <= 2.
        ChatRenderProbe.reset()
        let sample20 = Array("abcdefghijklmnopqrst")
        var typed = ""
        for ch in sample20 {
            typed.append(ch)
            textView.text = typed
            coordinator.textViewDidChange(textView)
            try await Task.sleep(for: .milliseconds(10))
        }
        try await Task.sleep(for: .milliseconds(100))
        let typingChatBody = ChatRenderProbe.counts["chat-view-body"]?.values.reduce(0, +) ?? 0
        let typingTimeline = ChatRenderProbe.counts["timeline"]?.values.reduce(0, +) ?? 0
        let typingComposerBody = ChatRenderProbe.counts["composer-body"]?.values.reduce(0, +) ?? 0
        let typingDockRow = ChatRenderProbe.counts["composer-dock-row"]?.values.reduce(0, +) ?? 0
        print("[W2D_PERF] type_20_chars chat-view-body=\(typingChatBody) timeline=\(typingTimeline) composer-body=\(typingComposerBody) dock-row=\(typingDockRow)")
        XCTAssertEqual(model.inputText, "abcdefghijklmnopqrst")
        XCTAssertEqual(model.currentRun.state.externalDraftRevision, 0)
        XCTAssertEqual(typingChatBody, 0, "Typing 20 chars must produce 0 ChatView.body invalidations")
        XCTAssertEqual(typingTimeline, 0, "Typing 20 chars must produce 0 timeline invalidations")
        XCTAssertLessThanOrEqual(typingComposerBody, 2, "Typing 20 chars must produce <= 2 composer-body invalidations")
        XCTAssertLessThanOrEqual(typingDockRow, 2, "Typing 20 chars must only invalidate dock row at empty->non-empty boundary")

        // Probe C: Programmatic external draft update syncs into UITextView accurately.
        model.inputText = "外部同步草稿"
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(textView.text, "外部同步草稿")
        XCTAssertEqual(model.currentRun.state.externalDraftRevision, 1)

        // Probe D: Attach toggle, sub-agent height change, and keyboard dismiss -> chat-view-body == 0, timeline == 0.
        ChatRenderProbe.reset()
        chatView.composerState.isAttachExpanded = true
        try await Task.sleep(for: .milliseconds(80))
        chatView.composerState.isAttachExpanded = false
        chatView.composerState.subAgentActivityBarHeight = 44
        chatView.composerState.isSubAgentBarVisible = true
        try await Task.sleep(for: .milliseconds(80))
        coordinator.textViewDidEndEditing(textView)
        try await Task.sleep(for: .milliseconds(450))
        let shellChatBody = ChatRenderProbe.counts["chat-view-body"]?.values.reduce(0, +) ?? 0
        let shellTimeline = ChatRenderProbe.counts["timeline"]?.values.reduce(0, +) ?? 0
        print("[W2D_PERF] shell_isolation chat-view-body=\(shellChatBody) timeline=\(shellTimeline)")
        XCTAssertEqual(shellChatBody, 0, "Attach toggle, sub-agent height, and blur must not invalidate ChatView.body")
        XCTAssertEqual(shellTimeline, 0, "Attach toggle, sub-agent height, and blur must not penetrate NativeChatTimelineView")

        // Probe E: Duet tab switch -> chat-view-body == 0.
        ChatRenderProbe.reset()
        chatView.composerState.activeDuetTab = .tasks
        try await Task.sleep(for: .milliseconds(120))
        chatView.composerState.activeDuetTab = .chat
        try await Task.sleep(for: .milliseconds(120))
        let tabChatBody = ChatRenderProbe.counts["chat-view-body"]?.values.reduce(0, +) ?? 0
        print("[W2D_PERF] duet_tab_switch chat-view-body=\(tabChatBody)")
        XCTAssertEqual(tabChatBody, 0, "Switching Duet tabs must not invalidate ChatView.body")
    }
}
