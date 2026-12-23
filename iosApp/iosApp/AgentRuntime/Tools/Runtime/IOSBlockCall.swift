import Foundation
@preconcurrency import Shared

/// Each task owns an immutable path. Sibling calls never consume each other's depth.
struct IOSBlockCall: Sendable {
    static let maxDepth = 4
    @TaskLocal static var current = IOSBlockCall()
    var path: [String] = []
    var tools: IOSJsSandboxTools?
    var snapshot: IOSDynamicToolCatalogSnapshot?
    var broker: IOSPluginCapabilityBroker?
    var terminal: IOSBlockTerminal?

    struct Stop: LocalizedError {
        let code: String
        var errorDescription: String? { code }
    }

    func entering(_ name: String, host: String = "local") throws -> Self {
        guard IOSDynamicToolRegistry.isDynamicWorkflowToolName(name) || ["exec", "ios_ish_execute"].contains(name)
        else { return self }
        let id = host + "/" + name
        guard !path.contains(id) else { throw Stop(code: "cycle_detected") }
        guard path.count < Self.maxDepth else { throw Stop(code: "depth_exceeded") }
        var next = self
        next.path.append(id)
        return next
    }

    static func checkResult(_ text: String) throws {
        guard let fields = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else { return }
        try checkResult(fields, original: text)
    }

    private static func checkResult(_ fields: [String: Any], original: String) throws {
        let status = fields["status"] as? String ?? ""
        let error = fields["error"] as? [String: Any]
        let code = error?["code"] as? String ?? fields["error_code"] as? String
            ?? fields["code"] as? String ?? fields["error"] as? String ?? ""
        let message = error?["message"] as? String ?? fields["reason"] as? String ?? fields["message"] as? String ?? code
        if fields["may_have_applied"] as? Bool == true ||
            ["pending", "unknown_after_action", "outcome_unknown", "unknown", "running"].contains(status) {
            throw IOSRecipePrimitiveOutcomeUnknownError(outputText: original)
        }
        let blocked = ["denied", "permission_denied", "capability_denied", "approval_denied", "approval_required",
                       "cancelled", "canceled", "timeout", "timed_out", "cycle_detected", "depth_exceeded",
                       "pending_confirmation", "device_denied", "device_timeout", "device_tool_forbidden",
                       "call_cancelled", "call_failed", "egress_authorization_required", "ledger_failed", "forbidden", "unauthorized",
                       "ledger_write_failed", "durability_failure", "unavailable", "disabled", "blocked"]
        if fields["cancelled"] as? Bool == true || fields["denied"] as? Bool == true || fields["fatal"] as? Bool == true || fields["timed_out"] as? Bool == true
            || blocked.contains(status) || blocked.contains(code) || blocked.contains(message) {
            throw Stop(code: message.isEmpty ? status : message)
        }
        if status == "completed", let result = fields["result"] as? [String: Any] {
            try checkResult(result, original: original)
        }
        if fields["ok"] as? Bool == false || status == "failed" || status == "error" ||
            (fields["ok"] == nil && !code.isEmpty) {
            throw IOSRecipeOrdinaryFailure(message: message.isEmpty ? "tool_failed" : message)
        }
    }

    @MainActor
    static func failure(_ code: String) -> String {
        IOSWorkspaceStore.json(["ok": false, "fatal": true, "error_code": code, "reason": code, "status": "denied"])
    }

    @MainActor
    static func scope(name: String, bridge: IosToolExposureBridge?, runner: IosExecNestedToolRunner?,
                      snapshot: IOSDynamicToolCatalogSnapshot?) throws -> Self {
        var next = try current.entering(name)
        next.snapshot = current.snapshot ?? snapshot
        guard next.path.count != current.path.count || name == "plugin_test" else { return next }
        if next.terminal == nil { next.terminal = IOSBlockTerminal() }
        if let broker = next.snapshot?.recipeTools.first(where: { $0.toolId == name })?.capabilityBroker {
            next.broker = broker
        }
        guard let runner, let bridge else { return next }
        let names = Set(bridge.fullToolDeclarations().map(\.name))
            .subtracting(IOSSecretArgumentRedaction.credentialToolNames)
        let parent = next
        let policy = IOSExecutionPolicyContext.snapshot
        let tainted = IOSTaintEgressGate.inheritedTaint
        next.tools = IOSJsSandboxTools(availableToolNames: names.sorted(), hostCall: { tool, args in
            if let failure = parent.terminal?.failure { return failure }
            guard !Task.isCancelled, names.contains(tool) else {
                let denied = failure("unavailable")
                parent.terminal?.failure = denied
                return denied
            }
            if let broker = parent.broker, let reason = broker.authorize(tool: tool, argumentsJSON: args) {
                let denied = failure(reason)
                parent.terminal?.failure = denied
                return denied
            }
            let inherited = tainted || IOSTaintEgressGate.inheritedTaint || parent.terminal?.tainted == true
            let result = await $current.withValue(parent) {
                await IOSExecutionPolicyContext.$snapshot.withValue(IOSExecutionPolicyContext.snapshot ?? policy) {
                    await IOSTaintEgressGate.$inheritedTaint.withValue(inherited) {
                        await IOSTaintEgressGate.$requiresHumanApproval.withValue(inherited && IOSTaintEgressGate.isEgress(toolName: tool, input: args)) {
                            await runner(tool, args)
                        }
                    }
                }
            }
            if IOSTaintEgressGate.isUntrustedSource(tool) { parent.terminal?.tainted = true }
            if let stopped = parent.terminal?.failure { return stopped }
            do { try checkResult(result) }
            catch is IOSRecipeOrdinaryFailure { /* A script may handle a determinate tool error. */ }
            catch { parent.terminal?.failure = result }
            return result
        })
        return next
    }
}

