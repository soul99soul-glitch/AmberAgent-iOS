import Foundation

// MARK: - IOSRecipeRunner
//
// Immutable plans run sequentially under the caller's executor, timeout and
// ledger. Only a confirmed ordinary failure can opt into continuing.

// MARK: - Plan

/// One immutable, resolved step of an execution plan.
struct IOSRecipePlanStep: Equatable, Sendable {
    let id: String
    let tool: String
    /// Tool version from the catalog entry (informational; reserved for
    /// lease attribution once a versioned tool catalog exists, §9.5).
    let toolVersion: String?
    let arguments: [String: IOSRecipeValue]
    let timeoutSeconds: Int
    let when: IOSRecipeJSONValue?
    let continueOnError: Bool
    let effectClass: IOSToolEffectClass
}

/// Immutable execution plan (§10.3.1): resolved once per call from the
/// manifest version + inputs + current catalog.
struct IOSRecipeExecutionPlan: Equatable, Sendable {
    let recipeName: String
    let recipeVersion: String
    let steps: [IOSRecipePlanStep]
    let inputs: [String: IOSRecipeJSONValue]
    let outputs: [String: IOSRecipeBinding]
    /// Conservative upper bound of all steps (I-10, §10.3.7).
    let permissionEnvelope: IOSToolEffectClass
}

// MARK: - Errors and outcome

enum IOSRecipeRunError: Error, Equatable, Sendable {
    case planInvalid([IOSRecipeValidationIssue])
    case inputInvalid(message: String)
    case argumentBinding(stepId: String, key: String, reason: String)
    case stepFailed(stepId: String, tool: String, message: String)
    case stepTimeout(stepId: String, tool: String, timeoutSeconds: Int)
    case outputResolution(outputName: String, reason: String)
}

struct IOSRecipeToolTerminalPersistenceError: Error, Sendable {}

/// A primitive side effect was dispatched, but its terminal result is
/// unknowable. Production recipe orchestration must stop and surface
/// reconciliation instead of collapsing this into an ordinary step failure.
struct IOSRecipePrimitiveOutcomeUnknownError: Error, Sendable {
    let outputText: String
}

struct IOSRecipeOrdinaryFailure: LocalizedError, Sendable {
    let message: String
    var errorDescription: String? { message }
}

enum IOSRecipeRunOutcome: Equatable {
    case partial(outputs: [String: IOSRecipeJSONValue], completedSteps: [String], skipped: [String], errors: [String: String])
    /// All steps completed and every output binding resolved.
    case succeeded(outputs: [String: IOSRecipeJSONValue], completedSteps: [String])
    /// `failedStep` is nil only when the run stopped before any step executed
    /// (plan/input validation) or during output resolution after the last
    /// step; `completedSteps` is the list of steps that ran to completion
    /// (the completed side effects, §10.3.6).
    case failed(failedStep: String?, error: IOSRecipeRunError, completedSteps: [String])
}

// MARK: - Runner

struct IOSRecipeRunner: Sendable {
    let manifest: IOSRecipeManifest
    let artifactId: String
    let catalog: IOSRecipeCatalogLookup
    /// `(toolId, argsJSON) async throws -> output JSON text`. Throws = step
    /// failure; a returned string is the step's raw output JSON (which later
    /// steps may bind into). `@MainActor`: production wiring runs the step
    /// through `ChatToolRuntime`'s per-tool dispatch (MainActor); the
    /// isolated closure type lets that wiring capture the runtime directly
    /// (the same pattern the runtime's own executor closures use).
    let executePrimitive: @MainActor @Sendable (String, String) async throws -> String
    /// Real ledger interface (production: `IOSAgentRunLedger`); nil skips
    /// ledger writes (used by the store-level tests only).
    let ledger: (any IOSAgentRunLedgering)?
    /// The agent run this recipe execution belongs to (ledger owner).
    let runId: String

