import Foundation

// MARK: - Cloud Native Task Contract (/v2/agents & /v2/work-items)

struct MacGatewayCloudAgent: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var memoryPolicy: String?
    var tags: [String]?
    var revision: Int?

    static let defaultMain = MacGatewayCloudAgent(id: "main", name: "Amber")

    var displayLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return id }
        return trimmed == id ? id : "\(trimmed) (\(id))"
    }
}

enum MacGatewayCloudWorkState: String, Codable, Equatable, CaseIterable, Sendable {
    case queued = "QUEUED"
    case starting = "STARTING"
    case working = "WORKING"
    case waiting = "WAITING"
    case idle = "IDLE"
    case completed = "COMPLETED"
    case failed = "FAILED"
    case cancelled = "CANCELLED"

    var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled:
            true
        case .queued, .starting, .working, .waiting, .idle:
            false
        }
    }

    var displayTitle: String {
        switch self {
        case .queued:
            IOSAppLocalization.string("排队中", defaultValue: "排队中")
        case .starting:
            IOSAppLocalization.string("启动中", defaultValue: "启动中")
        case .working:
            IOSAppLocalization.string("执行中", defaultValue: "执行中")
        case .waiting:
            IOSAppLocalization.string("等待中", defaultValue: "等待中")
        case .idle:
            IOSAppLocalization.string("空闲", defaultValue: "空闲")
        case .completed:
            IOSAppLocalization.string("已完成", defaultValue: "已完成")
        case .failed:
            IOSAppLocalization.string("执行失败", defaultValue: "执行失败")
        case .cancelled:
            IOSAppLocalization.string("已取消", defaultValue: "已取消")
        }
    }

    var iconName: String {
        switch self {
        case .queued, .starting, .waiting, .idle:
            "clock"
        case .working:
            "bolt.horizontal.circle"
        case .completed:
            "checkmark.circle"
        case .failed:
            "exclamationmark.triangle"
        case .cancelled:
            "xmark.circle"
        }
    }
}

struct MacGatewayCloudWorkItem: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var agentId: String
    var title: String
    var state: MacGatewayCloudWorkState
    var progress: String?
    var updatedAtMs: Int64
    var conversationId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var outcomeUnknown: Bool? = nil

    var sourceRefs: [String]? = nil
    var sourcePaths: [String]? = nil

    init(
        id: String,
        agentId: String,
        title: String,
        state: MacGatewayCloudWorkState,
        progress: String? = nil,
        updatedAtMs: Int64,
        conversationId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        outcomeUnknown: Bool? = nil
    ) {
        self.id = id
        self.agentId = agentId
        self.title = title
        self.state = state
        self.progress = progress
        self.updatedAtMs = updatedAtMs
        self.conversationId = conversationId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.outcomeUnknown = outcomeUnknown
    }

    var updatedAtDate: Date {
        Date(timeIntervalSince1970: TimeInterval(updatedAtMs) / 1_000.0)
    }
}

/// Request body for `POST /v2/work-items`. Unknown JSON fields are rejected with HTTP 400 by the cloud daemon,
/// so only the four contract fields (`requestId`, `text`, `agentId`, `title`) are encoded.
struct MacGatewayCloudTaskRequest: Codable, Equatable, Sendable {
    var requestId: String
    var text: String
    var agentId: String
    var title: String

    init(
        requestId: String = UUID().uuidString.lowercased(),
        text: String,
        agentId: String = "main",
        title: String = "云端任务"
    ) {
        self.requestId = requestId
        self.text = text
        self.agentId = agentId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "main" : agentId
        self.title = Self.normalizedTitle(title, fallbackFromText: text)
    }

