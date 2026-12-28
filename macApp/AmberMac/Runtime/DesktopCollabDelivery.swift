import Foundation
@preconcurrency import GatewayCore

// The shared snapshot DTO names the Apple origin type. Both targets use the same wire fields.
typealias IOSCollabDelivery = DesktopCollabDelivery

/// Common wire envelope. Message IDs are assigned only by the local conversation writer.
struct DesktopCollabDelivery: Codable, Equatable, Sendable {
    static let feature = "collab_delivery_v1"
    static let features = [feature, "summary", "collab_center_v1"]
    static let headers = ["X-Amber-Features": features.joined(separator: ",")]

    struct Origin: Codable, Equatable, Sendable {
        var deviceId: String
        var conversationId: String
        var anchorMessageId: String?
        var runId: String?
        var originLedgerId: String?
    }

    struct Aliases: Codable, Equatable, Sendable {
        var requestId: String?
        var workItemId: String?
        var callId: String?
        var roundtripId: String?
        var runId: String?
        var handoffId: String?
        var originLedgerId: String?
    }

    var realm = "cloud"
    var taskId: String
    var eventId: String
    var revision: Int64 = 0
    var resultVersion: Int32 = 1
    var origin: Origin
    var owner: String
    var executor: String
    var scope = "collaboration"
    var messageKind = "execute"
    var deliveryMode = "raw"
    var deliveryId: String?
    var claimEpoch: Int64?
    var leaseUntilMs: Int64?
    var claimRequestId: String?
    var aliases: Aliases
    var state: String?
    var resultRef: String?
    var answerRef: String?
    var result: CrossDeviceJSONValue?
    var request: CrossDeviceJSONValue?
    var snapshot: CrossDeviceJSONValue?
    var phase: String?
    var approvalStatus: String?
    var attachmentRefs: [String]?
    var missingAttachment: Bool?
    var summaryFailed: Bool?
    var createdAtMs: Int64?
    var requiredVersion: Int?
    var requiredFeature: String?
    var visibleMessageId: UUID?
    var cardMessageId: UUID?

    var supported: Bool {
        (requiredVersion ?? 1) == 1 && (requiredFeature.map(Self.features.contains) ?? true)
    }
    var committed: Bool { ["committed", "projected", "acked"].contains(state) }
    var isLocal: Bool { deliveryId?.hasPrefix("local:") == true }

    func validate(owner device: String, source: String, conversation: String, task: String) throws {
        guard supported, realm == "cloud", scope == "collaboration", taskId == task, !task.isEmpty,
              !eventId.isEmpty, revision >= 0, resultVersion > 0, (claimEpoch ?? 0) >= 0,
              owner == device, origin.deviceId == device, !device.isEmpty, executor == source, !source.isEmpty,
              UUID(uuidString: conversation) != nil, UUID(uuidString: origin.conversationId) == UUID(uuidString: conversation),
              deliveryId?.isEmpty == false, ["raw", "silent", "summary"].contains(deliveryMode)
        else { throw DesktopCloudError.invalidResponse }
    }

    func merging<T: Encodable>(_ request: T) throws -> Data {
        let encoder = JSONEncoder()
        guard var fields = try JSONSerialization.jsonObject(with: encoder.encode(request)) as? [String: Any],
              let envelope = try JSONSerialization.jsonObject(with: encoder.encode(self)) as? [String: Any]
        else { throw DesktopCloudError.invalidResponse }
        fields.merge(envelope) { _, value in value }
        return try JSONSerialization.data(withJSONObject: fields)
    }

    static func local(task: String, event: String, device: String, source: String, conversation: String,
                      aliases: Aliases) -> Self {
        Self(taskId: task, eventId: event, origin: .init(deviceId: device, conversationId: conversation),
             owner: device, executor: source, messageKind: "raw_result", deliveryId: "local:cloud:\(task):1",
             aliases: aliases, state: "committed")
    }
}

struct DesktopCollabAlias: Codable, Sendable {
    var realm = "cloud"
    let aliasType: String
    let aliasValue: String
    let taskId: String
    let originDeviceId: String
    let targetConversationId: String
    var anchorMessageId: String?
}

struct DesktopCollabProjection: Decodable, Sendable {
    let status: String
    let deliveryId: String
    var visibleMessageId: UUID?
    var inserted: Bool?
    var cardUpdated: Bool?
    var complete: Bool { ["projected", "acked", "orphaned", "superseded"].contains(status) }
}

