import Foundation
import CryptoKit

enum IOSCapabilityStatus: String, CaseIterable, Identifiable {
    case supported
    case degraded
    case requiresEntitlement
    case requiresExtensionTarget
    case requiresSystemSettings
    case unsupported

    var id: String { rawValue }

    var title: String {
        switch self {
        case .supported: "Supported"
        case .degraded: "Requires foreground system UI"
        case .requiresEntitlement: "Requires entitlement"
        case .requiresExtensionTarget: "Requires extension"
        case .requiresSystemSettings: "Requires Settings"
        case .unsupported: "Unavailable on iOS"
        }
    }
}

enum IOSCapabilityRisk: String, CaseIterable, Identifiable {
    case normal
    case sensitive
    case high

    var id: String { rawValue }

    var title: String {
        switch self {
        case .normal: "Normal"
        case .sensitive: "Sensitive"
        case .high: "High"
        }
    }
}

enum IOSCapabilityDomain: String, CaseIterable, Identifiable {
    case agentMemory
    case filesAndPhotos
    case healthAndMotion
    case location
    case contacts
    case calendarAndReminders
    case cameraAndMicrophone
    case speechAndMedia
    case notifications
    case networkAndConnectivity
    case identityAndAuthentication
    case homeAndNearby
    case extensionsAndEntitlements
    case externalApps
    case unavailableOnIOS

    var id: String { rawValue }

    var title: String {
        switch self {
        case .agentMemory: "Agent Memory"
        case .filesAndPhotos: "Files & Photos"
        case .healthAndMotion: "Health & Motion"
        case .location: "Location"
        case .contacts: "Contacts"
        case .calendarAndReminders: "Calendar & Reminders"
        case .cameraAndMicrophone: "Camera & Microphone"
        case .speechAndMedia: "Speech & Media"
        case .notifications: "Notifications"
        case .networkAndConnectivity: "Network & Connectivity"
        case .identityAndAuthentication: "Identity & Authentication"
        case .homeAndNearby: "Home & Nearby"
        case .extensionsAndEntitlements: "Extensions & Entitlements"
        case .externalApps: "External Apps & Sharing"
        case .unavailableOnIOS: "Unavailable on iOS"
        }
    }
}

enum IOSPermissionRequestKind: String, CaseIterable, Identifiable {
    case directSystemPrompt
    case foregroundSystemUI
    case foregroundSession
    case authenticationOperation
    case picker
    case settingsOnly
    case entitlementRequired
    case extensionTargetRequired
    case entitlementAndExtensionRequired
    case diagnosticOnly
    case unsupported

    var id: String { rawValue }

    var title: String {
        switch self {
        case .directSystemPrompt: "Direct system prompt"
        case .foregroundSystemUI: "Foreground system UI"
        case .foregroundSession: "Foreground session"
        case .authenticationOperation: "Authentication operation"
        case .picker: "System picker"
        case .settingsOnly: "Settings only"
        case .entitlementRequired: "Entitlement required"
        case .extensionTargetRequired: "Extension target required"
        case .entitlementAndExtensionRequired: "Entitlement and extension required"
        case .diagnosticOnly: "Diagnostic only"
        case .unsupported: "Unsupported"
        }
    }

    var canRequestInApp: Bool {
        switch self {
        case .directSystemPrompt, .foregroundSystemUI, .foregroundSession, .authenticationOperation, .picker:
            true
        case .settingsOnly,
             .entitlementRequired,
             .extensionTargetRequired,
             .entitlementAndExtensionRequired,
             .diagnosticOnly,
             .unsupported:
            false
        }
    }
}

enum IOSAgentPermissionPolicy: String, CaseIterable, Identifiable {
    case disabled
    case askEveryTime
    case allowOncePerRun
    case autoApprove
    case autoApproveHighRisk

    var id: String { rawValue }

    var title: String {
        switch self {
        case .disabled: "Disabled"
        case .askEveryTime: "Ask every time"
        case .allowOncePerRun: "Allow once per run"
        case .autoApprove: "Auto approve"
        case .autoApproveHighRisk: "Auto approve (high risk)"
        }
    }
}