    static func normalizedTitle(_ rawTitle: String, fallbackFromText text: String) -> String {
        let trimmed = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return String(trimmed.utf16.prefix(200)) ?? "云端任务"
        }
        let firstLine = text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty } ?? ""
        if !firstLine.isEmpty {
            return String(firstLine.utf16.prefix(48)) ?? "云端任务"
        }
        return "云端任务"
    }

    var validationError: String? {
        guard Self.isValidRequestId(requestId) else {
            return IOSAppLocalization.string("请求 ID 格式无效", defaultValue: "请求 ID 格式无效")
        }
        let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedText.isEmpty else {
            return IOSAppLocalization.string("请输入要交给云端执行的任务内容", defaultValue: "请输入要交给云端执行的任务内容")
        }
        guard text.utf16.count <= 24_000 else {
            return IOSAppLocalization.string("任务内容不能超过 24000 个字符", defaultValue: "任务内容不能超过 24000 个字符")
        }
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedTitle.isEmpty, title.utf16.count <= 200 else {
            return IOSAppLocalization.string("任务标题需在 1 到 200 个字符之间", defaultValue: "任务标题需在 1 到 200 个字符之间")
        }
        return nil
    }

    static func isValidRequestId(_ value: String) -> Bool {
        guard !value.isEmpty, value.utf16.count <= 128 else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            switch scalar.value {
            case 0x30...0x39, 0x41...0x5A, 0x61...0x7A, 0x2E, 0x5F, 0x3A, 0x2D:
                true
            default:
                false
            }
        }
    }
}

struct MacGatewayCloudTaskReceipt: Codable, Equatable, Sendable {
    var workItem: MacGatewayCloudWorkItem
    var replayed: Bool
    var conversationId: String? = nil
    var causedByInputId: String? = nil
    var causedByRequestId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var outcomeUnknown: Bool? = nil

    init(
        workItem: MacGatewayCloudWorkItem,
        replayed: Bool,
        conversationId: String? = nil,
        causedByInputId: String? = nil,
        causedByRequestId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        outcomeUnknown: Bool? = nil
    ) {
        self.workItem = workItem
        self.replayed = replayed
        self.conversationId = conversationId
        self.causedByInputId = causedByInputId
        self.causedByRequestId = causedByRequestId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.outcomeUnknown = outcomeUnknown
    }
}

/// Decode independently: even a malformed or unsupported snapshot must leave the result readable.
struct CloudScheduledCard: Codable, Equatable, Sendable {
    let surface: GenUINativeSurface?

    init(from decoder: Decoder) throws {
        let value = try? GenUIJSONValue(from: decoder)
        let raw = value?.stringValue ?? value.flatMap(ScheduledCardTemplate.json)
        surface = raw.flatMap { ScheduledCardTemplate.snapshot($0) }
    }

    func encode(to encoder: Encoder) throws {
        try surface.encode(to: encoder)
    }
}

struct MacGatewayCloudWorkDetail: Codable, Equatable, Sendable {
    var workItem: MacGatewayCloudWorkItem
    var brief: String
    var failure: String?
    var sessionArchived: Bool
    var resultMarkdown: String?
    var uiSnapshot: CloudScheduledCard?
    var conversationId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var outcomeUnknown: Bool? = nil

    var sourceRefs: [String]? = nil
    var sourcePaths: [String]? = nil

    init(
        workItem: MacGatewayCloudWorkItem,
        brief: String,
        failure: String? = nil,
        sessionArchived: Bool,
        resultMarkdown: String? = nil,
        conversationId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        outcomeUnknown: Bool? = nil
    ) {
        self.workItem = workItem
        self.brief = brief
        self.failure = failure
        self.sessionArchived = sessionArchived
        self.resultMarkdown = resultMarkdown
        self.conversationId = conversationId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.outcomeUnknown = outcomeUnknown
    }
}

enum MacGatewayCloudActivityPhase: String, Codable, Equatable, Sendable {
    case started = "STARTED"
    case progress = "PROGRESS"
    case done = "DONE"
    case failed = "FAILED"

    var isTerminal: Bool {
        switch self {
        case .done, .failed:
            true
        case .started, .progress:
            false
        }
    }
}

/// Sanitized outward activity entry returned by `GET /v2/agents/{id}/activity`.
struct MacGatewayCloudActivityStatus: Codable, Equatable, Identifiable, Sendable {
    var id: String { taskId }
    var taskId: String
    var label: String
    var phase: MacGatewayCloudActivityPhase
    var updatedAtMs: Int64

    var updatedAtDate: Date {
        Date(timeIntervalSince1970: TimeInterval(updatedAtMs) / 1_000.0)
    }
}