struct DesktopPendingDelivery: Decodable, Sendable {
    let taskId: String
    let resultVersion: Int32
    let deliveryId: String
    let targetConversationId: String
    let sourceDeviceId: String
    let state: String
    let messageKind: String
}

extension DesktopCloudClient {
    enum ReportAction: String { case claim, renew, prepare, commit, project, ack, fail }

    func collabRead(_ path: String, longPoll: Bool = false) async throws -> Data {
        let response = try await sendRawWithHeaders("GET", path,
            headers: supportsCollabDelivery ? DesktopCollabDelivery.headers : [:], longPoll: longPoll)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        return response.data
    }

    // Filter before the shared legacy DTO drops required version fields.
    func supportedPackets(_ packets: [[String: Any]]) async -> [[String: Any]] {
        var accepted: [[String: Any]] = []
        for packet in packets {
            if packet["requiredVersion"] != nil || packet["requiredFeature"] != nil {
                guard let data = try? JSONSerialization.data(withJSONObject: packet) else { continue }
                guard (try? JSONDecoder().decode(DesktopCollabRouting.self, from: data))?.supported == true else {
                    await onUnsupportedDelivery?(data)
                    continue
                }
            }
            accepted.append(packet)
        }
        return accepted
    }

    func delivery(task: String, version: Int32 = 1, workItem: Bool = false) async throws -> DesktopCollabDelivery {
        let key = workItem ? "workItemId" : "taskId"
        guard !task.isEmpty, version > 0, let value = task.addingPercentEncoding(withAllowedCharacters: .alphanumerics)
        else { throw DesktopCloudError.invalidResponse }
        let path = "/v2/cross-device/delivery?\(key)=\(value)&resultVersion=\(version)"
        let response = try await sendRawWithHeaders("GET", path, headers: DesktopCollabDelivery.headers)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        let routing = try JSONDecoder().decode(DesktopCollabRouting.self, from: response.data)
        guard routing.supported else { throw DesktopUnsupportedDelivery(data: response.data) }
        var row: DesktopCollabDelivery = try decode(response.data)
        guard row.realm == "cloud", row.resultVersion == version, row.deliveryId?.isEmpty == false, !row.isLocal,
              (workItem ? row.aliases.workItemId : row.taskId) == task else { throw DesktopCloudError.invalidResponse }
        row.visibleMessageId = nil
        row.cardMessageId = nil
        return row
    }

    func transition(_ action: ReportAction, row: DesktopCollabDelivery, requestID: String? = nil,
                    answerRef: String? = nil) async throws -> DesktopCollabDelivery {
        struct Command: Encodable {
            let taskId: String, resultVersion: Int32, deliveryId: String, claimEpoch: Int64
            let claimRequestId: String?, answerRef: String?, deliveryMode: String
        }
        guard let id = row.deliveryId, !row.isLocal, row.supported, row.realm == "cloud",
              let epoch = row.claimEpoch, epoch >= 0, epoch < Int64.max,
              action == .project || action == .ack || (row.deliveryMode == "summary" && requestID?.isEmpty == false)
        else { throw DesktopCloudError.invalidResponse }
        let command = Command(taskId: row.taskId, resultVersion: row.resultVersion, deliveryId: id,
                              claimEpoch: epoch, claimRequestId: requestID, answerRef: answerRef, deliveryMode: row.deliveryMode)
        let response = try await sendRawWithHeaders("POST", "/v2/cross-device/delivery/\(action.rawValue)",
            rawBody: JSONEncoder().encode(command), headers: DesktopCollabDelivery.headers)
        if let error = Self.responseError(status: response.status, data: response.data) { throw error }
        let next: DesktopCollabDelivery = try decode(response.data)
        guard next.supported, next.realm == row.realm, next.deliveryId == id, next.taskId == row.taskId,
              next.resultVersion == row.resultVersion, next.deliveryMode == row.deliveryMode,
              next.origin == row.origin, next.executor == row.executor, next.owner == row.owner,
              next.claimEpoch == (action == .claim ? epoch + 1 : epoch),
              (action == .fail ? next.state == "ready" && next.claimRequestId == nil : requestID == nil || next.claimRequestId == requestID) else { throw DesktopCloudError.invalidResponse }
        return next
    }
}

