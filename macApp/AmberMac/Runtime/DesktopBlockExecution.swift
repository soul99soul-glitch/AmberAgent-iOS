#if !AMBER_MAC_PREVIEW && canImport(Shared)
import Foundation
@preconcurrency import Shared

extension DesktopAgentExecutor {
    @MainActor var currentDeclarations: [DesktopToolDeclaration] {
        guard let plugins, declarations.contains(where: { $0.name == "plugin_import" }) else { return declarations }
        let enabled = plugins.isCoreEnabled(.recipes) ? blocks?.declarations ?? [] : []
        return declarations.filter { !$0.name.hasPrefix("plugin__") && !DesktopToolRegistry.isBlockTool($0.name) }
            + plugins.activeToolDeclarations + enabled
    }

    @MainActor func refreshToolCatalog() throws {
        let json = try DesktopAgentProvider.schemaJSON(currentDeclarations)
        let tools = try DesktopProviderBridge.shared.declarations(json: json)
        exposure.replaceFullCatalog(tools: tools, recipeSearchInfo: [:])
    }

    @MainActor func visibleCatalog(full: Bool = false) -> [DesktopObservabilityCatalogEntry] {
        let visible = Set(exposure.visibleTools().map(\.name))
        return currentDeclarations.filter { (full || visible.contains($0.name)) && permitsNested($0.name) }.map { decl in
            // device_call can carry live device descriptions. Expose only its static schema.
            let metadata = decl.name == CrossDeviceToolNames.deviceCall
                ? DesktopToolRegistry.declarations.first(where: { $0.name == decl.name }) ?? decl : decl
            let source = decl.name.hasPrefix("plugin__") ? "plugin" : decl.name.hasPrefix("recipe__") ? "recipe"
                : decl.name.hasPrefix("script__") ? "script" : (decl.name.hasPrefix("mcp_") ? "mcp" : "builtin")
            return DesktopObservabilityCatalogEntry(name: decl.name, description: metadata.description,
                parametersJSON: metadata.parametersJSON, needsApproval: metadata.needsApproval, source: source)
        }
    }

    @MainActor func executeNested(_ name: String, arguments argumentsJSON: String) async throws -> String {
        await tasks.waitForHandoff(runID)
        try Task.checkCancellation()
        if let scoped = backgroundExecutor { return try await scoped.executeNested(name, arguments: argumentsJSON) }
        guard autonomous == nil, !DesktopReplyTools.declarations.contains(where: { $0.name == name }),
              (name == "tool_search" || currentDeclarations.contains(where: { $0.name == name })), permitsNested(name) else {
            throw DesktopBlockFailure("本次任务不能调用工具 \(name)。")
        }
        try checkBlockAccess(name: name)
        if !exposure.fullToolDeclarations().contains(where: { $0.name == name }) { try refreshToolCatalog() }
        exposure.exposeToolNames(names: [name])
        let message = try DesktopProviderBridge.shared.toolInvocation(callId: UUID().uuidString, name: name, arguments: argumentsJSON)
        guard let tool = message.parts.compactMap({ $0 as? UIMessagePart.Tool }).first else {
            throw DesktopRuntimeError.message("无法构造Recipe工具调用。")
        }
        let invocation = try DesktopJSON.decode([DesktopMessage].self,
            from: DesktopProviderBridge.shared.projectMessages(messages: [DesktopEngineTranscript.history(message)])).first?.canonicalJSON
        let ledger = DesktopEngineLedger(tasks: tasks, runID: runID)
        let pluginEffect = plugins?.toolEffect(for: name)
        let mcpEffect = name == "mcp_call_tool" ? mcp.effect(forCall: tool.input) : nil
        let prepared = await ledger.recordToolCallPrepared(runId: runID.uuidString, toolCallId: tool.toolCallId,
            toolName: tool.toolName, argsDigest: chatInputDigest(for: tool.input),
            effectClass: DesktopToolRegistry.effectClass(
                for: name, arguments: tool.input,
                pluginEffect: pluginEffect.map { val in { _ in val } },
                mcpEffect: mcpEffect
            ))
        guard case .ready = prepared else { throw DesktopBlockFailure("无法保存工具调用或已经执行，未再次派发。", kind: .durability) }
        let callID = tool.toolCallId
        do {
            let record = try await tasks.journal.change(runID) {
                guard let index = $0.transactions.firstIndex(where: { $0.id == callID }) else {
                    throw DesktopBlockFailure("缺少工具记录。", kind: .durability)
                }
                $0.transactions[index].canonicalInvocation = invocation
            }
            tasks.publish(record)
        } catch {
            throw DesktopBlockFailure("工具调用无法保存。", kind: .durability)
        }
        return try await executeBatch(messages: [message], ledger: ledger, name: name)
    }