/// Snapshot returned by `GET /v2/agents/{id}/activity` (up to 100 active-first items).
struct MacGatewayCloudAgentActivity: Codable, Equatable, Sendable {
    var agentId: String
    var activities: [MacGatewayCloudActivityStatus]
    var workItems: [MacGatewayCloudWorkItem]
}

/// Read-only main timeline entry returned by `GET /v2/timeline`.
struct MacGatewayCloudTimelineEntry: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var role: String
    var agentId: String?
    var text: String
    var conversationId: String? = nil
    var causedByInputId: String? = nil
    var causedByRequestId: String? = nil
    var parentRunId: String? = nil
    var executorKind: String? = nil
    var executorId: String? = nil
    var epoch: Int64? = nil
    var observedSeq: Int64? = nil
    var ledgerId: String? = nil
    var outcomeUnknown: Bool? = nil

    init(
        id: String,
        role: String,
        agentId: String? = nil,
        text: String,
        conversationId: String? = nil,
        causedByInputId: String? = nil,
        causedByRequestId: String? = nil,
        parentRunId: String? = nil,
        executorKind: String? = nil,
        executorId: String? = nil,
        epoch: Int64? = nil,
        observedSeq: Int64? = nil,
        ledgerId: String? = nil,
        outcomeUnknown: Bool? = nil
    ) {
        self.id = id
        self.role = role
        self.agentId = agentId
        self.text = text
        self.conversationId = conversationId
        self.causedByInputId = causedByInputId
        self.causedByRequestId = causedByRequestId
        self.parentRunId = parentRunId
        self.executorKind = executorKind
        self.executorId = executorId
        self.epoch = epoch
        self.observedSeq = observedSeq
        self.ledgerId = ledgerId
        self.outcomeUnknown = outcomeUnknown
    }
}

struct MacGatewayCloudTimelinePage: Codable, Equatable, Sendable {
    var items: [MacGatewayCloudTimelineEntry]
    var nextCursor: String?
}

/// Persisted per paired `deviceId` so `requestId` and the exact request payload survive timeouts and restarts,
/// and `workItemId` resumes polling after relaunch.
struct MacGatewayCloudTaskRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String { request.requestId }
    var requestId: String { request.requestId }
    var gatewayId: String
    var deviceId: String
    var request: MacGatewayCloudTaskRequest
    var workItemId: String?
    var workItem: MacGatewayCloudWorkItem?
    var detail: MacGatewayCloudWorkDetail?
    var replayed: Bool = false
    var lastError: String?
    var createdAt: Date
    var updatedAt: Date

    var effectiveWorkItem: MacGatewayCloudWorkItem? {
        detail?.workItem ?? workItem
    }

    var state: MacGatewayCloudWorkState? {
        effectiveWorkItem?.state
    }

    var displayTitle: String {
        effectiveWorkItem?.title ?? request.title
    }

    var agentId: String {
        effectiveWorkItem?.agentId ?? request.agentId
    }

    var briefText: String {
        detail?.brief ?? request.text
    }

    var isTerminal: Bool {
        state?.isTerminal == true
    }

    var canCancel: Bool {
        guard let state, workItemId != nil else { return false }
        return !state.isTerminal
    }

    var needsSubmissionRetry: Bool {
        workItemId == nil
    }

    var summaryLine: String {
        if let lastError, !lastError.isEmpty, workItemId == nil {
            return IOSAppLocalization.string("提交未完成", defaultValue: "提交未完成") + " · " + lastError
        }
        let statusPart = state?.displayTitle ?? IOSAppLocalization.string("正在提交…", defaultValue: "正在提交…")
        if let failure = detail?.failure, !failure.isEmpty {
            return "\(statusPart) · \(failure)"
        }
        if let progress = effectiveWorkItem?.progress, !progress.isEmpty, !isTerminal {
            return "\(statusPart) · \(progress)"
        }
        if let preview = AmberUnifiedTaskBuilder.resultPreview(from: detail?.resultMarkdown) {
            return "\(statusPart) · \(preview)"
        }
        return statusPart
    }
}

// MARK: - Client Endpoints