/// The preview and in-memory fixtures have no Shared.framework. Production uses the same
/// repository and write transaction as the conversation, including its existing card.
protocol DesktopCollabStorage: Actor {
    func center(_ actor: String) async throws -> [DesktopCollabItem]
    func detail(_ actor: String, task: String, version: Int32) async throws -> DesktopCollabItem?
    func view(_ actor: String, task: String) async throws -> DesktopCollabItem?
    func changeView(_ actor: String, patch: DesktopCollabViewPatch) async throws -> DesktopCollabItem?
    func centerCursor(_ actor: String) async throws -> Int64
    func advanceCenterCursor(_ actor: String, to next: Int64) async throws
    func consumeInbox(_ item: DesktopCollabItem, actor: String) async throws
    func prune(bodyDays: Int32, expired: [String]) async throws
    func recordSummaryClaim(_ row: DesktopCollabDelivery) async throws -> Bool
    func failSummary(_ row: DesktopCollabDelivery) async throws -> Bool
    func candidateURL(_ deliveryID: String) -> URL
    func bind(_ alias: DesktopCollabAlias) async throws
    func alias(type: String, value: String) async throws -> DesktopCollabAlias?
    func projection(task: String, version: Int32) async throws -> DesktopCollabProjection?
    func receive(_ row: DesktopCollabDelivery, device: String, source: String, conversation: String) async throws -> DesktopCollabProjection
    func project(_ row: DesktopCollabDelivery, message: DesktopMessage?, card: DesktopMessage?, reconcile: Bool) async throws -> DesktopCollabProjection
    func pendingDeliveries() async throws -> [DesktopPendingDelivery]
    func acknowledge(_ id: String) async throws
    func count(_ activity: String)
    func diagnostics() throws -> [String: Int]
}

extension DesktopCollabStorage {
    func bindExecution(_ record: DesktopPendingRoundtripReply) async throws {
        for (type, value) in [("roundtrip_id", record.roundtripId), ("handoff_id", record.handoffId)] {
            try await bind(.init(aliasType: type, aliasValue: value, taskId: record.roundtripId,
                originDeviceId: record.sourceDeviceId, targetConversationId: record.conversationId,
                anchorMessageId: record.anchorMessageId))
        }
    }
}

struct DesktopCollabRouting: Decodable {
    var requiredVersion: Int?
    var requiredFeature: String?
    var scope: String?
    var messageKind: String?
    var deliveryId: String?
    var supported: Bool {
        (requiredVersion ?? 1) == 1 && (requiredFeature.map(DesktopCollabDelivery.features.contains) ?? true)
    }
    var legacyOrChat: Bool {
        (scope == nil && messageKind == nil) || (scope == "chat" && messageKind == "user_direct")
    }
}

extension DesktopCloudSelfStore {
    var collabEnabled: Bool { defaults.object(forKey: DesktopCollabDelivery.feature) as? Bool != false }

    func retainUnsupported(_ data: Data) {
        let id = DesktopChatSyncMessage.stableID(data.base64EncodedString())
        defaults.set(data, forKey: syncKey("collab.unsupported.\(id)"))
        notice = .init(text: "当前版本不支持这条协作消息，已保留，请升级后查看。", isError: true)
    }

    func permitsDelivery(_ item: DesktopUnifiedHandoffItem) -> Bool {
        if let data = item.unsupportedPacket { retainUnsupported(data) }
        return item.permitsIntake
    }

    func startDelivery(task: String, source: String, conversation: String, call: Bool,
                       client: DesktopCloudClient) async throws -> DesktopCollabDelivery? {
        guard collabEnabled, await client.supportsCollabDelivery else { return nil }
        guard let device = connection?.deviceId, let storage = collabStorage,
              activeCloudClient === client, UUID(uuidString: conversation) != nil,
              !source.isEmpty, source != device, !task.isEmpty else { throw DesktopCloudError.invalidResponse }
        // A saved summary preference is legacy. Keep existing deliveries on their negotiated mode.
        let preference: DesktopCollabMode = defaults.string(forKey: DesktopCollabMode.key) == DesktopCollabMode.silent.rawValue
            ? .silent : .raw
        let mode = await client.deliveryMode(for: source, preference: preference)
        guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
        let anchor = UUID(uuidString: conversation).flatMap { collabAnchor?($0) }
        let row = DesktopCollabDelivery(taskId: task, eventId: "execute:\(task)",
            origin: .init(deviceId: device, conversationId: conversation, anchorMessageId: anchor?.eventId,
                          originLedgerId: anchor?.originLedgerId), owner: device, executor: source, deliveryMode: mode.rawValue,
            aliases: .init(callId: call ? task : nil, roundtripId: call ? nil : task),
            createdAtMs: Int64(Date().timeIntervalSince1970 * 1000))
        try await storage.bind(.init(aliasType: call ? "call_id" : "roundtrip_id", aliasValue: task, taskId: task,
                                     originDeviceId: device, targetConversationId: conversation, anchorMessageId: anchor?.eventId))
        guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
        return row
    }