    @MainActor private func executeBatch(messages: sending [UIMessage], ledger: DesktopEngineLedger,
        name: String) async throws -> String {
        try Task.checkCancellation()
        let engine = IOSAgentToolEngine(provider: DesktopEngineTransport(), executors: [name: self],
            ledger: ledger, ledgerRunId: runID.uuidString)
        let result = await engine.executePreExistingToolsOnly(messages: messages)
        if result.toolOutcomeUnknown != nil {
            throw DesktopBlockFailure("工具结果未知，已停止，不会自动重放。", kind: .unknown)
        }
        if result.durabilityFailureMessage != nil {
            throw DesktopBlockFailure("工具账本写入失败，已停止。", kind: .durability)
        }
        if let approval = result.pendingApproval {
            _ = await tasks.awaitDecision(runID: runID, toolID: approval.toolCallId)
            if Task.isCancelled, tasks.records.first(where: { $0.id == runID })?.approval?.id == approval.toolCallId {
                _ = await tasks.decide(runID: runID, toolID: approval.toolCallId, allow: false)?.value
            }
            try Task.checkCancellation()
            guard tasks.decision(runID: runID, toolID: approval.toolCallId) != nil else { throw CancellationError() }
            return try await executeBatch(messages: result.messages, ledger: ledger, name: name)
        }
        try Task.checkCancellation()
        guard let tool = result.messages.flatMap(\.parts).compactMap({ $0 as? UIMessagePart.Tool }).last,
              !tool.output.isEmpty else {
            throw DesktopBlockFailure("工具未返回可确认的结果。", kind: .unknown)
        }
        let output = tool.output.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
        guard let transaction = tasks.records.first(where: { $0.id == runID })?.transactions.first(where: { $0.id == tool.toolCallId }),
              transaction.state == "finished" else {
            throw DesktopBlockFailure("工具账本没有确认完成。", kind: .durability)
        }
        if transaction.outcome == "denied", !DesktopBlockStack.frames.isEmpty || remoteAuthorization != nil {
            throw DesktopBlockFailure(output)
        }
        return output
    }

    // JSCore and the Unix socket resume on fresh tasks. Capture the caller's immutable
    // path here so a callback cannot start over with an empty stack.
    var pluginHostCall: DesktopPluginHostCall {
        let frames = DesktopBlockStack.frames
        return { [weak self] name, arguments in
            guard let self else { throw CancellationError() }
            let output = try await DesktopBlockStack.$frames.withValue(frames) {
                try await self.executeNested(name, arguments: arguments)
            }
            if let fields = try? DesktopJSON.decode([String: DesktopRecipeJSONValue].self, from: output) {
                try DesktopBlockFailure.checkResult(fields, tool: name, message: String(output.prefix(500)))
            }
            return output
        }
    }
}

@MainActor extension DesktopAgentExecutor {
    func isIsolatedWrapper(_ name: String) -> Bool {
        name.hasPrefix("recipe__") || (name.hasPrefix("script__")
            && blocks?.scripts.scripts.first(where: { "script__" + $0.name == name })?.runtime == "js")
    }