extension MacGatewayClient {
    private static let workItemPathAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#[]")
        return allowed
    }()

    private static func encodeWorkItemId(_ id: String) -> String {
        id.addingPercentEncoding(withAllowedCharacters: workItemPathAllowed) ?? id
    }

    func agents() async throws -> [MacGatewayCloudAgent] {
        struct Response: Decodable { var agents: [MacGatewayCloudAgent] }
        let response: Response = try decode(await send("GET", "/v2/agents"))
        return response.agents
    }

    func submitTask(_ request: MacGatewayCloudTaskRequest) async throws -> MacGatewayCloudTaskReceipt {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bodyData = try encoder.encode(request)
        guard let jsonString = String(data: bodyData, encoding: .utf8),
              jsonString.utf16.count <= 100_000 else {
            throw MacGatewayError.server(
                IOSAppLocalization.string("任务请求体超过 100000 字符上限", defaultValue: "任务请求体超过 100000 字符上限")
            )
        }
        return try decode(await sendData("POST", "/v2/work-items", bodyData: bodyData, slow: true))
    }

    func workItem(id: String) async throws -> MacGatewayCloudWorkDetail {
        let encoded = Self.encodeWorkItemId(id)
        return try decode(await send("GET", "/v2/work-items/\(encoded)"))
    }

    func cancelTask(id: String) async throws -> MacGatewayCloudWorkDetail {
        let encoded = Self.encodeWorkItemId(id)
        return try decode(await send("POST", "/v2/work-items/\(encoded)/cancel", slow: true))
    }

    func agentActivity(agentId: String) async throws -> MacGatewayCloudAgentActivity {
        let encoded = Self.encodeWorkItemId(agentId)
        return try decode(await send("GET", "/v2/agents/\(encoded)/activity"))
    }

    func timeline(limit: Int = 50, before: String? = nil) async throws -> MacGatewayCloudTimelinePage {
        let clampedLimit = min(max(limit, 1), 100)
        var path = "/v2/timeline?limit=\(clampedLimit)"
        if let before, !before.isEmpty,
           let encodedCursor = before.addingPercentEncoding(withAllowedCharacters: Self.workItemPathAllowed) {
            path += "&before=\(encodedCursor)"
        }
        return try decode(await send("GET", path))
    }
}

// MARK: - Store Operations & Persistence

extension MacGatewayStore {
    nonisolated static let cloudTasksKey = "macGateway.cloudTasks.v1"
    nonisolated static let maxTerminalDetailBackfillRetries = 4
    nonisolated static let persistenceQueue = DispatchQueue(label: "app.amber.ios.macGateway.persistence", qos: .utility)

    var effectiveCloudAgents: [MacGatewayCloudAgent] {
        if cloudAgents.isEmpty {
            return [.defaultMain]
        }
        if cloudAgents.contains(where: { $0.id == "main" }) {
            return cloudAgents
        }
        return [.defaultMain] + cloudAgents
    }

    func agentDisplayName(for agentId: String) -> String {
        if let match = effectiveCloudAgents.first(where: { $0.id == agentId }) {
            let trimmed = match.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }
        return agentId
    }

    var hasActiveCloudTasks: Bool {
        cloudTasks.contains { $0.workItemId != nil && !$0.isTerminal }
    }

    func loadPersistedCloudTasks() {
        let storageKey = tasksStorageKey
        guard let connection else {
            cloudTasks = []
            return
        }
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode([MacGatewayCloudTaskRecord].self, from: data) else {
            cloudTasks = []
            return
        }
        // Re-pairing produces a new deviceId; old deviceId records cannot be deduplicated or reused.
        let filtered = decoded.filter {
            $0.deviceId == connection.deviceId && $0.gatewayId == connection.gatewayId
        }
        if filtered.count != decoded.count {
            persistCloudTasks(filtered)
        }
        cloudTasks = filtered
    }

    func persistCloudTasks(_ records: [MacGatewayCloudTaskRecord]? = nil, forceAsync: Bool = false) {
        let list = records ?? cloudTasks
        let targetDefaults = defaults
        let storageKey = tasksStorageKey
        let (epoch, identity) = persistenceCoordinator.snapshot()
        let coordinator = persistenceCoordinator
        nonisolated(unsafe) let sendableDefaults = targetDefaults
        let commitBlock: @Sendable () -> Void = {
            guard coordinator.canCommit(epoch: epoch, identity: identity) else { return }
            if list.isEmpty || identity == nil {
                sendableDefaults.removeObject(forKey: storageKey)
            } else if let data = try? JSONEncoder().encode(list) {
                sendableDefaults.set(data, forKey: storageKey)
            }
        }
        if forceAsync || targetDefaults === UserDefaults.standard {
            Self.persistenceQueue.async(execute: commitBlock)
        } else {
            commitBlock()
        }
    }

