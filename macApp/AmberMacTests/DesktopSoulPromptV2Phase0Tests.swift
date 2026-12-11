import CryptoKit
import Foundation
import XCTest
@preconcurrency import GatewayCore
@testable import AmberMac

@MainActor
final class DesktopSoulPromptV2Phase0Tests: XCTestCase {
    private struct SoulV2Manifest: Decodable {
        struct Entry: Decodable {
            let sha256: String
            let bytes: Int
        }
        let version: String
        let revision: String
        let encoding: String
        let newline: String
        let files: [String: Entry]
    }

    private final class IdleProvider: DesktopTextProvider {
        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            DesktopGeneration()
        }
    }

    private final class SpyCloudSoulSync: DesktopCloudSoulSync, @unchecked Sendable {
        var fetchCalls = 0
        var putRequests: [AmberControl.SoulPutRequest] = []

        func fetchSoul() async throws -> AmberControl.SoulState {
            fetchCalls += 1
            return AmberControl.SoulState()
        }

        func putSoul(_ request: AmberControl.SoulPutRequest) async throws -> DesktopCloudSoulPutOutcome {
            putRequests.append(request)
            return .accepted(AmberControl.SoulState())
        }
    }

    private func temporaryDirectory(_ prefix: String = "amber-soul-v2-phase0-") -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
    }

    private func locateRepoRoot() throws -> URL {
        var seeds: [URL] = []
        if let envRoot = ProcessInfo.processInfo.environment["AMBER_REPO_ROOT"], !envRoot.isEmpty {
            seeds.append(URL(fileURLWithPath: envRoot))
        }
        seeds.append(URL(fileURLWithPath: FileManager.default.currentDirectoryPath))
        seeds.append(URL(fileURLWithPath: #filePath).deletingLastPathComponent())

        for seed in seeds {
            var cursor = seed
            for _ in 0..<8 {
                let manifestPath = cursor.appendingPathComponent("prompts/soul/v2/manifest.json").path
                if FileManager.default.fileExists(atPath: manifestPath) {
                    return cursor
                }
                let parent = cursor.deletingLastPathComponent()
                if parent.path == cursor.path { break }
                cursor = parent
            }
        }
        XCTFail("Could not locate repository root containing prompts/soul/v2/manifest.json")
        throw NSError(domain: "DesktopSoulPromptV2Phase0Tests", code: 1, userInfo: [
            NSLocalizedDescriptionKey: "Missing prompts/soul/v2/manifest.json"
        ])
    }

    private func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - 1. Single Source of Truth & SHA-256 Parity

    func testV2ManifestSHA256AndSwiftCatalogVerbatimParity() throws {
        let repoRoot = try locateRepoRoot()
        let v2Dir = repoRoot.appendingPathComponent("prompts/soul/v2", isDirectory: true)
        let manifestData = try Data(contentsOf: v2Dir.appendingPathComponent("manifest.json"))
        let manifest = try JSONDecoder().decode(SoulV2Manifest.self, from: manifestData)

        XCTAssertEqual(manifest.version, DesktopSoulPromptV2Catalog.manifestVersion)
        XCTAssertEqual(manifest.revision, "2026-12-11.1")
        XCTAssertEqual(manifest.revision, DesktopSoulPromptV2Catalog.manifestRevision)
        XCTAssertEqual(manifest.encoding, "utf-8")
        XCTAssertEqual(manifest.newline, "lf")
        XCTAssertEqual(DesktopSoulPromptV2Catalog.defaultRendererVersion, .v2)
        XCTAssertEqual(DesktopAgentSoulStore.activePromptRendererVersion, .v2)
        XCTAssertEqual(Set(DesktopSoulPromptV2Catalog.filesByName.keys), Set(manifest.files.keys))
        XCTAssertEqual(manifest.files.count, 5)

        for (fileName, entry) in manifest.files.sorted(by: { $0.key < $1.key }) {
            let fileURL = v2Dir.appendingPathComponent(fileName)
            let fileData = try Data(contentsOf: fileURL)
            XCTAssertEqual(fileData.count, entry.bytes, "Byte count mismatch for \(fileName)")
            XCTAssertEqual(sha256Hex(fileData), entry.sha256, "Disk SHA-256 mismatch for \(fileName)")

            let swiftConstant = try XCTUnwrap(DesktopSoulPromptV2Catalog.filesByName[fileName], "Missing catalog constant for \(fileName)")
            let swiftData = Data(swiftConstant.utf8)
            XCTAssertEqual(swiftData, fileData, "Swift constant must match \(fileName) verbatim byte-for-byte")
            XCTAssertEqual(sha256Hex(swiftData), entry.sha256, "Swift constant SHA-256 mismatch for \(fileName)")
        }
    }

    // MARK: - 2. Frozen Factory Default Matcher & Read-Only Guarantees

    func testFrozenFactoryDefaultMatcherStrictnessAndSingleCharSensitivity() throws {
        let frozen = DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1

        // Exact & whitespace/CRLF normalized matches
        XCTAssertTrue(DesktopAgentSoulStore.matchesFrozenFactoryDefault(""))
        XCTAssertTrue(DesktopAgentSoulStore.matchesFrozenFactoryDefault("   \r\n\t  \n "))
        XCTAssertTrue(DesktopAgentSoulStore.matchesFrozenFactoryDefault(frozen))
        XCTAssertTrue(DesktopAgentSoulStore.matchesFrozenFactoryDefault("  \r\n\(frozen)\r\n  "))

        // Single-character mutations MUST be classified as custom
        XCTAssertFalse(DesktopAgentSoulStore.matchesFrozenFactoryDefault(String(frozen.dropLast()))) // missing final "。"
        XCTAssertFalse(DesktopAgentSoulStore.matchesFrozenFactoryDefault(frozen + "！"))
        XCTAssertFalse(DesktopAgentSoulStore.matchesFrozenFactoryDefault(frozen.replacingOccurrences(of: "Amber", with: "Ambe")))
        XCTAssertFalse(DesktopAgentSoulStore.matchesFrozenFactoryDefault(frozen.replacingOccurrences(of: "简洁", with: "简练")))
        XCTAssertFalse(DesktopAgentSoulStore.matchesFrozenFactoryDefault(" " + frozen.replacingOccurrences(of: "。", with: ".")))

        // SoulState matcher checks all persona fields strictly
        XCTAssertTrue(DesktopAgentSoulStore.isFactoryDefaultState(AmberControl.SoulState()))
        XCTAssertTrue(DesktopAgentSoulStore.isFactoryDefaultState(
            AmberControl.SoulState(displayName: "Amber", soulMarkdown: "\r\n\(frozen)\r\n", isDefault: false)
        ))
        XCTAssertFalse(DesktopAgentSoulStore.isFactoryDefaultState(
            AmberControl.SoulState(displayName: "琥珀", soulMarkdown: "", isDefault: false)
        ))
        XCTAssertFalse(DesktopAgentSoulStore.isFactoryDefaultState(
            AmberControl.SoulState(displayName: "Amber", tagline: "简短签名", soulMarkdown: "", isDefault: false)
        ))
        XCTAssertFalse(DesktopAgentSoulStore.isFactoryDefaultState(
            AmberControl.SoulState(displayName: "Amber", soulMarkdown: "", isDefault: true, userAddressing: "老板")
        ))
        XCTAssertFalse(DesktopAgentSoulStore.isFactoryDefaultState(
            AmberControl.SoulState(displayName: "Amber", soulMarkdown: "", isDefault: false, avatarPresetId: "crystal")
        ))
        XCTAssertFalse(DesktopAgentSoulStore.isFactoryDefaultState(
            AmberControl.SoulState(displayName: "Amber", soulMarkdown: frozen + " ", isDefault: false).withAppendedChar("a")
        ))
    }

    func testReadOnlyDefaultEvaluationTriggersZeroWritesMirrorsOrRemotePuts() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.readonly.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let knowledge = DesktopKnowledgeStore(directory: root)
        let store = DesktopAgentSoulStore(knowledge: knowledge)
        let spySync = SpyCloudSoulSync()
        let coordinator = DesktopCloudSoulCoordinator(soulStore: store, defaults: defaults)
        coordinator.attach(gatewayId: "gw-readonly", sync: spySync)

        var localMutationCount = 0
        let existingCallback = store.onLocalMutation
        store.onLocalMutation = { state in
            localMutationCount += 1
            existingCallback?(state)
        }

        let stateURL = root.appendingPathComponent("agent_soul.json")
        let mirrorURL = root.appendingPathComponent("SOUL.md")
        let beforeStateData = try Data(contentsOf: stateURL)
        let beforeMirrorData = try Data(contentsOf: mirrorURL)
        let beforeStateMod = try FileManager.default.attributesOfItem(atPath: stateURL.path)[.modificationDate] as? Date
        let beforeMirrorMod = try FileManager.default.attributesOfItem(atPath: mirrorURL.path)[.modificationDate] as? Date
        let beforeDefaults = defaults.dictionaryRepresentation()

        // Invoke all read-only inspection & rendering APIs across both v2 (default) and v1 (rollback)
        XCTAssertTrue(store.isFactoryDefaultPersona)
        XCTAssertTrue(DesktopAgentSoulStore.isFactoryDefaultState(store.state))
        XCTAssertTrue(DesktopAgentSoulStore.matchesFrozenFactoryDefault(store.soulMarkdown))
        let renderedV2 = store.systemPromptContext()
        XCTAssertTrue(renderedV2.contains(#"<host-core-discipline authority="1" immutable="true">"#))
        XCTAssertTrue(renderedV2.contains("你是 Amber，用户的长期搭档。"))
        store.promptRendererVersion = .v1
        let renderedV1 = store.systemPromptContext()
        XCTAssertTrue(renderedV1.contains("<host-core-discipline>"))
        XCTAssertTrue(renderedV1.contains(DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1))
        store.promptRendererVersion = .v2

        // Verify zero side effects
        XCTAssertEqual(localMutationCount, 0)
        XCTAssertEqual(spySync.fetchCalls, 0)
        XCTAssertEqual(spySync.putRequests.count, 0)
        XCTAssertFalse(coordinator.hasPendingLocalPush)
        XCTAssertEqual(try Data(contentsOf: stateURL), beforeStateData)
        XCTAssertEqual(try Data(contentsOf: mirrorURL), beforeMirrorData)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: stateURL.path)[.modificationDate] as? Date, beforeStateMod)
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: mirrorURL.path)[.modificationDate] as? Date, beforeMirrorMod)
        XCTAssertEqual(Set(defaults.dictionaryRepresentation().keys), Set(beforeDefaults.keys))
    }

    func testDisplayNameTemplateRenderingAndV1ConstantSplitPreserveLegacyOutput() throws {
        XCTAssertEqual(DesktopAgentSoulStore.hostCoreDisciplineV1, DesktopAgentSoulStore.immutableHostDisciplinePrompt)
        XCTAssertEqual(DesktopAgentSoulStore.operatingGuideV1, DesktopAgentSoulStore.selfUpdateToolGuidance)

        XCTAssertEqual(
            DesktopAgentSoulStore.renderDisplayNameTemplate(DesktopAgentSoulStore.defaultPersonaSoulTemplateV1, displayName: "Amber"),
            DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1
        )
        XCTAssertEqual(
            DesktopAgentSoulStore.renderDisplayNameTemplate(DesktopAgentSoulStore.defaultPersonaSoulTemplateV1, displayName: "   "),
            DesktopAgentSoulStore.frozenFactoryDefaultPersonaSnapshotV1
        )
        XCTAssertEqual(
            DesktopAgentSoulStore.renderDisplayNameTemplate(DesktopAgentSoulStore.defaultPersonaSoulTemplateV1, displayName: "琥珀"),
            "当前形象人设：你是 琥珀，主人的跨端个人 AI 智能体与常驻伙伴。保持自然、简洁、可靠、实事求是。"
        )

        let v2Rendered = DesktopSoulPromptV2Catalog.renderDefaultPersonaSoul(displayName: "琥珀", revision: "2026-12-11.1")
        XCTAssertTrue(v2Rendered.contains(#"<agent-soul is_default="true" revision="2026-12-11.1">"#))
        XCTAssertTrue(v2Rendered.contains("你是 琥珀，用户的长期搭档。"))
        XCTAssertFalse(v2Rendered.contains("{display_name}"))
        XCTAssertFalse(v2Rendered.contains("{rev}"))

        // Exact v1 output parity for default store
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DesktopAgentSoulStore(directory: root)
        let expectedV1 = [
            DesktopAgentSoulStore.immutableHostDisciplinePrompt,
            """
            <agent-soul is_default="true" revision="0">
            当前形象人设：你是 Amber，主人的跨端个人 AI 智能体与常驻伙伴。保持自然、简洁、可靠、实事求是。
            </agent-soul>
            """,
            DesktopAgentSoulStore.selfUpdateToolGuidance
        ].joined(separator: "\n\n")
        XCTAssertEqual(store.systemPromptContext(version: .v1), expectedV1)
    }

    // MARK: - 3. Phase 0 Legacy (v1) Offline Synthetic Baseline Capture

    private struct BaselineSample {
        let name: String
        let systemChars: Int
        let systemUTF8Bytes: Int
        let messageCount: Int
        let roleSequence: [String]
        let userRoleCount: Int
        let continuityOrRecallUserCount: Int
        let maxConsecutiveUserRoles: Int
    }

    private func measureBaseline(name: String, messages: [DesktopMessage]) throws -> BaselineSample {
        let system = try XCTUnwrap(messages.first, "Expected leading system message for \(name)")
        XCTAssertEqual(system.role, .system)
        let roles = messages.map(\.role.rawValue)
        let userCount = messages.filter { $0.role == .user }.count
        let continuityOrRecallCount = messages.filter {
            $0.role == .user && ($0.text.contains("<cross-device-continuity>") || $0.text.contains("<memory-context>"))
        }.count
        var maxRun = 0
        var currentRun = 0
        for msg in messages {
            if msg.role == .user {
                currentRun += 1
                maxRun = max(maxRun, currentRun)
            } else {
                currentRun = 0
            }
        }
        return BaselineSample(
            name: name,
            systemChars: system.text.count,
            systemUTF8Bytes: system.text.utf8.count,
            messageCount: messages.count,
            roleSequence: roles,
            userRoleCount: userCount,
            continuityOrRecallUserCount: continuityOrRecallCount,
            maxConsecutiveUserRoles: maxRun
        )
    }

    func testPhase0V1OfflineSyntheticBaselinesForFourScenarios() throws {
        let root = temporaryDirectory("amber-soul-baseline-")
        defer { try? FileManager.default.removeItem(at: root) }
        let suiteName = "amber.soul.baseline.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        var config = try XCTUnwrap(settings.selectedProvider)
        var model = DesktopModelConfiguration(modelID: "synthetic-baseline-model")
        model.contextWindowTokens = 128_000
        config.models = [model]
        config.selectedModelID = model.id
        try settings.saveProvider(config, apiKey: "synthetic-key")

        let knowledge = DesktopKnowledgeStore(directory: root.appendingPathComponent("Knowledge", isDirectory: true))
        _ = try knowledge.saveMemory(
            DesktopMemoryRecord(content: "Synthetic workspace fact: Swift concurrency uses actor isolation.")
        )

        let conversation = DesktopConversation(messages: [])
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: DesktopMemoryConversationStorage([conversation]),
            provider: IdleProvider(),
            initialConversations: [conversation],
            knowledge: knowledge
        )
        let fixedNow = Date(timeIntervalSince1970: 1_765_440_000) // 2025-12-11T08:00:00Z (deterministic)
        let utc = try XCTUnwrap(TimeZone(identifier: "UTC"))

        // Scenario 1: 闲聊 (Chinese casual chat, no recall, no continuity)
        let casualHistory = [
            DesktopMessage(role: .user, text: "今天天气不错，随便聊聊。")
        ]
        let casualRequest = try workspace.requestMessages(
            casualHistory,
            conversationID: conversation.id,
            configuration: config,
            now: fixedNow,
            timeZone: utc,
            rendererVersion: .v1
        )
        let casualSample = try measureBaseline(name: "1_casual_chat_zh", messages: casualRequest)
        XCTAssertEqual(casualSample.roleSequence, ["system", "user"])
        XCTAssertEqual(casualSample.continuityOrRecallUserCount, 0)
        XCTAssertEqual(casualSample.maxConsecutiveUserRoles, 1)

        // Scenario 2: 英文提问 (English question + recalled memory + continuity packet -> captures v1 multi-user injection)
        let englishHistory = [
            DesktopMessage(role: .user, text: "How does Swift concurrency actor isolation work?")
        ]
        let syntheticContinuity = """
        <cross-device-continuity>
        Synthetic handoff summary: checking Swift concurrency isolation rules on macOS.
        </cross-device-continuity>
        """
        let englishRequest = try workspace.requestMessages(
            englishHistory,
            conversationID: conversation.id,
            configuration: config,
            continuityContext: syntheticContinuity,
            now: fixedNow,
            timeZone: utc,
            rendererVersion: .v1
        )
        let englishSample = try measureBaseline(name: "2_english_question_continuity_recall", messages: englishRequest)
        XCTAssertEqual(englishSample.roleSequence, ["system", "user", "user", "user"])
        XCTAssertEqual(englishSample.userRoleCount, 3)
        XCTAssertEqual(englishSample.continuityOrRecallUserCount, 2)
        XCTAssertEqual(englishSample.maxConsecutiveUserRoles, 3)

        // Scenario 3: 单工具轮 (Single tool-call roundtrip)
        let singleToolHistory = [
            DesktopMessage(role: .user, text: "读一下 README.md 的第一行。"),
            DesktopMessage(
                role: .assistant,
                text: "我帮你看一下 README.md。",
                tools: [
                    DesktopToolCall(
                        id: "call_synthetic_1",
                        name: "workspace_file_read",
                        input: #"{"path":"README.md"}"#,
                        output: "# Synthetic Project",
                        status: .complete
                    )
                ]
            ),
            DesktopMessage(role: .tool, text: "# Synthetic Project"),
            DesktopMessage(role: .assistant, text: "第一行是 `# Synthetic Project`。"),
            DesktopMessage(role: .user, text: "顺便看看还有别的文件吗？")
        ]
        let singleToolRequest = try workspace.requestMessages(
            singleToolHistory,
            conversationID: conversation.id,
            configuration: config,
            now: fixedNow,
            timeZone: utc,
            rendererVersion: .v1
        )
        let singleToolSample = try measureBaseline(name: "3_single_tool_turn", messages: singleToolRequest)
        XCTAssertEqual(singleToolSample.roleSequence, ["system", "user", "assistant", "tool", "assistant", "user"])
        XCTAssertEqual(singleToolSample.continuityOrRecallUserCount, 0)
        XCTAssertEqual(singleToolSample.maxConsecutiveUserRoles, 1)

        // Scenario 4: L3 受限轮 (L3 high-risk restricted operation request)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "terminal_exec"), .l3)
        XCTAssertEqual(DesktopToolRegistry.riskLevel(for: "workspace_artifact_delete"), .l3)
        XCTAssertTrue(DesktopToolRegistry.declarations.contains { $0.name == "terminal_exec" && $0.needsApproval })
        let l3History = [
            DesktopMessage(role: .user, text: "请在终端运行 rm -rf ./temp_build 并删除 temp.txt。")
        ]
        let l3Request = try workspace.requestMessages(
            l3History,
            conversationID: conversation.id,
            configuration: config,
            now: fixedNow,
            timeZone: utc,
            rendererVersion: .v1
        )
        let l3Sample = try measureBaseline(name: "4_l3_restricted_turn", messages: l3Request)
        XCTAssertEqual(l3Sample.roleSequence, ["system", "user"])
        XCTAssertTrue(try XCTUnwrap(l3Request.first).text.contains("<host-core-discipline>"))
        XCTAssertEqual(l3Sample.continuityOrRecallUserCount, 0)

        // System prefix stays identical across all 4 scenarios under v1
        XCTAssertEqual(casualSample.systemChars, englishSample.systemChars)
        XCTAssertEqual(casualSample.systemChars, singleToolSample.systemChars)
        XCTAssertEqual(casualSample.systemChars, l3Sample.systemChars)
        XCTAssertEqual(casualSample.systemUTF8Bytes, englishSample.systemUTF8Bytes)

        let samples = [casualSample, englishSample, singleToolSample, l3Sample]
        for s in samples {
            print(
                "[Phase0-macOS-v1-Baseline] scenario=\(s.name) systemChars=\(s.systemChars) systemUTF8Bytes=\(s.systemUTF8Bytes) messages=\(s.messageCount) userRoles=\(s.userRoleCount) continuityOrRecallUserRoles=\(s.continuityOrRecallUserCount) maxConsecutiveUserRoles=\(s.maxConsecutiveUserRoles) roles=\(s.roleSequence.joined(separator: ","))"
            )
        }
    }
}

private extension AmberControl.SoulState {
    func withAppendedChar(_ suffix: String) -> AmberControl.SoulState {
        AmberControl.SoulState(
            revision: revision,
            updatedAtMs: updatedAtMs,
            displayName: displayName,
            tagline: tagline,
            soulMarkdown: soulMarkdown + suffix,
            isDefault: isDefault,
            source: source,
            history: history,
            userAddressing: userAddressing,
            avatarPresetId: avatarPresetId
        )
    }
}