    private func version(_ name: String) throws -> String? {
        if name.hasPrefix("recipe__"), let blocks {
            return DesktopBlockStack.hash(try blocks.recipe(String(name.dropFirst(8))).json)
        }
        if name.hasPrefix("script__"), let blocks {
            return try blocks.scripts.script(named: String(name.dropFirst(8))).hash
        }
        if let parsed = DesktopPluginStore.parseQualifiedToolName(name) {
            guard let plugin = plugins?.plugins.first(where: { $0.id == parsed.pluginID && $0.enabled }) else {
                throw DesktopBlockFailure("插件已停用。")
            }
            return plugin.packageHash
        }
        return nil
    }

    func blockPath(name: String, callID: String) throws -> [DesktopBlockStack.Frame] {
        let path: [DesktopBlockStack.Frame]
        if name.hasPrefix("plugin__") || name.hasPrefix("recipe__") || name.hasPrefix("script__")
            || ["terminal_exec", "exec", "plugin_test"].contains(name) {
            path = try DesktopBlockStack.adding(name, hash: version(name))
        } else {
            path = DesktopBlockStack.frames
        }
        if let pending = pendingBlockVersions.removeValue(forKey: callID), pending != path {
            throw DesktopBlockFailure("审批期间积木版本发生变化，未执行。")
        }
        return path
    }

    func checkBlockAccess(name: String) throws {
        let path = DesktopBlockStack.frames
        if let remoteAuthorization {
            guard remoteAuthorization(), !DesktopCrossDevicePhase2ToolNames.isCrossDeviceTool(name),
                  !["terminal_exec", "exec", "script_write", "script_delete", "script_read", "plugin_read",
                    "plugin_install", "plugin_import", "plugin_test", "plugin_trigger_control",
                    "plugin_enable", "plugin_disable", "plugin_delete"].contains(name) else {
                throw DesktopBlockFailure("跨端调用权限不足。")
            }
            if name.hasPrefix("recipe__") || name.hasPrefix("script__") {
                guard blocks?.remoteName(name) == name else { throw DesktopBlockFailure("未允许跨端运行此积木。") }
            }
        }
        for (index, frame) in path.enumerated() {
            if DesktopToolRegistry.isBlockTool(frame.name), plugins?.isCoreEnabled(.recipes) != true {
                throw DesktopBlockFailure("Recipe 核心插件已停用。")
            }
            if let hash = frame.hash, try version(frame.name) != hash {
                throw DesktopBlockFailure("积木版本发生变化，未执行。")
            }
            // Direct plugin calls have already passed the sandbox's path and grant checks.
            // An indirect Recipe must not turn a narrow file grant into arbitrary workspace access.
            guard index + 1 < path.count, let parsed = DesktopPluginStore.parseQualifiedToolName(frame.name) else { continue }
            let tool = plugins?.runtimeHosts[parsed.pluginID]?.dynamicTools[parsed.toolName]?.manifest
                ?? plugins?.plugins.first { $0.id == parsed.pluginID }?.manifest.tools.first { $0.name == parsed.toolName }
            guard tool?.hostTools.contains(name) == true,
                  name.hasPrefix("recipe__") || ["tool_search", "tools_list", "get_time_info", "plugins_list", "plugin_sdk"].contains(name) else {
                throw DesktopBlockFailure("插件没有授权此 Recipe 步骤。")
            }
        }
    }

