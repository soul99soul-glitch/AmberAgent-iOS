import Foundation

/// Phone → Mac requests about Amber scheduled tasks. The daemon only authenticates and forwards; the Amber app
/// (listening on `GatewayPaths.amberSocket`) owns the tasks and decides. One JSON request, one JSON reply.
public enum AmberControl {
    public static let timeout: TimeInterval = 5
    public static let maxDialogueRequestBytes = 12 * 1024 * 1024

    public enum Action: String, Codable, Sendable {
        case decide, listSchedules, createSchedule, setScheduleEnabled, runSchedule, board, getSoul, putSoul
        case dialogueMessage, dialogueFollowup, dialogueStop, dialogueReceipt, dialogueEvents
        case dialogueMessageWithAttachments, dialogueFollowupWithAttachments
        case pendingApprovals, resolveApproval, runtimeStatus
    }

    public struct SoulSnapshot: Codable, Sendable, Equatable, Identifiable {
        public var id: String
        public var displayName: String
        public var tagline: String
        public var soulMarkdown: String
        public var updatedAtMs: Int64
        public var source: String
        public var userAddressing: String
        public var avatarPresetId: String

        public init(
            id: String,
            displayName: String,
            tagline: String,
            soulMarkdown: String,
            updatedAtMs: Int64,
            source: String,
            userAddressing: String = "",
            avatarPresetId: String = ""
        ) {
            self.id = id; self.displayName = displayName; self.tagline = tagline
            self.soulMarkdown = soulMarkdown; self.updatedAtMs = updatedAtMs; self.source = source
            self.userAddressing = userAddressing; self.avatarPresetId = avatarPresetId
        }

        private enum CodingKeys: String, CodingKey {
            case id, displayName, tagline, soulMarkdown, updatedAtMs, source, userAddressing, avatarPresetId
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            id = try container.decode(String.self, forKey: .id)
            displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? "Amber"
            tagline = try container.decodeIfPresent(String.self, forKey: .tagline) ?? ""
            soulMarkdown = try container.decodeIfPresent(String.self, forKey: .soulMarkdown) ?? ""
            updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
            source = try container.decodeIfPresent(String.self, forKey: .source) ?? "default"
            userAddressing = try container.decodeIfPresent(String.self, forKey: .userAddressing) ?? ""
            avatarPresetId = try container.decodeIfPresent(String.self, forKey: .avatarPresetId) ?? ""
        }
    }

    public struct SoulState: Codable, Sendable, Equatable {
        public var revision: Int64
        public var updatedAtMs: Int64
        public var displayName: String
        public var tagline: String
        public var soulMarkdown: String
        public var isDefault: Bool
        public var source: String
        public var history: [SoulSnapshot]
        public var userAddressing: String
        public var avatarPresetId: String

        public init(
            revision: Int64 = 0,
            updatedAtMs: Int64 = 0,
            displayName: String = "Amber",
            tagline: String = "",
            soulMarkdown: String = "",
            isDefault: Bool = true,
            source: String = "default",
            history: [SoulSnapshot] = [],
            userAddressing: String = "",
            avatarPresetId: String = ""
        ) {
            self.revision = revision; self.updatedAtMs = updatedAtMs; self.displayName = displayName
            self.tagline = tagline; self.soulMarkdown = soulMarkdown; self.isDefault = isDefault
            self.source = source; self.history = history
            self.userAddressing = userAddressing; self.avatarPresetId = avatarPresetId
        }

        private enum CodingKeys: String, CodingKey {
            case revision, updatedAtMs, displayName, tagline, soulMarkdown, isDefault, source, history, userAddressing, avatarPresetId
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            revision = try container.decodeIfPresent(Int64.self, forKey: .revision) ?? 0
            updatedAtMs = try container.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? 0
            displayName = try container.decodeIfPresent(String.self, forKey: .displayName) ?? "Amber"
            tagline = try container.decodeIfPresent(String.self, forKey: .tagline) ?? ""
            soulMarkdown = try container.decodeIfPresent(String.self, forKey: .soulMarkdown) ?? ""
            isDefault = try container.decodeIfPresent(Bool.self, forKey: .isDefault) ?? true
            source = try container.decodeIfPresent(String.self, forKey: .source) ?? "default"
            history = try container.decodeIfPresent([SoulSnapshot].self, forKey: .history) ?? []
            userAddressing = try container.decodeIfPresent(String.self, forKey: .userAddressing) ?? ""
            avatarPresetId = try container.decodeIfPresent(String.self, forKey: .avatarPresetId) ?? ""
        }
    }

