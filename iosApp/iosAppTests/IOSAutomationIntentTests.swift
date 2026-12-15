import AppIntents
import UniformTypeIdentifiers
import XCTest
@testable import iosApp

@MainActor
final class IOSAutomationIntentTests: XCTestCase {
    func testAppShortcutsRegisterSixHighFrequencyShortcutsLedByVoiceCall() {
        let shortcuts = IOSAmberAppShortcuts.appShortcuts
        XCTAssertEqual(shortcuts.count, 6)
        XCTAssertEqual(IOSStartVoiceCallIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(IOSAskAmberIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(IOSSendImageToAmberIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(IOSAddAmberTodoIntent.supportedModes, .background)
        XCTAssertEqual(IOSOpenAmberTabIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertEqual(IOSDailyBriefIntent.supportedModes, [.foreground(.immediate)])
        XCTAssertFalse(IOSDailyBriefIntent.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        XCTAssertLessThanOrEqual(IOSDailyBriefIntent.prompt.count, IOSAppDeepLink.maximumPromptLength)
    }

    func testVoiceCallColdStartGateRequiresBootstrapAndActiveScene() {
        XCTAssertFalse(AppShell.shouldStartShortcutVoiceCall(
            pendingLaunch: false, didBootstrapConversations: true, isSceneActive: true
        ))
        XCTAssertFalse(AppShell.shouldStartShortcutVoiceCall(
            pendingLaunch: true, didBootstrapConversations: false, isSceneActive: true
        ))
        XCTAssertFalse(AppShell.shouldStartShortcutVoiceCall(
            pendingLaunch: true, didBootstrapConversations: true, isSceneActive: false
        ))
        XCTAssertTrue(AppShell.shouldStartShortcutVoiceCall(
            pendingLaunch: true, didBootstrapConversations: true, isSceneActive: true
        ))
    }

    func testVoiceCallShortcutStartsCallWhenIdleAndFocusesExistingCallWithoutError() async {
        let router = RouterPath()
        router.path = [.settings]
        let session = VoiceCallSession(postCallDigestEnabled: false)
        var ensuredCount = 0
        var startedCount = 0

        let idleOutcome = await AppShell.resolveShortcutVoiceCall(
            router: router,
            session: session,
            ensureMainConversation: {
                ensuredCount += 1
                return true
            },
            startCall: {
                startedCount += 1
            }
        )
        XCTAssertEqual(idleOutcome, .started)
        XCTAssertEqual(ensuredCount, 1)
        XCTAssertEqual(startedCount, 1)
        XCTAssertTrue(router.isShowingChat)
        XCTAssertEqual(router.consumePendingDuetTab(), .chat)

        // When a call is already active, pressing the shortcut focuses the immersive surface
        // without restarting or throwing an error.
        router.path = [.settings]
        session.phase = .listening
        session.presentationMode = .inlineTalkBar
        let activeOutcome = await AppShell.resolveShortcutVoiceCall(
            router: router,
            session: session,
            ensureMainConversation: {
                XCTFail("Must not switch conversation when already in an active voice call")
                return false
            },
            startCall: {
                XCTFail("Must not restart an active voice call")
            }
        )
        XCTAssertEqual(activeOutcome, .focusedExistingCall)
        XCTAssertEqual(session.presentationMode, .immersiveOrb)
        XCTAssertTrue(router.isShowingChat)
        XCTAssertEqual(router.consumePendingDuetTab(), .chat)
    }

    func testVoiceCallShortcutReportsUnavailableWhenMainConversationCannotBePrepared() async {
        let router = RouterPath()
        let session = VoiceCallSession(postCallDigestEnabled: false)
        var started = false

        let outcome = await AppShell.resolveShortcutVoiceCall(
            router: router,
            session: session,
            ensureMainConversation: { false },
            startCall: { started = true }
        )
        XCTAssertEqual(outcome, .unavailable)
        XCTAssertFalse(started)
    }

    func testAskTargetAppliesLocalCloudAndUnpairedCloudErrorWithoutSilentFallback() {
        let suite = "shortcut-target-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        let gateway = MacGatewayStore(defaults: defaults)
        gateway.composerExecutionTarget = .local

        // Unpaired cloud returns a clear error instead of silently falling back.
        let unpairedError = AppShell.applyShortcutTarget(.cloud, gatewayStore: gateway)
        XCTAssertNotNil(unpairedError)
        XCTAssertEqual(gateway.composerExecutionTarget, .local)

        // Paired cloud switches the unified composer target to cloud.
        let connection = MacGatewayConnection(
            gatewayId: "cloud-shortcut-gw",
            name: "Amber Cloud",
            addrs: ["127.0.0.1"],
            port: 8443,
            fingerprint: "fp-shortcut",
            deviceId: "ios-shortcut-test",
            role: .cloud
        )
        let client = MacGatewayClient(
            addrs: connection.addrs,
            port: connection.port,
            fingerprint: connection.fingerprint,
            token: "tok"
        )
        gateway.configureForTesting(role: .cloud, connection: connection, client: client)
        defer { gateway.stopCloudDialoguePolling() }
        gateway.setCloudMainDialogueSelected(true)

        XCTAssertNil(AppShell.applyShortcutTarget(.cloud, gatewayStore: gateway))
        XCTAssertFalse(gateway.isCloudMainDialogueSelected)
        XCTAssertEqual(gateway.composerExecutionTarget, .cloud)

        // .current preserves the existing selection.
        XCTAssertNil(AppShell.applyShortcutTarget(.current, gatewayStore: gateway))
        XCTAssertEqual(gateway.composerExecutionTarget, .cloud)

        // .local switches cleanly back to local.
        XCTAssertNil(AppShell.applyShortcutTarget(.local, gatewayStore: gateway))
        XCTAssertFalse(gateway.isCloudMainDialogueSelected)
        XCTAssertEqual(gateway.composerExecutionTarget, .local)
    }

    func testSendImageShortcutStagesImageAndUsesDefaultPromptWhenBlank() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shortcut-img-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let inbox = IOSDeepLinkInbox(handoffDirectoryURL: dir)
        var submittedURLs: [URL] = []
        inbox.installHandler { submittedURLs.append($0) }

        let sampleData = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        let file = IntentFile(data: sampleData, filename: "screenshot.png", type: .png)
        try IOSSendImageToAmberIntent.enqueue(image: file, prompt: "  \n ", inbox: inbox)

        let url = try XCTUnwrap(submittedURLs.first)
        guard case .agentPrompt(let handoffID) = IOSAppDeepLink.parse(url) else {
            return XCTFail("Expected agentPrompt destination")
        }

        // Verify disk-backed handoff survives a fresh inbox instance (cold-start handoff).
        let freshInbox = IOSDeepLinkInbox(handoffDirectoryURL: dir)
        let payload = try XCTUnwrap(freshInbox.consumePromptHandoffPayload(id: handoffID))
        XCTAssertEqual(payload.prompt, IOSSendImageToAmberIntent.defaultPrompt)
        XCTAssertEqual(payload.target, .current)
        let stagedURL = try XCTUnwrap(payload.imageFileURL)
        XCTAssertEqual(stagedURL.pathExtension, "png")
        XCTAssertEqual(try Data(contentsOf: stagedURL), sampleData)
        // Single-use: consuming a second time returns nil.
        XCTAssertNil(freshInbox.consumePromptHandoffPayload(id: handoffID))
    }

    func testSendImageShortcutRejectsEmptyImageAndOversizePrompt() {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shortcut-img-bad-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let inbox = IOSDeepLinkInbox(handoffDirectoryURL: dir)

        let emptyFile = IntentFile(data: Data(), filename: "empty.jpg", type: .jpeg)
        XCTAssertThrowsError(try IOSSendImageToAmberIntent.enqueue(image: emptyFile, prompt: "看看这个", inbox: inbox)) { error in
            XCTAssertEqual(error as? IOSAppIntentError, .invalidImage)
        }

        let validFile = IntentFile(data: Data([0x01, 0x02]), filename: "ok.jpg", type: .jpeg)
        let longPrompt = String(repeating: "a", count: IOSAppDeepLink.maximumPromptLength + 1)
        XCTAssertThrowsError(try IOSSendImageToAmberIntent.enqueue(image: validFile, prompt: longPrompt, inbox: inbox)) { error in
            XCTAssertEqual(error as? IOSAppIntentError, .promptTooLong)
        }
    }

    func testAddTodoShortcutPersistsToPersonalTodoStoreWithOptionalDueDate() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("shortcut-todo-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = dir.appendingPathComponent("personal_todos.json")
        let store = PersonalTodoStore(storageFileURL: fileURL)

        let due = Date(timeIntervalSince1970: 1_800_000_000)
        let confirmationWithDue = try IOSAmberTodoIntentService.addTodo(
            title: "  给产品文档\n补截图  ",
            dueDate: due,
            store: store
        )
        XCTAssertTrue(confirmationWithDue.contains("给产品文档 补截图"))

        let confirmationNoDue = try IOSAmberTodoIntentService.addTodo(
            title: "买咖啡豆",
            dueDate: nil,
            store: store
        )
        XCTAssertTrue(confirmationNoDue.contains("买咖啡豆"))

        // Reload from disk to confirm atomic persistence for background intent execution.
        let reloaded = PersonalTodoStore(storageFileURL: fileURL)
        XCTAssertEqual(reloaded.list().count, 2)
        let timed = try XCTUnwrap(reloaded.list().first { $0.title == "给产品文档 补截图" })
        XCTAssertEqual(timed.kind, .todo)
        XCTAssertFalse(timed.completed)
        XCTAssertEqual(timed.dueAtMs, 1_800_000_000_000)
        XCTAssertEqual(timed.sourceLabel, String(localized: "快捷指令", table: "AppIntents"))

        let untimed = try XCTUnwrap(reloaded.list().first { $0.title == "买咖啡豆" })
        XCTAssertNil(untimed.dueAtMs)

        XCTAssertThrowsError(try IOSAmberTodoIntentService.addTodo(title: " \n ", dueDate: nil, store: store)) { error in
            XCTAssertEqual(error as? IOSAppIntentError, .emptyTodoTitle)
        }
        let tooLong = String(repeating: "待", count: PersonalTodoStore.maxTitleLength + 1)
        XCTAssertThrowsError(try IOSAmberTodoIntentService.addTodo(title: tooLong, dueDate: nil, store: store)) { error in
            XCTAssertEqual(error as? IOSAppIntentError, .todoTitleTooLong)
        }
    }

    func testOpenAmberTabResetsNavigationAndSelectsTargetDuetTab() {
        let router = RouterPath()
        router.path = [.settings, .appleIntegrations]

        AppShell.openAmberTab(.tasks, router: router)
        XCTAssertTrue(router.path.isEmpty)
        XCTAssertEqual(router.consumePendingDuetTab(), .tasks)
        XCTAssertNil(router.consumePendingDuetTab())

        AppShell.openAmberTab(.notes, router: router)
        XCTAssertEqual(router.consumePendingDuetTab(), .hubs)

        AppShell.openAmberTab(.chat, router: router)
        XCTAssertEqual(router.consumePendingDuetTab(), .chat)
    }

    func testPromptValidationTrimsAndEnforcesLengthLimit() throws {
        XCTAssertEqual(try IOSAppIntentError.validatedPrompt("  帮我总结一下  "), "帮我总结一下")
        XCTAssertThrowsError(try IOSAppIntentError.validatedPrompt(" \n ")) { error in
            XCTAssertEqual(error as? IOSAppIntentError, .emptyPrompt)
        }
        let tooLong = String(repeating: "x", count: IOSAppDeepLink.maximumPromptLength + 1)
        XCTAssertThrowsError(try IOSAppIntentError.validatedPrompt(tooLong)) { error in
            XCTAssertEqual(error as? IOSAppIntentError, .promptTooLong)
        }
    }
}