    /// Treat a notification as a hint. A negotiated task always reads the immutable owner result,
    /// even after rollback or if the notification was delivered in the legacy format.
    func resolveDelivery(task: String, type: String, source: String, conversation: String,
                         event: String, negotiated: Bool?, hint: DesktopCollabDelivery? = nil) async throws -> DesktopCollabDelivery {
        guard let device = connection?.deviceId, let storage = collabStorage, let client,
              !source.isEmpty, source != device, !task.isEmpty, UUID(uuidString: conversation) != nil
        else { throw DesktopCloudError.invalidResponse }
        let alias = try await storage.alias(type: type, value: task)
        let id = alias?.taskId ?? task
        let version = hint?.resultVersion ?? 1
        let existing = try await storage.projection(task: id, version: version)
        let remote = existing.map { !$0.deliveryId.hasPrefix("local:") } ?? negotiated ?? (hint != nil)
        var row: DesktopCollabDelivery
        if remote {
            row = try await client.delivery(task: id, version: version)
            guard row.canSettle, row.resultRef == "task:\(id)",
                  existing == nil || existing?.deliveryId == row.deliveryId,
                  row.deliveryMode != "summary" || existing != nil || negotiated == true,
                  hint == nil || row.deliveryId == hint?.deliveryId,
                  type == "call_id" ? row.aliases.callId == task : row.aliases.roundtripId == task
            else { throw DesktopCloudError.invalidResponse }
        } else {
            guard hint == nil, version == 1 else { throw DesktopCloudError.invalidResponse }
            row = .local(task: id, event: event, device: device, source: source, conversation: conversation,
                         aliases: .init(callId: type == "call_id" ? task : nil, roundtripId: type == "roundtrip_id" ? task : nil))
        }
        try row.validate(owner: device, source: source, conversation: conversation, task: id)
        guard activeCloudClient === client, !Task.isCancelled else { throw CancellationError() }
        for (kind, value) in [(type, Optional(task)), ("handoff_id", row.aliases.handoffId),
                              ("work_item_id", row.aliases.workItemId)] {
            guard let value else { continue }
            try await storage.bind(.init(aliasType: kind, aliasValue: value, taskId: id, originDeviceId: device,
                                         targetConversationId: conversation, anchorMessageId: row.origin.anchorMessageId))
        }
        return row
    }

    func downloadDeliveryAttachment(_ id: String, row: DesktopCollabDelivery?) async -> RelayItemFull? {
        guard let client else { return nil }
        do {
            let item = try await client.getRelayItem(id: id)
            return activeCloudClient === client ? item : nil
        } catch let error as DesktopCloudError where error == .notFound || error == .envelopeExpired || error == .taskNotFound {
            if var row, activeCloudClient === client, row.owner == connection?.deviceId {
                row.missingAttachment = true
                _ = try? await collabStorage?.receive(row, device: row.owner, source: row.executor,
                                                     conversation: row.origin.conversationId)
                if let item = try? await collabStorage?.view(row.owner, task: row.taskId), activeCloudClient === client {
                    updateCollabUnread(item)
                }
            }
            return nil
        } catch { return nil }
    }

    func acknowledgeProjection(_ original: DesktopCollabDelivery) async throws {
        guard let storage = collabStorage, let id = original.deliveryId, original.owner == connection?.deviceId
        else { throw DesktopCloudError.invalidResponse }
        if !original.isLocal {
            guard let client else { throw DesktopCloudError.unauthorized }
            var row = original
            do {
                if row.state == "committed" { row = try await client.transition(.project, row: row) }
                guard activeCloudClient === client else { throw CancellationError() }
                if row.state == "projected" { row = try await client.transition(.ack, row: row) }
                guard activeCloudClient === client, row.state == "acked" else { throw DesktopCloudError.invalidResponse }
            } catch DesktopCloudError.conflict {
                await storage.count("stale_claim_rejected")
                throw DesktopCloudError.invalidResponse
            }
        }
        try await storage.acknowledge(id)
    }