    @discardableResult
    func mergeCloudTaskSnapshot(
        at index: Int,
        workItem: MacGatewayCloudWorkItem,
        detail: MacGatewayCloudWorkDetail?,
        replayed: Bool? = nil
    ) -> Bool {
        let existing = cloudTasks[index]
        if let existingWorkItem = existing.effectiveWorkItem {
            if workItem.updatedAtMs < existingWorkItem.updatedAtMs {
                return false
            }
            if existingWorkItem.state.isTerminal && !workItem.state.isTerminal {
                return false
            }
        }
        let updatedDate = workItem.updatedAtDate
        let resolvedDetail: MacGatewayCloudWorkDetail?
        if let detail {
            resolvedDetail = detail
        } else if var existingDetail = existing.detail {
            existingDetail.workItem = workItem
            resolvedDetail = existingDetail
        } else {
            resolvedDetail = nil
        }
        if let replayed {
            cloudTasks[index].replayed = replayed
        }
        guard existing.workItemId != workItem.id
            || existing.workItem != workItem
            || existing.detail != resolvedDetail
            || existing.lastError != nil
            || existing.updatedAt != updatedDate else {
            return false
        }
        cloudTasks[index].workItemId = workItem.id
        cloudTasks[index].workItem = workItem
        cloudTasks[index].detail = resolvedDetail
        cloudTasks[index].lastError = nil
        cloudTasks[index].updatedAt = updatedDate
        notifyWatchRemoteStateChanged()
        return true
    }

    func refreshCloudAgents() async {
        guard let client else { return }
        requestGeneration.cloudAgents += 1
        let generation = requestGeneration.cloudAgents
        do {
            let list = try await client.agents()
            guard self.client === client, generation == requestGeneration.cloudAgents else { return }
            if cloudAgents != list {
                cloudAgents = list
            }
            await refreshCloudAgentActivity(agentId: list.first?.id ?? "main")
        } catch is CancellationError {
        } catch {
            guard self.client === client, generation == requestGeneration.cloudAgents else { return }
            _ = forgetIfRevoked(error)
        }
    }

    func refreshCloudAgentActivity(agentId: String = "main") async {
        guard let client else { return }
        do {
            let snapshot = try await client.agentActivity(agentId: agentId)
            guard self.client === client else { return }
            if cloudAgentActivities[agentId] != snapshot {
                cloudAgentActivities[agentId] = snapshot
            }
        } catch is CancellationError {
        } catch {
            guard self.client === client else { return }
            _ = forgetIfRevoked(error)
        }
    }

