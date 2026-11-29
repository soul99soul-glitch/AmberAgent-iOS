import Foundation
import Testing
@testable import AmberMac

private actor StubDirectProcessExecutor: DesktopDirectProcessExecuting {
    private(set) var recordedInvocations: [DesktopProcessInvocation] = []
    private var responses: [DesktopProcessOutput]

    init(responses: [DesktopProcessOutput]) {
        self.responses = responses
    }

    func run(_ invocation: DesktopProcessInvocation) async throws -> DesktopProcessOutput {
        recordedInvocations.append(invocation)
        if responses.isEmpty {
            return DesktopProcessOutput(exitCode: 0, stdout: Data("{}".utf8), stderr: Data(), timedOut: false, stdoutTruncated: false)
        }
        return responses.removeFirst()
    }
}

@MainActor
private final class StubReadOnlyCalendarService: DesktopCalendarService {
    var calendarAuth: DesktopCalendarAuthorization = .granted
    var remindersAuth: DesktopCalendarAuthorization = .granted
    var requestAccessCalled = false
    var writeMethodCalled = false
    var stubEvents: [DesktopCalendarEventRecord] = []
    var stubReminders: [DesktopCalendarReminderRecord] = []

    func authorization(for kind: DesktopCalendarKind) -> DesktopCalendarAuthorization {
        kind == .calendar ? calendarAuth : remindersAuth
    }

    func requestAccess(for kind: DesktopCalendarKind) async throws {
        requestAccessCalled = true
    }

    func events(from start: Date, to end: Date, limit: Int) throws -> [DesktopCalendarEventRecord] {
        Array(stubEvents.prefix(limit))
    }

    func createEvent(_ draft: DesktopCalendarEventDraft) throws -> DesktopCalendarEventRecord {
        writeMethodCalled = true
        throw DesktopCalendarError.saveFailed("forbidden")
    }

    func updateEvent(_ draft: DesktopCalendarEventDraft) throws -> DesktopCalendarEventRecord {
        writeMethodCalled = true
        throw DesktopCalendarError.saveFailed("forbidden")
    }

    func deleteEvent(id: String) throws {
        writeMethodCalled = true
        throw DesktopCalendarError.saveFailed("forbidden")
    }

    func reminders(dueBefore: Date?, limit: Int) async throws -> [DesktopCalendarReminderRecord] {
        Array(stubReminders.prefix(limit))
    }

    func completeReminder(id: String) throws -> DesktopCalendarReminderRecord {
        writeMethodCalled = true
        throw DesktopCalendarError.saveFailed("forbidden")
    }
}

private actor StubDeviceToolTransport: DesktopCloudDeviceToolTransport {
    private(set) var announced: [DesktopDeviceCapabilitiesPayload] = []
    private(set) var submitted: [(callId: String, payload: DesktopDeviceCallResultPayload)] = []
    private var queuedPolls: [Result<[DesktopDeviceCallItem], Error>]
    private var submitStatuses: [Int]

    init(polls: [Result<[DesktopDeviceCallItem], Error>], submitStatuses: [Int] = [200]) {
        self.queuedPolls = polls
        self.submitStatuses = submitStatuses
    }

    func putDeviceCapabilities(_ payload: DesktopDeviceCapabilitiesPayload) async throws {
        announced.append(payload)
    }

    func pollDeviceCalls(waitSeconds: Int) async throws -> [DesktopDeviceCallItem] {
        if queuedPolls.isEmpty {
            try await Task.sleep(for: .milliseconds(50))
            return []
        }
        return try queuedPolls.removeFirst().get()
    }

    func submitDeviceCallResult(callId: String, payload: DesktopDeviceCallResultPayload) async throws -> Int {
        submitted.append((callId, payload))
        if submitStatuses.isEmpty { return 200 }
        return submitStatuses.removeFirst()
    }
}

@Suite("P3 Mac Device Tool & Gmail Adapter Tests")
struct DesktopP3DeviceToolAndGmailTests {