    func recordDeliveryActivity(_ name: String, count: Int = 1) {
        guard count > 0, let storage = collabStorage else { return }
        Task { for _ in 0..<count { await storage.count(name) } }
    }
}

/// A normal save captured during SQLite projection must not erase the new tail on the next write.
@MainActor final class DesktopCollabWrite {
    var inserted: DesktopMessage?
    var updated: DesktopMessage?

    func merge(into conversation: inout DesktopConversation) {
        if let updated, let index = conversation.messages.firstIndex(where: { $0.id == updated.id }) {
            conversation.messages[index] = updated
        }
        if let inserted, !conversation.messages.contains(where: { $0.id == inserted.id }) {
            conversation.messages.append(inserted)
        }
    }
}

extension DesktopWorkspace {
    func projectDelivery(_ receipt: DesktopCollabDelivery, key: String, voiceKey: String?, succeeded: Bool,
                         sourceLabel: String, text: String, images: [DesktopMessageImage], target: UUID) async -> Bool {
        let dialogue = receipt.resultRef?.hasPrefix("dialogue:") == true &&
            receipt.aliases.requestId == receipt.origin.conversationId && key == "result:cloud:\(receipt.origin.conversationId)"
        guard let cloudSelf, let device = cloudSelf.connection?.deviceId, device == receipt.owner,
              let ledger = storage as? any DesktopCollabStorage, let deliveryID = receipt.deliveryId,
              receipt.committed, receipt.supported, receipt.canSettle,
              dialogue || UUID(uuidString: receipt.origin.conversationId) == target,
              receipt.deliveryMode == "silent" || !text.isEmpty || !images.isEmpty else { return false }
        let client = cloudSelf.activeCloudClient
        let write = DesktopCollabWrite()
        collabWrites[target, default: []].append(write)
        var outcome: DesktopCollabProjection?
        enqueue {
            defer {
                self.collabWrites[target]?.removeAll { $0 === write }
                if self.collabWrites[target]?.isEmpty == true { self.collabWrites[target] = nil }
            }
            guard !self.unsavedConversationIDs.contains(target), cloudSelf.activeCloudClient === client else { return }
            var row = receipt
            if dialogue {
                // The cloud input anchor belongs to the private dialogue ledger, not to the Mac transcript.
                row.origin.conversationId = target.uuidString
                row.origin.anchorMessageId = nil
            }
            if row.deliveryMode == "raw" && row.result == nil { row.result = .string(text) }
            if !succeeded && row.phase != "cancelled" { row.phase = "failed" }
            if row.deliveryMode == "raw", row.missingAttachment == false {
                _ = try await ledger.receive(row, device: device, source: row.executor, conversation: row.origin.conversationId)
            }
            let prior = try await ledger.projection(task: row.taskId, version: row.resultVersion)
            var messages = self.conversations.first { $0.id == target }?.messages ?? []
            func matches(_ message: DesktopMessage) -> Bool {
                message.remoteResultID == key || (voiceKey != nil && message.remoteResultID == voiceKey)
            }
            func taskCard(_ message: DesktopMessage) -> Bool {
                guard let card = message.crossDeviceCard, card.kind == .result else { return false }
                return card.cardId == key || card.cardId == voiceKey
            }
            if prior?.complete != true, self.hasOlderMessages(for: target), !messages.contains(where: matches) {
                messages = try await self.storage.load(target)?.messages ?? messages
            }
            let old = messages.first(where: matches)
            let visible = prior?.visibleMessageId ?? old?.id ?? DesktopChatSyncMessage.stableID("collab:\(deliveryID)")
            let message = row.deliveryMode == "silent" ? nil : DesktopMessage.remoteAssistantReply(
                id: visible, resultID: key, sourceLabel: sourceLabel, text: text, images: images)
            var replacement: DesktopMessage?
            if let call = row.aliases.callId, let original = messages.first(where: {
                $0.orchestrationCard?.payload.steps.contains { $0.callId == call && $0.targetDeviceId == row.executor } == true
            }), var card = original.orchestrationCard,
               let index = card.payload.steps.firstIndex(where: { $0.callId == call }) {
                let response = CrossDeviceCallResponse(callId: call, status: succeeded ? "completed" : row.phase ?? "failed",
                    result: receipt.deliveryMode == "raw"
                        ? receipt.result?.objectValue?["result"] ?? .object(["summary": .string(String(text.prefix(160)))]) : nil)
                DesktopCloudSelfStore.updateOrchestration(&card, index: index, response: response, errorMessage: nil)
                replacement = .orchestrationCardMessage(id: original.id, card: card)
            } else if let original = messages.first(where: taskCard), var card = original.crossDeviceCard {
                card.status = succeeded ? .done : .failed
                card.payload.terminalPhase = row.phase ?? (succeeded ? "completed" : "failed")
                replacement = .crossDeviceCardMessage(id: original.id, card: card)
            }
            row.visibleMessageId = message?.id
            row.cardMessageId = replacement?.id
            guard cloudSelf.activeCloudClient === client, cloudSelf.connection?.deviceId == device else { return }
            let result = try await ledger.project(row, message: message, card: replacement, reconcile: false)
            outcome = result
            guard result.inserted == true || result.cardUpdated == true else { return }
            if result.inserted == true { write.inserted = message }
            if result.cardUpdated == true {
                write.updated = replacement
                if let card = replacement?.orchestrationCard,
                   cloudSelf.activeOrchestrationsByConversation[row.origin.conversationId]?.cardId == card.cardId {
                    cloudSelf.activeOrchestrationsByConversation[row.origin.conversationId] = card
                }
            }
            if let index = self.conversations.firstIndex(where: { $0.id == target }) {
                if let inserted = write.inserted { self.announceInsertion(inserted, in: target) }
                write.merge(into: &self.conversations[index])
                self.conversations[index].updatedAt = Date()
                self.noteConversationHistory(self.conversations[index], edited: true)
                self.updateSummary(self.conversations[index])
            }
        }
        await persistence?.value
        guard let outcome, outcome.complete, cloudSelf.activeCloudClient === client else { return false }
        // The latest version may still need attention even when this receipt was superseded.
        if let item = try? await ledger.view(device, task: receipt.taskId), cloudSelf.activeCloudClient === client {
            cloudSelf.updateCollabUnread(item)
        }
        if outcome.status == "orphaned" || outcome.status == "superseded" { return true }
        if outcome.inserted == true {
            await ledger.count("delivery_commit")
            cloudSelf.deliveryCounts.final_visible_insert += 1
            if receipt.deliveryMode == "raw", let voiceKey {
                _ = voiceCall.receiveDeviceReply(.init(key: voiceKey, conversationId: target.uuidString,
                                                      source: sourceLabel, succeeded: succeeded, body: text))
            }
        } else if receipt.deliveryMode != "silent" { cloudSelf.deliveryCounts.duplicate_suppressed += 1 }
        // A durable projection releases the conversation FIFO. Recovery owns any outstanding ACK.
        if outcome.status != "acked" { try? await cloudSelf.acknowledgeProjection(receipt) }
        return true
    }
}