    init(
        manifest: IOSRecipeManifest,
        artifactId: String,
        catalog: @escaping IOSRecipeCatalogLookup,
        executePrimitive: @escaping @MainActor @Sendable (String, String) async throws -> String,
        ledger: (any IOSAgentRunLedgering)?,
        runId: String
    ) {
        self.manifest = manifest
        self.artifactId = artifactId
        self.catalog = catalog
        self.executePrimitive = executePrimitive
        self.ledger = ledger
        self.runId = runId
    }

    // MARK: Plan resolution

    /// Resolves and validates the immutable plan for one call (§10.3.1-2).
    /// Throws `IOSRecipeRunError.planInvalid` for manifest/catalog problems
    /// and `.inputInvalid` when the provided inputs violate the declared
    /// input schema (missing, extra or wrong-typed values).
    func resolvePlan(inputs: [String: IOSRecipeJSONValue]) throws -> IOSRecipeExecutionPlan {
        let validation = IOSRecipeValidator.validate(manifest: manifest, catalog: catalog)
        guard validation.isValid, let envelope = validation.permissionEnvelope else {
            throw IOSRecipeRunError.planInvalid(validation.issues)
        }
        let normalized = try IOSRecipeInputType.normalized(inputs, types: manifest.inputs)

        let steps = manifest.steps.map { step -> IOSRecipePlanStep in
            let tool = step.tool.trimmingCharacters(in: .whitespacesAndNewlines)
            // Validator guarantees the catalog entry exists and the tool has
            // no surrounding whitespace; fail-closed `.sideEffect` default for
            // a (unreachable) missing entry, matching the ledger classifier.
            let entry = catalog(tool)
            return IOSRecipePlanStep(
                id: step.id,
                tool: tool,
                toolVersion: entry?.minVersion,
                arguments: step.arguments,
                timeoutSeconds: step.timeoutSeconds ?? IOSRecipeLimits.defaultStepTimeoutSeconds,
                when: step.when, continueOnError: step.onError == "continue",
                effectClass: entry?.effectClass ?? .sideEffect
            )
        }
        var outputs: [String: IOSRecipeBinding] = [:]
        for (name, value) in manifest.outputs {
            if case .binding(let binding) = value {
                outputs[name] = binding
            }
        }
        return IOSRecipeExecutionPlan(
            recipeName: manifest.name,
            recipeVersion: manifest.version,
            steps: steps,
            inputs: normalized,
            outputs: outputs,
            permissionEnvelope: envelope
        )
    }

    // MARK: Execution

    /// Runs the recipe with the given inputs and returns the outcome. Never
    /// throws: all failure modes are reported in `IOSRecipeRunOutcome.failed`.
    /// This is the linear no-approval case; the production route drives the
    /// SAME per-step machinery (`runStep`) so a mutation step can pause the
    /// whole recipe call for approval without duplicating execution logic.
    func run(inputs: [String: IOSRecipeJSONValue]) async -> IOSRecipeRunOutcome {
        let executionId = "recipe-\(UUID().uuidString)"
        let plan: IOSRecipeExecutionPlan
        do {
            plan = try resolvePlan(inputs: inputs)
        } catch let error as IOSRecipeRunError {
            return .failed(failedStep: nil, error: error, completedSteps: [])
        } catch {
            return .failed(
                failedStep: nil,
                error: .inputInvalid(message: "无法解析执行计划：\(error.localizedDescription)"),
                completedSteps: []
            )
        }

        var stepOutputs: [String: String] = [:]
        var completedSteps: [String] = []

        var skipped: [String] = []
        var errors: [String: String] = [:]
        for step in plan.steps {
            do {
                try Task.checkCancellation()
                if let condition = step.when, try !IOSRecipeBindings(inputs: plan.inputs, steps: stepOutputs).matches(condition) {
                    stepOutputs[step.id] = "null"
                    skipped.append(step.id)
                    continue
                }
                let output = try await runStep(
                    plan: plan, step: step, executionId: executionId,
                    inputs: plan.inputs, stepOutputs: stepOutputs
                )
                stepOutputs[step.id] = output
                completedSteps.append(step.id)
            } catch let error as IOSRecipeOrdinaryFailure where step.continueOnError && !Task.isCancelled {
                errors[step.id] = error.message
                stepOutputs[step.id] = "null"
            } catch let error as IOSRecipeRunError {
                return .failed(failedStep: step.id, error: error, completedSteps: completedSteps)
            } catch {
                let runError = IOSRecipeRunError.stepFailed(
                    stepId: step.id, tool: step.tool, message: error.localizedDescription
                )
                return .failed(failedStep: step.id, error: runError, completedSteps: completedSteps)
            }
        }

        do {
            try Task.checkCancellation()
            let outputs = try resolveOutputs(plan: plan, stepOutputs: stepOutputs)
            if !errors.isEmpty || !skipped.isEmpty {
                return .partial(outputs: outputs, completedSteps: completedSteps, skipped: skipped, errors: errors)
            }
            return .succeeded(outputs: outputs, completedSteps: completedSteps)
        } catch let error as IOSRecipeRunError {
            return .failed(failedStep: nil, error: error, completedSteps: completedSteps)
        } catch {
            let runError = IOSRecipeRunError.outputResolution(
                outputName: "", reason: error.localizedDescription
            )
            return .failed(failedStep: nil, error: runError, completedSteps: completedSteps)
        }
    }

