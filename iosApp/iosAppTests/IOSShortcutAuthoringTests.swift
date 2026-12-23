import XCTest
@testable import iosApp

@MainActor
final class IOSShortcutAuthoringTests: XCTestCase {
    func testRegistryUsesRealAmberIntentTypeNamesAndParameterNames() {
        let types: [Any.Type] = [
            IOSSignalWakeEventIntent.self,
            IOSStartVoiceCallIntent.self,
            IOSAskAmberIntent.self,
            IOSSendImageToAmberIntent.self,
            IOSAddAmberTodoIntent.self,
            IOSOpenAmberTabIntent.self,
            IOSDailyBriefIntent.self,
        ]
        XCTAssertEqual(Set(IOSShortcutAuthoringRegistry.actions.map(\.id)), Set(types.map { String(describing: $0) }))

        let ask = IOSShortcutAuthoringRegistry.actions.first { $0.id == "IOSAskAmberIntent" }
        XCTAssertEqual(ask?.parameters.filter(\.required).map(\.name), ["question"])
        XCTAssertEqual(ask?.parameters.map(\.name), ["question", "target"])

        let sendImage = IOSShortcutAuthoringRegistry.actions.first { $0.id == "IOSSendImageToAmberIntent" }
        XCTAssertEqual(sendImage?.parameters.filter(\.required).map(\.name), ["image"])
        XCTAssertEqual(sendImage?.parameters.map(\.name), ["image", "prompt"])

        let todo = IOSShortcutAuthoringRegistry.actions.first { $0.id == "IOSAddAmberTodoIntent" }
        XCTAssertEqual(todo?.parameters.filter(\.required).map(\.name), ["title"])
        XCTAssertEqual(todo?.parameters.map(\.name), ["title", "dueDate"])

        let openTab = IOSShortcutAuthoringRegistry.actions.first { $0.id == "IOSOpenAmberTabIntent" }
        XCTAssertEqual(openTab?.parameters.map(\.name), ["page"])

        // These key paths fail compilation if any intent parameter is renamed.
        _ = \IOSAskAmberIntent.question
        _ = \IOSAskAmberIntent.target
        _ = \IOSSendImageToAmberIntent.image
        _ = \IOSSendImageToAmberIntent.prompt
        _ = \IOSAddAmberTodoIntent.title
        _ = \IOSAddAmberTodoIntent.dueDate
        _ = \IOSOpenAmberTabIntent.page
    }

    func testComposeWakeEventRequiresNameAndAcceptsOptionalPayload() async throws {
        let action = String(describing: IOSSignalWakeEventIntent.self)
        let plan = try await compose(actions: [["action": action, "parameters": ["event": "office", "content": "arrived"]]])
        XCTAssertEqual(plan["ok"] as? Bool, true)
        let missing = try await compose(actions: [["action": action, "parameters": ["content": "arrived"]]])
        XCTAssertEqual(missing["ok"] as? Bool, false)
    }

    func testComposeDoesNotClaimThatTheShortcutWasInstalledOrVerified() async throws {
        let result = try await compose(actions: [["action": "IOSStartVoiceCallIntent", "parameters": [:]]])
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertEqual(result["status"] as? String, "plan_ready")
        XCTAssertEqual(result["installed"] as? Bool, false)
        XCTAssertEqual(result["verified"] as? Bool, false)
        XCTAssertEqual(result["execution_required"] as? Bool, true)
        let steps = try XCTUnwrap(result["phone_ui_steps"] as? [[String: String]])
        XCTAssertEqual(steps.first?["tool"], "phone_apps")
        XCTAssertEqual(steps[1]["tool"], "phone_add_app")
        XCTAssertTrue(steps.contains { $0["tool"] == "phone_observe" })
        XCTAssertEqual(steps.last?["tool"], "phone_return_to_amber")
        XCTAssertTrue((result["continuation"] as? String)?.contains("继续执行手机 UI") == true)
    }

    func testMissingRequiredAndUnknownParametersAreRejected() async throws {
        let missing = try await compose(actions: [["action": "IOSAddAmberTodoIntent", "parameters": [:]]])
        XCTAssertEqual(missing["ok"] as? Bool, false)
        XCTAssertTrue((missing["reason"] as? String)?.contains("title") == true)

        let unknown = try await compose(actions: [[
            "action": "IOSStartVoiceCallIntent", "parameters": ["autoSpeak": true],
        ]])
        XCTAssertEqual(unknown["ok"] as? Bool, false)
        XCTAssertTrue((unknown["reason"] as? String)?.contains("autoSpeak") == true)
    }