struct DesktopUnsupportedDelivery: Error { let data: Data }

extension DesktopCloudSelfStore {
    func receiveCollabProgress(_ data: Data) async {
        guard let storage = collabStorage, let device = connection?.deviceId,
              let snap = try? JSONDecoder().decode(CrossDeviceTaskSnapshot.self, from: data),
              let task = snap.taskId, let source = snap.targetDeviceId, let conversation = snap.conversationId,
              snap.originDeviceId == device, snap.revision >= 0 else { return }
        let call = CrossDevicePendingCall.load(from: defaults, deviceId: device)[task]
        let expected = PendingDeviceReply.load(defaults)[task]
        guard (call?.deviceId ?? expected?.target) == source,
              (call?.conversationId ?? expected?.conversationId)?.lowercased() == conversation.lowercased()
        else { return }
        var row: DesktopCollabDelivery
        if call?.negotiatedDelivery == true || expected?.negotiatedDelivery == true {
            // A cursor-only hint cannot allocate a delivery ID. Reuse the original owner binding.
            if let prior = try? await storage.view(device, task: task) {
                guard prior.state == "waiting" else { return }
                row = DesktopCollabDelivery(taskId: task, eventId: "", origin: prior.origin,
                    owner: device, executor: source, deliveryMode: prior.deliveryMode.rawValue, deliveryId: prior.deliveryId, aliases: .init())
            } else {
                guard let client, let sealed = try? await client.delivery(task: task), activeCloudClient === client,
                      sealed.supported, sealed.owner == device, sealed.executor == source,
                      sealed.origin.conversationId.lowercased() == conversation.lowercased() else { return }
                row = sealed
                row.result = nil
                row.resultRef = nil
            }
        } else {
            row = .local(task: task, event: "", device: device, source: source, conversation: conversation, aliases: .init())
        }
        row.createdAtMs = row.createdAtMs ?? snap.startedAtMs ?? snap.updatedAtMs
        row.eventId = "progress:\(row.deliveryId ?? task):\(snap.revision)"
        row.revision = snap.revision
        row.messageKind = "progress"
        row.snapshot = try? JSONDecoder().decode(CrossDeviceJSONValue.self, from: data)
        _ = try? await storage.receive(row, device: device, source: source, conversation: conversation)
        if let item = try? await storage.view(device, task: row.taskId), connection?.deviceId == device {
            updateCollabUnread(item)
        }
    }