    /// Resolves one step's arguments into canonical JSON WITHOUT executing —
    /// the production route uses it before the approval gate so the approval
    /// card can show exactly what the step will call with; `runStep` calls
    /// the same resolution again (deterministic, so no divergence).
    func resolveArguments(
        step: IOSRecipePlanStep,
        inputs: [String: IOSRecipeJSONValue],
        stepOutputs: [String: String]
    ) throws -> String {
        var resolvedArguments: [String: IOSRecipeJSONValue] = [:]
        for (key, value) in step.arguments {
            if manifest.isV2 {
                do { resolvedArguments[key] = try IOSRecipeBindings(inputs: inputs, steps: stepOutputs).resolve(value.json) }
                catch { throw IOSRecipeRunError.argumentBinding(stepId: step.id, key: key, reason: error.localizedDescription) }
                continue
            }
            switch value {
            case .literal(let literal):
                resolvedArguments[key] = literal
            case .binding(let binding):
                resolvedArguments[key] = try resolve(
                    binding, stepId: step.id, key: key, inputs: inputs, stepOutputs: stepOutputs
                )
            }
        }
        return try Self.canonicalArgumentsJSON(resolvedArguments)
    }

    /// Resolves + executes ONE step of a resolved plan. Shared by `run()` and
    /// the resumable production loop (ChatToolRuntime's `recipe__*` route): a
    /// mutation step can be paused for approval between `runStep` calls, and
    /// each `runStep` invocation is an independent, W1-paired ledger
    /// Started/Finished unit under `recipe-<executionId>-<step.id>`.
    ///
    /// Throws `IOSRecipeRunError` on ANY failure; the Finished(failed) ledger
    /// record is written here (same codes as the pre-refactor `run()`), so a
    /// caller translating the throw into an outcome must NOT write the ledger
    /// again. A successful return is the step's raw output JSON, which later
    /// steps may bind into.
    func runStep(
        plan: IOSRecipeExecutionPlan,
        step: IOSRecipePlanStep,
        executionId: String,
        inputs: [String: IOSRecipeJSONValue],
        stepOutputs: [String: String]
    ) async throws -> String {
        let toolCallId = "recipe-\(executionId)-\(step.id)"

        // Resolve this step's arguments strictly: literals pass through,
        // bindings resolve against call inputs / earlier step outputs.
        let argsJSON: String
        do {
            argsJSON = try resolveArguments(step: step, inputs: inputs, stepOutputs: stepOutputs)
        } catch let error as IOSRecipeRunError {
            await recordFinished(
                plan: plan, executionId: executionId, toolCallId: toolCallId, step: step,
                outcome: "failed", outcomeKind: "error", errorCode: "argument_binding",
            )
            throw error
        } catch {
            let runError = IOSRecipeRunError.argumentBinding(
                stepId: step.id, key: "", reason: error.localizedDescription
            )
            await recordFinished(
                plan: plan, executionId: executionId, toolCallId: toolCallId, step: step,
                outcome: "failed", outcomeKind: "error", errorCode: "argument_binding",
            )
            throw runError
        }

        // W1 durable boundary: record Started before the primitive runs.
        // A failed Started write fails the step closed (no side effect
        // without a durable trace), mirroring IOSAgentToolEngine.
        if let ledger {
            let didStart = await ledger.recordToolCallStarted(
                runId: runId,
                toolCallId: toolCallId,
                toolName: step.tool,
                argsDigest: chatInputDigest(for: argsJSON),
                effectClass: step.effectClass
            )
            guard didStart else {
                let runError = IOSRecipeRunError.stepFailed(
                    stepId: step.id, tool: step.tool, message: "ledger started write failed"
                )
                await recordFinished(
                    plan: plan, executionId: executionId, toolCallId: toolCallId, step: step,
                    outcome: "failed", outcomeKind: "error", errorCode: "ledger_write_failed",
                )
                throw runError
            }
        }

        let output: String
        do {
            try Task.checkCancellation()
            let text = try await executeStepWithTimeout(step, argsJSON: argsJSON)
            try Task.checkCancellation()
            try IOSBlockCall.checkResult(text)
            output = text
        } catch let error as IOSRecipePrimitiveOutcomeUnknownError {
            let didFinish = await recordOutcomeUnknown(
                toolCallId: toolCallId
            )
            guard didFinish else { throw IOSRecipeToolTerminalPersistenceError() }
            throw error
        } catch let error as IOSRecipeRunError {
            let didFinish = await recordFinished(
                plan: plan, executionId: executionId, toolCallId: toolCallId, step: step,
                outcome: "failed", outcomeKind: "error",
                errorCode: Self.errorCode(for: error),
            )
            guard didFinish else { throw IOSRecipeToolTerminalPersistenceError() }
            throw error
        } catch {
            let runError = IOSRecipeRunError.stepFailed(
                stepId: step.id, tool: step.tool, message: error.localizedDescription
            )
            let didFinish = await recordFinished(
                plan: plan, executionId: executionId, toolCallId: toolCallId, step: step,
                outcome: "failed", outcomeKind: "error", errorCode: "step_failed",
            )
            guard didFinish else { throw IOSRecipeToolTerminalPersistenceError() }
            if let ordinary = error as? IOSRecipeOrdinaryFailure, step.continueOnError { throw ordinary }
            throw runError
        }
        if let ledger {
            let didFinish = await ledger.recordToolCallFinished(
                runId: runId,
                toolCallId: toolCallId,
                outcome: "completed",
                artifactId: artifactId,
                artifactVersion: plan.recipeVersion,
                outcomeKind: "success",
                errorCode: nil,
                sourceRef: executionId
            )
            guard didFinish else {
                throw IOSRecipeToolTerminalPersistenceError()
            }
        }
        return output
    }

