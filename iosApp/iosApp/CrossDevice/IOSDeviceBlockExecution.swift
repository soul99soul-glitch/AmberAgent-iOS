import Foundation

@MainActor
extension IOSDeviceToolExecutor {
    func executeMiniApp(_ call: IOSDeviceCallItem, repository: IOSMiniAppRepository, requester: String,
                        policy: IOSMiniAppBridgePolicy, global: Bool, highRisk: Bool) -> String {
        guard consentStore.miniApps, policy.miniAppEnabled, !requester.isEmpty,
              Self.supportedTools.contains(call.tool), IOSMiniAppTools.names.contains(call.tool),
              call.args["view"]?.stringValue != "source",
              IOSMiniAppTools.reads.contains(call.tool) || IOSToolApprovalPolicyResolver.shouldAutoApprove(
                tier: IOSToolApprovalPolicyResolver.tier(forToolName: call.tool), capabilityPolicy: nil,
                globalAutoApprove: global, highRiskAutoApprove: highRisk
              ) else { return IOSBlockCall.failure("denied") }
        return repository.performTool(call.tool, input: IOSWorkspaceStore.json(call.args.mapValues(\.jsonAny)),
                                      owner: "device:" + requester, policy: policy, allowBinding: false)
    }

    /// The mailbox is the principal. Its only leaves are device capabilities
    /// that the destination consent store grants at the instant of each call.
    func runDeviceBlock(_ call: IOSDeviceCallItem, registry: IOSDynamicToolRegistry) async -> String {
        guard consentStore.blocks, call.tool == "block_run", call.requesterDeviceId?.isEmpty == false,
              Set(call.args.keys).isSubset(of: ["name", "inputs", "depth"]), let name = call.args["name"]?.stringValue,
              case .object(let fields) = call.args["inputs"] else { return IOSBlockCall.failure("denied") }
        guard case .int(let depth) = call.args["depth"] ?? .int(1), (1...Int64(IOSBlockCall.maxDepth)).contains(depth)
        else { return IOSBlockCall.failure("depth_exceeded") }
        guard let snapshot = await registry.refresh() else { return IOSBlockCall.failure("denied") }
        let matches = snapshot.recipeTools.filter {
            $0.pluginId == nil && ($0.toolId == name || $0.recipeName == name)
        }
        guard matches.count == 1, let descriptor = matches.first else { return IOSBlockCall.failure("unavailable") }
        let input = IOSWorkspaceStore.json(fields.mapValues(\.jsonAny))
        // The destination's entering() adds the current frame. Remote names are unknown.
        var scope = IOSBlockCall(path: Array(repeating: "remote", count: Int(depth) - 1))
        scope.snapshot = snapshot
        scope.terminal = IOSBlockTerminal()
        return await executeDeviceBlock(descriptor, input: input, request: call, parent: scope)
    }

    private func executeDeviceBlock(_ descriptor: IOSDynamicRecipeToolDescriptor, input: String,
                                    request: IOSDeviceCallItem, parent: IOSBlockCall) async -> String {
        guard consentStore.blocks, !Task.isCancelled,
              request.deadlineAt <= 0 || Int64(Date().timeIntervalSince1970 * 1000) < request.deadlineAt,
              let snapshot = parent.snapshot,
              let inputs = try? JSONDecoder().decode([String: IOSRecipeJSONValue].self, from: Data(input.utf8)) else {
            return IOSBlockCall.failure("denied")
        }
        let path: IOSBlockCall
        do { path = try parent.entering(descriptor.toolId) }
        catch { return IOSBlockCall.failure(error.localizedDescription) }
        let exported = snapshot.recipeTools.filter { descriptor in
            guard descriptor.pluginId == nil else { return false }
            switch descriptor.implementation {
            case .recipe(let manifest): return manifest.allow_remote == true
            case .script(let script): return script.allow_remote == true && script.runtime == "js"
            default: return false
            }
        }
        guard exported.contains(where: { $0.toolId == descriptor.toolId }) else { return IOSBlockCall.failure("denied") }
        let allowed = Self.supportedTools.subtracting(["block_run"]).union(exported.map(\.toolId))
        let tools = IOSJsSandboxTools(availableToolNames: allowed.sorted(), hostCall: { [weak self] tool, args in
            if let stopped = path.terminal?.failure { return stopped }
            guard let self, self.consentStore.blocks, !Task.isCancelled, allowed.contains(tool),
                  let fields = ChatToolCallParsing.jsonObject(args) else { return IOSBlockCall.failure("denied") }
            let result: String
            if let nested = exported.first(where: { $0.toolId == tool }) {
                result = await self.executeDeviceBlock(nested, input: args, request: request, parent: path)
            } else {
                let child = IOSDeviceCallItem(callId: request.callId, tool: tool,
                    args: fields.mapValues(IOSDeviceToolJSONValue.from(jsonObject:)),
                    deadlineAt: request.deadlineAt, requesterDeviceId: request.requesterDeviceId)
                let payload = await self.execute(child)
                if payload.status == "ok", let object = payload.result.jsonAny as? [String: Any] {
                    result = IOSWorkspaceStore.json(object)
                } else { result = IOSBlockCall.failure(payload.status) }
            }
            do { try IOSBlockCall.checkResult(result) }
            catch is IOSRecipeOrdinaryFailure { }
            catch { path.terminal?.failure = result }
            return result
        })
        return await IOSBlockCall.$current.withValue(path) {
            switch descriptor.implementation {
            case .script(let script):
                return await script.execute(input: input, tools: tools,
                    jsEnabled: UserDefaults.standard.bool(forKey: IOSExecutionPreferenceKeys.execJavaScriptEnabled),
                    engine: IOSJsSandboxEngine())
            case .recipe(let manifest):
                let runner = IOSRecipeRunner(manifest: manifest, artifactId: descriptor.toolId,
                    catalog: { allowed.contains($0) ? .init(exists: true, minVersion: nil, effectClass: .sideEffect) : nil },
                    executePrimitive: { name, args in await tools.hostCall(name, args) ?? IOSBlockCall.failure("denied") },
                    ledger: nil, runId: request.callId)
                let outcome = await runner.run(inputs: inputs)
                if let failure = path.terminal?.failure { return failure }
                switch outcome {
                case .failed: return runner.structuredErrorJSON(for: outcome) ?? IOSBlockCall.failure("denied")
                case .partial(let outputs, let steps, let skipped, let errors):
                    return ChatRecipeExecution.resultJSON(outputs: outputs, completedSteps: steps, skipped: skipped, errors: errors)
                case .succeeded(let outputs, let steps):
                    return ChatRecipeExecution.resultJSON(outputs: outputs, completedSteps: steps)
                }
            default: return IOSBlockCall.failure("denied")
            }
        }
    }
}