    public struct SoulPutRequest: Codable, Sendable, Equatable {
        public var displayName: String?
        public var tagline: String?
        public var soulMarkdown: String?
        public var isDefault: Bool?
        public var updatedAtMs: Int64?
        public var source: String?
        public var baseRevision: Int64?
        public var userAddressing: String?
        public var avatarPresetId: String?

        public init(
            displayName: String? = nil,
            tagline: String? = nil,
            soulMarkdown: String? = nil,
            isDefault: Bool? = nil,
            updatedAtMs: Int64? = nil,
            source: String? = nil,
            baseRevision: Int64? = nil,
            userAddressing: String? = nil,
            avatarPresetId: String? = nil
        ) {
            self.displayName = displayName; self.tagline = tagline; self.soulMarkdown = soulMarkdown
            self.isDefault = isDefault; self.updatedAtMs = updatedAtMs; self.source = source
            self.baseRevision = baseRevision; self.userAddressing = userAddressing; self.avatarPresetId = avatarPresetId
        }
    }

    /// Constructed by the daemon only after authenticating the paired device.
    public struct ApprovalProof: Codable, Sendable, Equatable {
        public let platform: DevicePlatform
        public let nativeApp: Bool
        public let foreground: Bool
        public let biometric: Bool

        public init(platform: DevicePlatform, headers: [String: String]) {
            self.platform = platform
            nativeApp = headers["x-amber-surface"] == "app"
            foreground = headers["x-amber-trusted-foreground"] == "true"
            biometric = headers["x-amber-biometric-verified"] == "true"
        }
    }

    public struct ExternalAgent: Codable, Sendable, Equatable {
        public enum Intent: String, Codable, Sendable { case ask, notify, ack }
        public var sender: String?
        public var sender_id: String?
        public var sender_name: String?
        public var intent: Intent?
        public var expect_reply: Bool?
        public var reply_mode: String?
        public var trace_id: String?
        public var hop: Int?
        public var max_hops: Int?

        public init(sender: String? = nil, sender_id: String? = nil, sender_name: String? = nil,
                    intent: Intent? = nil, expect_reply: Bool? = nil, reply_mode: String? = nil,
                    trace_id: String? = nil, hop: Int? = nil, max_hops: Int? = nil) {
            self.sender = sender
            self.sender_id = sender_id
            self.sender_name = sender_name
            self.intent = intent
            self.expect_reply = expect_reply
            self.reply_mode = reply_mode
            self.trace_id = trace_id
            self.hop = hop
            self.max_hops = max_hops
        }
    }

    public struct Request: Codable, Sendable, Equatable {
        /// Always replaced by the receiving socket before dispatch.
        public var localPeerID: String?
        public var approvalProof: ApprovalProof?
        public var action: Action
        /// `decide`: the gateway session (`amber:<run id>`) and the exact pending call.
        public var sessionKey: String?
        public var toolCallId: String?
        public var allow: Bool?
        /// Schedule actions.
        public var scheduleId: String?
        public var enabled: Bool?
        public var draft: ScheduleDraft?
        /// Paired device that sent it, for the app's own records.
        public var deviceName: String?
        /// Paired device ID (for `/v2/dialogue/*` idempotency & ownership).
        public var deviceId: String?
        /// `putSoul`: C-SOUL-V1 persona payload.
        public var soulPut: SoulPutRequest?
        /// `/v2/dialogue/*` & `/v2/work-items/{id}/*` pass-through fields.
        public var gatewayId: String?
        public var dialogueVersion: String?
        public var dialogueFeatures: String?
        public var attachmentFingerprint: String?
        public var workItemId: String?
        public var requestId: String?
        public var rawBody: String?
        public var after: Int64?
        public var limit: Int?
        public var approvalId: String?