    /// Persists `requestId` + full request BEFORE sending, then submits to `POST /v2/work-items` and saves `workItem.id`.
    @discardableResult
    func submitCloudTask(_ request: MacGatewayCloudTaskRequest) async -> Result<MacGatewayCloudTaskRecord, Error> {
        guard let connection, let client else {
            let error = MacGatewayError.server(localized("未与云端或 Mac 配对"))
            return .failure(error)
        }
        if let validationMessage = request.validationError {
            let error = MacGatewayError.server(validationMessage)
            return .failure(error)
        }
        let now = Date()
        let recordIndex = cloudTasks.firstIndex(where: { $0.requestId == request.requestId })
        var record: MacGatewayCloudTaskRecord
        if let recordIndex {
            record = cloudTasks[recordIndex]
            // Preserve the originally persisted request if already saved for this requestId.
            record.lastError = nil
            record.updatedAt = now
            cloudTasks[recordIndex] = record
        } else {
            record = MacGatewayCloudTaskRecord(
                gatewayId: connection.gatewayId,
                deviceId: connection.deviceId,
                request: request,
                workItemId: nil,
                workItem: nil,
                detail: nil,
                replayed: false,
                lastError: nil,
                createdAt: now,
                updatedAt: now
            )
            cloudTasks.insert(record, at: 0)
        }
        persistCloudTasks()

        busyCloudTaskIds.insert(record.requestId)
        defer { busyCloudTaskIds.remove(record.requestId) }

        do {
            let receipt = try await client.submitTask(record.request)
            guard self.client === client else {
                return .failure(CancellationError())
            }
            if let index = cloudTasks.firstIndex(where: { $0.requestId == record.requestId }) {
                _ = mergeCloudTaskSnapshot(
                    at: index,
                    workItem: receipt.workItem,
                    detail: nil,
                    replayed: receipt.replayed
                )
                record = cloudTasks[index]
                persistCloudTasks()
            }
            await refreshCloudTask(workItemId: receipt.workItem.id)
            if let updated = cloudTasks.first(where: { $0.requestId == record.requestId }) {
                record = updated
            }
            startCloudTaskPollingIfNeeded()
            return .success(record)
        } catch {
            guard self.client === client else {
                return .failure(CancellationError())
            }
            if forgetIfRevoked(error, for: client) {
                return .failure(MacGatewayError.unauthorized)
            }
            if let index = cloudTasks.firstIndex(where: { $0.requestId == record.requestId }) {
                cloudTasks[index].lastError = error.localizedDescription
                cloudTasks[index].updatedAt = Date()
                persistCloudTasks()
            }
            return .failure(error)
        }
    }

    /// Re-sends a previously persisted request using its exact `requestId` and payload.
    @discardableResult
    func retryCloudTask(requestId: String) async -> Result<MacGatewayCloudTaskRecord, Error> {
        guard let record = cloudTasks.first(where: { $0.requestId == requestId }) else {
            return .failure(MacGatewayError.server(localized("找不到待重试的云端任务")))
        }
        if let workItemId = record.workItemId {
            await refreshCloudTask(workItemId: workItemId)
            if let updated = cloudTasks.first(where: { $0.requestId == requestId }) {
                return .success(updated)
            }
        }
        return await submitCloudTask(record.request)
    }

    func refreshCloudTask(workItemId: String) async {
        guard let client else { return }
        do {
            let detail = try await client.workItem(id: workItemId)
            guard self.client === client else { return }
            terminalCloudTaskDetailRetryState.removeValue(forKey: workItemId)
            upsertBackfilledCloudTask(detail)
        } catch is CancellationError {
        } catch {
            guard self.client === client else { return }
            if forgetIfRevoked(error, for: client) { return }
            if let index = cloudTasks.firstIndex(where: { $0.workItemId == workItemId }) {
                if cloudTasks[index].isTerminal && cloudTasks[index].detail == nil {
                    var retry = terminalCloudTaskDetailRetryState[workItemId] ?? TerminalCloudTaskDetailRetryState()
                    retry.failureCount += 1
                    let backoffSeconds = min(pow(2.0, Double(retry.failureCount)), 16.0)
                    retry.nextRetryAt = Date().addingTimeInterval(backoffSeconds)
                    terminalCloudTaskDetailRetryState[workItemId] = retry
                }
                let errorMessage = error.localizedDescription
                guard cloudTasks[index].lastError != errorMessage else { return }
                cloudTasks[index].lastError = errorMessage
                persistCloudTasks()
            }
        }
    }

    /// Backfills a cloud task record fetched from `GET /v2/work-items/{id}` (e.g. a schedule run
    /// triggered on the cloud daemon rather than originated on this device).
    @discardableResult
    func upsertBackfilledCloudTask(_ detail: MacGatewayCloudWorkDetail) -> MacGatewayCloudTaskRecord {
        if let index = cloudTasks.firstIndex(where: { $0.workItemId == detail.workItem.id || $0.requestId == detail.workItem.id }) {
            if mergeCloudTaskSnapshot(at: index, workItem: detail.workItem, detail: detail) {
                persistCloudTasks()
            }
            return cloudTasks[index]
        }
        let syntheticRequestId = detail.workItem.id
        let record = MacGatewayCloudTaskRecord(
            gatewayId: connection?.gatewayId ?? "",
            deviceId: connection?.deviceId ?? "",
            request: MacGatewayCloudTaskRequest(
                requestId: syntheticRequestId,
                text: detail.brief.isEmpty ? detail.workItem.title : detail.brief,
                agentId: detail.workItem.agentId,
                title: detail.workItem.title
            ),
            workItemId: detail.workItem.id,
            workItem: detail.workItem,
            detail: detail,
            replayed: false,
            lastError: nil,
            createdAt: detail.workItem.updatedAtDate,
            updatedAt: detail.workItem.updatedAtDate
        )
        cloudTasks.insert(record, at: 0)
        persistCloudTasks()
        return record
    }