    /// Resolves the plan's outputs after every step completed: each output is
    /// a binding into a step's raw output JSON (top-level field only). Throws
    /// `IOSRecipeRunError.outputResolution` — shared by `run()` and the
    /// resumable production loop.
    func resolveOutputs(
        plan: IOSRecipeExecutionPlan,
        stepOutputs: [String: String]
    ) throws -> [String: IOSRecipeJSONValue] {
        if manifest.isV2 {
            let bindings = IOSRecipeBindings(inputs: plan.inputs, steps: stepOutputs)
            return try manifest.outputs.mapValues { try bindings.resolve($0.json) }
        }
        var outputs: [String: IOSRecipeJSONValue] = [:]
        for (name, binding) in plan.outputs.sorted(by: { $0.key < $1.key }) {
            guard case .stepOutput(let stepId, let field) = binding.source else { continue }
            guard let raw = stepOutputs[stepId] else {
                throw IOSRecipeRunError.outputResolution(
                    outputName: name, reason: "step「\(stepId)」没有输出"
                )
            }
            guard let value = Self.extractField(from: raw, field: field) else {
                throw IOSRecipeRunError.outputResolution(
                    outputName: name,
                    reason: "step「\(stepId)」的输出不是 JSON 对象或缺少顶层字段「\(field)」"
                )
            }
            outputs[name] = value
        }
        return outputs
    }