/// 统一 4 档工具风险分层（L0–L3），用于消除各路径对自动批准的口径漂移。
enum IOSToolRiskTier: String, CaseIterable, Identifiable, Sendable {
    /// 设备内纯只读（天气、日程/提醒列表、工作区读取等），所有模式免批。
    case l0ReadOnly
    /// 公开网络只读（search_web/scrape_web）与本地可逆写（工作区编辑、日程/提醒创建与完成），「日常自动」与「完全托管」放行。
    case l1RoutineLocalWrite
    /// 高风险与外部代操作（如日程修改/删除、记忆写入、工作区删除、终端/SSH 命令、WebMount 敏感动作、MCP、插件/技能导入），「完全托管」放行。
    case l2HighRiskExternal
    /// 仅限真正人机交互（`ask_user`、`theme_pack_import`、首次未知或变更 SSH 主机指纹），任何自动模式都不跳过。
    case l3HumanInteractionOnly

    var id: String { rawValue }
}

/// 统一 3 档执行模式，向下兼容现有 `globalAutoApprove` / `highRiskAutoApprove` 两个持久化键。
enum IOSExecutionApprovalMode: String, CaseIterable, Identifiable, Sendable {
    case cautious
    case dailyAuto
    case fullAutonomy

    var id: String { rawValue }

    var title: String {
        switch self {
        case .cautious:
            IOSAppLocalization.string("谨慎确认", defaultValue: "谨慎确认")
        case .dailyAuto:
            IOSAppLocalization.string("日常自动", defaultValue: "日常自动")
        case .fullAutonomy:
            IOSAppLocalization.string("完全托管", defaultValue: "完全托管")
        }
    }

    var shortDescription: String {
        switch self {
        case .cautious:
            IOSAppLocalization.string("修改数据或调用外部服务前先问你", defaultValue: "修改数据或调用外部服务前先问你")
        case .dailyAuto:
            IOSAppLocalization.string("常用读取与日常操作自动放行，高风险操作先问你", defaultValue: "常用读取与日常操作自动放行，高风险操作先问你")
        case .fullAutonomy:
            IOSAppLocalization.string("日常与高风险操作自动放行，仅需人机交互时打断", defaultValue: "日常与高风险操作自动放行，仅需人机交互时打断")
        }
    }

    /// 完全托管（`highRiskAutoApprove == true`）向下兼容 L1 + L2，不要求同时开启 `globalAutoApprove`。
    static func resolved(globalAutoApprove: Bool, highRiskAutoApprove: Bool) -> Self {
        if highRiskAutoApprove {
            return .fullAutonomy
        }
        if globalAutoApprove {
            return .dailyAuto
        }
        return .cautious
    }

    var storageFlags: (globalAutoApprove: Bool, highRiskAutoApprove: Bool) {
        switch self {
        case .cautious: (false, false)
        case .dailyAuto: (true, false)
        case .fullAutonomy: (true, true)
        }
    }

    func allowsAutoApproval(tier: IOSToolRiskTier) -> Bool {
        switch tier {
        case .l0ReadOnly:
            true
        case .l1RoutineLocalWrite:
            self == .dailyAuto || self == .fullAutonomy
        case .l2HighRiskExternal:
            self == .fullAutonomy
        case .l3HumanInteractionOnly:
            false
        }
    }
}

/// 4 档分层 × 3 档模式的统一放行裁决：
/// 1. 显式 `.disabled` 永远硬拒绝；
/// 2. L3 永远不自动放行；
/// 3. 3 档模式命中对应分层时直接放行，单项旧策略残留 `.askEveryTime` / `.allowOncePerRun` 不再覆盖「完全托管」；
/// 4. 未被全局模式放行时，仍尊重单项显式 `.autoApprove` / `.autoApproveHighRisk`。
enum IOSToolApprovalPolicyResolver {
    static let l3HumanInteractionToolNames: Set<String> = [
        "ask_user",
        "theme_pack_import"
    ]

    static func tier(forCapability capability: IOSPlatformCapability) -> IOSToolRiskTier {
        if capability.risk == .high {
            return .l2HighRiskExternal
        }
        return .l1RoutineLocalWrite
    }