    func executeBlock(_ name: String, arguments: String) async throws -> String {
        guard let blocks, let plugins, plugins.isCoreEnabled(.recipes) else {
            throw DesktopBlockFailure("本次任务未启用积木。")
        }
        if name == "recipes_list" { return try blocks.listRecipes() }
        if name.hasPrefix("recipe__") {
            let inputs = try DesktopJSON.decode([String: DesktopRecipeJSONValue].self, from: arguments)
            let outerRecipe = DesktopBlockStack.frames.filter { $0.name.hasPrefix("recipe__") }.count <= 1
            let result = await blocks.recipes.run(name: String(name.dropFirst(8)), inputs: inputs, progress: { steps in
                if outerRecipe { self.tasks.updateRecipeProgress(self.runID, steps: steps) }
            }) { [self] tool, json in
                try await executeNested(tool, arguments: json)
            }
            if let failure = result.failure { throw failure }
            return try DesktopJSON.encode(result.jsonValue)
        }
        if name.hasPrefix("script__") {
            let directory = try await files.commandDirectory(conversationID: owner)
            let script = try blocks.scripts.script(named: String(name.dropFirst(8)))
            guard script.hash == DesktopBlockStack.frames.last?.hash else { throw DesktopBlockFailure("脚本版本已变化。") }
            if script.runtime == "js" {
                return try await plugins.executeJavaScript(code: script.code, hostTools: [], timeoutMs: 10_000,
                    workspaceDirectory: directory, runID: runID.uuidString.lowercased(), catalog: visibleCatalog(full: true),
                    inputsJSON: arguments, hostCall: pluginHostCall)
            }
            let command = try await DesktopCommandRunner.run(script.code, directory: directory,
                inputsJSON: arguments, hostCall: pluginHostCall)
            if command.cancelled { throw CancellationError() }
            guard !command.timedOut else { throw DesktopBlockFailure("脚本执行超时。", kind: .unknown) }
            let text = command.output.trimmingCharacters(in: .whitespacesAndNewlines)
            // Accept a complete JSON document, or log lines followed by one JSON result.
            var result = try? DesktopJSON.decode(DesktopRecipeJSONValue.self, from: text)
            var logs: [DesktopRecipeJSONValue] = []
            if result == nil, let split = text.lastIndex(of: "\n"),
               let last = try? DesktopJSON.decode(DesktopRecipeJSONValue.self, from: String(text[text.index(after: split)...])) {
                result = last
                logs = text[..<split].split(separator: "\n").map { .string(String($0)) }
            }
            return try DesktopJSON.encode(DesktopRecipeJSONValue.object([
                "ok": .bool(command.exitCode == 0 && !command.truncated), "result": result ?? .string(text), "logs": .array(logs),
                "exit_code": .number(Double(command.exitCode)), "truncated": .bool(command.truncated)
            ]))
        }
        let output = try blocks.scripts.executeManagement(name: name, argumentsJSON: arguments)
        if name != "script_read" { try refreshToolCatalog() }
        return output
    }
}

extension DesktopAgentProvider {
    /// A mailbox call owns a private workspace and journal. It never borrows the selected chat.
    func runRemoteBlock(_ requested: String, inputs: String, callID: String,
        authorized: @escaping @MainActor @Sendable () -> Bool) async throws -> String? {
        guard authorized(), let blocks, let name = blocks.remoteName(requested) else { return nil }
        let owner = UUID()
        let context = DesktopRunContext(conversationID: owner, toolsEnabled: true,
            approvalPolicy: tasks.delegatedPolicy(for: owner), isDeviceToolTask: true)
        var pending: Task<String, Error>?
        let id = try await tasks.begin(conversationID: owner, title: "执行跨端任务", route: .call(callID), cancel: { pending?.cancel() })
        do {
            try Task.checkCancellation()
            let executor = try standaloneExecutor(id: id, context: context)
            executor.remoteAuthorization = authorized
            let operation = Task { try await executor.executeNested(name, arguments: inputs) }
            pending = operation
            let result = try await withTaskCancellationHandler {
                try await operation.value
            } onCancel: { operation.cancel() }
            guard authorized() else { throw CancellationError() }
            let object = try DesktopJSON.decode([String: DesktopRecipeJSONValue].self, from: result)
            await tasks.finish(id, status: object["ok"] == .bool(true) ? .completed : .failed)
            return result
        } catch {
            let unknown = (error as? DesktopBlockFailure)?.kind == .unknown ||
                tasks.records.first(where: { $0.id == id })?.transactions.contains { ["started", "outcome_unknown"].contains($0.state) } == true
            await tasks.finish(id, status: unknown ? .outcomeUnknown : error is CancellationError ? .cancelled : .failed,
                error: error.localizedDescription)
            throw error
        }
    }
}
#endif