    @discardableResult
    func ensureCloudTaskLoaded(workItemId: String) async -> MacGatewayCloudTaskRecord? {
        await refreshCloudTask(workItemId: workItemId)
        return cloudTasks.first(where: { $0.workItemId == workItemId || $0.requestId == workItemId })
    }

    func openCloudTaskFromDeepLink(workItemId: String) async {
        pendingCloudTaskWorkItemId = workItemId
        _ = await ensureCloudTaskLoaded(workItemId: workItemId)
    }

    func refreshActiveCloudTasks(now: Date = Date()) async {
        let targets = cloudTasks.compactMap { record -> String? in
            guard let workItemId = record.workItemId else { return nil }
            if !record.isTerminal {
                return workItemId
            }
            if record.detail == nil {
                if let retry = terminalCloudTaskDetailRetryState[workItemId] {
                    guard retry.failureCount < Self.maxTerminalDetailBackfillRetries,
                          now >= retry.nextRetryAt else {
                        return nil
                    }
                }
                return workItemId
            }
            return nil
        }
        for workItemId in targets {
            if Task.isCancelled { return }
            await refreshCloudTask(workItemId: workItemId)
        }
    }

    @discardableResult
    func cancelCloudTask(workItemId: String) async -> Bool {
        guard let client else { return false }
        let requestId = cloudTasks.first(where: { $0.workItemId == workItemId })?.requestId ?? workItemId
        guard busyCloudTaskIds.insert(requestId).inserted else { return false }
        defer { busyCloudTaskIds.remove(requestId) }
        do {
            let detail = try await client.cancelTask(id: workItemId)
            guard self.client === client else { return false }
            if let index = cloudTasks.firstIndex(where: { $0.workItemId == workItemId }),
               mergeCloudTaskSnapshot(at: index, workItem: detail.workItem, detail: detail) {
                persistCloudTasks()
            }
            return detail.workItem.state == .cancelled
        } catch is CancellationError {
            return false
        } catch {
            guard self.client === client else { return false }
            if !forgetIfRevoked(error, for: client) {
                if let index = cloudTasks.firstIndex(where: { $0.workItemId == workItemId }) {
                    cloudTasks[index].lastError = error.localizedDescription
                    persistCloudTasks()
                }
                notice = Notice(text: error.localizedDescription, isError: true)
            }
            return false
        }
    }

    /// Poll accepted work items in the foreground with 2s -> 5s -> 10s backoff.
    /// The dialogue SSE stream does not reconcile these task records.
    func startCloudTaskPollingIfNeeded() {
        guard cloudPollTask == nil,
              hasActiveCloudTasks,
              client != nil else { return }
        cloudPollTask = Task { @MainActor [weak self] in
            defer { if !Task.isCancelled { self?.cloudPollTask = nil } }
            let backoffSeconds: [Int] = [2, 5, 10]
            var backoffIndex = 0
            while !Task.isCancelled {
                let delaySeconds = backoffSeconds[min(backoffIndex, backoffSeconds.count - 1)]
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard let self,
                      !Task.isCancelled,
                      self.client != nil,
                      self.hasActiveCloudTasks else { break }
                guard self.isApplicationForeground() else {
                    backoffIndex = backoffSeconds.count - 1
                    continue
                }
                let previousTasks = self.cloudTasks
                await self.refreshActiveCloudTasks()
                if !self.hasActiveCloudTasks { break }
                if self.cloudTasks != previousTasks {
                    backoffIndex = 0
                } else {
                    backoffIndex = min(backoffIndex + 1, backoffSeconds.count - 1)
                }
            }
        }
    }

    func stopCloudTaskPolling() {
        cloudPollTask?.cancel()
        cloudPollTask = nil
    }
}