@MainActor
final class IOSBlockTerminal {
    var failure: String?
    var tainted = false
}

extension IOSScriptManifest {
    @MainActor
    func execute(input: String, tools: IOSJsSandboxTools?, jsEnabled: Bool, engine: IOSJsSandboxEngine) async -> String {
        let output = await run(input: input, tools: tools, jsEnabled: jsEnabled, engine: engine)
        guard var fields = ChatToolCallParsing.jsonObject(output) else { return IOSBlockCall.failure("invalid_result") }
        if fields["result"] == nil { fields["result"] = NSNull() }
        if fields["logs"] == nil { fields["logs"] = [] }
        return IOSWorkspaceStore.json(fields)
    }

    @MainActor
    private func run(input: String, tools: IOSJsSandboxTools?, jsEnabled: Bool, engine: IOSJsSandboxEngine) async -> String {
        do {
            try Task.checkCancellation()
            let supplied = try JSONDecoder().decode([String: IOSRecipeJSONValue].self, from: Data(input.utf8))
            let values = try IOSRecipeInputType.normalized(supplied, types: inputs ?? [:])
            let literal = String(decoding: try JSONEncoder().encode(values), as: UTF8.self)
            let output: String
            let logs: [String]
            if runtime == "js" {
                guard jsEnabled else { return IOSBlockCall.failure("disabled") }
                let encoded = String(decoding: try JSONEncoder().encode(literal), as: UTF8.self)
                let code = "(function(inputs){\n\(source)\n})(JSON.parse(\(encoded)))"
                let evaluation = await engine.evaluate(code: code, timeoutMs: 30_000, maxOutputChars: 32_000, tools: tools)
                if let failure = IOSBlockCall.current.terminal?.failure { return failure }
                switch evaluation {
                case .success(let result, let items): output = result; logs = items
                case .failure(let message):
                    if message.contains("tool not available in exec") { return IOSBlockCall.failure("unavailable") }
                    throw IOSRecipeOrdinaryFailure(message: message)
                case .timedOut: return IOSBlockCall.failure("timeout")
                }
            } else {
                #if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
                guard let tools else { return IOSBlockCall.failure("unavailable") }
                let quoted = literal.replacingOccurrences(of: "'", with: "'\\''")
                let command = "export AMBER_INPUTS='\(quoted)'\n" + source
                guard let text = await tools.hostCall("ios_ish_execute", IOSWorkspaceStore.json(["command": command])),
                      let result = ChatToolCallParsing.jsonObject(text) else { return IOSBlockCall.failure("unavailable") }
                guard result["ok"] as? Bool == true else { return text }
                output = result["stdout"] as? String ?? ""
                logs = (result["stderr"] as? String ?? "").components(separatedBy: .newlines).filter { !$0.isEmpty }
                #else
                return IOSBlockCall.failure("unavailable")
                #endif
            }
            try Task.checkCancellation()
            guard output.count <= 32_000 else { throw IOSRecipeOrdinaryFailure(message: "output_too_large") }
            let value = (try? JSONSerialization.jsonObject(with: Data(output.utf8), options: .fragmentsAllowed)) ?? output
            return IOSWorkspaceStore.json(["ok": true, "result": value, "logs": logs])
        } catch is CancellationError {
            return IOSBlockCall.failure("cancelled")
        } catch {
            let reason: String
            if case IOSRecipeRunError.inputInvalid(let message) = error { reason = message }
            else { reason = error.localizedDescription }
            return IOSWorkspaceStore.json(["ok": false, "result": NSNull(), "logs": [], "error": reason])
        }
    }
}
