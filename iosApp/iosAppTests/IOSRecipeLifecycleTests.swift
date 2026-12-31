import XCTest
import WebKit
import CryptoKit
@preconcurrency import Shared
@testable import iosApp

/// Recipe lifecycle, validation, and tool declarations.
@MainActor
final class IOSRecipeLifecycleTests: IOSRecipeIntegrationTestCase {
    func testPrimitiveCatalogMatchesExecutableRecipeRoutes() {
        for supported in [
            "workspace_file_read",
            "tools_list",
            "skill_validate",
            "ios_shell_execute",
            "mcp_call",
            "provider_config_status",
            "theme_pack_status", "theme_pack_import", "recipe_import", "skill_import",
            "generate_image", "wm_site_memory", "plugins_list", "plugin_validate",
            "device_call", "device_list", "recipes_list", "scripts_list"
        ] {
            XCTAssertNotNil(IOSDynamicToolRegistry.primitiveCatalogEntry(for: supported), supported)
        }

        for rejected in [
            "mcp__unknown__missing",
            "wm_eval",
        ] {
            XCTAssertNil(
                IOSDynamicToolRegistry.primitiveCatalogEntry(for: rejected),
                "\(rejected) must fail validation instead of changing semantics at runtime"
            )
        }
    }

    func testMalformedRecipeReportsFieldInValidationAndImportWithoutWrites() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        let workspace = makeWorkspaceStore(root: root)
        let service = IOSRecipeToolService(
            workspaceStore: workspace,
            recipeStore: store,
            catalog: IOSDynamicToolRegistry.primitiveCatalogEntry,
            refreshRegistry: { nil }
        )
        var object = try XCTUnwrap(JSONSerialization.jsonObject(
            with: listingRecipeJSON(version: "1.0.0")
        ) as? [String: Any])
        object["steps"] = [["id": "list", "tool": "tools_list"]]
        let missingArguments = try JSONSerialization.data(withJSONObject: object)
        object["steps"] = [["id": "list", "tool": "tools_list", "arguments": [:]]]
        object["inputs"] = ["query": ["type": "string"]]
        let wrongInputType = try JSONSerialization.data(withJSONObject: object)
        let before = directorySnapshot(store.recipesDirectory)
        for (data, path) in [(missingArguments, "steps[0].arguments"), (wrongInputType, "inputs.query")] {
            try await seedWorkspaceRecipe(
                workspace: workspace, json: data,
                workspacePath: "/workspace/recipes/invalid/recipe.json"
            )
            let args = #"{"workspace_path":"/workspace/recipes/invalid/recipe.json"}"#
            let result = await service.execute(toolName: "recipe_validate", arguments: args)
            let parsed = try XCTUnwrap(parse(result))
            XCTAssertEqual(parsed["ok"] as? Bool, false, result)
            XCTAssertEqual(parsed["path"] as? String, path, result)
            XCTAssertEqual(parsed["code"] as? String, "invalidManifestJSON", result)
            XCTAssertThrowsError(try service.prepareRecipeImport(arguments: args)) { error in
                XCTAssertEqual((error as? IOSRecipeValidationIssue)?.path, path)
                XCTAssertTrue(error.localizedDescription.contains(path))
            }
            XCTAssertEqual(IOSRecipeValidator.validate(
                data: data, catalog: IOSDynamicToolRegistry.primitiveCatalogEntry
            ).issues.first?.path, path)
        }
        XCTAssertEqual(directorySnapshot(store.recipesDirectory), before)
    }

    func testRecipeLifecycleSeparatesInstalledPackagesFromEnabledCatalog() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        let registry = makeRegistry(store: store)
        let hash = try apply(store: store, json: try listingRecipeJSON(version: "1.0.0"))

        XCTAssertEqual(store.listInstalledRecipes().map(\.package.name), ["catalog_probe"])
        XCTAssertTrue(store.isRecipeEnabled(name: "catalog_probe"))
        let enabledSnapshot = try unwrapSnapshot(await registry.refresh())
        XCTAssertEqual(enabledSnapshot.recipeTools.map(\.toolId), ["recipe__catalog_probe"])

        let disabled = try store.setRecipeEnabled(
            name: "catalog_probe",
            enabled: false,
            expectedHash: hash
        )
        XCTAssertTrue(disabled.changed)
        XCTAssertEqual(store.listInstalledRecipes().map(\.isEnabled), [false])
        let disabledSnapshot = try unwrapSnapshot(await registry.refresh())
        XCTAssertTrue(disabledSnapshot.recipeTools.isEmpty)
        XCTAssertGreaterThan(disabledSnapshot.revision, enabledSnapshot.revision)

        XCTAssertThrowsError(try store.setRecipeEnabled(
            name: "catalog_probe",
            enabled: true,
            expectedHash: "stale"
        ))

        _ = try store.setRecipeEnabled(name: "catalog_probe", enabled: true, expectedHash: hash)
        let reenabledSnapshot = try unwrapSnapshot(await registry.refresh())
        XCTAssertEqual(reenabledSnapshot.recipeTools.map(\.toolId), ["recipe__catalog_probe"])

        _ = try store.deleteRecipe(name: "catalog_probe", expectedHash: hash)
        XCTAssertTrue(store.listInstalledRecipes().isEmpty)
        let deletedSnapshot = try unwrapSnapshot(await registry.refresh())
        XCTAssertTrue(deletedSnapshot.recipeTools.isEmpty)
    }

    func testRecipeLifecycleToolsAreDeclaredWithExpectedRisk() {
        XCTAssertEqual(IOSRecipeToolCatalog.toolNames, [
            "recipes_list", "recipe_validate", "recipe_import",
            "recipe_enable", "recipe_disable", "recipe_delete",
            "scripts_list", "script_read", "script_write", "script_delete",
        ])
        XCTAssertEqual(Set(IOSScriptManifest.declarations.map(\.name)), IOSScriptManifest.managementNames)
        for name in IOSRecipeToolCatalog.toolNames.subtracting(IOSScriptManifest.managementNames) {
            XCTAssertNotNil(ToolKt.iosToolDeclaration(name: name), "missing declaration for \(name)")
        }
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("recipes_list", input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("recipe_validate", input: "{}"), .pure)
        XCTAssertEqual(IOSToolEffectClassMapping.forToolName("recipe_delete", input: "{}"), .sideEffect)
    }


    func testDataManageRecipeCASAndRollback() async throws {
        let root = tempRoot()
        let store = makeStore(root: root)
        let workspace = makeWorkspaceStore(root: root)
        let (_, dao) = makeDatabase(root: root)
        let runtime = makeRuntime(root: root, ledger: IOSAgentRunLedger(dao: dao), workspaceStore: workspace)
        let name = "catalog_probe"
        let base = try apply(store: store, json: try listingRecipeJSON(version: "1.0.0"))
        let path = "/workspace/recipes/catalog_probe/recipe.json"
        try await seedWorkspaceRecipe(workspace: workspace, json: listingRecipeV2JSON(version: "2.0.0"))
        let validation = await runtime.recipeToolService.execute(toolName: "recipe_validate",
            arguments: IOSWorkspaceStore.json(["workspace_path": path]))
        let candidate = try XCTUnwrap(parse(validation)?["candidate_hash"] as? String)
        let args: [String: Any] = ["id": name, "domain": "recipe", "action": "update",
            "values": ["expected_hash": base, "candidate_hash": candidate, "workspace_path": path]]
        var stale = args
        stale["id"] = "different"
        XCTAssertThrowsError(try runtime.recipeToolService.prepareRecipeUpdate(stale))
        let call = makeRecipeToolCall(name: "data_manage", input: IOSWorkspaceStore.json(args))
        let pending = pendingContext(for: call, runId: "update")
        let output = await executeRecipeCall(runtime: runtime, toolCall: call, snapshot: nil, bridge: nil, runId: "update")
        guard case .waitingForApproval(.recipe(let request)) = output, case .recipeImport = request.payload else {
            return XCTFail("Expected the existing recipe candidate approval")
        }
        XCTAssertEqual(try store.readLiveRecipe(name: name).hash, base)
        let prepared = try XCTUnwrap(runtime.takePreparedRecipeImportForApproval(toolCallId: call.toolCallId))
        _ = await runtime.finishRecipeImportApproval(pending: pending, allow: true, prepared: prepared)
        let read = try await runtime.manageRecipe("read", ["id": name], pending)
        XCTAssertEqual(read["hash"] as? String, candidate)
        XCTAssertEqual(read["rollback_hash"] as? String, base)
        let disabled = try await runtime.manageRecipe("disable", ["id": name, "values": ["expected_hash": candidate]], pending)
        XCTAssertEqual(disabled["enabled"] as? Bool, false)
        let rollback = try await runtime.manageRecipe("rollback", ["id": name,
            "values": ["expected_hash": candidate, "rollback_hash": base]], pending)
        XCTAssertEqual(rollback["status"] as? String, "restored")
        XCTAssertEqual(try store.readLiveRecipe(name: name).hash, base)

        let managed = IOSExecutionPolicySnapshot(capabilityPolicies: [:], globalAutoApproveEnabled: true,
            highRiskAutoApproveEnabled: true, execJavaScriptEnabled: false, webSearchEnabled: true)
        let retry = makeRecipeToolCall(name: "data_manage", input: IOSWorkspaceStore.json(args))
        let result = await executeRecipeCall(runtime: runtime, toolCall: retry, snapshot: nil, bridge: nil,
                                             runId: "managed-update", executionPolicy: managed)
        guard case .completed = result else { return XCTFail("Managed recipe update paused") }
        XCTAssertEqual(try store.readLiveRecipe(name: name).hash, candidate)
    }
}