        public init(action: Action, sessionKey: String? = nil, toolCallId: String? = nil, allow: Bool? = nil,
                    scheduleId: String? = nil, enabled: Bool? = nil, draft: ScheduleDraft? = nil,
                    deviceName: String? = nil, deviceId: String? = nil, soulPut: SoulPutRequest? = nil,
                    dialogueVersion: String? = nil, dialogueFeatures: String? = nil, workItemId: String? = nil, requestId: String? = nil,
                    rawBody: String? = nil, after: Int64? = nil, limit: Int? = nil, attachmentFingerprint: String? = nil,
                    approvalId: String? = nil, approvalProof: ApprovalProof? = nil) {
            self.approvalProof = approvalProof
            self.action = action; self.sessionKey = sessionKey; self.toolCallId = toolCallId; self.allow = allow
            self.scheduleId = scheduleId; self.enabled = enabled; self.draft = draft
            self.deviceName = deviceName; self.deviceId = deviceId; self.soulPut = soulPut
            self.dialogueVersion = dialogueVersion; self.dialogueFeatures = dialogueFeatures; self.workItemId = workItemId; self.requestId = requestId
            self.rawBody = rawBody; self.after = after; self.limit = limit
            self.attachmentFingerprint = attachmentFingerprint
            self.approvalId = approvalId
        }
    }

    /// What a phone may set on a new task. Approval policy is deliberately absent: tasks created remotely
    /// always start with nothing auto-approved.
    public struct ScheduleDraft: Codable, Sendable, Equatable {
        public enum Rule: String, Codable, Sendable { case once, daily, weekdays, weekly, interval }
        public var name: String
        public var prompt: String
        public var rule: Rule
        public var hour: Int?
        public var minute: Int?
        /// Calendar weekdays, 1 = Sunday.
        public var weekdays: [Int]?
        public var intervalMinutes: Int?
        public var at: Date?

        public init(name: String, prompt: String, rule: Rule, hour: Int? = nil, minute: Int? = nil,
                    weekdays: [Int]? = nil, intervalMinutes: Int? = nil, at: Date? = nil) {
            self.name = name; self.prompt = prompt; self.rule = rule; self.hour = hour; self.minute = minute
            self.weekdays = weekdays; self.intervalMinutes = intervalMinutes; self.at = at
        }
    }

    public struct ScheduleSummary: Codable, Sendable, Equatable {
        public var id: String
        public var name: String
        /// Human-readable rule, e.g. 每天 09:00.
        public var rule: String
        public var enabled: Bool
        public var running: Bool
        /// All scheduled tasks are paused on the Mac (menu bar 「暂停所有定时任务」).
        public var paused: Bool
        public var nextRunAt: Date?
        public var lastStatus: String?
        public var lastRunAt: Date?
        /// Shown so the phone can warn; never editable from the phone.
        public var autoApprovesHighRisk: Bool

        public init(id: String, name: String, rule: String, enabled: Bool, running: Bool, paused: Bool = false, nextRunAt: Date?,
                    lastStatus: String?, lastRunAt: Date?, autoApprovesHighRisk: Bool) {
            self.id = id; self.name = name; self.rule = rule; self.enabled = enabled; self.running = running; self.paused = paused
            self.nextRunAt = nextRunAt; self.lastStatus = lastStatus; self.lastRunAt = lastRunAt
            self.autoApprovesHighRisk = autoApprovesHighRisk
        }
    }

    /// One card on the task board. Built on the Mac (scheduled tasks, their runs, agent sessions) so the Mac and the
    /// phone show the same grouping; the phone only renders.
    public struct BoardItem: Codable, Sendable, Equatable, Identifiable {
        public enum Kind: String, Codable, Sendable { case schedule, run, agentSession }
        public enum Column: String, Codable, Sendable, CaseIterable { case needsYou, running, scheduled, done }
        public struct Approval: Codable, Sendable, Equatable {
            public var sessionKey: String
            public var workItemId: String?
            public var conversationId: String?
            public var toolCallId: String
            public var tool: String
            public var detail: String?
            public var highRisk: Bool
            public let summary: String?
            public let targetDeviceName: String?
            public var riskLevel: String?
            public var targetDevice: String?
            public var targetSummary: String?
            public var diffPreview: String?
            public var requiresLocalApproval: Bool?
            public init(sessionKey: String, toolCallId: String, tool: String, detail: String?, highRisk: Bool,
                        riskLevel: String? = nil, targetDevice: String? = nil, targetSummary: String? = nil,
                        diffPreview: String? = nil, requiresLocalApproval: Bool? = nil) {
                self.sessionKey = sessionKey; self.toolCallId = toolCallId; self.tool = tool; self.detail = detail; self.highRisk = highRisk
                self.summary = targetSummary; self.targetDeviceName = targetDevice
                self.riskLevel = riskLevel; self.targetDevice = targetDevice; self.targetSummary = targetSummary
                self.diffPreview = diffPreview; self.requiresLocalApproval = requiresLocalApproval
            }
        }

