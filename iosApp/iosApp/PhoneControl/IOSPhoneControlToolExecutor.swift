import AmberPhoneControl
import Foundation
import UIKit
@preconcurrency import Shared

/// 整轮手机任务结束后返回原对话；阶段汇报由显式返回工具决定。
enum IOSPhoneControlReturnPreference {
    static let key = "app.amber.ios.phoneControl.returnAfterRun"

    /// 默认返回；保留用户已经保存的开关选择，不在每个子流程结束时切换。
    static func enabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func set(_ value: Bool, _ defaults: UserDefaults = .standard) {
        defaults.set(value, forKey: key)
    }
}

/// Foreground and background engines use the same run-scoped controller.
/// Authorization and launcher ownership stay outside the model's arguments.
@MainActor
final class IOSPhoneControlToolExecutor: IOSToolExecutor {
    private let approvalID: String?
    private let observabilityStore: IOSAgentObservabilityStore
    private let highRiskAutoApprove: Bool
    private let voiceRuntime: VoiceCallRuntimeRegistry

    private let runID: String
    private let controller: IOSPhoneControlController
    var planningDriverRoute: IOSPhoneDriverRoute? {
        controller.driver == .decisionFirst ? controller.driverRoute() : nil
    }
    private let ensureClaimedOnFirstUse: (@MainActor () -> Bool)?
    private let reportActivity: @MainActor (AgentPhoneControlActivityPhase) async -> Void
    private let jev: IOSJevPhoneControlService
    struct ClipboardAccess {
        let isForeground: @MainActor () -> Bool
        let read: @MainActor () -> String?
        let write: @MainActor (String) -> Void

        init(isForeground: @escaping @MainActor () -> Bool, read: @escaping @MainActor () -> String?,
             write: @escaping @MainActor (String) -> Void = { UIPasteboard.general.string = $0 }) {
            self.isForeground = isForeground
            self.read = read
            self.write = write
        }

        static let system = ClipboardAccess(
            isForeground: { UIApplication.shared.applicationState == .active },
            read: { UIPasteboard.general.string })
    }
    private let clipboard: ClipboardAccess

    static func preflightJSON(controller: IOSPhoneControlController) -> String {
        let enabled = controller.enabled
        let hasPairing = controller.hasPreparedPairing
        let connectionPrepared = controller.isConnectionPrepared
        let selectedAppsCount = controller.selectedBundleIDs.count
        let occupied = controller.isOccupied
        let blocker: String
        let summary: String
        if !enabled {
            blocker = "disabled"
            summary = "手机控制总开关未开启，请前往设置启用。"
        } else if !hasPairing {
            blocker = "missing_pairing"
            summary = "尚未保存本机配对文件，请前往手机控制设置完成配对。"
        } else if !connectionPrepared {
            blocker = "connection_unprepared"
            summary = "尚未准备本机控制连接，请前往手机控制设置启用。"
        } else if occupied {
            blocker = "occupied"
            summary = "当前已有手机控制任务正在运行或收尾，请稍后再试。"
        } else if selectedAppsCount == 0 {
            blocker = "no_scope"
            summary = "控制连接已准备，但尚未选择允许控制的应用（可用 phone_apps 查询并 phone_add_app 添加，或在设置中添加）。"
        } else {
            blocker = "none"
            summary = "手机控制准备就绪，可执行授权操作。"
        }
        let deepLink = IOSAppDeepLink.url(for: .phoneControl)?.absoluteString ?? "amber://settings/phone-control"
        return json([
            "ok": true,
            "tool": IOSPhoneControlToolCatalog.preflightToolName,
            "phone_control_driver": controller.driverRoute(cachedOnly: true).status,
            "ready": blocker == "none",
            "blocker": blocker,
            "enabled": enabled,
            "has_pairing": hasPairing,
            "connection_prepared": connectionPrepared,
            "selected_apps_count": selectedAppsCount,
            "occupied": occupied,
            "settings_deep_link": deepLink,
            "summary": summary,
        ])
    }

    init(runID: String, controller: IOSPhoneControlController = .shared,
         approvalBox: ChatToolRuntime.IOSForegroundApprovalPromptBox? = nil,
         approvalID: String? = nil,
         highRiskAutoApprove: Bool? = nil,
         observabilityStore: IOSAgentObservabilityStore = .shared,
         voiceRuntime: VoiceCallRuntimeRegistry = .shared,
         jev: IOSJevPhoneControlService = .shared,
         clipboard: ClipboardAccess = .system,
         reportActivity: (@MainActor (AgentPhoneControlActivityPhase) async -> Void)? = nil,
         ensureClaimedOnFirstUse: (@MainActor () -> Bool)? = nil) {
        self.approvalID = approvalID
        self.observabilityStore = observabilityStore
        self.highRiskAutoApprove = highRiskAutoApprove ?? IOSExecutionPolicyContext.snapshot?.highRiskAutoApproveEnabled
            ?? IOSLocalToolExecutor.isHighRiskAutoApproveEnabled
        self.voiceRuntime = voiceRuntime
        self.runID = runID
        self.controller = controller
        self.jev = jev
        self.clipboard = clipboard
        self.ensureClaimedOnFirstUse = ensureClaimedOnFirstUse
        self.reportActivity = reportActivity ?? { phase in
            // Each phone phase is real work: it keeps the run's liveness heartbeat beating
            // through long goal/flow tool calls that report no model or tool-result progress.
            BackgroundGenerationKeepAlive.shared.updateProgress(runID, completed: 0)
            await AgentLiveActivityController.shared.updatePhoneControl(runID: runID, phase: phase)
        }
    }

    /// Consume the slot once, before any suspension. Never infer authorization from transcript metadata.
    func takeVoicePlan(anchor: String, text: String) async -> VoicePhonePlan? {
        guard let slot = controller.localVoiceSlot, slot.runId == runID,
              slot.anchorUserMessageId == anchor, slot.phoneControlUserInitiated else { return nil }
        controller.localVoiceSlot = nil
        guard controller.enabled, controller.hasPreparedPairing, controller.isConnectionPrepared,
              !controller.isOccupied || controller.ownerRunID == runID,
              !controller.isUpdatingPairing, !controller.isPreparingConnection, !controller.isLoadingApplications,
              !Task.isCancelled else { return nil }
        var names = controller.applicationNames
        for app in controller.installedApplications { names[app.bundleID] = app.name }
        // Polite launch requests still use the planner. Only the verified tail can be local.
        let summaryOnly = text.hasPrefix("请打开") || text.hasPrefix("帮我打开")
        let phrase = summaryOnly ? String(text.dropFirst(text.hasPrefix("请") ? 1 : 2)) : text
        guard let command = VoicePhonePlan.command(phrase, names: names, allowed: controller.selectedBundleIDs) else { return nil }
        switch command {
        case .launch(let id, let name):
            return VoicePhonePlan(tool: "phone_launch_app", input: Self.json(["bundle_id": id]),
                                  bundle: id, reply: "已打开\(name)。", summaryOnly: summaryOnly)
        case .home:
            return VoicePhonePlan(tool: "phone_system", input: Self.json(["action": "home"]),
                                  bundle: "com.apple.springboard", reply: "已回到桌面。")
        case .back:
            // iOS has no universal Back key. Resolve exactly one navigation button on a fresh tree.
            guard case .filledParts = await execute(name: "phone_observe", arguments: "{}", isUserInitiated: true),
                  let runner = try? controller.runner(runID: runID), let screen = await runner.latestObservation,
                  controller.selectedBundleIDs.contains(screen.bundleID), controller.canDispatchAction(runID: runID),
                  let ref = VoicePhonePlan.backRef(on: screen) else { return nil }
            return VoicePhonePlan(tool: "phone_act", input: Self.json(["action": "tap", "ref": ref]),
                                  bundle: screen.bundleID, reply: "已点按返回按钮。")
        }
    }

    func finishVoiceNavigation() async {
        // The foreground destination is itself the goal. Normal terminal cleanup would undo it.
        await controller.stop(runID: runID, returnToAmber: false)
    }

    func execute(tool: UIMessagePart.Tool, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        let startedAt = Date()
        let runner = tool.toolName == "phone_observe" ? try? controller.runner(runID: runID) : nil
        let prior = await runner?.latestObservation
        let result = await dispatch(tool: tool, isUserInitiated: isUserInitiated)
        var readback: (bundle: String, priorObservation: String)?
        if let prior, let current = await runner?.latestObservation, current.bundleID == prior.bundleID {
            if case .failed = result {
                readback = (prior.bundleID, prior.observationID)
            } else if current.observationID != prior.observationID {
                readback = (prior.bundleID, prior.observationID)
            }
        }
        observabilityStore.recordOutcome(
            runId: runID, callId: tool.toolCallId, name: tool.toolName, arguments: tool.input,
            outcome: result, startedAt: startedAt, phoneReadback: readback
        )
        return result
    }

    private func dispatch(tool: UIMessagePart.Tool, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        if tool.toolName == "phone_act", approvalID == nil,
           let request = try? Self.request(name: tool.toolName, arguments: tool.input),
           let runner = try? controller.runner(runID: runID), let screen = await runner.latestObservation {
            switch request {
            case .act(let action), .verifiedAct(let action, _):
                if case .confirm(let label) = IOSPhoneActionRisk.assess(action, on: screen) {
                    let target = screen.bundleID + "/" + label
                    if controller.wasCommitCancelled(runID: runID, target: target) {
                        return .denied(Self.json([
                            "outcome": "not_sent", "retry_safe": false, "code": "action_cancelled",
                            "message": "用户已取消这项提交操作，本轮禁止再次发起。"
                        ]))
                    }
                }
            default: break
            }
        }
        return await execute(name: tool.toolName, arguments: tool.input, isUserInitiated: isUserInitiated)
    }

    func execute(name: String, arguments: String, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        let barrier = ["phone_run_goal", "phone_scroll_until", "phone_collect_list"].contains(name)
        func finish(_ outcome: IOSAgentToolOutcome) -> IOSAgentToolOutcome {
            guard barrier else { return outcome }
            switch outcome {
            case .denied(let text), .failed(let text), .filled(let text):
                return .replanRequired([UIMessagePart.Text(text: text, metadata: nil)])
            default: return outcome
            }
        }
        let request: Request
        do {
            request = try Self.request(name: name, arguments: arguments,
                                       decisionFirst: name == "phone_run_goal" && controller.driverRoute().effective == .decisionFirst)
        } catch {
            await reportActivity(.failed)
            return finish(.failed(Self.json([
                "outcome": "not_sent", "retry_safe": true,
                "code": "invalid_arguments", "message": error.localizedDescription,
            ])))
        }

        let outcome: IOSAgentToolOutcome
        switch request {
        case .status:
            if controller.ownerRunID != runID { _ = ensureClaimedOnFirstUse?() }
            outcome = await perform(request)
        case .stop:
            outcome = await perform(request)
        default:
            outcome = await performWithHandoff(request, isUserInitiated: isUserInitiated)
        }
        if name == "phone_act", controller.ownerRunID == runID { controller.goalProgress?.recordSingleAction() }
        let completion = Self.completionActivity(request: request, outcome: outcome)
        // Cancellation after dispatch must not hide an unknown action outcome.
        await reportActivity(completion == .outcomeUnknown ? completion : (Task.isCancelled ? .stopped : completion))
        return finish(outcome)
    }