    /// Only outstanding owner deliveries may resume here. Feed and progress handlers never start a report.
    func recoverDeliveries() async {
        guard !recoveringDeliveries, let storage = collabStorage, let client, let device = connection?.deviceId else { return }
        recoveringDeliveries = true
        defer { recoveringDeliveries = false }
        guard let pending = try? await storage.pendingDeliveries(), activeCloudClient === client else { return }
        var handled = Set<String>()
        var deliveries = Set<String>()
        for item in pending {
            guard !Task.isCancelled, activeCloudClient === client else { return }
            guard deliveries.insert(item.deliveryId).inserted else { continue }
            handled.insert(item.taskId)
            if item.deliveryId.hasPrefix("local:") {
                if item.state == "projected" { try? await storage.acknowledge(item.deliveryId) }
                continue
            }
            await recoverDelivery(task: item.taskId, source: item.sourceDeviceId, conversation: item.targetConversationId,
                                  version: item.resultVersion, id: item.deliveryId, projected: item.state == "projected")
        }
        // A crash can precede the first notification, including loss of the creation response.
        for (task, reply) in PendingDeviceReply.load(defaults) where reply.negotiatedDelivery == true && !handled.contains(task) {
            guard !Task.isCancelled, activeCloudClient === client else { return }
            await recoverDelivery(task: task, source: reply.target, conversation: reply.conversationId)
        }
        for (task, call) in CrossDevicePendingCall.load(from: defaults, deviceId: device)
            where call.negotiatedDelivery == true && !handled.contains(task) {
            guard !Task.isCancelled, activeCloudClient === client else { return }
            await recoverDelivery(task: task, source: call.deviceId, conversation: call.conversationId)
        }
    }

