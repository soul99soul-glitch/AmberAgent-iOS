import Foundation
@preconcurrency import Shared

/// Request-only guidance and automatic effort for an already active phone task.
/// Adds no canonical system message and preserves the user's saved reasoning choice.
enum IOSPhoneAutomationRequestPolicy {
    static let sectionName = "phone_execution"
    private static let launchPrompt = "Open apps with phone_launch_app using only bundle_id from phone_apps. Check the fresh screen before searching, typing or swiping."
    static let planningPrompt = """
    For phone tasks, understand the current screen once, then execute the known work:
    - For multi-step interactions within the same page (such as toggling filters, selecting options, or choosing among dynamic/same-name candidates), prefer one phone_run_goal call (goal, bundle_id, completion, and page_anchor for the current header) over separate phone_act calls.
    - When a short sequence has unique, unambiguous targets and each step has an independent observable postcondition (including text typing), use phone_run_flow instead of separate phone_act calls.
    - Hand back on page semantic change, unexpected state, an unknown page, a final commit lacking user authorization, or a new visual decision. Do not invent future targets or feedback labels.
    - Use phone_act only for isolated gestures or text input, visual coordinate taps, or already authorized final commits. Omit fields unrelated to the action.
    - Reuse the fresh tree returned by an action; when truncated=false, omitted counts only unlabeled empty layout containers, so do not repeat phone_observe when the needed elements are already displayed. Preserve authorization, unknown-result stops and completed-step receipts.
    """

    static let decisionPrompt = """
    Use phone_run_goal as the default for dynamic multi-step work in the current authorized app. Give the remaining goal, exact bundle_id and observable completion. If the final UI is not predictable, use completion.kind=goal_reached and verify the returned screen before reporting success. Supply exact non-sensitive input in text_slots. Cross pages within the same app unless a specific page_anchor is required.
    - Use a deterministic flow for known steps with unique verifiable results, and dedicated list or scroll tools for collection or lookup. Reserve single actions for isolated gestures, exact input, visual targeting, authorized final submission or one necessary correction.
    - Never queue another screen change behind a goal. Reuse fresh evidence. After a handback, inspect the blocker and correct only the remaining work. Do not repeat a stalled path. Stop on unknown outcome and never replay completed actions. Respect the user's authorization without asking again for an already authorized action.
    """

    static let flowPlanningPrompt = """
    For phone tasks, understand the current screen once, then execute the known work:
    - Goal routing is currently inactive. When a short sequence has unique, unambiguous targets and each step has an independent observable postcondition (including multi-step taps or text typing), use phone_run_flow instead of separate phone_act calls.
    - For dynamic or ambiguous multi-step pages where targets depend on intermediate screen changes, observe the current state and use phone_run_flow for deterministic sub-sequences or phone_act for single actions.
    - Hand back on page semantic change, unexpected state, an unknown page, a final commit lacking user authorization, or a new visual decision. Do not invent future targets or feedback labels.
    - Use phone_act only for isolated gestures or text input, visual coordinate taps, or already authorized final commits. Omit fields unrelated to the action.
    - Reuse the fresh tree returned by an action; when truncated=false, omitted counts only unlabeled empty layout containers, so do not repeat phone_observe when the needed elements are already displayed. Preserve authorization, unknown-result stops and completed-step receipts.
    """

    nonisolated(unsafe) static var liveGoalPlanningActiveProvider: @Sendable () -> Bool = { true }

    static let presentationPrompt = """
    - Keep the user informed at meaningful milestones. After capturing the requested content or detecting a relevant change, use phone_return_to_amber before substantial analysis, writing or presenting results. Write a concise assistant update with the finding and next step, then continue the requested work in the conversation. Do this even when the user is not watching; do not leave the useful output hidden behind another app.
    - For monitoring, capture the relevant evidence, return to Amber to process and show it, then launch the target app again only when another observation is needed. Choose app switches at task boundaries, not between routine taps. Respect an explicit user request to leave a target app visible: finish phone control with phone_stop(return_to_amber=false) so automatic terminal return will not override it. Do not claim indefinite monitoring: this is a local run subject to iOS background limits.
    - phone_return_to_amber verifies foreground and opens this run's conversation. Its activation receipt alone is not proof that Amber is visible. After a switch, old refs and screenshots are invalid; use the fresh observation from launch before acting again. An unknown result stops all further phone actions, including app switching.
    - Use phone_system to inspect system UI or return Home when the task needs it; system permission buttons still require the user's authorization. Read copied text with phone_clipboard only when needed for this task, with Amber in the foreground; a missing value can mean access was denied, not an empty clipboard.
    """

    static func isPlanningMessage(_ message: UIMessage) -> Bool {
        message.role == .system && message.parts.contains {
            IosToolOutputJsonBridge.shared.metadataString(part: $0, key: "amber_prompt_section") == sectionName
        }
    }