    static func tier(forToolName toolName: String) -> IOSToolRiskTier {
        if IOSMiniAppTools.reads.contains(toolName) { return .l0ReadOnly }
        if toolName == "miniapp_data_write" { return .l1RoutineLocalWrite }
        if IOSMiniAppTools.writes.contains(toolName) { return .l2HighRiskExternal }
        if let explicit = IOSCapabilityRegistry.explicitRiskTier(forToolName: toolName) {
            return explicit
        }
        if IOSAppleAgentToolCatalog.backgroundSafeToolNames.contains(toolName)
            || toolName == IOSWeatherToolCatalog.toolName {
            return .l0ReadOnly
        }
        if IOSAppleAgentToolCatalog.mutatingToolNames.contains(toolName) {
            return .l2HighRiskExternal
        }
        if IOSAppleAgentToolCatalog.approvalRequiredToolNames.contains(toolName) {
            // 日历/提醒/闹钟/健身计划列表与健康摘要读取属于只读/日常数据读取。
            return .l1RoutineLocalWrite
        }
        if toolName == "script_write" || toolName == "script_delete"
            || toolName == "plugin_import"
            || toolName == "recipe_import"
            || toolName == "skill_import"
            || toolName == "phone_add_app"
            || toolName == IOSShortcutRunnerToolCatalog.toolName
            || toolName == "mcp_call"
            || toolName == "mcp_import_from_skill"
            || IOSWorkspaceToolCatalog.writeToolNames.contains(toolName) {
            return .l2HighRiskExternal
        }
        if let capability = IOSCapabilityRegistry.capability(forToolName: toolName) {
            return tier(forCapability: capability)
        }
        return .l1RoutineLocalWrite
    }

    static func shouldAutoApprove(
        tier: IOSToolRiskTier,
        capabilityPolicy: IOSAgentPermissionPolicy?,
        globalAutoApprove: Bool,
        highRiskAutoApprove: Bool
    ) -> Bool {
        if capabilityPolicy == .disabled {
            return false
        }
        let mode = IOSExecutionApprovalMode.resolved(
            globalAutoApprove: globalAutoApprove,
            highRiskAutoApprove: highRiskAutoApprove
        )
        if mode.allowsAutoApproval(tier: tier) {
            return true
        }
        switch tier {
        case .l1RoutineLocalWrite:
            return capabilityPolicy == .autoApprove || capabilityPolicy == .autoApproveHighRisk
        case .l2HighRiskExternal:
            return capabilityPolicy == .autoApproveHighRisk
        case .l0ReadOnly, .l3HumanInteractionOnly:
            return false
        }
    }
}

struct IOSPlatformToolGate: Hashable {
    let requiresFreshUserPresence: Bool
    let allowRunScopedReuse: Bool
    let allowGlobalAutoApproval: Bool
}

struct IOSPlatformCapability: Identifiable, Hashable {
    let id: String
    let title: String
    let summary: String
    let domain: IOSCapabilityDomain
    let status: IOSCapabilityStatus
    let risk: IOSCapabilityRisk
    let requestKind: IOSPermissionRequestKind
    let requestEntryPoint: String
    let uiActionNames: [String]
    let modelToolNames: [String]
    let blockedToolNames: [String]
    let unavailableReason: String?
    let requiredInfoPlistKeys: [String]
    let requiredEntitlements: [String]
    let requiredBackgroundModes: [String]
    let requiredExtensionTargets: [String]
    let defaultEnabled: Bool
    let canOpenSettings: Bool
    let gate: IOSPlatformToolGate

    var canRequestInApp: Bool {
        requestKind.canRequestInApp && status != .unsupported
    }
}

extension IOSCapabilityRegistry {
    static func capability(forToolName toolName: String) -> IOSPlatformCapability? {
        capabilities
            .filter { $0.modelToolNames.contains(toolName) || $0.blockedToolNames.contains(toolName) }
            .max { lhs, rhs in
                lhs.enforcementRank < rhs.enforcementRank
            }
    }

    static func capability(forUIActionName actionName: String) -> IOSPlatformCapability? {
        capabilities
            .filter { $0.uiActionNames.contains(actionName) }
            .max { lhs, rhs in
                lhs.enforcementRank < rhs.enforcementRank
            }
    }