    private func recoverDelivery(task: String, source: String, conversation: String, version: Int32 = 1,
                                 id: String? = nil, projected: Bool = false) async {
        guard let client, let device = connection?.deviceId else { return }
        do {
            let row = try await client.delivery(task: task, version: version)
            guard activeCloudClient === client, !Task.isCancelled else { return }
            var original = conversation
            if projected, row.resultRef?.hasPrefix("dialogue:") == true, let work = row.aliases.workItemId {
                guard let alias = try await collabStorage?.alias(type: "work_item_id", value: work),
                      alias.taskId == task, alias.targetConversationId == conversation.lowercased(),
                      alias.originDeviceId == device, let request = row.aliases.requestId else { return }
                original = request
            }
            try row.validate(owner: device, source: source, conversation: original, task: task)
            guard id == nil || row.deliveryId == id else { return }
            if projected {
                guard row.committed else { return }
                try await acknowledgeProjection(row)
                if row.deliveryMode == "summary", let id = row.deliveryId, let collabStorage {
                    let url = await collabStorage.candidateURL(id)
                    try? FileManager.default.removeItem(at: url)
                }
            } else if row.deliveryMode != "raw" {
                guard row.canSettle, await settleSpecialDelivery(row) else { return }
            } else if row.aliases.roundtripId == task, let payload = row.result {
                var handoff = try JSONDecoder().decode(DesktopUnifiedHandoffItem.self, from: JSONEncoder().encode(payload))
                handoff.delivery = row
                guard await receiveReturnResultHandoff(handoff) else { return }
            } else if row.aliases.callId == task, let payload = row.result {
                let call = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: JSONEncoder().encode(payload))
                let owner = CrossDevicePendingCall.load(from: defaults, deviceId: device)[task] ??
                    .init(conversationId: conversation, deviceId: source, deviceName: "其他设备", tool: "mac_run_task", negotiatedDelivery: true)
                guard call.callId == task, await insertDeviceCallReceipt(.init(callId: task, status: call.status,
                    error: call.error, result: call.result), owner: owner, now: Int64(Date().timeIntervalSince1970 * 1000)) else { return }
            } else { return }
            guard activeCloudClient === client else { return }
            if row.aliases.callId == task {
                var calls = CrossDevicePendingCall.load(from: defaults, deviceId: device)
                calls[task] = nil
                CrossDevicePendingCall.save(calls, to: defaults, deviceId: device)
            } else {
                _ = PendingDeviceReply.claim(id: task, conversationId: conversation, source: source, defaults: defaults)
            }
        } catch let unsupported as DesktopUnsupportedDelivery {
            retainUnsupported(unsupported.data)
        } catch { /* Keep the pending record for the next authenticated inbox pull. */ }
    }
}

extension DesktopWorkspace {
    /// Read only attributed, already visible replies. Never import a progress card as a final answer.
    func reconcileCollabHistory() async throws {
        guard let ledger = storage as? any DesktopCollabStorage, let cloudSelf, !isStorageReadOnlyLegacyFallback,
              let device = cloudSelf.connection?.deviceId else { return }
        let key = cloudSelf.syncKey("collab.history.v1")
        guard !cloudSelf.defaults.bool(forKey: key) else { return }
        for record in DesktopPendingRoundtripReply.loadAll(from: cloudSelf.defaults).values
            where record.pairingDeviceId == device && record.state != .persisting {
            try await ledger.bindExecution(record)
        }
        let pending = PendingDeviceReply.load(cloudSelf.defaults)
        let calls = CrossDevicePendingCall.load(from: cloudSelf.defaults, deviceId: device)
        for summary in try await storage.listSummaries() {
            var before = Int64.max
            while true {
                try Task.checkCancellation()
                guard cloudSelf.connection?.deviceId == device else { return }
                let page = try await storage.loadOlderMessages(summary.id, beforeSeq: before, limit: 100)
                for message in page.messages where message.role == .assistant && message.state == .complete {
                    guard let result = message.remoteResultID,
                          let prefix = ["handoff:return:", "device_call:", "device-call:"].first(where: result.hasPrefix)
                    else { continue }
                    let task = String(result.dropFirst(prefix.count))
                    guard !task.isEmpty, pending[task]?.negotiatedDelivery != true, calls[task]?.negotiatedDelivery != true,
                          try await ledger.projection(task: task, version: 1) == nil else { continue }
                    let conversation = summary.id.uuidString
                    let type = prefix == "handoff:return:" ? "roundtrip_id" : "call_id"
                    try await ledger.bind(.init(aliasType: type, aliasValue: task, taskId: task, originDeviceId: device,
                                                targetConversationId: conversation))
                    var row = DesktopCollabDelivery.local(task: task, event: "history:\(message.id.uuidString)",
                        device: device, source: pending[task]?.target ?? calls[task]?.deviceId ?? "legacy",
                        conversation: conversation, aliases: .init())
                    row.createdAtMs = Int64((message.effectiveCreatedAt ?? summary.updatedAt).timeIntervalSince1970 * 1000)
                    row.visibleMessageId = message.id
                    let reconciled = try await ledger.project(row, message: nil, card: nil, reconcile: true)
                    if reconciled.status == "projected" { try await ledger.acknowledge(reconciled.deliveryId) }
                    // The result already appeared in chat. Backfill only this participant's view.
                    _ = try await ledger.changeView(device, patch: .init(taskId: task, unread: false))
                }
                guard page.hasOlder, page.firstSeq < before else { break }
                before = page.firstSeq
                await Task.yield()
            }
        }
        cloudSelf.defaults.set(true, forKey: key)
    }
}