    private func performWithHandoff(_ request: Request, isUserInitiated: Bool) async -> IOSAgentToolOutcome {
        if controller.ownerRunID != runID {
            _ = ensureClaimedOnFirstUse?()
        }
        let lease: IOSPhoneControlToolLease
        do { lease = try controller.beginPhoneTool(runID: runID) }
        catch { return .denied(Self.denial(error)) }
        do {
            if try controller.requiresFreshObservation(lease) {
                controller.endPhoneTool(lease)
                return await returnAfterHumanControl(lease, prior: nil)
            }
        } catch {
            controller.endPhoneTool(lease)
            return .denied(Self.denial(error))
        }

        let outcome = await perform(request, lease: lease, isUserInitiated: isUserInitiated)
        let unknown: Bool
        if case .outcomeUnknown = outcome { unknown = true } else { unknown = false }
        controller.endPhoneTool(lease, outcomeUnknown: unknown)
        // Unknown belongs to the durable engine ledger. Never wait or read over it.
        guard !unknown else { return outcome }
        guard controller.ownerRunID == runID,
              (try? controller.requiresFreshObservation(lease)) == true else { return outcome }
        return await returnAfterHumanControl(lease, prior: outcome)
    }

    /// The old request has ended. A resumed tool returns new evidence to the model;
    /// it never continues an interrupted action list or uses the old coordinates.
    private func returnAfterHumanControl(_ lease: IOSPhoneControlToolLease,
                                        prior: IOSAgentToolOutcome?) async -> IOSAgentToolOutcome {
        var fields: [String: Any] = [
            "status": "handback", "reason_code": "human_intervened", "retry_safe": false,
            "message": "用户已接手操作；原请求已结束，不重放原动作或步骤。请根据新的界面重新规划。",
        ]
        if let prior { fields["prior_tool_receipt"] = Self.receipt(prior) }
        else { fields["outcome"] = "not_sent" }
        do {
            while true {
                let generation = try await controller.waitForAutomationResume(lease)
                if controller.isReplanningCorrection(runID: runID) {
                    fields["reason_code"] = "user_correction"
                    fields["message"] = "用户刚调整了要求。请结合最新指示和界面重新规划，不重放之前的步骤。"
                }
                try Task.checkCancellation()
                let runner: PhoneRunnerClient
                switch await prepareRunner() {
                case .outcome(let failure):
                    fields["fresh_observation_available"] = false
                    fields["resume_error"] = Self.receipt(failure)
                    return .replanRequired([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
                case .ready(let ready): runner = ready
                }
                await reportActivity(.observing)
                let observation: PhoneObservation
                do {
                    observation = try await runner.observe(maxNodes: 1_000, includeScreenSize: true)
                    try Task.checkCancellation()
                } catch {
                    if !(error is CancellationError), !Task.isCancelled {
                        controller.failResumeObservation(lease, generation: generation, message: error.localizedDescription)
                    }
                    throw error
                }
                // Another pause during the read must be acknowledged separately.
                guard try controller.consumeFreshObservation(lease, generation: generation) else { continue }
                fields["fresh_observation_available"] = true
                return .replanRequired([
                    UIMessagePart.Text(text: Self.json(fields), metadata: nil),
                    UIMessagePart.Text(text: observation.compactText, metadata: nil),
                ])
            }
        } catch {
            fields["fresh_observation_available"] = false
            fields["resume_error"] = error.localizedDescription
            return .replanRequired([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
        }
    }

    private static func receipt(_ outcome: IOSAgentToolOutcome) -> [String: Any] {
        switch outcome {
        case .filled(let text): ["kind": "filled", "result": text]
        case .filledParts(let parts), .replanRequired(let parts):
            // First part holds the receipt/steps. Old screenshots and refs are not
            // carried forward as actionable evidence after human intervention.
            ["kind": "filled", "result": (parts.first as? UIMessagePart.Text)?.text ?? ""]
        case .failed(let text): ["kind": "failed", "result": text]
        case .denied(let text): ["kind": "denied", "result": text]
        case .needsApproval(let text): ["kind": "needs_approval", "result": text]
        case .durabilityFailure(let text): ["kind": "durability_failure", "result": text]
        case .outcomeUnknown: ["kind": "unknown"]
        }
    }

    private func dispatch(_ action: PhoneAction, pageAnchorRef: String? = nil,
                          pageAnchorRegion: PhoneElementRect? = nil, requireUnchangedObservation: Bool = false,
                          runner: PhoneRunnerClient) async -> PhoneActionResult {
        guard !Task.isCancelled, IOSLiveInterjectionSignal.toolPlanIsStale?() != true,
              let lease = controller.dispatchLease(runID: runID) else {
            return .unsent(.init(.stopped, "自动操作已暂停或停止；本次动作未发送。"))
        }
        var action = action
        var screen = await runner.latestObservation
        if let partial = screen, partial.truncated,
           case .confirm(let label) = IOSPhoneActionRisk.classify(action, on: partial) {
            guard approvalID == nil, highRiskAutoApprove else {
                return .unsent(.init(.stopped, "当前没有完整界面的提交授权，未发送。"))
            }
            do {
                let full = try await runner.observe(maxNodes: 1_000, includeScreenSize: partial.screenBounds != nil,
                                                    bypassLightweightLimit: true)
                guard let rebound = IOSPhoneActionRisk.rebindCommit(action, from: partial, to: full),
                      IOSPhoneActionRisk.assess(rebound, on: full) == .confirm(label) else {
                    return .unsent(.init(.unsupportedNode, "补全至 1000 个节点后仍无法核实原提交目标，已停止，请由用户核对。"))
                }
                if case .tapPoint = rebound { _ = try await runner.screenshotObservation() }
                if case .longPressPoint = rebound { _ = try await runner.screenshotObservation() }
                action = rebound
                screen = full
            } catch {
                return .unsent(.init(.staleObservation, "提交前补全界面失败，未发送。"))
            }
        }
        guard IOSLiveInterjectionSignal.toolPlanIsStale?() != true else {
            return .unsent(.init(.stopped, "用户已改口，未发送动作。"))
        }
        if let screen, IOSPhoneActionRisk.requiresUser(action, on: screen) {
            return .unsent(.init(.unsupportedNode, "密码、系统授权或身份验证需要本人操作。"))
        }
        let risk = IOSPhoneActionRisk.assess(action, on: screen)
        let approved: String?
        switch risk {
        case .observeAgain:
            return .unsent(.init(.staleObservation, "请重新观察手机界面。"))
        case .reuse:
            guard approvalID == nil else { return .unsent(.init(.staleObservation, "获批操作已变化。")) }
            approved = nil
        case .confirm(let label):
            guard let screen, !screen.truncated else {
                return .unsent(.init(.staleObservation, "请重新观察手机界面。"))
            }
            if let approvalID {
                guard controller.beginCountdown(lease, approvalID: approvalID, action: action,
                                                observationID: screen.observationID)
                else { return .unsent(.init(.staleObservation, "获批操作已变化。")) }
                approved = approvalID
            } else {
                guard highRiskAutoApprove else {
                    return .unsent(.init(.stopped, "当前没有提交授权，已停在提交前，请由用户本人完成。"))
                }
                guard let id = controller.beginAutomaticCountdown(lease, target: screen.bundleID + "/" + label)
                else { return .unsent(.init(.stopped, "操作已取消或已接管。")) }
                approved = id
            }
        }
        defer {
            if let approved {
                controller.clearCountdown(runID: runID, id: approved)
                AgentLiveActivityController.shared.clearPhoneCountdown(runID: runID, id: approved)
            }
        }
        // Voice ownership may revoke an authorized action, never grant one.
        let needsVoiceOwner = approved != nil && voiceRuntime.phoneRunID?() == runID
        if let approved {
            let deadline = ContinuousClock.now + .seconds(3)
            await AgentLiveActivityController.shared.showPhoneCountdown(runID: runID, id: approved)
            guard IOSLiveInterjectionSignal.toolPlanIsStale?() != true else { return .unsent(.init(.stopped, "用户已改口。")) }
            do { try await controller.waitForCountdown(lease, id: approved, until: deadline) }
            catch { return .unsent(.init(.cancelled, "操作已取消。")) }
        }
        guard IOSLiveInterjectionSignal.toolPlanIsStale?() != true, controller.permits(lease, actionID: approved), !Task.isCancelled else {
            return .unsent(.init(.stopped, "操作已取消。"))
        }
        let permit: @MainActor @Sendable () -> Bool = { [controller, voiceRuntime] in
            guard IOSLiveInterjectionSignal.toolPlanIsStale?() != true, controller.permits(lease, actionID: approved),
                  !needsVoiceOwner || voiceRuntime.phoneRunID?() == lease.runID else { return false }
            // Once sent, only the runner receipt can determine the outcome.
            if let approved {
                controller.clearCountdown(runID: lease.runID, id: approved)
                AgentLiveActivityController.shared.clearPhoneCountdown(runID: lease.runID, id: approved)
            }
            return true
        }
        return await runner.act(action, pageAnchorRef: pageAnchorRef, pageAnchorRegion: pageAnchorRegion,
                                requireUnchangedObservation: requireUnchangedObservation,
                                approvedObservationID: approved == nil ? nil : screen?.observationID,
                                dismissKeyboardAfterTyping: true, permit: permit)
    }

    private func perform(_ request: Request, lease: IOSPhoneControlToolLease? = nil, isUserInitiated: Bool = false) async -> IOSAgentToolOutcome {
        guard !Task.isCancelled else { return Self.applicationFailure(CancellationError()) }
        switch request {
        case .returnToAmber:
            await reportActivity(.openingApp)
            let receipt = await controller.returnToAmber(runID: runID, lease: lease)
            var fields: [String: Any] = ["outcome": receipt.outcome, "verified": receipt.verified]
            fields["activation_completed"] = receipt.activation_completed
            fields["foreground_verified"] = receipt.foreground_verified
            fields["verification_attempts"] = receipt.verification_attempts
            if let reason = receipt.failure_reason { fields["failure_reason"] = reason }
            if let bundleID = receipt.bundleID { fields["bundle_id"] = bundleID }
            if let observed = receipt.observedBundleID { fields["observed_bundle_id"] = observed }
            fields["retry_safe"] = false
            // Switching apps consumes the old screen even when activation is acknowledged.
            fields["fresh_observation_available"] = false
            fields["message"] = receipt.message + " 原 App 的引用和截图已失效；继续前先打开目标 App 并使用新观察。"
            let text = Self.json(fields)
            if receipt.outcome == "unknown" {
                return .outcomeUnknown([UIMessagePart.Text(text: text, metadata: nil)])
            }
            return receipt.verified ? .filled(text) : .failed(text)
        case .clipboard(let maximum):
            await reportActivity(.observing)
            guard clipboard.isForeground() else {
                return .failed(Self.json([
                    "status": "unavailable", "code": "clipboard_requires_foreground",
                    "message": "Amber 尚未处于可交互前台；先用 phone_return_to_amber 返回，确认前台后再读取剪贴板。",
                ]))
            }
            guard let text = clipboard.read() else {
                return .failed(Self.json([
                    "status": "unavailable", "code": "clipboard_text_unavailable",
                    "message": "未取得剪贴板文本：可能没有文本或系统未允许读取。不能据此断言剪贴板为空；若出现粘贴许可，请由用户决定。",
                ]))
            }
            let returned = String(text.prefix(maximum))
            return .filled(Self.json([
                "status": "completed", "text": returned, "returned_chars": returned.count,
                "total_chars": text.count, "truncated": returned.count < text.count,
            ]))
        case .writeClipboard(let text):
            await reportActivity(.typing)
            guard clipboard.isForeground() else {
                return .failed(Self.json(["status": "unavailable", "code": "clipboard_requires_foreground",
                    "message": "请先返回 Amber 前台，再写入剪贴板。上一份剪贴板内容尚未修改。"] ))
            }
            clipboard.write(text)
            return .filled(Self.json(["status": "completed", "written_chars": text.count, "copied_to_clipboard": true]))
        case .system(let action, let includeScreenshot):
            do { try await controller.allowSystemNavigation(runID: runID) }
            catch { return Self.applicationFailure(error) }
            switch await prepareRunner() {
            case .outcome(let failure): return failure
            case .ready(let runner):
                var fields: [String: Any] = ["status": "completed", "outcome": "not_sent", "retry_safe": false]
                do {
                    try await controller.allowSystemNavigation(runID: runID)
                    let operation: PhoneAction?
                    switch action {
                    case "home":
                        let locked = try await runner.screenLockState()
                        fields["locked"] = locked
                        if locked {
                            try controller.preserveExplicitLock(runID: runID, locked: true)
                            fields["status"] = "locked"
                            fields["message"] = "手机已锁屏，未执行回到桌面。请用户先解锁。"
                            return .filled(Self.json(fields))
                        }
                        operation = .home
                    case "volume_up": operation = .pressButton(.volumeUp)
                    case "volume_down": operation = .pressButton(.volumeDown)
                    case "lock": operation = .lockScreen
                    case "unlock": operation = .unlockScreen
                    case "dismiss_keyboard": operation = .dismissKeyboard
                    default: operation = nil
                    }
                    if let operation {
                        await reportActivity(Self.actionActivity(operation))
                        let receipt = await dispatch(operation, runner: runner)
                        guard receipt == .completed else { return Self.actionOutcome(receipt) }
                        fields["outcome"] = "completed"
                        if action == "lock" { try controller.preserveExplicitLock(runID: runID, locked: true) }
                    }
                    if ["lock", "unlock", "lock_state"].contains(action) {
                        let locked = try await runner.screenLockState()
                        fields["locked"] = locked
                        if action == "unlock", !locked { try controller.preserveExplicitLock(runID: runID, locked: false) }
                        if action != "lock_state" {
                            fields["verification"] = ["status": locked == (action == "lock") ? "satisfied" : "unmet"]
                        }
                        return .filled(Self.json(fields))
                    }
                    await reportActivity(.observing)
                    let observation = try await runner.observe(maxNodes: 1_000, includeScreenSize: true)
                    return await observationResult(fields: fields, observation: observation,
                                                   needsScreenshot: includeScreenshot, runner: runner)
                } catch {
                    if fields["outcome"] as? String == "completed" {
                        fields["fresh_observation_available"] = false
                        fields["observation_error"] = error.localizedDescription
            fields["tree_quality"] = (error as? PhoneControlProblem)?.kind == .appChanged ? "stale" : "unavailable"
                        fields["verification"] = ["status": "insufficient", "reason": error.localizedDescription]
                        return .filled(Self.json(fields))
                    }
                    return Self.readFailure(error)
                }
            }
        case .status:
            await reportActivity(.checkingStatus)
            // Status is useful after stop as well; it never starts a session.
            return .filled(controller.statusText(runID: runID))
        case .stop(let returnToAmber):
            await reportActivity(.stopping)
            guard let stopped = await controller.stop(runID: runID, returnToAmber: returnToAmber) else {
                return .denied(Self.json([
                    "outcome": "not_sent", "retry_safe": false,
                    "code": "run_not_authorized", "message": "该 run 已不拥有手机控制会话。",
                ]))
            }
            var fields: [String: Any] = [
                "outcome": "stopped", "cleanup_complete": stopped.cleanupComplete,
                "retry_safe": stopped.cleanupComplete,
                "message": "当前 run 已停止接受手机控制动作；已发送的动作不能撤销。",
            ]
            if let receipt = stopped.returnReceipt {
                fields["return_to_amber"] = Self.object(receipt)
                if receipt.outcome == "unknown" {
                    fields["outcome"] = "unknown"
                    fields["retry_safe"] = false
                    return .outcomeUnknown([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
                }
            }
            if let failure = stopped.cleanupFailure {
                fields["code"] = "phone_control_cleanup_failed"
                fields["message"] = failure
                return .failed(Self.json(fields))
            }
            return .filled(Self.json(fields))
        case .apps(let query, let offset, let limit):
            await reportActivity(.listingApps)
            do {
                let all = try await controller.loadInstalledApplications(runID: runID)
                let matches = all.filter { app in
                    query.isEmpty || app.name.localizedCaseInsensitiveContains(query)
                        || app.bundleID.localizedCaseInsensitiveContains(query)
                }
                let start = min(offset, matches.count)
                let page = matches.dropFirst(start).prefix(limit)
                return .filled(Self.json([
                    "applications": page.map { app -> [String: Any] in
                        var value: [String: Any] = [
                            "name": app.name, "bundle_id": app.bundleID,
                            "selected": controller.selectedBundleIDs.contains(app.bundleID),
                        ]
                        if let isSystem = app.isSystem { value["is_system"] = isSystem }
                        return value
                    },
                    "total": matches.count, "offset": offset,
                    "has_more": start + page.count < matches.count,
                    "message": "本机开发服务返回的应用名称和 ID；名称可能是英文。这里只查询应用，不启动目标 App 或控制 runner。",
                ]))
            } catch {
                return Self.applicationFailure(error)
            }
        case .addApp(let bundleID):
            guard isUserInitiated || highRiskAutoApprove || controller.selectedBundleIDs.contains(bundleID) else {
                return .denied(Self.addAppDenialJSON())
            }
            await reportActivity(.addingApp)
            do {
                let app = try await controller.addInstalledApplication(bundleID: bundleID, runID: runID)
                return .filled(Self.json([
                    "name": app.name, "bundle_id": app.bundleID, "selected": true,
                    "outcome": "completed", "retry_safe": true,
                    "message": "应用已加入允许控制列表，并可在当前任务使用；尚未打开应用或执行界面动作。",
                ]))
            } catch {
                return Self.applicationFailure(error)
            }
        case .observe(let maxNodes, let includeScreenshot, let includeScreenText, let ocrMode):
            switch await prepareRunner() {
            case .outcome(let outcome):
                return outcome
            case .ready(let runner):
                do {
                    await reportActivity(.observing)
                    try Task.checkCancellation()
                    let observation: PhoneObservation
                    let preCapturedScreenshot: PhoneScreenshot?
                    if includeScreenshot || includeScreenText {
                        let pair = try await runner.observeWithScreenshot(maxNodes: maxNodes)
                        observation = pair.observation
                        preCapturedScreenshot = pair.screenshot
                    } else {
                        observation = try await runner.observe(maxNodes: maxNodes, includeScreenSize: true)
                        preCapturedScreenshot = nil
                    }
                    var parts: [UIMessagePart] = [UIMessagePart.Text(text: observation.compactText, metadata: nil)]
                    if let diagnostics = observation.diagnostics {
                        parts.append(UIMessagePart.Text(text: Self.json(["observation_metrics": Self.object(diagnostics)]), metadata: nil))
                    }
                    let quality = IOSPhoneTreeQuality(observation)
                    var details = quality.fields
                    if quality.needsVisual {
                        details["next_step_hint"] = IOSPhoneTreeQuality.visualHint
                    }
                    details["alerts"] = Self.object(observation.alerts)
                    details["alert_actions_supported"] = observation.alertActionsSupported
                    parts.append(UIMessagePart.Text(text: Self.json(details), metadata: nil))
                    if let preCapturedScreenshot {
                        parts += try await formatScreenshotEvidence(
                            preCapturedScreenshot,
                            includeImage: includeScreenshot,
                            includeScreenText: includeScreenText, ocrMode: ocrMode
                        )
                    }
                    return .filledParts(parts)
                } catch {
                    return Self.readFailure(error)
                }
            }
        case .act(let action):
            switch await prepareRunner() {
            case .outcome(let outcome):
                return outcome
            case .ready(let runner):
                await reportActivity(Self.actionActivity(action))
                guard !Task.isCancelled else { return Self.applicationFailure(CancellationError()) }
                let receipt = await dispatch(action, runner: runner)
                guard receipt == .completed else { return Self.actionOutcome(receipt) }
                return await observeCompletedAction(action: action, runner: runner)
            }
        case .verifiedAct(let action, let expectation):
            switch await prepareRunner() {
            case .outcome(let outcome): return outcome
            case .ready(let runner):
                let before = await runner.latestObservation
                await reportActivity(Self.actionActivity(action))
                guard !Task.isCancelled else { return Self.applicationFailure(CancellationError()) }
                let receipt = await dispatch(action, runner: runner)
                guard receipt == .completed else { return Self.actionOutcome(receipt) }
                return await verifyCompletedAction(action, expectation: expectation, before: before, runner: runner)
            }
        case .scrollUntil(let request):
            switch await prepareRunner() {
            case .outcome(let outcome): return outcome
            case .ready(let runner):
                let search = IOSPhoneScrollSearch(deps: .init(
                    observe: { try await runner.observe(maxNodes: 1_000, includeScreenSize: true) },
                    act: { await self.dispatch($0, runner: runner) },
                    isCurrent: { [controller, runID] in IOSLiveInterjectionSignal.toolPlanIsStale?() != true && controller.canDispatchAction(runID: runID) },
                    reportActivity: reportActivity))
                let result = await search.run(request)
                var fields: [String: Any] = [
                    "status": result.status.rawValue, "reason": result.reason,
                    "outcome": result.status == .unknown ? "unknown" : (result.swipeCount == 0 ? "not_sent" : "completed"),
                    "target_visible": result.status == .completed, "swipe_count": result.swipeCount,
                    "retry_safe": result.swipeCount == 0 && result.status != .unknown,
                ]
                Self.addProblem(result.actionProblem, to: &fields)
                if result.status == .unknown {
                    return .outcomeUnknown([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
                }
                return await observationResult(fields: fields, observation: result.observation,
                                               needsScreenshot: false, runner: runner,
                                               requiresReplan: result.status != .completed || result.swipeCount > 0)
            }
        case .collectList(let request):
            switch await prepareRunner() {
            case .outcome(let outcome): return outcome
            case .ready(let runner):
                let collector = IOSPhoneListCollection(deps: .init(
                    observe: { try await runner.observe(maxNodes: 1_000, includeScreenSize: true) },
                    act: { await self.dispatch($0, runner: runner) },
                    isCurrent: { [controller, runID] in IOSLiveInterjectionSignal.toolPlanIsStale?() != true && controller.canDispatchAction(runID: runID) },
                    reportActivity: reportActivity,
                    observeAfterAction: {
                        let swipeBudget = PhoneControlPerformancePolicy.settleBudgetMs(
                            for: .swipePoint(observationID: "", startX: 0.5, startY: 0.8, endX: 0.5, endY: 0.2)
                        )
                        return try await runner.observe(maxNodes: 1_000, includeScreenSize: true, settleBudgetMs: swipeBudget)
                    }))
                let result = await collector.run(request)
                var fields: [String: Any] = [
                    "status": result.status.rawValue, "reason": result.reason,
                    "items": Self.object(result.items), "coverage": result.coverage.rawValue,
                    "deduplication": result.deduplication.rawValue,
                    "screen_count": result.screenCount, "swipe_count": result.swipeCount,
                    "item_limit_reached": result.reachedItemLimit,
                    "outcome": result.status == .unknown ? "unknown" : (result.swipeCount == 0 ? "not_sent" : "completed"),
                    "retry_safe": result.swipeCount == 0 && result.status != .unknown,
                ]
                Self.addProblem(result.actionProblem, to: &fields)
                if result.status == .unknown {
                    return .outcomeUnknown([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
                }
                return await observationResult(fields: fields, observation: result.observation,
                                               needsScreenshot: false, runner: runner,
                                               requiresReplan: result.status != .completed || result.swipeCount > 0)
            }
        case .runFlow(let request):
            switch await prepareRunner() {
            case .outcome(let outcome): return outcome
            case .ready(let runner):
                let completionRead = CompletionRead(runner: runner, required:
                    request.completion.requiresFullTree || request.steps.contains { $0.expectation.requiresFullTree })
                let flow = IOSPhoneFlow(deps: .init(
                    observe: { try await completionRead.observe() },
                    act: { await self.dispatch($0, runner: runner) },
                    isCurrent: { [controller, runID] in IOSLiveInterjectionSignal.toolPlanIsStale?() != true && controller.canDispatchAction(runID: runID) },
                    reportActivity: reportActivity,
                    observeAfterAction: {
                        let tapBudget = PhoneControlPerformancePolicy.settleBudgetMs(for: .tap(ref: ""))
                        return try await completionRead.observe(settleBudgetMs: tapBudget)
                    }))
                let result = await flow.run(request)
                let acknowledged = result.steps.contains { $0.outcome == "completed" }
                var fields: [String: Any] = [
                    "status": result.status.rawValue, "reason": Self.flowReason(result.reason),
                    "reason_code": result.reason,
                    "steps": Self.object(result.steps), "metrics": Self.object(result.metrics),
                    "goal_satisfied": result.status == .completed,
                    "fresh_observation_available": result.observation != nil,
                    "outcome": result.status == .unknown ? "unknown" : (acknowledged ? "completed" : "not_sent"),
                    "retry_safe": !acknowledged && result.status != .unknown,
                ]
                if let verification = result.verification { fields["verification"] = Self.object(verification) }
                Self.addProblem(result.actionProblem, to: &fields)
                if result.status == .unknown {
                    return .outcomeUnknown([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
                }
                return await observationResult(fields: fields, observation: result.observation,
                                               needsScreenshot: result.needsScreenshot, runner: runner,
                                               requiresReplan: result.status == .handback)
            }
        case .runGoal(let request):
            guard Self.phoneActionMode() != .off else {
                return .filled(Self.json([
                    "status": "handback", "outcome": "not_sent", "retry_safe": true,
                    "reason_code": "mode_off",
                    "reason": "Jev 手机快速操作未启用或数据范围未开放；确定性多步序列请改用 phone_run_flow，单步操作或观察使用 phone_observe / phone_act。",
                ]))
            }
            switch await prepareRunner() {
            case .outcome(let outcome): return outcome
            case .ready(let runner):
                let preferred = controller.driver
                let decisionFirst = controller.driverRoute().effective == .decisionFirst
                let batch = decisionFirst || request.completion.kind == .goalReached || !request.textSlots.isEmpty || !request.subgoals.isEmpty
                let completionRead = CompletionRead(runner: runner, required:
                    request.completion.requiresFullTree || request.steps?.contains { $0.expectation.requiresFullTree } == true
                        || request.subgoals.contains { $0.completion?.requiresFullTree == true })
                let loop = IOSPhoneGoalLoop(deps: .init(
                    observe: { try await completionRead.observe() },
                    act: { await self.dispatch($0, pageAnchorRef: $1, pageAnchorRegion: $2,
                                               requireUnchangedObservation: $3, runner: runner) },
                    choose: { [jev, runID] goal, observation, candidates, recent, expectation in
                        await Self.chooseGoalAction(
                            jev: jev, goal: goal, observation: observation, candidates: candidates,
                            recentSteps: recent, expectation: expectation, runID: runID, batch: batch,
                            screenshotProvider: { try await runner.screenshotObservation(forDecision: true) }
                        )
                    },
                    advise: { [jev, runID] goal, expectation, before, after, verification in
                        await jev.adviseAfterAction(goal: goal, expectation: expectation, before: before,
                                                   after: after, verification: verification, runID: runID,
                                                   screenshotProvider: { try await runner.screenshotObservation(forDecision: true) })
                    },
                    mode: { Self.phoneActionMode() },
                    isCurrent: { [controller, runID] in IOSLiveInterjectionSignal.toolPlanIsStale?() != true && controller.driver == preferred && controller.canDispatchAction(runID: runID) },
                    reportActivity: reportActivity,
                    configurationRevision: { IOSSharedSettingsStore.loadPersistedJevSettings().revision },
                    waitForStability: { try await runner.waitForStability() },
                    observeAfterAction: {
                        let tapBudget = PhoneControlPerformancePolicy.settleBudgetMs(for: .tap(ref: ""))
                        return try await completionRead.observe(settleBudgetMs: tapBudget, adaptiveSettle: true)
                    },
                    candidateLimit: {
                        max(1, IOSJevPhoneControlService.candidateCap(IOSSharedSettingsStore.loadPersistedJevSettings()) - (batch ? 4 : 3))
                    }, decisionFirst: decisionFirst, progress: controller.goalProgress
                ))
                let priorRecipes = PhoneRecipeStore.candidates(bundleID: request.bundleID, goal: request.goal)
                let priorPath = priorRecipes.first?.steps
                let result = await loop.run(request)
                // 沉淀成功路径：下一轮同一 App 的任务只将其作为提示词参考。
                if result.status == .completed {
                    PhoneRecipeStore.save(bundleID: request.bundleID, goal: request.goal, steps: result.steps)
                } else if result.status == .handback || result.stepVerification != nil {
                    PhoneRecipeStore.markNeedsReverify(bundleID: request.bundleID, goal: request.goal)
                }
                var fields: [String: Any] = [
                    "status": result.status.rawValue,
                    "outcome": result.status == .unknown ? "unknown" : (result.steps.isEmpty ? "not_sent" : "completed"),
                    "goal_satisfied": result.status == .completed,
                    "reason": result.reason, "steps": result.steps,
                    "reason_code": result.reasonCode.rawValue,
                    "candidate_diagnostics": Self.object(result.candidateDiagnostics),
                    "metrics": Self.object(result.metrics),
                    "retry_safe": result.steps.isEmpty && result.status != .unknown,
                ]
                if let verification = result.verification { fields["verification"] = Self.object(verification) }
                if !request.subgoals.isEmpty {
                    fields["completed_subgoals"] = result.completedSubgoals
                    fields["subgoal_count"] = request.subgoals.count
                    if let index = result.activeSubgoalIndex {
                        fields["active_subgoal_index"] = index
                        fields["active_subgoal"] = request.subgoals[index].description
                    }
                }
                if let metrics = controller.goalProgress?.metrics {
                    fields["gui_metrics"] = Self.object(metrics)
                    fields["run_share"] = metrics.runShare
                    fields["decision_step_share"] = metrics.decisionStepShare
                    fields["handbacks_per_10_steps"] = metrics.handbacksPer10Steps
                }
                if let reason = result.guiReason { fields["gui_reason"] = reason.rawValue }
                if !result.withheldFinalActions.isEmpty {
                    fields["withheld_final_actions"] = Array(result.withheldFinalActions.prefix(10))
                    fields["withheld_final_actions_hint"] = "这些最终提交/授权控件不会被自动点击；确认符合用户意图后用 phone_act 执行。"
                }
                if let continuedFrom = result.continuedFrom { fields["continued_from"] = continuedFrom.rawValue }
                if let priorPath { fields["last_successful_path"] = priorPath }
                if !priorRecipes.isEmpty {
                    fields["recipe_candidates"] = priorRecipes.map { entry in
                        [
                            "goal": entry.goal,
                            "steps": entry.steps,
                            "success_count": entry.successCount,
                            "needs_reverify": entry.needsReverify,
                        ] as [String: Any]
                    }
                }
                if let jevReason = result.jevReason { fields["jev_reason"] = jevReason }
                if request.steps != nil {
                    fields["verified_step_count"] = result.verifiedStepCount
                    if let checked = result.stepVerification { fields["step_verification"] = Self.object(checked) }
                }
                Self.addProblem(result.actionProblem, to: &fields)
                if result.status == .unknown {
                    return .outcomeUnknown([UIMessagePart.Text(text: Self.json(fields), metadata: nil)])
                }
                return await observationResult(fields: fields, observation: result.observation,
                                               needsScreenshot: result.needsScreenshot, runner: runner,
                                               requiresReplan: result.status == .handback || result.steps.isEmpty)
            }
        }
    }

    private func observeCompletedAction(action: PhoneAction, runner: PhoneRunnerClient) async -> IOSAgentToolOutcome {
        var fields: [String: Any] = [
            "outcome": "completed", "retry_safe": false,
            "visual_actions_available": false,
            "message": "动作已有执行回执；请用新观察核验效果。原截图已失效，下一次坐标动作先重新截图；不能据此宣称业务完成或重放动作。",
        ]
        if let diagnostics = await runner.latestOperationDiagnostics {
            fields["action_metrics"] = Self.object(diagnostics)
        }
        guard !Task.isCancelled, controller.canDispatchAction(runID: runID) else {
            fields["fresh_observation_available"] = false
            return .filled(Self.json(fields))
        }
        await reportActivity(.verifying)
        do {
            let settleBudget = PhoneControlPerformancePolicy.settleBudgetMs(for: action)
            let after = try await runner.observe(maxNodes: 1_000, includeScreenSize: true, settleBudgetMs: settleBudget)
            guard !Task.isCancelled, controller.canDispatchAction(runID: runID) else {
                fields["fresh_observation_available"] = false
                return .filled(Self.json(fields))
            }
            fields["fresh_observation_available"] = true
            return await observationResult(fields: fields, observation: after, needsScreenshot: false, runner: runner)
        } catch {
            // Reading the effect cannot change an acknowledged mutation to not_sent.
            fields["fresh_observation_available"] = false
            fields["observation_error"] = error.localizedDescription
            return .filled(Self.json(fields))
        }
    }

    /// At most one explicit full read per invocation. A still-truncated result stays insufficient.
    @MainActor
    final class CompletionRead {
        let runner: PhoneRunnerClient
        private var canExpand: Bool
        private var firstRead: Bool

        init(runner: PhoneRunnerClient, required: Bool, startsBeforeAction: Bool = true) {
            self.firstRead = startsBeforeAction
            self.runner = runner
            self.canExpand = required
        }

        func observe(settleBudgetMs: Int? = nil, adaptiveSettle: Bool = false) async throws -> PhoneObservation {
            let frame = try await runner.observe(maxNodes: 1_000, includeScreenSize: true,
                                                 settleBudgetMs: settleBudgetMs, adaptiveSettle: adaptiveSettle)
            if firstRead {
                firstRead = false
                return frame
            }
            guard frame.truncated, canExpand, !Task.isCancelled,
                  IOSLiveInterjectionSignal.toolPlanIsStale?() != true else { return frame }
            canExpand = false
            let full = try await runner.observe(maxNodes: 1_000, includeScreenSize: true, bypassLightweightLimit: true)
            guard full.bundleID == frame.bundleID, full.processID == frame.processID,
                  full.backend == frame.backend, full.screenBounds == frame.screenBounds else {
                throw PhoneControlProblem(.appChanged, "补全界面期间前台或屏幕发生变化。")
            }
            return full
        }
    }

    private func verifyCompletedAction(_ action: PhoneAction, expectation: IOSPhoneGoalExpectation, before: PhoneObservation?,
                                       runner: PhoneRunnerClient) async -> IOSAgentToolOutcome {
        var fields: [String: Any] = ["outcome": "completed", "retry_safe": false,
                                    "message": "动作已收到执行回执；业务效果以 verification 为准，不重放该动作。"]
        guard !Task.isCancelled, controller.ownerRunID == runID else {
            fields["verification"] = ["status": "insufficient", "reason": "run_stopped_after_action"]
            return .filled(Self.json(fields))
        }
        await reportActivity(.verifying)
        do {
            let completionRead = CompletionRead(runner: runner, required: expectation.requiresFullTree, startsBeforeAction: false)
            let result = try await IOSPhoneActionVerification.check(
                action: action, expectation: expectation, before: before, dependencies: .init(
                    observe: { try await completionRead.observe() },
                    isCurrent: { self.controller.canDispatchAction(runID: self.runID) },
                    reportWaiting: { await self.reportActivity(.waitingForUI) }))
            let after = result.observation
            let checked = result.verification
            fields["verification"] = Self.object(checked)
            fields["verification_observations"] = result.observations
            guard !Task.isCancelled, controller.ownerRunID == runID else {
                fields["verification"] = ["status": "insufficient", "reason": "run_stopped_during_verification"]
                return .filled(Self.json(fields))
            }
            let advice = await jev.adviseAfterAction(
                goal: "核验本次动作的指定界面条件", expectation: expectation,
                before: before, after: after, verification: checked, runID: runID,
                screenshotProvider: { try await runner.screenshotObservation(forDecision: true) })
            fields["next_step"] = advice.rawValue
            return await observationResult(fields: fields, observation: after,
                                           needsScreenshot: checked.needsScreenshot || advice == .needsScreenshot, runner: runner)
        } catch {
            // Observation failing after an acknowledged action does not undo it.
            fields["verification"] = ["status": "insufficient", "reason": error.localizedDescription]
            return .filled(Self.json(fields))
        }
    }

    private func observationResult(fields: [String: Any], observation: PhoneObservation?,
                                   needsScreenshot: Bool, runner: PhoneRunnerClient,
                                   requiresReplan: Bool = false) async -> IOSAgentToolOutcome {
        var fields = fields
        if let stability = observation?.screenStability { fields["screen_stability"] = Self.object(stability) }
        if let diagnostics = observation?.diagnostics { fields["observation_metrics"] = Self.object(diagnostics) }
        if let observation {
            fields["alerts"] = Self.object(observation.alerts)
            fields["alert_actions_supported"] = observation.alertActionsSupported
        }
        var parts: [UIMessagePart] = [UIMessagePart.Text(text: Self.json(fields), metadata: nil)]
        if let observation { parts.append(UIMessagePart.Text(text: observation.compactText, metadata: nil)) }
        if needsScreenshot, observation != nil, !Task.isCancelled, controller.canDispatchAction(runID: runID) {
            do {
                parts += try await screenshotEvidence(runner: runner, includeImage: true, includeScreenText: false)
            } catch {
                parts.append(UIMessagePart.Text(text: Self.json([
                    "screenshot_available": false, "reason": error.localizedDescription,
                ]), metadata: nil))
            }
        }
        if let observation {
            let latest = await runner.latestObservation
            let reusable = latest?.observationID == observation.observationID
                && controller.canDispatchAction(runID: runID) && !Task.isCancelled
            fields["observation_id"] = observation.observationID
            fields["bundle_id"] = observation.bundleID
            fields["fresh_observation_available"] = reusable
            let quality = IOSPhoneTreeQuality(observation)
            fields.merge(quality.fields) { _, new in new }
            if !reusable {
                fields["tree_quality"] = "stale"
                fields["visual_fallback_recommended"] = false
                fields["next_step_hint"] = "该观察已不可用于后续动作；任务仍获授权时重新 phone_observe，禁止重放已派发步骤。"
            } else if quality.needsVisual {
                fields["next_step_hint"] = IOSPhoneTreeQuality.visualHint
            } else {
                fields["next_step_hint"] = "已返回最新界面；若已有所需 ref，不必重复 phone_observe。固定小流程用 phone_run_flow。只规划未完成内容，禁止整体重放。"
            }
            parts[0] = UIMessagePart.Text(text: Self.json(fields), metadata: nil)
        }
        return requiresReplan ? .replanRequired(parts) : .filledParts(parts)
    }

    private func screenshotEvidence(runner: PhoneRunnerClient, includeImage: Bool,
                                    includeScreenText: Bool) async throws -> [UIMessagePart] {
        try Task.checkCancellation()
        let screenshot = try await runner.screenshotObservation()
        return try await formatScreenshotEvidence(
            screenshot,
            includeImage: includeImage,
            includeScreenText: includeScreenText
        )
    }

    private func formatScreenshotEvidence(_ screenshot: PhoneScreenshot, includeImage: Bool,
                                          includeScreenText: Bool, ocrMode: IOSPhoneScreenText.Mode = .accurate) async throws -> [UIMessagePart] {
        var parts: [UIMessagePart] = [UIMessagePart.Text(text: Self.json([
            "screenshot_observation_id": screenshot.observationID,
            "screen_width_points": screenshot.width, "screen_height_points": screenshot.height,
            "tap_point_coordinates": "x/y 是本次整张截图的 0 到 1 比例；OCR 位置也来自这张截图。无法确认控件区域时先请求图像，不重放旧坐标。",
        ]), metadata: nil)]
        if includeScreenText {
            let text = try await IOSPhoneScreenText.recognize(screenshot, mode: ocrMode)
            try Task.checkCancellation()
            guard controller.canDispatchAction(runID: runID) else { throw CancellationError() }
            parts.append(UIMessagePart.Text(text: Self.json(["screen_text": Self.object(text)]), metadata: nil))
        }
        if includeImage {
            parts.append(await Self.imagePartOffMain(screenshot.data))
            try Task.checkCancellation()
        }
        return parts
    }

    private static func object<T: Encodable>(_ value: T) -> Any {
        try! JSONSerialization.jsonObject(with: JSONEncoder().encode(value))
    }

    private static func flowReason(_ reason: String) -> String {
        switch reason.components(separatedBy: ":").first {
        case "completed": "全部步骤和最终完成条件均已核验。"
        case "task_stopped": "当前自动操作已暂停或停止；已执行的步骤保留回执。"
        case "time_budget_exhausted": "已达到流程时间预算；请根据最新界面继续。"
        case "foreground_app_changed": "前台 App 或进程发生变化，原流程已结束。"
        case "observation_backend_changed": "界面读取方式发生变化，需要重新观察。"
        case "screen_bounds_changed": "屏幕尺寸发生变化，需要重新定位。"
        case "fresh_observation_required": "没有获得新的界面证据，原流程已结束。"
        case "step_not_executable": "当前步骤的目标未能唯一定位或不可执行，需要根据最新界面重新规划。"
        case "action_not_sent": "当前步骤未发送，请依据返回的原因重新规划。"
        case "step_verification_failed": "动作已有执行回执，但该步验收条件尚未确认。"
        case "completion_not_satisfied": "步骤已结束，最终完成条件尚未确认。"
        case "invalid_request": "流程参数不符合执行条件。"
        case "observation_interrupted": "界面读取中断；已执行的步骤不能重放。"
        default: reason
        }
    }

    static func chooseGoalAction(
        jev: IOSJevPhoneControlService,
        goal: String,
        observation: PhoneObservation,
        candidates: [IOSJevPhoneControlService.Candidate],
        recentSteps: [String],
        expectation: IOSPhoneGoalExpectation?,
        runID: String,
        batch: Bool = false,
        screenshotProvider: (() async throws -> PhoneScreenshot)?
    ) async -> IOSJevPhoneControlService.Selection {
        if batch {
            let first = await jev.chooseAction(goal: goal, observation: observation, candidates: candidates,
                                               recentSteps: recentSteps, expectation: expectation, runID: runID,
                                               batch: true, screenshotProvider: screenshotProvider)
            guard case .batch(let decision) = first, decision.action == .needsImage,
                  !IOSJevPhoneControlService.needsVisualEvidence(observation),
                  jev.canSendActionScreenshots, let screenshotProvider,
                  IOSJevPhoneControlService.safeForImage(observation),
                  !Task.isCancelled, IOSLiveInterjectionSignal.toolPlanIsStale?() != true else { return first }
            return await jev.chooseAction(goal: goal, observation: observation, candidates: candidates,
                                          recentSteps: recentSteps, expectation: expectation, runID: runID,
                                          batch: true, forceImage: true, screenshotProvider: screenshotProvider)
        }
        let textChoice = await jev.chooseAction(
            goal: goal, observation: observation, candidates: candidates,
            recentSteps: recentSteps, expectation: expectation, runID: runID,
            recentStepLimit: 12,
            screenshotProvider: nil
        )
        guard IOSLiveInterjectionSignal.toolPlanIsStale?() != true, textChoice == .needsScreenshot,
              screenshotProvider != nil,
              jev.canSendActionScreenshots else {
            return textChoice
        }
        return await jev.chooseAction(
            goal: goal, observation: observation, candidates: candidates,
            recentSteps: recentSteps, expectation: expectation, runID: runID,
            recentStepLimit: 12,
            screenshotProvider: screenshotProvider
        )
    }

    func executeApprovedAddApp(arguments: String) async -> String {
        switch await execute(name: "phone_add_app", arguments: arguments, isUserInitiated: true) {
        case .filled(let text), .failed(let text), .denied(let text), .durabilityFailure(let text), .needsApproval(let text):
            return text
        case .filledParts(let parts), .replanRequired(let parts), .outcomeUnknown(let parts):
            return parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined()
        }
    }

    static func requiresAddAppDenial(
        arguments: String,
        controller: IOSPhoneControlController
    ) -> Bool {
        guard let parsed = try? request(name: "phone_add_app", arguments: arguments),
              case .addApp(let bundleID) = parsed else {
            return false
        }
        return !controller.selectedBundleIDs.contains(bundleID)
    }

    nonisolated static func addAppDenialJSON() -> String {
        json([
            "outcome": "not_sent",
            "retry_safe": true,
            "code": "app_scope_not_authorized",
            "message": "未获扩展应用范围的授权，已停手。请在手机控制设置中选择该应用。",
        ])
    }

    nonisolated static func isGoalPlanningActive() -> Bool {
        phoneActionMode() == .active
    }

    nonisolated private static func phoneActionMode() -> IOSJevMode {
        let settings = IOSSharedSettingsStore.loadPersistedJevSettings()
        return settings.canSend(useCase: .phoneActions, required: [.selectedTaskText, .phoneContent])
            ? settings.effectiveMode(for: .phoneActions) : .off
    }

    private func prepareRunner() async -> RunnerPreparation {
        guard controller.ownerRunID == runID else {
            return .outcome(.denied(Self.denial(IOSPhoneControlError.unauthorized)))
        }
        do {
            if controller.phase != .ready { await reportActivity(.connecting) }
            try Task.checkCancellation()
            _ = try await controller.start(runID: runID)
        } catch {
            // Controller.start revokes the matching owner on startup failure; await the
            // minimum cleanup needed before releasing the slot to a later run.
            await controller.stop(runID: runID)
            return .outcome(.failed(Self.startFailure(error)))
        }
        do {
            return .ready(try controller.runner(runID: runID))
        } catch {
            return .outcome(.denied(Self.denial(error)))
        }
    }

    static func actionActivity(_ action: PhoneAction) -> AgentPhoneControlActivityPhase {
        switch action {
        case .launch: .openingApp
        case .tap, .tapPoint, .longPress, .longPressPoint, .tapAlert: .tapping
        case .type, .clear: .typing
        case .swipe, .swipePoint: .swiping
        case .dismissKeyboard: .typing
        case .home: .openingApp
        case .pressButton, .lockScreen, .unlockScreen: .tapping
        }
    }

    static func completionActivity(request: Request, outcome: IOSAgentToolOutcome) -> AgentPhoneControlActivityPhase {
        switch outcome {
        case .filled, .filledParts, .replanRequired:
            if case .stop = request { return .stopped }
            return .waitingForModel
        case .outcomeUnknown: return .outcomeUnknown
        case .failed, .denied, .durabilityFailure, .needsApproval: return .failed
        }
    }

    // Internal seams keep tests focused on argument and engine-result contracts.
    enum Request: Equatable {
        case returnToAmber
        case clipboard(maxChars: Int)
        case writeClipboard(text: String)
        case system(action: String, includeScreenshot: Bool)
        case status
        case apps(query: String, offset: Int, limit: Int)
        case addApp(bundleID: String)
        case observe(maxNodes: Int, includeScreenshot: Bool, includeScreenText: Bool = false, ocrMode: IOSPhoneScreenText.Mode = .accurate)
        case act(PhoneAction)
        case verifiedAct(PhoneAction, IOSPhoneGoalExpectation)
        case runGoal(IOSPhoneGoalRequest)
        case runFlow(IOSPhoneFlowRequest)
        case scrollUntil(IOSPhoneScrollSearchRequest)
        case collectList(IOSPhoneListCollectionRequest)
        case stop(returnToAmber: Bool)
    }

    static func request(name: String, arguments: String, decisionFirst: Bool = false) throws -> Request {
        guard let data = arguments.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw InvalidArguments("参数必须是 JSON 对象。")
        }
        switch name {
        case "phone_status", "phone_return_to_amber":
            guard object.isEmpty else { throw InvalidArguments("\(name) 不接受参数。") }
            return name == "phone_status" ? .status : .returnToAmber
        case "phone_stop":
            guard Set(object.keys).isSubset(of: ["return_to_amber"]) else {
                throw InvalidArguments("phone_stop 只接受布尔参数 return_to_amber。")
            }
            struct StopArguments: Decodable { let return_to_amber: Bool? }
            let input = try JSONDecoder().decode(StopArguments.self, from: data)
            return .stop(returnToAmber: input.return_to_amber ?? true)
        case "phone_clipboard":
            guard Set(object.keys).isSubset(of: ["action", "max_chars", "text"]),
                  object["action"] == nil || object["action"] is String else { throw InvalidArguments("剪贴板参数不合法。") }
            switch object["action"] as? String ?? "read" {
            case "read":
                guard object["text"] == nil else { throw InvalidArguments("读取剪贴板不接受 text。") }
                struct Read: Decodable { let max_chars: Int? }
                let input = try JSONDecoder().decode(Read.self, from: data)
                let maximum = input.max_chars ?? 20_000
                guard (1...100_000).contains(maximum) else { throw InvalidArguments("max_chars 必须为1到100000。") }
                return .clipboard(maxChars: maximum)
            case "write":
                guard object["max_chars"] == nil, let text = object["text"] as? String, text.count <= 100_000 else {
                    throw InvalidArguments("写入需要 text，最多100000字符，不接受 max_chars。")
                }
                return .writeClipboard(text: text)
            default: throw InvalidArguments("剪贴板 action 必须为 read 或 write。")
            }
        case "phone_system":
            struct SystemArguments: Decodable { let action: String; let include_screenshot: Bool? }
            guard Set(object.keys).isSubset(of: ["action", "include_screenshot"]) else { throw InvalidArguments("系统工具包含未知参数。") }
            let input = try JSONDecoder().decode(SystemArguments.self, from: data)
            guard ["observe", "home", "volume_up", "volume_down", "lock", "unlock", "lock_state", "dismiss_keyboard"].contains(input.action) else {
                throw InvalidArguments("系统 action 不受支持。")
            }
            return .system(action: input.action, includeScreenshot: input.include_screenshot ?? false)
        case "phone_apps":
            guard Set(object.keys).isSubset(of: ["query", "offset", "limit"]) else {
                throw InvalidArguments("phone_apps 只接受 query、offset 和 limit。")
            }
            let input = try JSONDecoder().decode(ApplicationsArguments.self, from: data)
            let offset = input.offset ?? 0
            let limit = input.limit ?? 50
            guard offset >= 0, (1...100).contains(limit) else {
                throw InvalidArguments("offset 必须大于等于 0；limit 必须是 1 到 100 的整数。")
            }
            return .apps(query: (input.query ?? "").trimmingCharacters(in: .whitespacesAndNewlines), offset: offset, limit: limit)
        case "phone_add_app", "phone_launch_app":
            guard Set(object.keys) == ["bundle_id"] else {
                throw InvalidArguments("\(name) 需要且只接受 bundle_id。")
            }
            guard let bundleID = object["bundle_id"] as? String, IOSPhoneControlController.validBundleID(bundleID) else {
                throw InvalidArguments("bundle_id 必须使用 phone_apps 返回的准确 ID。")
            }
            return name == "phone_launch_app" ? .act(.launch(bundleID: bundleID)) : .addApp(bundleID: bundleID)
        case "phone_observe":
            guard Set(object.keys).isSubset(of: ["max_nodes", "include_screenshot", "include_screen_text", "ocr_mode"]) else {
                throw InvalidArguments("phone_observe 包含未知参数。")
            }
            let input = try JSONDecoder().decode(ObserveArguments.self, from: data)
            let maximum = input.maxNodes ?? 500
            guard (1...2000).contains(maximum) else {
                throw InvalidArguments("max_nodes 必须是 1 到 2000 的整数。")
            }
            guard let mode = IOSPhoneScreenText.Mode(rawValue: input.ocrMode ?? "accurate") else {
                throw InvalidArguments("ocr_mode 必须是 navigation 或 accurate。")
            }
            return .observe(maxNodes: maximum, includeScreenshot: input.includeScreenshot ?? false,
                            includeScreenText: input.includeScreenText ?? false, ocrMode: mode)
        case "phone_collect_list":
            guard Set(object.keys).isSubset(of: ["container", "direction", "max_swipes", "max_items"]) else {
                throw InvalidArguments("phone_collect_list 包含未知参数。")
            }
            try validateTargetObject(object["container"])
            let request = try JSONDecoder().decode(IOSPhoneListCollectionRequest.self, from: data)
            try request.validate()
            return .collectList(request)
        case "phone_scroll_until":
            guard Set(object.keys).isSubset(of: ["target", "container", "direction", "max_swipes"]) else {
                throw InvalidArguments("phone_scroll_until 包含未知参数。")
            }
            try validateTargetObject(object["target"])
            try validateTargetObject(object["container"])
            let request = try JSONDecoder().decode(IOSPhoneScrollSearchRequest.self, from: data)
            try request.validate()
            return .scrollUntil(request)
        case "phone_run_flow":
            guard Set(object.keys).isSubset(of: ["goal", "bundle_id", "steps", "completion"]) else {
                throw InvalidArguments("phone_run_flow 包含未知参数。")
            }
            try validateExpectationObject(object["completion"])
            guard let steps = object["steps"] as? [[String: Any]] else { throw InvalidArguments("steps 必须是有序步骤数组。") }
            for step in steps {
                guard Set(step.keys).isSubset(of: ["operation", "expectation"]) else {
                    throw InvalidArguments("流程步骤包含未知参数。")
                }
                try validateOperationObject(step["operation"])
                try validateExpectationObject(step["expectation"])
            }
            let request = try JSONDecoder().decode(IOSPhoneFlowRequest.self, from: data)
            try request.validate()
            guard IOSPhoneControlController.validBundleID(request.bundleID) else { throw InvalidArguments("bundle_id 无效。") }
            return .runFlow(request)
        case "phone_run_goal":
            guard Set(object.keys).isSubset(of: ["goal", "bundle_id", "page_anchor", "actions", "steps", "completion", "max_steps", "control_scope", "text_slots", "subgoals", "forbidden_labels", "forbidden_actions"]) else {
                throw InvalidArguments("phone_run_goal 包含未知参数。")
            }
            guard object["actions"] == nil || object["steps"] == nil else {
                throw InvalidArguments("phone_run_goal 只能提供 actions 或 steps 其中一个。")
            }
            guard object["page_anchor"] == nil || object["steps"] == nil else {
                throw InvalidArguments("phone_run_goal 的根级 page_anchor 不能与 steps 同时使用。")
            }
            if let subgoals = object["subgoals"] {
                guard let list = subgoals as? [[String: Any]] else { throw InvalidArguments("subgoals 应为数组。") }
                for step in list {
                    guard Set(step.keys).isSubset(of: ["description", "completion"]) else {
                        throw InvalidArguments("子目标只接受 description 和 completion。")
                    }
                    if let condition = step["completion"] { try validateExpectationObject(condition) }
                }
            }
            if let slots = object["text_slots"] {
                guard let list = slots as? [[String: Any]], list.count <= 4,
                      list.allSatisfy({ Set($0.keys) == ["slot_id", "purpose", "text"] }) else {
                    throw InvalidArguments("text_slots 需要最多四项 slot_id、purpose 和 text。")
                }
            }
            if object["completion"] as? [String: String] != ["kind": "goal_reached"] {
                try validateExpectationObject(object["completion"])
            }
            if let pageAnchor = object["page_anchor"] {
                try validateTargetObject(pageAnchor)
            }
            if let actions = object["actions"] {
                try validateGoalActionsObject(actions)
            }
            if let steps = object["steps"] {
                try validateSequenceStepsObject(steps)
            }
            let goalData = decisionFirst && object["max_steps"] == nil
                ? try JSONSerialization.data(withJSONObject: object.merging(["max_steps": 20]) { old, _ in old })
                : data
            let request = try JSONDecoder().decode(IOSPhoneGoalRequest.self, from: goalData)
            try request.validate()
            guard IOSPhoneControlController.validBundleID(request.bundleID) else { throw InvalidArguments("bundle_id 无效。") }
            return .runGoal(request)
        case "phone_act":
            if object.keys.contains("expectation") { try validateExpectationObject(object["expectation"]) }
            let input = try JSONDecoder().decode(ActionArguments.self, from: data)
            let keys: Set<String>
            let action: PhoneAction
            switch input.action {
            case "launch":
                // Keep already-issued phone_act calls valid for older turns.
                keys = ["action", "bundle_id"]
                action = .launch(bundleID: try required(input.bundleID, "bundle_id"))
            case "tap":
                keys = ["action", "ref"]
                action = .tap(ref: try required(input.ref, "ref"))
            case "tap_alert":
                keys = ["action", "ref"]
                action = .tapAlert(ref: try required(input.ref, "ref"))
            case "long_press":
                keys = ["action", "ref", "duration_ms"]
                let duration = input.durationMs ?? 750
                guard (300...3000).contains(duration) else { throw InvalidArguments("duration_ms 必须是 300 到 3000 的整数。") }
                action = .longPress(ref: try required(input.ref, "ref"), durationMs: duration)
            case "long_press_point":
                keys = ["action", "observation_id", "x", "y", "duration_ms"]
                let duration = input.durationMs ?? 750
                guard (300...3000).contains(duration), let x = input.x, let y = input.y,
                      x.isFinite, y.isFinite, (0..<1).contains(x), (0..<1).contains(y) else {
                    throw InvalidArguments("long_press_point 需要最新截图的比例位置，duration_ms 为 300 到 3000。")
                }
                action = .longPressPoint(observationID: try required(input.observationID, "observation_id"),
                                        x: x, y: y, durationMs: duration)
            case "tap_point":
                keys = ["action", "observation_id", "x", "y"]
                guard let x = input.x, let y = input.y,
                      x.isFinite, y.isFinite, (0..<1).contains(x), (0..<1).contains(y) else {
                    throw InvalidArguments("tap_point 的 x/y 必须是整张最新截图上的位置比例，范围 0 <= x,y < 1，不是像素坐标。")
                }
                action = .tapPoint(observationID: try required(input.observationID, "observation_id"), x: x, y: y)
            case "swipe_point":
                keys = ["action", "observation_id", "x", "y", "end_x", "end_y"]
                guard let x = input.x, let y = input.y, let endX = input.endX, let endY = input.endY,
                      [x, y, endX, endY].allSatisfy({ $0.isFinite && (0..<1).contains($0) }),
                      x != endX || y != endY else {
                    throw InvalidArguments("swipe_point 需要最新截图上不同的起点 x/y 和终点 end_x/end_y，范围均为 0 <= 值 < 1，不是像素坐标。")
                }
                action = .swipePoint(observationID: try required(input.observationID, "observation_id"),
                                     startX: x, startY: y, endX: endX, endY: endY)
            case "type":
                keys = ["action", "ref", "text", "submit"]
                let text = try required(input.text, "text")
                // submit presses the keyboard's return key after the text (a chat's 发送 key):
                // send buttons living on the keyboard are not in the App's accessibility tree.
                action = .type(ref: try required(input.ref, "ref"), text: input.submit == true ? text + "\u{E007}" : text)
            case "clear":
                keys = ["action", "ref"]
                action = .clear(ref: try required(input.ref, "ref"))
            case "swipe":
                keys = ["action", "ref", "direction"]
                guard let direction = input.direction.flatMap(PhoneSwipeDirection.init(rawValue:)) else {
                    throw InvalidArguments("direction 必须是 up、down、left 或 right。")
                }
                action = .swipe(ref: try required(input.ref, "ref"), direction: direction)
            default:
                throw InvalidArguments("action 必须是 tap、tap_point、tap_alert、long_press、long_press_point、type、clear、swipe 或 swipe_point。打开应用请用 phone_launch_app。")
            }
            guard Set(object.keys).isSubset(of: keys.union(["expectation"])) else {
                if input.action == "launch" {
                    throw InvalidArguments("打开应用请用 phone_launch_app，只传 bundle_id。等返回新界面后再操作。")
                }
                throw InvalidArguments("\(input.action) 包含不适用的参数。")
            }
            if let expectation = input.expectation {
                try validateExpectationObject(object["expectation"])
                try expectation.validate()
                return .verifiedAct(action, expectation)
            }
            return .act(action)
        default:
            throw InvalidArguments("未知的手机控制工具：\(name)。")
        }
    }

    private static func validateOperationObject(_ value: Any?) throws {
        guard let object = value as? [String: Any],
              Set(object.keys).isSubset(of: ["action", "target", "text", "direction"]) else {
            throw InvalidArguments("语义动作包含未知参数或不是对象。")
        }
        try validateTargetObject(object["target"])
    }

    private static func validateExpectationObject(_ value: Any?) throws {
        guard let object = value as? [String: Any] else {
            throw InvalidArguments("验收条件必须是包含 kind 和 target 的对象。")
        }
        let unknown = Set(object.keys).subtracting(["kind", "target", "value", "anchor"])
        guard unknown.isEmpty else {
            throw InvalidArguments("验收条件包含未知字段：\(unknown.sorted().joined(separator: ", "))；label、identifier、type、region 必须放在 target 内。")
        }
        guard object["kind"] != nil, object["kind"] as? String != "goal_reached", object["target"] != nil else {
            throw InvalidArguments("验收条件缺少 kind 或 target。")
        }
        if object["kind"] as? String == "enabled", object.keys.contains("value") || object.keys.contains("anchor") {
            throw InvalidArguments("enabled 仅接受 kind 和 target。")
        }
        try validateTargetObject(object["target"])
        if let anchor = object["anchor"] { try validateTargetObject(anchor) }
    }

    private static func validateGoalActionsObject(_ value: Any?) throws {
        guard let actions = value as? [[String: Any]] else {
            throw InvalidArguments("actions 必须是动作数组。")
        }
        for action in actions {
            guard Set(action.keys).isSubset(of: ["action", "target", "text", "direction"]) else {
                throw InvalidArguments("候选动作包含未知参数。")
            }
            try validateTargetObject(action["target"])
        }
    }

    private static func validateSequenceStepsObject(_ value: Any?) throws {
        guard let steps = value as? [[String: Any]] else {
            throw InvalidArguments("steps 必须是步骤数组。")
        }
        for step in steps {
            guard Set(step.keys).isSubset(of: ["page_anchor", "actions", "expectation", "wait_for_stability"]) else {
                throw InvalidArguments("步骤包含未知参数。")
            }
            try validateTargetObject(step["page_anchor"])
            try validateGoalActionsObject(step["actions"])
            try validateExpectationObject(step["expectation"])
            if let wait = step["wait_for_stability"], !(wait is Bool) {
                throw InvalidArguments("wait_for_stability 必须是布尔值。")
            }
        }
    }

    private static func validateTargetObject(_ value: Any?) throws {
        guard let object = value as? [String: Any], Set(object.keys).isSubset(of: ["label", "identifier", "type", "region"]) else {
            throw InvalidArguments("目标仅接受精确 label、identifier、元素 type 和 region。")
        }
        guard object["label"] != nil || object["identifier"] != nil else {
            throw InvalidArguments("目标至少需要 label 或 identifier；type 和 region 不能单独定位目标。")
        }
        if let region = object["region"] {
            guard let bounds = region as? [String: Any], Set(bounds.keys) == ["x", "y", "width", "height"] else {
                throw InvalidArguments("region 必须且仅包含屏幕比例 x、y、width、height。")
            }
        }
    }

    /// Screenshot sent to the model: downscaled JPEG (see IOSPhoneScreenshotEncoder);
    /// the original PNG is kept only when re-encoding fails or would not shrink it.
    /// Off the main actor: decoding and re-encoding a full-resolution screenshot takes tens of ms.
    static func imagePartOffMain(_ png: Data) async -> UIMessagePart.Image {
        let url = await Task.detached(priority: .userInitiated) { modelImageURL(png) }.value
        return UIMessagePart.Image(url: url, metadata: nil)
    }

    nonisolated static func modelImageURL(_ png: Data) -> String {
        if let encoded = IOSPhoneScreenshotEncoder.encodeCompactForPhoneControl(png), encoded.data.count < png.count {
            return encoded.dataURL
        }
        return "data:image/png;base64,\(png.base64EncodedString())"
    }

    static func actionOutcome(_ result: PhoneActionResult) -> IOSAgentToolOutcome {
        switch result {
        case .completed:
            return .filled(json([
                "outcome": "completed", "retry_safe": false,
                "message": "控制 runner 已返回执行回执。请重新 phone_observe 验证业务效果，不要重放同一动作。界面未变化不证明控制连接失效；截图点击请对照新截图核对目标中心与刚才的位置。",
            ]))
        case .unsent(let problem):
            let text = json(problemFields(problem, outcome: "not_sent", retrySafe: problem.kind != .previousOutcomeUnknown))
            return isDenied(problem) ? .denied(text) : .failed(text)
        case .unknown(let problem):
            let text = json(problemFields(problem, outcome: "unknown", retrySafe: false))
            return .outcomeUnknown([UIMessagePart.Text(text: text, metadata: nil)])
        }
    }

    private static func startFailure(_ error: Error) -> String {
        json([
            "outcome": "not_sent", "retry_safe": false,
            "code": "phone_control_start_failed",
            "message": "本机手机控制会话启动失败；本次未发送任何手机动作。",
            "detail": error.localizedDescription,
        ])
    }

    private enum RunnerPreparation {
        case ready(PhoneRunnerClient)
        case outcome(IOSAgentToolOutcome)
    }

    private static func readFailure(_ error: Error) -> IOSAgentToolOutcome {
        if let problem = error as? PhoneControlProblem {
            var fields = problemFields(problem, outcome: "not_sent", retrySafe: true)
            if fields["tree_quality"] == nil { fields["tree_quality"] = "unavailable" }
            let text = json(fields)
            return isDenied(problem) ? .denied(text) : .failed(text)
        }
        return .failed(json([
            "outcome": "not_sent", "retry_safe": true,
            "code": "observation_failed", "tree_quality": "unavailable", "message": error.localizedDescription,
        ]))
    }

    private static func applicationFailure(_ error: Error) -> IOSAgentToolOutcome {
        if let error = error as? IOSPhoneControlError, case .unauthorized = error {
            return .denied(denial(error))
        }
        if let problem = error as? PhoneControlProblem {
            let result = json(problemFields(problem, outcome: "not_sent", retrySafe: !isDenied(problem)))
            return isDenied(problem) ? .denied(result) : .failed(result)
        }
        return .failed(json([
            "outcome": "not_sent", "retry_safe": false,
            "code": "phone_app_catalog_failed", "message": error.localizedDescription,
        ]))
    }

    private static func isDenied(_ problem: PhoneControlProblem) -> Bool {
        problem.kind == .appOutOfScope || problem.kind == .stopped
            || problem.kind == .previousOutcomeUnknown
    }

    private static func problemFields(_ problem: PhoneControlProblem, outcome: String, retrySafe: Bool) -> [String: Any] {
        var fields: [String: Any] = ["outcome": outcome, "retry_safe": retrySafe]
        addProblem(problem, to: &fields)
        return fields
    }

    // These describe the failed step. The enclosing tool owns its aggregate outcome and retry policy.
    static func addProblem(_ problem: PhoneControlProblem?, to fields: inout [String: Any]) {
        guard let problem else { return }
        fields["code"] = problem.kind.rawValue
        fields["message"] = problem.message
        fields["dropped_before_execution"] = problem.wasDroppedBeforeExecution
        if [.staleObservation, .appChanged].contains(problem.kind) {
            fields["tree_quality"] = "stale"
        }
        if let status = problem.statusCode { fields["http_status"] = status }
        if let code = problem.runnerCode { fields["runner_code"] = code }
    }

    private static func denial(_ error: Error) -> String {
        json([
            "outcome": "not_sent", "retry_safe": false,
            "code": "run_not_authorized", "message": error.localizedDescription,
        ])
    }

    private static func required(_ value: String?, _ name: String) throws -> String {
        guard let value, !value.isEmpty else {
            throw InvalidArguments("\(name) 是必填的非空字符串。")
        }
        return value
    }

    nonisolated private static func json(_ value: [String: Any]) -> String {
        // All result fields are primitives, so serialization cannot fail.
        let data = try! JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    private struct ApplicationsArguments: Decodable {
        let query: String?
        let offset: Int?
        let limit: Int?
    }

    private struct ObserveArguments: Decodable {
        let maxNodes: Int?
        let includeScreenshot: Bool?
        let includeScreenText: Bool?
        let ocrMode: String?
        enum CodingKeys: String, CodingKey {
            case ocrMode = "ocr_mode", maxNodes = "max_nodes", includeScreenshot = "include_screenshot", includeScreenText = "include_screen_text"
        }
    }

    private struct ActionArguments: Decodable {
        let action: String
        let bundleID: String?
        let ref: String?
        let text: String?
        let direction: String?
        let observationID: String?
        let x: Double?
        let y: Double?
        let endX: Double?
        let endY: Double?
        let durationMs: Int?
        let submit: Bool?
        let expectation: IOSPhoneGoalExpectation?
        enum CodingKeys: String, CodingKey {
            case action, bundleID = "bundle_id", ref, text, direction, submit
            case observationID = "observation_id", x, y
            case endX = "end_x", endY = "end_y", expectation
            case durationMs = "duration_ms"
        }
    }

    private struct InvalidArguments: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}

// MARK: - Deterministic Single-Step Short-Circuit Policy

struct VoicePhonePlan: Sendable {
    enum Command: Equatable { case home, back, launch(String, String) }
    let tool: String
    let input: String
    let bundle: String
    let reply: String
    var summaryOnly = false

    static func command(_ raw: String, names: [String: String], allowed: Set<String>) -> Command? {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.last == "。" { text.removeLast() }
        if text == "回到桌面" { return .home }
        if text == "返回" { return allowed.isEmpty ? nil : .back }
        guard text.hasPrefix("打开") || text.hasPrefix("启动"),
              case .openApp = IOSPhoneControlShortCircuitPolicy.parseDirectUserIntent(text) else { return nil }
        let name = text.dropFirst(2).trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name.count <= 18, !name.contains("?"), !name.contains("？"),
              !name.hasSuffix("吗"), !name.hasSuffix("吧") else { return nil }
        let matches = names.filter { $0.value.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1, let id = matches.keys.first, allowed.contains(id),
              id.lowercased() != "com.apple.preferences" else { return nil }
        return .launch(id, name)
    }

    @MainActor static func backRef(on screen: PhoneObservation) -> String? {
        guard !screen.truncated, screen.alerts.isEmpty else { return nil }
        var barDepth: Int?
        var match: String?
        for node in screen.nodes {
            if let depth = barDepth, node.depth <= depth { barDepth = nil }
            if node.type == "XCUIElementTypeNavigationBar", !node.covered { barDepth = node.depth }
            guard barDepth != nil, node.type == "XCUIElementTypeButton", node.enabled, !node.covered,
                  node.label == "返回" || node.label == "Back", let ref = node.ref else { continue }
            guard match == nil, IOSPhoneActionRisk.assess(.tap(ref: ref), on: screen) == .reuse else { return nil }
            match = ref
        }
        return match
    }

    func chunk() -> MessageChunk {
        let call = UIMessagePart.Tool(toolCallId: UUID().uuidString, toolName: tool, input: input, output: [],
                                      approvalState: ToolApprovalState.Auto.shared, streamIndex: nil, metadata: nil)
        let base = UIMessage.companion.assistant(prompt: "")
        let message = UIMessage(id: base.id, role: .assistant, parts: [call], annotations: [],
                                createdAt: base.createdAt, finishedAt: nil, modelId: nil, usage: nil, translation: nil)
        return MessageChunk(id: UUID().uuidString, model: "local-phone",
                            choices: [UIMessageChoice(index: 0, delta: nil, message: message, finishReason: "tool_calls")], usage: nil)
    }
}

/// Recognizes unambiguous single-step phone control commands (open App / home / back / single explicit swipe)
/// so `IOSAgentToolEngine` can return a deterministic reply right after a completed tool receipt without
/// spending an extra LLM summary round-trip.
enum IOSPhoneControlShortCircuitPolicy {
    enum DirectIntent: Equatable {
        case openApp(targetName: String)
        case home
        case back
        case swipe(directionLabel: String?)
    }

    private static let appNamesByBundle = [
        "com.tencent.xin": ["微信", "wechat"],
        "com.xingin.discover": ["小红书", "rednote"],
        "com.taobao.taobao4iphone": ["淘宝"],
        "com.ss.iphone.ugc.aweme": ["抖音"],
        "com.xunmeng.pinduoduo": ["拼多多"],
        "com.360buy.jdmobile": ["京东"],
        "com.meituan.imeituan": ["美团"],
        "tv.danmaku.bilianime": ["哔哩哔哩", "b站", "bilibili"],
        "com.sina.weibo": ["微博"],
        "com.alipay.iphoneclient": ["支付宝"],
        "com.apple.preferences": ["设置", "settings"],
        "com.apple.mobilesafari": ["safari"],
    ]

    private static let compoundSeparators = [
        "然后", "再", "并且", "并", "接着", "顺便", "之后", "帮我查", "搜索", "搜一下",
        "发给", "发送", "回复", "看看", "告诉我", "截图", "点击", "输入", "买", "下单",
        "，", ",", "；", ";", " and ", " then "
    ]

    static func parseDirectUserIntent(_ rawText: String) -> DirectIntent? {
        let trimmed = rawText
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "。！!？? "))
        guard !trimmed.isEmpty, trimmed.count <= 28 else { return nil }
        let lowered = trimmed.lowercased()
        if compoundSeparators.contains(where: { lowered.contains($0) }) {
            return nil
        }

        // 1. Home
        let homePatterns: Set<String> = [
            "回到桌面", "回桌面", "返回桌面", "回主屏幕", "回到主屏幕", "返回主屏幕",
            "帮我回到桌面", "帮我回桌面", "go home", "home screen"
        ]
        if homePatterns.contains(lowered) {
            return .home
        }

        // 2. Back
        let backPatterns: Set<String> = [
            "返回", "返回上一页", "退回上一页", "回到上一页", "退回", "上一页",
            "帮我返回", "帮我返回上一页", "go back", "back"
        ]
        if backPatterns.contains(lowered) {
            return .back
        }

        // 3. Single explicit swipe
        let swipeMap: [(matches: [String], label: String?)] = [
            (["往上滑", "向上滑", "往上滑动", "向上滑动", "往上滑一下", "向上滑一下", "往上翻", "向上滚动", "swipe up"], "向上"),
            (["往下滑", "向下滑", "往下滑动", "向下滑动", "往下滑一下", "向下滑一下", "往下翻", "向下滚动", "swipe down"], "向下"),
            (["往左滑", "向左滑", "左滑", "左滑一下", "向左滑动", "swipe left"], "向左"),
            (["往右滑", "向右滑", "右滑", "右滑一下", "向右滑动", "swipe right"], "向右"),
            (["滑一下", "滑动一下"], nil),
        ]
        for entry in swipeMap {
            let stripped = lowered
                .replacingOccurrences(of: "帮我", with: "")
                .replacingOccurrences(of: "请", with: "")
                .trimmingCharacters(in: .whitespaces)
            if entry.matches.contains(stripped) {
                return .swipe(directionLabel: entry.label)
            }
        }

        // 4. Open App
        let openPrefixes = ["帮我打开", "请打开", "打开", "帮我启动", "启动", "切换到", "切到", "open "]
        for prefix in openPrefixes {
            if lowered.hasPrefix(prefix) {
                var target = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                for suffix in ["一下", "吧"] where target.hasSuffix(suffix) {
                    target = String(target.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
                    break
                }
                guard !target.isEmpty, target.count <= 18,
                      !target.contains("里面"), !target.contains("里的"), !target.contains("中的") else {
                    return nil
                }
                return .openApp(targetName: target)
            }
        }

        return nil
    }

    static func directReplyIfEligible(
        messages: [UIMessage],
        voicePlan: VoicePhonePlan? = nil,
        batchOutputs: [(tool: UIMessagePart.Tool, parts: [UIMessagePart])]
    ) -> String? {
        guard batchOutputs.count == 1, let single = batchOutputs.first else { return nil }
        let toolName = single.tool.toolName
        guard toolName == "phone_act" || toolName == "phone_system" || toolName == "phone_launch_app" else { return nil }

        guard let latestUserText = messages.last(where: { $0.role == MessageRole.user })?
            .parts
            .compactMap({ ($0 as? UIMessagePart.Text)?.text })
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines),
              let intent = parseDirectUserIntent(latestUserText) else {
            return nil
        }

        // Parse tool input JSON
        guard let inputData = single.tool.input.data(using: .utf8),
              let inputObj = (try? JSONSerialization.jsonObject(with: inputData)) as? [String: Any] else {
            return nil
        }
        let action = (inputObj["action"] as? String)?.lowercased()

        guard let output = firstJSONObject(in: single.parts),
              output["outcome"] as? String == "completed",
              output["fresh_observation_available"] as? Bool == true,
              let alerts = output["alerts"] as? [[String: Any]], alerts.isEmpty,
              let foreground = (output["bundle_id"] as? String)?.lowercased() else { return nil }
        let verification = (output["verification"] as? [String: Any])?["status"] as? String
        guard output["verification"] == nil || verification == "satisfied" else { return nil }

        // The lock screen also belongs to SpringBoard.
        if foreground == "com.apple.springboard", output["locked"] as? Bool != false { return nil }
        if let voicePlan {
            let matchesInput = voicePlan.summaryOnly
                ? inputObj["bundle_id"] as? String == voicePlan.bundle && inputObj.count == 1
                : single.tool.input == voicePlan.input
            guard single.tool.toolName == voicePlan.tool, matchesInput,
                  foreground == voicePlan.bundle.lowercased(),
                  output["status"] == nil || output["status"] as? String == "completed",
                  output["error"] == nil, output["observation_error"] == nil else { return nil }
            return voicePlan.reply
        }
        switch intent {
        case .openApp(let targetName):
            let target = targetName.lowercased()
            guard toolName == "phone_launch_app" || (toolName == "phone_act" && action == "launch"),
                  (inputObj["bundle_id"] as? String)?.lowercased() == foreground,
                  target == foreground || appNamesByBundle[foreground]?.contains(target) == true else { return nil }
            return "已打开\(targetName)。"
        case .home:
            guard toolName == "phone_system", action == "home", foreground == "com.apple.springboard" else { return nil }
            return "已回到桌面。"
        case .back:
            return nil
        case .swipe(let directionLabel):
            guard toolName == "phone_act", action == "swipe", verification == "satisfied" else { return nil }
            let directions = ["向上": "up", "向下": "down", "向左": "left", "向右": "right"]
            if let directionLabel {
                guard let direction = directions[directionLabel], inputObj["direction"] as? String == direction else { return nil }
                return "已\(directionLabel)滑动。"
            }
            return "已完成滑动。"
        }
    }

    private static func firstJSONObject(in parts: [UIMessagePart]) -> [String: Any]? {
        for part in parts {
            guard let text = (part as? UIMessagePart.Text)?.text,
                  let data = text.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                continue
            }
            return obj
        }
        return nil
    }
}