    func testUnknownActionsAndTopLevelKeysAreRejected() async throws {
        let unknown = try await compose(actions: [["action": "IOSRunDueWakeTasksIntent", "parameters": [:]]])
        XCTAssertEqual(unknown["ok"] as? Bool, false)
        XCTAssertNotNil(unknown["supported_actions"])

        let root = try await execute([
            "title": "语音对话", "goal": "测试", "install": true,
            "actions": [["action": "IOSStartVoiceCallIntent", "parameters": [:]]],
        ])
        XCTAssertEqual(root["ok"] as? Bool, false)
        XCTAssertTrue((root["reason"] as? String)?.contains("install") == true)
    }

    func testDatesChoicesFilesAndShortcutVariableBindingsAreValidated() async throws {
        let invalidChoice = try await compose(actions: [[
            "action": "IOSOpenAmberTabIntent", "parameters": ["page": "settings"],
        ]])
        XCTAssertEqual(invalidChoice["ok"] as? Bool, false)

        let validChoice = try await compose(actions: [[
            "action": "IOSOpenAmberTabIntent", "parameters": ["page": "tasks"],
        ]])
        XCTAssertEqual(validChoice["ok"] as? Bool, true)

        let validTodo = try await compose(actions: [[
            "action": "IOSAddAmberTodoIntent",
            "parameters": ["title": "提交周报", "dueDate": "2026-12-16T18:00:00+08:00"],
        ]])
        XCTAssertEqual(validTodo["ok"] as? Bool, true)

        let malformedDate = try await compose(actions: [[
            "action": "IOSAddAmberTodoIntent",
            "parameters": ["title": "提交周报", "dueDate": "tomorrow"],
        ]])
        XCTAssertEqual(malformedDate["ok"] as? Bool, false)

        let screenshotWorkflow = try await compose(actions: [[
            "action": "IOSSendImageToAmberIntent",
            "parameters": ["image": "{{截屏}}", "prompt": "帮我提取里面的要点"],
        ]])
        XCTAssertEqual(screenshotWorkflow["ok"] as? Bool, true)
        let workflow = try XCTUnwrap(screenshotWorkflow["workflow"] as? [String: Any])
        let actions = try XCTUnwrap(workflow["actions"] as? [[String: Any]])
        let parameters = try XCTUnwrap(actions.first?["parameters"] as? [String: Any])
        XCTAssertEqual(parameters["image"] as? String, "{{截屏}}")
        XCTAssertTrue((screenshotWorkflow["variable_binding"] as? String)?.contains("不能把占位符文本直接填进最终动作") == true)
    }

    func testURLsRoundTripUnicodeAndQueryCharactersWithoutImportPayload() async throws {
        let title = "Amber：截屏 & 提问？#1/语音 + 待办"
        let result = try await compose(title: title, actions: [["action": "IOSDailyBriefIntent", "parameters": [:]]])
        let urls = try XCTUnwrap(result["urls"] as? [String: String])
        XCTAssertEqual(urls["create"], "shortcuts://create-shortcut")
        for key in ["open", "run"] {
            let components = try XCTUnwrap(URLComponents(string: try XCTUnwrap(urls[key])))
            XCTAssertEqual(components.scheme, "shortcuts")
            XCTAssertEqual(components.queryItems, [URLQueryItem(name: "name", value: title)])
            XCTAssertNil(components.fragment)
        }
    }

    func testAutomationRequiresConfigurationAndAnActualTriggerReceipt() async throws {
        let result = try await compose(actions: [["action": "IOSDailyBriefIntent", "parameters": [:]]], trigger: "每天上午 8 点")
        let steps = try XCTUnwrap(result["phone_ui_steps"] as? [[String: String]])
        XCTAssertTrue(steps.contains { $0["instruction"]?.contains("个人自动化界面") == true })
        let acceptance = try XCTUnwrap(result["acceptance"] as? [String])
        XCTAssertTrue(acceptance.contains { $0.contains("只手动运行快捷指令不能证明自动化触发成功") })
        XCTAssertEqual(result["verified"] as? Bool, false)
    }

    func testCatalogIsLocalAndNeedsNoApproval() throws {
        let declaration = try XCTUnwrap(IOSShortcutAuthoringToolCatalog.declarations.first)
        XCTAssertEqual(declaration.name, "shortcut_compose")
        XCTAssertFalse(declaration.needsApproval)
        XCTAssertFalse(declaration.mandatoryApproval)
    }

    private func compose(title: String = "Amber 快捷指令", actions: [[String: Any]], trigger: String? = nil) async throws -> [String: Any] {
        var input: [String: Any] = ["title": title, "goal": "完成已授权的工作", "actions": actions]
        if let trigger { input["trigger"] = trigger }
        return try await execute(input)
    }

    private func execute(_ object: [String: Any]) async throws -> [String: Any] {
        let input = String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self)
        let output = await IOSShortcutAuthoringToolExecutor.execute(input: input)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
    }
}