    static func capabilities(forActionName actionName: String) -> [IOSPlatformCapability] {
        let directMatches = capabilities.filter {
            $0.uiActionNames.contains(actionName) ||
                $0.modelToolNames.contains(actionName) ||
                $0.blockedToolNames.contains(actionName)
        }
        let compositeIds = compositeActionRequirements[actionName] ?? []
        let compositeMatches = capabilities.filter { compositeIds.contains($0.id) }
        return Array(Set(directMatches + compositeMatches))
            .sorted { lhs, rhs in
                if lhs.enforcementRank == rhs.enforcementRank {
                    lhs.id < rhs.id
                } else {
                    lhs.enforcementRank > rhs.enforcementRank
                }
            }
    }

    static func capability(
        id: String,
        title: String,
        summary: String,
        domain: IOSCapabilityDomain,
        status: IOSCapabilityStatus,
        risk: IOSCapabilityRisk,
        requestKind: IOSPermissionRequestKind,
        requestEntryPoint: String,
        uiActionNames: [String] = [],
        modelToolNames: [String] = [],
        blockedToolNames: [String] = [],
        unavailableReason: String? = nil,
        requiredInfoPlistKeys: [String] = [],
        requiredEntitlements: [String] = [],
        requiredBackgroundModes: [String] = [],
        requiredExtensionTargets: [String] = [],
        defaultEnabled: Bool,
        canOpenSettings: Bool = true,
        gate: IOSPlatformToolGate
    ) -> IOSPlatformCapability {
        IOSPlatformCapability(
            id: id,
            title: title,
            summary: summary,
            domain: domain,
            status: status,
            risk: risk,
            requestKind: requestKind,
            requestEntryPoint: requestEntryPoint,
            uiActionNames: uiActionNames,
            modelToolNames: modelToolNames,
            blockedToolNames: blockedToolNames,
            unavailableReason: unavailableReason,
            requiredInfoPlistKeys: requiredInfoPlistKeys,
            requiredEntitlements: requiredEntitlements,
            requiredBackgroundModes: requiredBackgroundModes,
            requiredExtensionTargets: requiredExtensionTargets,
            defaultEnabled: defaultEnabled,
            canOpenSettings: canOpenSettings,
            gate: gate
        )
    }

    static func unsupported(
        id: String,
        title: String,
        toolNames: [String],
        reason: String
    ) -> IOSPlatformCapability {
        capability(
            id: id,
            title: title,
            summary: reason,
            domain: .unavailableOnIOS,
            status: .unsupported,
            risk: .high,
            requestKind: .unsupported,
            requestEntryPoint: "No public iOS API",
            blockedToolNames: toolNames,
            unavailableReason: reason,
            defaultEnabled: false,
            canOpenSettings: false,
            gate: freshHighRiskGate
        )
    }
}

private extension IOSPlatformCapability {
    var enforcementRank: Int {
        var rank = 0
        if risk == .sensitive { rank += 10 }
        if risk == .high { rank += 20 }
        if gate.requiresFreshUserPresence { rank += 8 }
        if !gate.allowGlobalAutoApproval { rank += 4 }
        if requestKind == .entitlementRequired || requestKind == .entitlementAndExtensionRequired { rank += 18 }
        if requestKind == .extensionTargetRequired { rank += 18 }
        if status == .unsupported { rank += 100 }
        return rank
    }
}

extension IOSPlatformCapability {
    /// `title` remains the canonical capability label used by policy snapshots
    /// and tool execution; this variant is for user-facing display only.
    var localizedTitle: String {
        IOSAppLocalization.string(title, defaultValue: title)
    }
}

extension IOSAgentPermissionPolicy {
    /// `title` remains the canonical policy label; this variant is for settings UI.
    var localizedTitle: String {
        let key: String
        switch self {
        case .disabled:
            key = "禁用"
        case .askEveryTime, .allowOncePerRun:
            key = "每次询问"
        case .autoApprove:
            key = "自动批准"
        case .autoApproveHighRisk:
            key = "自动批准·高风险"
        }
        return IOSAppLocalization.string(key, defaultValue: key)
    }
}