    /// This projection is for one model request only. The run's executor and
    /// authorization tables remain intact for pending calls and ledger replay.
    static func projectTools(_ params: TextGenerationParams, route: IOSPhoneDriverRoute?) -> TextGenerationParams {
        guard let route, route.preferred == .decisionFirst,
              let goalIndex = params.tools.firstIndex(where: { $0.name == "phone_run_goal" }) else { return params }
        var tools = params.tools
        if route.effective == .decisionFirst {
            guard let first = tools.firstIndex(where: { IOSPhoneControlToolCatalog.isPhoneTool(name: $0.name) }),
                  first != goalIndex else { return params }
            let goal = tools.remove(at: goalIndex)
            tools.insert(goal, at: first)
        } else {
            tools.remove(at: goalIndex)
        }
        return params.replacingTools(tools)
    }

    static func requestMessages(
        _ messages: [UIMessage],
        tools: [Tool],
        goalPlanningActive: Bool = true, decisionFirst: Bool = false
    ) -> [UIMessage] {
        let retained = messages.compactMap(removingPlanningMessage)
        let useDecision = goalPlanningActive && decisionFirst && tools.contains { $0.name == "phone_run_goal" }
        guard useDecision || tools.contains(where: { $0.name == "phone_run_flow" }) else { return retained }
        let names = Set(tools.map(\.name))
        let hasPresentationTools = Set(["phone_return_to_amber", "phone_clipboard", "phone_system"]).isSubset(of: names)
        let selectedPlanningPrompt = (goalPlanningActive && names.contains("phone_run_goal"))
            ? planningPrompt
            : flowPlanningPrompt
        var text = useDecision ? decisionPrompt : selectedPlanningPrompt
        if names.contains("phone_launch_app") { text += "\n" + launchPrompt }
        if hasPresentationTools { text += "\n" + presentationPrompt }
        return [PromptTranscript.shared.sectionMessage(name: sectionName, text: text)] + retained
    }

    private static func removingPlanningMessage(_ message: UIMessage) -> UIMessage? {
        guard message.role == .system else { return message }
        var changed = false
        let parts = message.parts.compactMap { part -> UIMessagePart? in
            if IosToolOutputJsonBridge.shared.metadataString(part: part, key: "amber_prompt_section") == sectionName {
                changed = true
                return nil
            }
            // Legacy endpoints coalesce system sections before handoff and lose
            // section metadata. Remove only our exact text from that merged part.
            guard let text = part as? UIMessagePart.Text else { return part }
            let retained = [planningPrompt, flowPlanningPrompt, decisionPrompt, launchPrompt, presentationPrompt].reduce(text.text) {
                $0.replacingOccurrences(of: $1, with: "")
            }
            guard retained != text.text else { return part }
            changed = true
            return retained.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil : PromptTranscript.shared.doCopyText(part: text, text: retained)
        }
        guard changed else { return message }
        guard !parts.isEmpty else { return nil }
        return UIMessage(
            id: message.id, role: message.role, parts: parts, annotations: message.annotations,
            createdAt: message.createdAt, finishedAt: message.finishedAt, modelId: message.modelId,
            usage: message.usage, translation: message.translation)
    }

    /// Only the latest batch can request deeper reasoning. A later tool call,
    /// new user turn or screen text containing the same words cannot trigger it.
    static func needsDeepCorrection(_ messages: [UIMessage]) -> Bool {
        guard let latest = messages.last(where: { $0.role != .system }), latest.role == .assistant else { return false }
        return latest.parts.contains { part in
            guard let tool = part as? UIMessagePart.Tool, tool.toolName == "phone_run_goal",
                  let receipt = tool.output.first as? UIMessagePart.Text,
                  let fields = try? JSONSerialization.jsonObject(with: Data(receipt.text.utf8)) as? [String: Any],
                  let reason = fields["reason_code"] as? String else { return false }
            return reason == "loop_detected" || reason == "oscillation"
        }
    }

    static func requestParams(
        _ params: TextGenerationParams,
        provider: ProviderSetting,
        automaticReasoning: Bool,
        activePhoneSession: Bool,
        messages: [UIMessage] = []
    ) -> TextGenerationParams {
        guard automaticReasoning, activePhoneSession,
              params.tools.contains(where: { IOSPhoneControlToolCatalog.isPhoneTool(name: $0.name) }),
              !needsDeepCorrection(messages),
              params.model.abilities.contains(.reasoning),
              params.model.reasoningOptions(provider: provider).contains(where: { $0.level == .low }),
              params.reasoningLevel != .off, params.reasoningLevel != .low else { return params }
        return params.replacingReasoningLevel(.low)
    }
}