        public var id: String
        public var kind: Kind
        public var column: Column
        public var title: String
        /// One line under the title: source and state, or a run's result summary.
        public var detail: String
        public var updatedAt: Date
        public var scheduleId: String?
        /// Mac-side conversation of a run (opens it on the Mac; the phone ignores it).
        public var conversationId: String?
        public var nextRunAt: Date?
        /// Waiting for a reply rather than a tool approval (agent sessions).
        public var waitingForReply: Bool
        public var failed: Bool
        public var approval: Approval?

        public init(id: String, kind: Kind, column: Column, title: String, detail: String, updatedAt: Date, scheduleId: String? = nil,
                    conversationId: String? = nil, nextRunAt: Date? = nil, waitingForReply: Bool = false, failed: Bool = false,
                    approval: Approval? = nil) {
            self.id = id; self.kind = kind; self.column = column; self.title = title; self.detail = detail; self.updatedAt = updatedAt
            self.scheduleId = scheduleId; self.conversationId = conversationId; self.nextRunAt = nextRunAt
            self.waitingForReply = waitingForReply; self.failed = failed; self.approval = approval
        }
    }

    /// Local diagnostics only. Never include credentials, endpoint URLs or prompt content.
    public struct RuntimeStatus: Codable, Sendable, Equatable {
        public let provider: String?
        public let model: String?
        public let magpie: String
        public let cloudSSE: String
        public let activePlugins: Int
        public let mcpServers: Int
        public let enabledSchedules: Int
        public let menuBarOnly: Bool

        public init(provider: String?, model: String?, magpie: String, cloudSSE: String,
                    activePlugins: Int, mcpServers: Int, enabledSchedules: Int, menuBarOnly: Bool) {
            self.provider = provider
            self.model = model
            self.magpie = magpie
            self.cloudSSE = cloudSSE
            self.activePlugins = activePlugins
            self.mcpServers = mcpServers
            self.enabledSchedules = enabledSchedules
            self.menuBarOnly = menuBarOnly
        }
    }

    public struct Response: Codable, Sendable, Equatable {
        /// HTTP status the daemon returns to the phone.
        public var status: Int
        public var error: String?
        public var code: String?
        public var runtimeStatus: RuntimeStatus?
        public var schedules: [ScheduleSummary]?
        public var schedule: ScheduleSummary?
        public var board: [BoardItem]?
        public var soul: SoulState?
        public var riskLevel: String?
        public var targetDevice: String?
        public var targetSummary: String?
        public var diffPreview: String?
        public var requiresLocalApproval: Bool?
        /// Raw JSON payload for contract-exact pass-through responses (e.g. `/v2/dialogue/*`).
        public var rawJSON: String?
        public var dialogueFeatures: String?

        public init(status: Int, error: String? = nil, schedules: [ScheduleSummary]? = nil, schedule: ScheduleSummary? = nil,
                    board: [BoardItem]? = nil, soul: SoulState? = nil, riskLevel: String? = nil,
                    targetDevice: String? = nil, targetSummary: String? = nil, diffPreview: String? = nil,
                    requiresLocalApproval: Bool? = nil, rawJSON: String? = nil, dialogueFeatures: String? = nil) {
            self.status = status; self.error = error; self.schedules = schedules; self.schedule = schedule
            self.board = board; self.soul = soul; self.riskLevel = riskLevel; self.targetDevice = targetDevice
            self.targetSummary = targetSummary; self.diffPreview = diffPreview; self.requiresLocalApproval = requiresLocalApproval
            self.rawJSON = rawJSON
            self.dialogueFeatures = dialogueFeatures
        }

        public static func failure(_ status: Int, _ message: String, riskLevel: String? = nil, targetDevice: String? = nil,
                                   targetSummary: String? = nil, diffPreview: String? = nil,
                                   requiresLocalApproval: Bool? = nil) -> Response {
            Response(status: status, error: message, riskLevel: riskLevel, targetDevice: targetDevice,
                     targetSummary: targetSummary, diffPreview: diffPreview, requiresLocalApproval: requiresLocalApproval)
        }
    }
}