    /// Deterministic JSON rendering of a failure (§10.3.6), shaped like the
    /// existing tool failure envelope (`{"ok":false,"tool":...,"reason":...}`)
    /// so the tool timeline UI renders it without new code. Nil when the
    /// outcome is a success.
    func structuredErrorJSON(for outcome: IOSRecipeRunOutcome) -> String? {
        guard case .failed(let failedStep, let error, _) = outcome else { return nil }
        let reason: String
        switch error {
        case .planInvalid(let issues):
            reason = "Recipe 校验失败（\(issues.count) 个问题）。"
        case .inputInvalid(let message):
            reason = message
        case .argumentBinding(let stepId, let key, let bindingReason):
            let keyText = key.isEmpty ? "" : "「\(key)」"
            reason = "step「\(stepId)」参数\(keyText)绑定失败：\(bindingReason)"
        case .stepFailed(_, _, let message):
            reason = message
        case .stepTimeout(let stepId, _, let seconds):
            reason = "step「\(stepId)」超过 \(seconds) 秒超时。"
        case .outputResolution(let outputName, let outputReason):
            reason = "输出「\(outputName)」解析失败：\(outputReason)"
        }
        let payload: [String: Any] = [
            "ok": false,
            "tool": artifactId,
            "step": failedStep ?? NSNull(),
            "reason": reason,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              let text = String(data: data, encoding: .utf8) else {
            return nil
        }
        return text
    }

    // MARK: Private

    private func resolve(
        _ binding: IOSRecipeBinding,
        stepId: String,
        key: String,
        inputs: [String: IOSRecipeJSONValue],
        stepOutputs: [String: String]
    ) throws -> IOSRecipeJSONValue {
        switch binding.source {
        case .input(let name):
            guard let value = inputs[name] else {
                throw IOSRecipeRunError.argumentBinding(
                    stepId: stepId, key: key, reason: "输入「\(name)」在本次调用中缺失"
                )
            }
            return value
        case .stepOutput(let referencedStepId, let field):
            guard let raw = stepOutputs[referencedStepId] else {
                throw IOSRecipeRunError.argumentBinding(
                    stepId: stepId, key: key, reason: "前序 step「\(referencedStepId)」尚未产生输出"
                )
            }
            guard let value = Self.extractField(from: raw, field: field) else {
                throw IOSRecipeRunError.argumentBinding(
                    stepId: stepId, key: key,
                    reason: "step「\(referencedStepId)」的输出不是 JSON 对象或缺少顶层字段「\(field)」"
                )
            }
            return value
        }
    }

    private func executeStepWithTimeout(_ step: IOSRecipePlanStep, argsJSON: String) async throws -> String {
        // `wm_open` owns an internal, intentionally non-cancellable WKWebView
        // deadline. Keep the recipe deadline behind it so a recipe timeout
        // cannot close the ledger as an ordinary failure while that
        // side-effect's outcome is still unknowable.
        let timeoutSeconds = effectiveTimeoutSeconds(for: step, argsJSON: argsJSON)
        do {
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { [executePrimitive] in
                    // The primitive closure is MainActor-isolated (production
                    // wiring dispatches through ChatToolRuntime); calling it
                    // from this nonisolated child task hops onto the MainActor
                    // (the same automatic hop as any isolated async call).
                    try await executePrimitive(step.tool, argsJSON)
                }
                group.addTask {
                    try await Task.sleep(for: .seconds(Double(timeoutSeconds)))
                    throw IOSRecipeRunError.stepTimeout(
                        stepId: step.id, tool: step.tool, timeoutSeconds: step.timeoutSeconds
                    )
                }
                guard let first = try await group.next() else {
                    // Unreachable: the timeout task always yields a result.
                    throw CancellationError()
                }
                group.cancelAll()
                return first
            }
        } catch let error as IOSRecipePrimitiveOutcomeUnknownError {
            throw error
        } catch let error as IOSRecipeRunError {
            throw error
        } catch {
            // The primitive failed (or the enclosing task was cancelled).
            if Task.isCancelled {
                throw IOSRecipeRunError.stepFailed(
                    stepId: step.id, tool: step.tool, message: "执行被取消"
                )
            }
            throw IOSRecipeRunError.stepFailed(
                stepId: step.id, tool: step.tool, message: error.localizedDescription
            )
        }
    }

