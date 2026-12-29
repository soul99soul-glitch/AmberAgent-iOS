import XCTest
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class IOSPhoneControlCatalogTests: XCTestCase {
    func testForegroundCatalogIncludesPhoneToolsForEnabledUserTurnWithoutPreparation() async throws {
        let suite = "PhoneCatalog-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = IOSPhoneControlController(defaults: defaults, credentials: CatalogPairingStore())
        let viewModel = ChatViewModel(
            settingsStore: SettingsStore(userDefaults: defaults, storageKey: "phone-catalog-settings"),
            sharedSettings: IOSSharedSettingsStore(userDefaults: defaults),
            autoGenerateResponses: false,
            phoneControl: controller
        )
        let ungranted = viewModel.textGenerationParamsForTesting(includePhoneControlTools: true)
        var bridge = try XCTUnwrap(viewModel.toolExposureBridgeForTesting())
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: Set(bridge.fullToolDeclarations().map(\.name))))
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: Set(ungranted.tools.map(\.name))))

        controller.enabled = true
        XCTAssertTrue(controller.selectedBundleIDs.isEmpty)
        XCTAssertFalse(controller.hasPreparedPairing)
        let granted = viewModel.textGenerationParamsForTesting(includePhoneControlTools: true)
        bridge = try XCTUnwrap(viewModel.toolExposureBridgeForTesting())
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isSubset(of: Set(bridge.fullToolDeclarations().map(\.name))))
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isSubset(of: Set(granted.tools.map(\.name))))
        let launch = try XCTUnwrap(granted.tools.first { $0.name == "phone_launch_app" })
        let schema = try XCTUnwrap(launch.parametersJsonSchema())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any])
        let properties = try XCTUnwrap(object["properties"] as? [String: Any])
        XCTAssertEqual(Set(properties.keys), ["bundle_id"])
        XCTAssertEqual(object["required"] as? [String], ["bundle_id"])
        XCTAssertEqual(object["additionalProperties"] as? Bool, false)
        XCTAssertTrue(granted.tools.contains { $0.name == "phone_run_goal" },
                      "Jev 手机目标工具必须通过真实前台目录暴露")
        let goal = try XCTUnwrap(bridge.fullToolDeclarations().first { $0.name == "phone_run_goal" })
        try assertGoalSchema(goal)

        let automatic = viewModel.textGenerationParamsForTesting()
        bridge = try XCTUnwrap(viewModel.toolExposureBridgeForTesting())
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: Set(bridge.fullToolDeclarations().map(\.name))))
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: Set(automatic.tools.map(\.name))))
        XCTAssertTrue(controller.enabled, "Automatic assembly must not change the persisted switch")
        XCTAssertNil(controller.ownerRunID, "Catalog assembly must not claim a control run")
        controller.enabled = false
        let revoked = viewModel.textGenerationParamsForTesting(includePhoneControlTools: true)
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: Set(revoked.tools.map(\.name))))
    }

    func testBackgroundRebuildKeepsFrozenPhoneSchemaAndDoesNotAddNewGrantTools() {
        let frozenNames = ["runtime_status", "phone_observe", "phone_act"]
        let declarations = IOSPhoneControlToolCatalog.declarations.filter { frozenNames.contains($0.name) }
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: frozenNames,
            handoffVisibleTools: declarations,
            additionalDeclarations: declarations
        )
        XCTAssertEqual(Set(bridge.fullToolDeclarations().map(\.name)), Set(frozenNames).union(["tool_search"]))
        let action = bridge.fullToolDeclarations().first { $0.name == "phone_act" }
        XCTAssertFalse(bridge.fullToolDeclarations().contains { $0.name == "phone_launch_app" })
        XCTAssertEqual(action?.parametersJsonSchema(), declarations.first { $0.name == "phone_act" }?.parametersJsonSchema())
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("swipe") == true)
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("tap_point") == true)
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("swipe_point") == true)
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("end_x") == true)
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("end_y") == true)
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("observation_id") == true)
        XCTAssertTrue(action?.parametersJsonSchema()?.contains("expectation") == true)
        XCTAssertFalse(bridge.fullToolDeclarations().contains { $0.name == "phone_run_goal" })

        let oldRunWithNewCatalog = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: frozenNames,
            handoffVisibleTools: declarations,
            additionalDeclarations: IOSPhoneControlToolCatalog.declarations.filter { frozenNames.contains($0.name) }
        )
        XCTAssertFalse(oldRunWithNewCatalog.fullToolDeclarations().contains { $0.name == "phone_run_goal" },
                       "新版本的完整目录不能给冻结的旧run追加手机目标工具")

        let ungranted = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: ["runtime_status"],
            handoffVisibleTools: []
        )
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.isDisjoint(with: Set(ungranted.fullToolDeclarations().map(\.name))))
    }

    func testBackgroundRebuildPreservesNewGoalToolAndItsCompletionSchema() throws {
        let goal = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_run_goal" })
        let frozenNames = ["runtime_status", "phone_observe", "phone_run_goal"]
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: frozenNames,
            handoffVisibleTools: [goal],
            additionalDeclarations: IOSPhoneControlToolCatalog.declarations.filter { frozenNames.contains($0.name) }
        )
        let restored = try XCTUnwrap(bridge.fullToolDeclarations().first { $0.name == "phone_run_goal" })
        XCTAssertEqual(restored.parametersJsonSchema(), goal.parametersJsonSchema())
        try assertGoalSchema(restored)
        XCTAssertFalse(bridge.fullToolDeclarations().contains { $0.name == "phone_act" })
    }

    func testObservationIsReadOnlyAndActionsStayOutOfNestedReplayPaths() {
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_status", input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_observe", input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_apps", input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_add_app", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_act", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_launch_app", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_run_goal", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_run_flow", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_scroll_until", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_collect_list", input: "{}"), .sideEffect)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("phone_stop", input: "{}"), .sideEffect)
        for name in ["phone_return_to_amber", "phone_clipboard", "phone_system"] {
            XCTAssertEqual(IOSToolEffectClassMapping.forToolName(name, input: "{}"), .sideEffect)
            XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.contains(name))
        }
        XCTAssertTrue(ChatToolRuntime.execNestedToolWhitelist(visibleToolNames: IOSPhoneControlToolCatalog.toolNames).isEmpty)
    }

    func testScrollSearchIsPreservedByFrozenBackgroundCatalog() throws {
        let tool = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_scroll_until" })
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: [tool.name], handoffVisibleTools: [tool], additionalDeclarations: [tool])
        let restored = try XCTUnwrap(bridge.fullToolDeclarations().first { $0.name == tool.name })
        XCTAssertEqual(restored.parametersJsonSchema(), tool.parametersJsonSchema())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(tool.parametersJsonSchema()).utf8)) as? [String: Any])
        XCTAssertEqual(Set(object["required"] as? [String] ?? []), ["target", "container", "direction"])
        XCTAssertEqual(object["additionalProperties"] as? Bool, false)
    }

    func testObservationCatalogMakesOCRExplicitAndActionCatalogIncludesGuardedGestures() throws {
        let observe = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_observe" })
        let observeObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(observe.parametersJsonSchema()).utf8)) as? [String: Any])
        let observeProperties = try XCTUnwrap(observeObject["properties"] as? [String: Any])
        let screenText = try XCTUnwrap(observeProperties["include_screen_text"] as? [String: Any])
        XCTAssertEqual(screenText["type"] as? String, "boolean")
        XCTAssertEqual(screenText["default"] as? Bool, false)
        XCTAssertFalse((observeObject["required"] as? [String] ?? []).contains("include_screen_text"))

        let action = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_act" })
        let actionObject = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(action.parametersJsonSchema()).utf8)) as? [String: Any])
        let actionProperties = try XCTUnwrap(actionObject["properties"] as? [String: Any])
        let kinds = try XCTUnwrap(actionProperties["action"] as? [String: Any])
        XCTAssertFalse(try XCTUnwrap(kinds["enum"] as? [String]).contains("launch"))
        XCTAssertNil(actionProperties["bundle_id"])
        XCTAssertTrue(Set(["long_press", "long_press_point", "tap_alert"]).isSubset(of: Set(kinds["enum"] as? [String] ?? [])))
        let duration = try XCTUnwrap(actionProperties["duration_ms"] as? [String: Any])
        XCTAssertEqual(duration["type"] as? String, "integer")
        XCTAssertEqual(duration["minimum"] as? Int, 300)
        XCTAssertEqual(duration["maximum"] as? Int, 3000)
        XCTAssertEqual(duration["default"] as? Int, 750)
        let expectation = try XCTUnwrap(actionProperties["expectation"] as? [String: Any])
        let expectationProperties = try XCTUnwrap(expectation["properties"] as? [String: Any])
        let expectationKind = try XCTUnwrap(expectationProperties["kind"] as? [String: Any])
        XCTAssertEqual(Set(expectationKind["enum"] as? [String] ?? []), ["visible", "enabled", "absent", "value_equals"])
    }

    func testListCollectionFrozenCatalogPreservesBoundsWithoutGrantingItToOldRuns() throws {
        let tool = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_collect_list" })
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: [tool.name], handoffVisibleTools: [tool], additionalDeclarations: [tool])
        let restored = try XCTUnwrap(bridge.fullToolDeclarations().first { $0.name == tool.name })
        XCTAssertEqual(restored.parametersJsonSchema(), tool.parametersJsonSchema())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(restored.parametersJsonSchema()).utf8)) as? [String: Any])
        XCTAssertEqual(Set(object["required"] as? [String] ?? []), ["container", "direction"])
        XCTAssertEqual(object["additionalProperties"] as? Bool, false)
        let properties = try XCTUnwrap(object["properties"] as? [String: Any])
        let direction = try XCTUnwrap(properties["direction"] as? [String: Any])
        XCTAssertEqual(Set(direction["enum"] as? [String] ?? []), ["up", "down"])
        let swipes = try XCTUnwrap(properties["max_swipes"] as? [String: Any])
        XCTAssertEqual(swipes["minimum"] as? Int, 0)
        XCTAssertEqual(swipes["maximum"] as? Int, 8)
        let items = try XCTUnwrap(properties["max_items"] as? [String: Any])
        XCTAssertEqual(items["minimum"] as? Int, 1)
        XCTAssertEqual(items["maximum"] as? Int, 200)

        let oldRun = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: ["phone_observe"],
            handoffVisibleTools: IOSPhoneControlToolCatalog.declarations.filter { $0.name == "phone_observe" },
            additionalDeclarations: IOSPhoneControlToolCatalog.declarations.filter { $0.name == "phone_observe" })
        XCTAssertFalse(oldRun.fullToolDeclarations().contains { $0.name == tool.name },
                       "A catalog update cannot extend an existing run's frozen phone-tool grant")
    }

    func testOrderedFlowIsRegisteredWithSemanticStepsAndFrozenGrant() throws {
        XCTAssertTrue(IOSPhoneControlToolCatalog.toolNames.contains("phone_run_flow"))
        let tool = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_run_flow" })
        let bridge = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: [tool.name], handoffVisibleTools: [tool], additionalDeclarations: [tool])
        let restored = try XCTUnwrap(bridge.fullToolDeclarations().first { $0.name == tool.name })
        XCTAssertEqual(restored.parametersJsonSchema(), tool.parametersJsonSchema())
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(restored.parametersJsonSchema()).utf8)) as? [String: Any])
        XCTAssertEqual(Set(object["required"] as? [String] ?? []), ["goal", "bundle_id", "steps", "completion"])
        XCTAssertEqual(object["additionalProperties"] as? Bool, false)
        let properties = try XCTUnwrap(object["properties"] as? [String: Any])
        let steps = try XCTUnwrap(properties["steps"] as? [String: Any])
        XCTAssertEqual(steps["minItems"] as? Int, 1)
        XCTAssertEqual(steps["maxItems"] as? Int, 12)
        XCTAssertNotEqual(steps["uniqueItems"] as? Bool, true, "Repeated operations retain their explicit order")
        let step = try XCTUnwrap(steps["items"] as? [String: Any])
        XCTAssertEqual(Set(step["required"] as? [String] ?? []), ["operation", "expectation"])
        XCTAssertEqual(step["additionalProperties"] as? Bool, false)
        let stepProperties = try XCTUnwrap(step["properties"] as? [String: Any])
        let operation = try XCTUnwrap(stepProperties["operation"] as? [String: Any])
        let operationProperties = try XCTUnwrap(operation["properties"] as? [String: Any])
        let action = try XCTUnwrap(operationProperties["action"] as? [String: Any])
        XCTAssertEqual(Set(action["enum"] as? [String] ?? []), ["tap", "type", "swipe"])
        XCTAssertNil(operationProperties["ref"])
        XCTAssertNil(operationProperties["observation_id"])
        XCTAssertNil(operationProperties["x"])
        let expectation = try XCTUnwrap(stepProperties["expectation"] as? [String: Any])
        let expectationProperties = try XCTUnwrap(expectation["properties"] as? [String: Any])
        let expectationKind = try XCTUnwrap(expectationProperties["kind"] as? [String: Any])
        XCTAssertEqual(Set(expectationKind["enum"] as? [String] ?? []), ["visible", "enabled", "absent", "value_equals"])
        let completion = try XCTUnwrap(properties["completion"] as? [String: Any])
        XCTAssertTrue(NSDictionary(dictionary: expectation).isEqual(to: completion))

        let frozenGoal = try XCTUnwrap(IOSPhoneControlToolCatalog.declarations.first { $0.name == "phone_run_goal" })
        let oldRun = IOSChatBackgroundGenerationCoordinator.makeBackgroundToolExposureBridge(
            fullToolNames: [frozenGoal.name], handoffVisibleTools: [frozenGoal], additionalDeclarations: [frozenGoal])
        XCTAssertFalse(oldRun.fullToolDeclarations().contains { $0.name == tool.name })
    }

    func testAllPhoneDeclarationsUseGeminiCompatibleSchemas() throws {
        func check(_ node: [String: Any]) throws {
            XCTAssertNil(node["oneOf"])
            XCTAssertNil(node["anyOf"])
            if node["enum"] != nil || node["pattern"] != nil {
                XCTAssertFalse((node["description"] as? String ?? "").trimmingCharacters(in: .whitespaces).isEmpty)
            }
            if let properties = node["properties"] as? [String: Any] {
                for value in properties.values { try check(XCTUnwrap(value as? [String: Any])) }
            }
            if let items = node["items"] { try check(XCTUnwrap(items as? [String: Any])) }
        }
        let tools = IOSPhoneControlToolCatalog.declarations + [IOSPhoneControlToolCatalog.preflightDeclaration]
        let wire = GeminiWireToolMapper.shared.functionDeclarationsJson(tools: tools)
        let declarations = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(wire.utf8)) as? [[String: Any]])
        XCTAssertEqual(declarations.compactMap { $0["name"] as? String }, tools.map(\.name))
        for declaration in declarations {
            if let parameters = declaration["parameters"] ?? declaration["parametersJsonSchema"] {
                try check(XCTUnwrap(parameters as? [String: Any]))
            }
        }
        for tool in tools {
            let data = Data(try XCTUnwrap(tool.parametersJsonSchema()).utf8)
            try check(XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]))
        }
    }

    private func assertGoalSchema(_ tool: Tool, file: StaticString = #filePath, line: UInt = #line) throws {
        let schema = try XCTUnwrap(tool.parametersJsonSchema(), file: file, line: line)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(schema.utf8)) as? [String: Any], file: file, line: line)
        let properties = try XCTUnwrap(object["properties"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(Set(object["required"] as? [String] ?? []), ["goal", "bundle_id", "completion"], file: file, line: line)
        XCTAssertEqual(object["additionalProperties"] as? Bool, false, file: file, line: line)
        let completion = try XCTUnwrap(properties["completion"] as? [String: Any], file: file, line: line)
        let completionProperties = try XCTUnwrap(completion["properties"] as? [String: Any], file: file, line: line)
        let kind = try XCTUnwrap(completionProperties["kind"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(Set(kind["enum"] as? [String] ?? []), ["visible", "enabled", "absent", "value_equals", "goal_reached"], file: file, line: line)
        XCTAssertNotNil(completionProperties["anchor"], file: file, line: line)
        let target = try XCTUnwrap(completionProperties["target"] as? [String: Any], file: file, line: line)
        let targetProperties = try XCTUnwrap(target["properties"] as? [String: Any], file: file, line: line)
        let region = try XCTUnwrap(targetProperties["region"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(Set(region["required"] as? [String] ?? []), ["x", "y", "width", "height"], file: file, line: line)
        XCTAssertEqual(region["additionalProperties"] as? Bool, false, file: file, line: line)
        XCTAssertEqual(Set(completion["required"] as? [String] ?? []), ["kind"], file: file, line: line)
        XCTAssertEqual(completion["additionalProperties"] as? Bool, false, file: file, line: line)
        XCTAssertNil(properties["actions"], "新调用只暴露目标模式或有序 steps，避免误入另一条候选路径")

        let steps = try XCTUnwrap(properties["steps"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(steps["maxItems"] as? Int, 12, file: file, line: line)
        let step = try XCTUnwrap(steps["items"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(Set(step["required"] as? [String] ?? []), ["page_anchor", "actions", "expectation"], file: file, line: line)
        XCTAssertEqual(step["additionalProperties"] as? Bool, false, file: file, line: line)
        let stepProperties = try XCTUnwrap(step["properties"] as? [String: Any], file: file, line: line)
        let actions = try XCTUnwrap(stepProperties["actions"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(actions["maxItems"] as? Int, 12, file: file, line: line)
        let item = try XCTUnwrap(actions["items"] as? [String: Any], file: file, line: line)
        let actionProperties = try XCTUnwrap(item["properties"] as? [String: Any], file: file, line: line)
        let action = try XCTUnwrap(actionProperties["action"] as? [String: Any], file: file, line: line)
        XCTAssertEqual(Set(action["enum"] as? [String] ?? []), ["tap", "type", "swipe"], file: file, line: line)
        XCTAssertNil(actionProperties["ref"], file: file, line: line)
        XCTAssertNil(actionProperties["x"], file: file, line: line)
        XCTAssertNil(actionProperties["bundle_id"], file: file, line: line)

        XCTAssertNotNil(stepProperties["page_anchor"], file: file, line: line)
        XCTAssertNotNil(stepProperties["expectation"], file: file, line: line)
        XCTAssertEqual((stepProperties["wait_for_stability"] as? [String: Any])?["type"] as? String, "boolean", file: file, line: line)
    }
}

private actor CatalogPairingStore: IOSPhoneControlCredentialStoring {
    func loadPairing() -> Data? { nil }
    func savePairing(_ data: Data) { }
    func deletePairing() { }
}