    @Test("Direct process validator rejects shells and relative paths")
    func rejectsShellAndRelativePaths() {
        #expect(throws: DesktopGWSAdapterError.self) {
            _ = try DesktopFoundationProcessExecutor.validateExecutablePath("/bin/zsh")
        }
        #expect(throws: DesktopGWSAdapterError.self) {
            _ = try DesktopFoundationProcessExecutor.validateExecutablePath("/bin/sh")
        }
        #expect(throws: DesktopGWSAdapterError.self) {
            _ = try DesktopFoundationProcessExecutor.validateExecutablePath("/usr/bin/env")
        }
        #expect(throws: DesktopGWSAdapterError.self) {
            _ = try DesktopFoundationProcessExecutor.validateExecutablePath("gws")
        }
        let valid = try? DesktopFoundationProcessExecutor.validateExecutablePath("/opt/homebrew/bin/gws")
        #expect(valid?.path == "/opt/homebrew/bin/gws")
    }

    @Test("GWS invocation builds fixed argv array, JSON params, and restricted environment")
    func buildsFixedArgvAndRestrictedEnv() throws {
        let adapter = DesktopGWSGmailAdapter(
            executablePath: "/opt/homebrew/bin/gws",
            configDirectory: "/tmp/amber-gws-isolated",
            expectedAccountBinding: "alice@gmail.com",
            timeZone: TimeZone(identifier: "Asia/Shanghai")!
        )
        let inv = try adapter.buildInvocation(
            method: .messagesList,
            params: ["userId": "me", "maxResults": 3, "q": "after:1700000000 invoice"],
            timeoutSeconds: 20.0
        )
        #expect(inv.executablePath == "/opt/homebrew/bin/gws")
        #expect(inv.arguments.prefix(4) == ["gmail", "users", "messages", "list"])
        #expect(inv.arguments[4] == "--params")
        #expect(inv.arguments[6] == "--format")
        #expect(inv.arguments[7] == "json")
        #expect(inv.timeoutSeconds == DesktopGWSGmailAdapter.maxTimeoutSeconds)
        #expect(inv.environment["GOOGLE_WORKSPACE_CLI_CONFIG_DIR"] == "/tmp/amber-gws-isolated")
        #expect(inv.environment["XDG_CONFIG_HOME"] == "/tmp/amber-gws-isolated")
        #expect(inv.environment["TZ"] == "Asia/Shanghai")
        #expect(inv.environment["GOOGLE_WORKSPACE_CLI_TOKEN"] == nil)
        #expect(inv.environment["HTTP_PROXY"] == nil)
    }

    @Test("GWS search deduplicates messageId, preserves coverage/truncation, and read strips headers/OTP/reply chains")
    func searchAndReadParsingAndSanitization() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_732_850_000)
        let profileJSON = #"{"emailAddress":"alice@gmail.com","historyId":"9001"}"#
        let listJSON = #"{"messages":[{"id":"m1","threadId":"t1"},{"id":"m1","threadId":"t1"},{"id":"m2","threadId":"t1"}],"nextPageToken":"page-2"}"#
        let getM1 = #"{"id":"m1","threadId":"t1","internalDate":"1732840000000","snippet":"项目方已改交付日期到 12 月 5 日，验证码：849201","payload":{"headers":[{"name":"From","value":"PM <pm@vendor.com>"},{"name":"Subject","value":"交付日期变更"},{"name":"Date","value":"Fri, 29 Nov 2026 09:00:00 +0800"},{"name":"Received","value":"from secret.internal"},{"name":"DKIM-Signature","value":"v=1; a=rsa"}]}}"#
        let getM2 = #"{"id":"m2","threadId":"t1","internalDate":"1732841000000","snippet":"确认收到","payload":{"headers":[{"name":"From","value":"pm@vendor.com"},{"name":"Subject","value":"Re: 交付日期变更"},{"name":"Date","value":"Fri, 29 Nov 2026 10:00:00 +0800"}]}}"#

        let plainBody = """
        你好，交付日期已确定推迟到 12 月 5 日。你的验证码：123456，临时 token: sk-ant-api03-secretvalue1234567890，链接 https://track.example.com/click?id=99
        On Thu, Nov 28, 2026 at 8:00 PM Alice wrote:
        > 之前约定的是 12 月 1 日
        """
        let bodyB64 = Data(plainBody.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let fullM1 = """
        {"id":"m1","threadId":"t1","internalDate":"1732840000000","payload":{"mimeType":"multipart/mixed","headers":[{"name":"From","value":"pm@vendor.com"},{"name":"Subject","value":"交付日期变更"},{"name":"Received","value":"hidden"}],"parts":[{"mimeType":"text/plain","body":{"data":"\(bodyB64)"}},{"mimeType":"application/pdf","filename":"contract.pdf","body":{"attachmentId":"att-1"}}]}}
        """

        let stub = StubDirectProcessExecutor(responses: [
            DesktopProcessOutput(exitCode: 0, stdout: Data(profileJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(listJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(getM1.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(getM2.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(profileJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(fullM1.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
        ])
        let adapter = DesktopGWSGmailAdapter(
            executablePath: "/opt/homebrew/bin/gws",
            configDirectory: "/tmp/amber-gws-test",
            expectedAccountBinding: "alice@gmail.com",
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            executor: stub,
            nowProvider: { fixedNow }
        )

        let searchResult = try await adapter.search(filter: DesktopMailSearchFilter(query: "交付日期", days: 30), limit: 5)
        #expect(searchResult.items.count == 2) // deduplicated m1
        #expect(searchResult.hasMore == true)
        #expect(searchResult.truncated == true)
        #expect(searchResult.coverage.timezone == "Asia/Shanghai")
        #expect(searchResult.coverage.returnedCount == 2)
        #expect(!searchResult.items[0].snippet.contains("849201"))

        let readResult = try await adapter.read(mailRef: "m1")
        #expect(readResult.mailRef == "m1")
        #expect(readResult.truncated == true) // quoted reply chain stripped
        #expect(readResult.excerpt.contains("12 月 5 日"))
        #expect(!readResult.excerpt.contains("123456"))
        #expect(!readResult.excerpt.contains("sk-ant-api03-secretvalue1234567890"))
        #expect(!readResult.excerpt.contains("之前约定的是 12 月 1 日"))
        #expect(!readResult.excerpt.contains("track.example.com"))
        #expect(readResult.excerpt.count <= DesktopGWSGmailAdapter.maxExcerptChars)
    }

    @Test("GWS error mapping handles invalid_grant, 403 policy/permission/quota, 429, keychain lock, and account binding mismatch")
    func errorMappingAndBindingChange() async {
        #expect(
            DesktopGWSGmailAdapter.mapError(
                exitCode: 1,
                stdout: Data(),
                stderr: Data("oauth2: invalid_grant Token has been expired or revoked".utf8)
            ) == .reauthRequired(reason: "invalid_grant")
        )
        #expect(
            DesktopGWSGmailAdapter.mapError(
                exitCode: 1,
                stdout: Data(),
                stderr: Data("security: errSecInteractionNotAllowed User interaction is not allowed (keychain is locked)".utf8)
            ) == .deviceLocked
        )
        #expect(
            DesktopGWSGmailAdapter.mapError(
                exitCode: 1,
                stdout: Data(#"{"error":{"code":403,"message":"Admin policy blocked","errors":[{"reason":"org_policy"}]}}"#.utf8),
                stderr: Data()
            ) == .policyDenied(reason: "policy_denied")
        )
        #expect(
            DesktopGWSGmailAdapter.mapError(
                exitCode: 1,
                stdout: Data(#"{"error":{"code":403,"message":"Rate limit exceeded","errors":[{"reason":"userRateLimitExceeded"}]}}"#.utf8),
                stderr: Data()
            ) == .quotaExceeded(retryAfterSeconds: 60)
        )
        #expect(
            DesktopGWSGmailAdapter.mapError(
                exitCode: 1,
                stdout: Data(),
                stderr: Data("HTTP 429 Too Many Requests Retry-After: 45".utf8)
            ) == .rateLimited(retryAfterSeconds: 45)
        )

        // Account binding change must throw accountBindingChanged
        let stub = StubDirectProcessExecutor(responses: [
            DesktopProcessOutput(
                exitCode: 0,
                stdout: Data(#"{"emailAddress":"other@gmail.com"}"#.utf8),
                stderr: Data(),
                timedOut: false,
                stdoutTruncated: false
            )
        ])
        let adapter = DesktopGWSGmailAdapter(
            executablePath: "/opt/homebrew/bin/gws",
            configDirectory: "/tmp/amber-gws-test",
            expectedAccountBinding: "alice@gmail.com",
            executor: stub
        )
        await #expect(throws: DesktopGWSAdapterError.accountBindingChanged(expected: "alice@gmail.com", actual: "other@gmail.com")) {
            _ = try await adapter.verifyAccountBinding()
        }
    }

    @Test("Executor enforces static L1 table, local consent switches, read-only EventKit, and history/memory redaction")
    @MainActor
    func executorLocalL1AndConsentBoundaries() async throws {
        let suiteName = "amber.test.p3.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        // All toggles default to false!
        #expect(consent.mailRead == false)
        #expect(consent.calendar == false)
        #expect(consent.reminders == false)
        #expect(consent.history == false)
        #expect(consent.memory == false)

        let calendarStub = StubReadOnlyCalendarService()
        calendarStub.stubEvents = [
            DesktopCalendarEventRecord(id: "ev-1", title: "Weekly Sync", start: "2026-11-29 14:00", end: "2026-11-29 15:00", calendar: "Work"),
        ]
        calendarStub.stubReminders = [
            DesktopCalendarReminderRecord(id: "r-1", title: "Send report", due: "2026-11-30 10:00", isCompleted: false, list: "Inbox"),
            DesktopCalendarReminderRecord(id: "r-2", title: "Done item", due: nil, isCompleted: true, list: "Inbox"),
        ]

        let conv = DesktopConversation(
            id: UUID(),
            title: "Design Discussion",
            updatedAt: Date(),
            messages: [
                DesktopMessage(id: UUID(), role: .user, text: "We discussed Project Phoenix with token sk-ant-api03-abcdefghijklmnop1234"),
            ]
        )
        let storage = DesktopMemoryConversationStorage([conv])

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("p3-mem-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let knowledge = DesktopKnowledgeStore(directory: tmpDir)
        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "Prefers dark roast coffee", scope: .longTerm, kind: .user))
        _ = try knowledge.saveMemory(DesktopMemoryRecord(content: "coffee portal password=supersecret", scope: .longTerm, kind: .note))
        var localOnlyMem = DesktopMemoryRecord(content: "Prefers localOnly coffee beans on Mac only", scope: .longTerm, kind: .user)
        localOnlyMem.localOnly = true
        _ = try knowledge.saveMemory(localOnlyMem)
        let savedToDelete = try knowledge.saveMemory(DesktopMemoryRecord(content: "Prefers deleted coffee grinder", scope: .longTerm, kind: .user))
        try knowledge.deleteMemory(id: savedToDelete.id)

        let executor = DesktopDeviceToolExecutor(
            consentStore: consent,
            calendarService: calendarStub,
            conversationStorage: storage,
            knowledgeStore: knowledge
        )
        let futureDeadline = Int64(Date().addingTimeInterval(10).timeIntervalSince1970 * 1_000)

        // 1. Unknown / L3 tool -> unsupported (fail-closed)
        let l3Res = await executor.execute(DesktopDeviceCallItem(callId: "c1", tool: "terminal_exec", args: [:], deadlineAt: futureDeadline))
        #expect(l3Res.status == "unsupported")

        // 2. Consent off -> denied
        let deniedCal = await executor.execute(DesktopDeviceCallItem(
            callId: "c2",
            tool: "local_calendar_list",
            args: ["fromMs": .int(1_000), "toMs": .int(86_401_000)],
            deadlineAt: futureDeadline
        ))
        #expect(deniedCal.status == "denied")

        // 3. Calendar consent on + TCC notDetermined -> denied WITHOUT calling requestAccess
        consent.calendar = true
        calendarStub.calendarAuth = .notDetermined
        let tccDenied = await executor.execute(DesktopDeviceCallItem(
            callId: "c3",
            tool: "local_calendar_list",
            args: ["fromMs": .int(1_000), "toMs": .int(86_401_000)],
            deadlineAt: futureDeadline
        ))
        #expect(tccDenied.status == "denied")
        #expect(calendarStub.requestAccessCalled == false)

        // 4. Calendar consent on + TCC granted -> ok, no write methods called
        calendarStub.calendarAuth = .granted
        let calOk = await executor.execute(DesktopDeviceCallItem(
            callId: "c4",
            tool: "local_calendar_list",
            args: ["fromMs": .int(1_000), "toMs": .int(86_401_000)],
            deadlineAt: futureDeadline
        ))
        #expect(calOk.status == "ok")
        #expect(calendarStub.writeMethodCalled == false)

        // 5. Reminders consent on -> filters completed by default
        consent.reminders = true
        let remOk = await executor.execute(DesktopDeviceCallItem(
            callId: "c5",
            tool: "local_reminders_list",
            args: ["includeCompleted": .bool(false), "limit": .int(10)],
            deadlineAt: futureDeadline
        ))
        #expect(remOk.status == "ok")
        #expect(remOk.result.objectValue?["count"]?.intValue == 1)

        // 6. History search redacts credentials
        consent.history = true
        let histOk = await executor.execute(DesktopDeviceCallItem(
            callId: "c6",
            tool: "local_history_search",
            args: ["query": .string("Phoenix"), "limit": .int(5)],
            deadlineAt: futureDeadline
        ))
        #expect(histOk.status == "ok")
        let histJSON = String(decoding: try histOk.encodeJSONData(), as: UTF8.self)
        #expect(histJSON.contains("Phoenix"))
        #expect(!histJSON.contains("sk-ant-api03-abcdefghijklmnop1234"))

        // 7. Memory search excludes sensitive, localOnly, and deleted records (I3)
        consent.memory = true
        let memOk = await executor.execute(DesktopDeviceCallItem(
            callId: "c7",
            tool: "local_memory_search",
            args: ["query": .string("coffee"), "limit": .int(5)],
            deadlineAt: futureDeadline
        ))
        #expect(memOk.status == "ok")
        let memJSON = String(decoding: try memOk.encodeJSONData(), as: UTF8.self)
        #expect(memJSON.contains("Prefers dark roast coffee"))
        #expect(!memJSON.contains("supersecret"))
        #expect(!memJSON.contains("localOnly coffee beans"))
        #expect(!memJSON.contains("deleted coffee grinder"))
    }

    @Test("M3 DesktopMessage legacy JSON compatibility, sidecar persistence, dual-ledger reaction folding, and feature negotiation")
    func m3DesktopMessagePersistenceAndDualLedgerReactions() throws {
        // 1. Legacy JSON without originRef / replyTo / reactions decodes cleanly with defaults
        let legacyID = UUID()
        let legacyJSON = """
        {"id":"\(legacyID.uuidString)","role":"assistant","text":"旧版消息","reasoning":"","state":"complete","unsupportedPartCount":0,"variantIDs":[],"images":[],"tools":[]}
        """
        let decodedLegacy = try JSONDecoder().decode(DesktopMessage.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.id == legacyID)
        #expect(decodedLegacy.originRef == nil)
        #expect(decodedLegacy.replyTo == nil)
        #expect(decodedLegacy.reactions.isEmpty)

        // 2. Round-trip with originRef, replyTo, reactions + sidecar hydration across restart
        let convID = UUID()
        let ref = DesktopMessageOriginRef(conversationId: convID.uuidString.lowercased(), originLedgerId: "cloud-main", eventId: "evt-100")
        let reply = DesktopReplyTo(conversationId: ref.conversationId, originLedgerId: "cloud-main", eventId: "evt-99", role: "user", preview: "交付日期确定了吗？")
        let msg = DesktopMessage(
            id: UUID(),
            role: .assistant,
            text: "已确认改到周五",
            originRef: ref,
            replyTo: reply,
            reactions: ["agent": DesktopMessageReactionState(emoji: "🫶", seq: 12, updatedAtMs: 1_760_000_000_000, sourceLedgerId: "cloud-main")]
        )
        let encoded = try JSONEncoder().encode(msg)
        let redecoded = try JSONDecoder().decode(DesktopMessage.self, from: encoded)
        #expect(redecoded.originRef == ref)
        #expect(redecoded.replyTo == reply)
        #expect(redecoded.reactions["agent"]?.emoji == "🫶")

        let sidecarDir = FileManager.default.temporaryDirectory.appendingPathComponent("mac-m3-sidecar-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: sidecarDir) }
        let sidecar = DesktopMessageInteractionSidecarStore(directory: sidecarDir)
        let conv = DesktopConversation(id: convID, title: "M3", updatedAt: Date(), messages: [msg])
        sidecar.record(conversation: conv)
        // Simulate KMP round-trip stripping Swift-only fields, then fresh sidecar instance after restart
        let stripped = DesktopConversation(id: convID, title: "M3", updatedAt: Date(), messages: [DesktopMessage(id: msg.id, role: .assistant, text: msg.text)])
        let reopenedSidecar = DesktopMessageInteractionSidecarStore(directory: sidecarDir)
        let hydrated = reopenedSidecar.hydrate(stripped)
        #expect(hydrated.messages.first?.originRef == ref)
        #expect(hydrated.messages.first?.replyTo == reply)
        #expect(hydrated.messages.first?.reactions["agent"]?.emoji == "🫶")

        // 3. Dual-ledger isolation with same eventId, reaction-before-target folding, seq ordering & withdraw
        var ledger = DesktopReactionFoldingLedger()
        let cloudTarget = DesktopMessageOriginRef(conversationId: "conv-1", originLedgerId: "cloud-main", eventId: "evt-same")
        let macTarget = DesktopMessageOriginRef(conversationId: "conv-1", originLedgerId: "mac-local", eventId: "evt-same")
        let applied1 = ledger.apply(reactionEventId: "r-1", target: cloudTarget, actor: "agent", emoji: "🎉", seq: 10, updatedAtMs: 1000, sourceLedgerId: "cloud-main")
        let applied2 = ledger.apply(reactionEventId: "r-2", target: macTarget, actor: "agent", emoji: "👍", seq: 2, updatedAtMs: 1000, sourceLedgerId: "mac-local")
        #expect(applied1)
        #expect(applied2)
        #expect(ledger.reactions(for: cloudTarget)["agent"]?.emoji == "🎉")
        #expect(ledger.reactions(for: macTarget)["agent"]?.emoji == "👍")
        // Stale seq on same source is ignored
        let appliedStale = ledger.apply(reactionEventId: "r-3", target: cloudTarget, actor: "agent", emoji: "❤️", seq: 9, updatedAtMs: 2000, sourceLedgerId: "cloud-main")
        #expect(!appliedStale)
        #expect(ledger.reactions(for: cloudTarget)["agent"]?.emoji == "🎉")
        // Newer seq withdrawal clears reaction
        let appliedWithdraw = ledger.apply(reactionEventId: "r-4", target: cloudTarget, actor: "agent", emoji: nil, seq: 11, updatedAtMs: 3000, sourceLedgerId: "cloud-main")
        #expect(appliedWithdraw)
        #expect(ledger.reactions(for: cloudTarget)["agent"] == nil)
        #expect(ledger.reactions(for: macTarget)["agent"]?.emoji == "👍")

        // 4. Feature negotiation & autoReactionsEnabled default/decoding
        let parsedFeatures = DesktopDialogueFeatureSupport.parse("reaction-v1, reply-ref-v1")
        #expect(parsedFeatures.negotiated && parsedFeatures.replyRef && parsedFeatures.reaction)
        let legacyFeatures = DesktopDialogueFeatureSupport.parse(nil)
        #expect(!legacyFeatures.negotiated && !legacyFeatures.replyRef && !legacyFeatures.reaction)

        let defaultRestraint = try JSONDecoder().decode(DesktopCloudRestraintSnapshot.self, from: Data("{}".utf8))
        #expect(defaultRestraint.autoReactionsEnabled == true)
        let disabledRestraint = try JSONDecoder().decode(DesktopCloudRestraintSnapshot.self, from: Data(#"{"autoReactionsEnabled":false}"#.utf8))
        #expect(disabledRestraint.autoReactionsEnabled == false)
    }

    @Test("Long-poll loop announces capabilities, executes calls, handles 409, and stops on 401")
    @MainActor
    func longPollLoopLifecycle() async throws {
        let suiteName = "amber.test.p3.loop.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.calendar = true
        let calendarStub = StubReadOnlyCalendarService()
        let executor = DesktopDeviceToolExecutor(consentStore: consent, calendarService: calendarStub)
        let deadline = Int64(Date().addingTimeInterval(10).timeIntervalSince1970 * 1_000)

        let transport = StubDeviceToolTransport(
            polls: [
                .success([
                    DesktopDeviceCallItem(
                        callId: "call-ok",
                        tool: "local_calendar_list",
                        args: ["fromMs": .int(1_000), "toMs": .int(86_401_000)],
                        deadlineAt: deadline
                    ),
                ]),
                .failure(DesktopCloudError.unauthorized),
            ],
            submitStatuses: [409]
        )
        var revoked = false
        let loop = DesktopCloudDeviceToolLoop(
            executor: executor,
            appVersion: "1.0.0",
            pollWaitSeconds: 1,
            backoffSeconds: 0.05,
            onRevoked: { revoked = true }
        )
        loop.attach(transport: transport)
        for _ in 0..<40 {
            if revoked { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(revoked == true)
        #expect(loop.state == .revoked)
        let announced = await transport.announced
        let submitted = await transport.submitted
        #expect(announced.count >= 1)
        #expect(announced.first?.protocolVersion == "device-tool/1")
        #expect(submitted.count == 1)
        #expect(submitted.first?.callId == "call-ok")
        #expect(submitted.first?.payload.status == "ok")
    }

    @Test("GWS history.list filters messagesAdded only, ignores label-only changes, skips single 404, and rebuilds on expired history 404")
    func historyDeltaPaginationAnd404Classification() async throws {
        let fixedNow = Date(timeIntervalSince1970: 1_732_900_000)
        let profileJSON = #"{"emailAddress":"alice@gmail.com","historyId":"2005"}"#
        // Contains: label-only record (must be ignored), message m-missing (404 skipped), and message m-hit (matches narrow filter)
        let historyPage1JSON = """
        {
          "historyId": "2010",
          "nextPageToken": "tok-page-2",
          "history": [
            {"id":"2001","labelsAdded":[{"message":{"id":"m-label-only","threadId":"t-old"},"labelIds":["STARRED"]}]},
            {"id":"2002","messagesAdded":[{"message":{"id":"m-missing","threadId":"t-1"}},{"message":{"id":"m-hit","threadId":"t-2"}}]}
          ]
        }
        """
        let bodyB64 = Data("项目交付日期改到 12 月 5 日".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let hitMsgJSON = """
        {"id":"m-hit","threadId":"t-2","internalDate":"1732899000000","payload":{"mimeType":"text/plain","headers":[{"name":"From","value":"pm@vendor.com"},{"name":"Subject","value":"交付日期更新"},{"name":"Date","value":"2026-11-29"}],"body":{"data":"\(bodyB64)"}}}
        """
        let missing404 = #"{"error":{"code":404,"message":"Requested entity was not found."}}"#

        let stub = StubDirectProcessExecutor(responses: [
            DesktopProcessOutput(exitCode: 0, stdout: Data(profileJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(historyPage1JSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 1, stdout: Data(missing404.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(hitMsgJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
        ])
        let adapter = DesktopGWSGmailAdapter(
            executablePath: "/opt/homebrew/bin/gws",
            configDirectory: "/tmp/amber-gws-test",
            expectedAccountBinding: "alice@gmail.com",
            timeZone: TimeZone(identifier: "Asia/Shanghai")!,
            executor: stub,
            nowProvider: { fixedNow }
        )

        let delta = try await adapter.fetchMailDelta(
            startHistoryId: "2000",
            continuation: nil,
            filter: DesktopMailWatchFilter(from: "pm@vendor.com", keywords: ["交付"]),
            maxMatches: 5
        )
        #expect(delta.historyId == "2010")
        #expect(delta.nextPageToken == "tok-page-2")
        #expect(delta.skippedUnavailableCount == 1)
        #expect(delta.rebuiltFromExpiredHistory == false)
        #expect(delta.items.count == 1)
        #expect(delta.items[0].mailRef == "m-hit")
        #expect(delta.items[0].excerpt.contains("12 月 5 日"))

        // Verify direct argv invocation used `gmail users history list` (never shell)
        let invocations = await stub.recordedInvocations
        #expect(invocations[1].arguments.prefix(4) == ["gmail", "users", "history", "list"])

        // Expired history 404 -> rebuild baseline within authorized window, honestly mark gapDetected when exceeding 7d window
        let rescanListJSON = #"{"messages":[{"id":"m-hit","threadId":"t-2"}]}"#
        let catchupHistoryJSON = #"{"historyId":"2099","history":[]}"#
        let expiredStub = StubDirectProcessExecutor(responses: [
            DesktopProcessOutput(exitCode: 0, stdout: Data(profileJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 1, stdout: Data(missing404.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(rescanListJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(hitMsgJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
            DesktopProcessOutput(exitCode: 0, stdout: Data(catchupHistoryJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
        ])
        let expiredAdapter = DesktopGWSGmailAdapter(
            executablePath: "/opt/homebrew/bin/gws",
            configDirectory: "/tmp/amber-gws-test",
            expectedAccountBinding: "alice@gmail.com",
            executor: expiredStub,
            nowProvider: { fixedNow }
        )
        let nowMs = Int64(fixedNow.timeIntervalSince1970 * 1_000)
        let rebuilt = try await expiredAdapter.fetchMailDelta(
            startHistoryId: "100",
            filter: DesktopMailWatchFilter(from: "pm@vendor.com"),
            lastFullCheckAtMs: nowMs - 10 * 86_400_000, // 10 days ago -> exceeds 7-day rescan window -> gapDetected=true
            windowStartMs: nowMs - 7 * 86_400_000,
            windowEndMs: nowMs
        )
        #expect(rebuilt.rebuiltFromExpiredHistory == true)
        #expect(rebuilt.gapDetected == true)
        #expect(rebuilt.historyId == "2099")
        #expect(rebuilt.items.count == 1)
    }

    @Test("Executor enforces independent mailWatch consent for local_mail_delta and DesktopMessage preserves replyTo with legacy JSON compat")
    @MainActor
    func mailDeltaConsentAndDesktopReplyToCompat() async throws {
        let suiteName = "amber.test.m2b.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let consent = DesktopDeviceToolConsentStore(defaults: defaults)
        consent.mailRead = true
        consent.gmailAccountBinding = "alice@gmail.com"
        #expect(consent.mailWatch == false)

        let profileJSON = #"{"emailAddress":"alice@gmail.com","historyId":"5001"}"#
        let stub = StubDirectProcessExecutor(responses: [
            DesktopProcessOutput(exitCode: 0, stdout: Data(profileJSON.utf8), stderr: Data(), timedOut: false, stdoutTruncated: false),
        ])
        let executor = DesktopDeviceToolExecutor(
            consentStore: consent,
            makeGmailAdapter: { path, binding in
                DesktopGWSGmailAdapter(executablePath: path, configDirectory: "/tmp/gws", expectedAccountBinding: binding, executor: stub)
            }
        )
        let deadline = Int64(Date().addingTimeInterval(10).timeIntervalSince1970 * 1_000)

        // mailWatch off -> denied even when mailRead is on
        let denied = await executor.execute(DesktopDeviceCallItem(
            callId: "delta-1",
            tool: "local_mail_delta",
            args: ["watchRef": .string("mw-1"), "accountBinding": .string("alice@gmail.com")],
            deadlineAt: deadline
        ))
        #expect(denied.status == "denied")

        // Enable independent mailWatch -> ok and records lastFullMailWatchCheckAtMs
        consent.mailWatch = true
        let armed = await executor.execute(DesktopDeviceCallItem(
            callId: "delta-2",
            tool: "local_mail_delta",
            args: ["watchRef": .string("mw-1"), "accountBinding": .string("alice@gmail.com")],
            deadlineAt: deadline
        ))
        #expect(armed.status == "ok")
        #expect(armed.result.objectValue?["historyId"]?.stringValue == "5001")
        #expect(consent.state.lastFullMailWatchCheckAtMs != nil)

        // DesktopMessage replyTo round-trip + legacy JSON without replyTo decodes cleanly
        let legacyJSON = #"{"id":"00000000-0000-0000-0000-000000000001","role":"assistant","text":"旧消息"}"#
        let decodedLegacy = try JSONDecoder().decode(DesktopMessage.self, from: Data(legacyJSON.utf8))
        #expect(decodedLegacy.replyTo == nil)

        let withReply = DesktopMessage(
            role: .assistant,
            text: "已查到新日期",
            replyTo: DesktopReplyTo(conversationId: "conv-1", originLedgerId: "cloud-main", eventId: "evt-1", role: "user", preview: "日期改了吗？")
        )
        let roundTrip = try JSONDecoder().decode(DesktopMessage.self, from: try JSONEncoder().encode(withReply))
        #expect(roundTrip.replyTo?.eventId == "evt-1")
        #expect(roundTrip.replyTo?.preview == "日期改了吗？")
    }
}