    private func effectiveTimeoutSeconds(for step: IOSRecipePlanStep, argsJSON: String) -> Int {
        guard step.tool == "wm_open" else { return step.timeoutSeconds }
        let internalTimeoutSeconds = Self.webMountOpenTimeoutSeconds(argsJSON: argsJSON)
        return max(step.timeoutSeconds, internalTimeoutSeconds + 1)
    }

    private static func webMountOpenTimeoutSeconds(argsJSON: String) -> Int {
        let defaultTimeoutMillis = 30_000
        guard let data = argsJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let requestedMillis = object["timeout_ms"] as? Int else {
            return defaultTimeoutMillis / 1_000
        }
        let timeoutMillis = requestedMillis.clamped(to: 1_000...60_000)
        return (timeoutMillis + 999) / 1_000
    }

    @discardableResult
    private func recordOutcomeUnknown(
        toolCallId: String
    ) async -> Bool {
        guard let ledger else { return true }
        return await ledger.recordToolCallRecoveryTransition(
            runId: runId,
            toolCallId: toolCallId,
            expected: .started,
            to: .outcomeUnknown,
            outcome: "executor_reported_unknown_after_action"
        )
    }

    @discardableResult
    private func recordFinished(
        plan: IOSRecipeExecutionPlan,
        executionId: String,
        toolCallId: String,
        step: IOSRecipePlanStep,
        outcome: String,
        outcomeKind: String,
        errorCode: String?
    ) async -> Bool {
        guard let ledger else { return true }
        return await ledger.recordToolCallFinished(
            runId: runId,
            toolCallId: toolCallId,
            outcome: outcome,
            artifactId: artifactId,
            artifactVersion: plan.recipeVersion,
            outcomeKind: outcomeKind,
            errorCode: errorCode,
            sourceRef: executionId
        )
    }

    private static func errorCode(for error: IOSRecipeRunError) -> String {
        switch error {
        case .planInvalid: return "plan_invalid"
        case .inputInvalid: return "input_invalid"
        case .argumentBinding: return "argument_binding"
        case .stepFailed: return "step_failed"
        case .stepTimeout: return "step_timeout"
        case .outputResolution: return "output_resolution"
        }
    }

    private static func extractField(from rawJSON: String, field: String) -> IOSRecipeJSONValue? {
        guard let data = rawJSON.data(using: .utf8),
              let value = try? JSONDecoder().decode(IOSRecipeJSONValue.self, from: data),
              case .object(let dict) = value,
              let fieldValue = dict[field] else {
            return nil
        }
        return fieldValue
    }

    private static func canonicalArgumentsJSON(_ args: [String: IOSRecipeJSONValue]) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(args)
        guard let text = String(data: data, encoding: .utf8) else {
            throw IOSRecipeRunError.argumentBinding(
                stepId: "", key: "", reason: "参数 JSON 不是 UTF-8"
            )
        }
        return text
    }
}
