import Foundation
@preconcurrency import Shared

/// A single continuation request. Never overwrite the run's chat provider or tool registry.
public struct AutomationModelRoute: @unchecked Sendable {
    let provider: ProviderSetting
    let params: TextGenerationParams
    let transport: any IOSAgentTextProvider

    /// Immutable KMP request snapshot. The engine waits for the main actor before proceeding.
    public struct Input: @unchecked Sendable {
        let messages: [UIMessage]
        let params: TextGenerationParams
    }

    #if os(iOS)
    let settings: Settings

    @MainActor
    func fits(_ input: Input) -> Bool {
        // Validate the final transcript without fitting again or repeating upload side effects.
        (try? IOSContextCompactionCoordinator.shared.finalizedMessagesForRequest(
            input.messages, settings: settings, params: input.params, preserveMessageOrder: true
        )) != nil
    }
    #endif
    var followsChat = false

    func prepareStep(_ step: IOSAgentProviderStep, tools: [Tool]) async throws -> IOSAgentProviderStep.PreparedStepRequest? {
        do {
            return try await step.prepareStepRequest(providerSetting: provider, params: params.replacingTools(tools))
        } catch {
            #if os(macOS)
            // OAuth and Magpie resolve here. No generation has been dispatched yet.
            try Task.checkCancellation()
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw error }
            return nil
            #else
            throw error
            #endif
        }
    }

    static func accepts(_ messages: [UIMessage], model: Model) -> Bool {
        let inputs = model.inputModalities.isEmpty
            ? ModelRegistry.shared.MODEL_INPUT_MODALITIES.getData(modelId: model.modelId) as? [Modality] ?? []
            : model.inputModalities
        func supported(_ part: UIMessagePart) -> Bool {
            switch part {
            case is UIMessagePart.Image: return inputs.contains(.image)
            case is UIMessagePart.Audio: return inputs.contains(.audio)
            case is UIMessagePart.Video: return inputs.contains(.video)
            case let tool as UIMessagePart.Tool: return tool.output.allSatisfy(supported)
            default: return true
            }
        }
        return messages.allSatisfy { $0.parts.allSatisfy(supported) }
    }

    static func continuesAutomation(_ messages: [UIMessage]) -> Bool {
        guard let last = messages.last(where: { $0.role != .system }), last.role == .assistant else { return false }
        let tools = last.getTools()
        return !tools.isEmpty && tools.allSatisfy { tool in
            guard !tool.output.isEmpty else { return false }
            switch tool.toolName {
            #if os(iOS)
            case "phone_apps", "phone_launch_app", "phone_observe", "phone_act", "phone_system",
                 "phone_scroll_until", "phone_collect_list", "phone_clipboard",
                 "wm_open", "wm_navigate", "wm_tab_new", "wm_tab_list", "wm_back", "wm_forward",
                 "wm_snapshot", "wm_visual_snapshot", "wm_visual_read", "wm_click", "wm_tap",
                 "wm_type", "wm_keys", "wm_scroll", "wm_select", "wm_find", "wm_wait", "wm_get",
                 "wm_act", "wm_observe", "wm_screenshot", "wm_eval":
                return true
            case "phone_run_goal", "phone_run_flow", "wm_run_goal":
                return needsReplan(tool)
            #else
            case DesktopMacUITools.snapshot, DesktopMacUITools.act:
                return true
            case DesktopMacUITools.run:
                return needsReplan(tool)
            #endif
            default:
                return false
            }
        }
    }

    private static func needsReplan(_ tool: UIMessagePart.Tool) -> Bool {
        guard let text = tool.output.first as? UIMessagePart.Text,
              let fields = try? JSONSerialization.jsonObject(with: Data(text.text.utf8)) as? [String: Any],
              let status = fields["status"] as? String else { return false }
        let handBack = ["goal_reached", "loop_detected", "oscillation", "correction_limit", "user_redirected", "task_stopped"]
        return GUIHandbackReason(rawValue: status) != nil && !handBack.contains(status)
            && !handBack.contains(fields["reason_code"] as? String ?? "")
    }
}
