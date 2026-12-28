import Foundation
@preconcurrency import Shared

extension IOSHandoffItem {
    var supportedDelivery: Bool {
        (requiredFeature == nil || requiredFeature == IOSCollabDelivery.feature) && (requiredVersion ?? 1) == 1
    }

    var permitsIntake: Bool {
        guard supportedDelivery, !isReturnResult else { return false }
        switch (scope, messageKind) {
        case (nil, nil), ("chat", "user_direct"): return true
        case ("collaboration", "execute"):
            return isUnifiedRoundtripRequest && targetDeviceId == pairingDeviceId && pairingDeviceId != nil &&
                !sourceDeviceId.isEmpty && sourceDeviceId != pairingDeviceId && roundtripId?.isEmpty == false
        default: return false
        }
    }
}

extension MacGatewayStore {
    /// Rollback affects only new negotiations. Existing tasks retain their protocol.
    var collabEnabled: Bool { endpointRole == .cloud && defaults.object(forKey: IOSCollabDelivery.feature) as? Bool != false }
    var collabRealm: String {
        endpointRole == .cloud ? "cloud" : "gateway:\(connection?.gatewayId ?? "")"
    }

    func retainUnsupported<T: Encodable>(_ item: T, id: String) {
        if let data = (item as? Data) ?? (try? JSONEncoder().encode(item)) {
            defaults.set(data, forKey: syncPreference("collab.unsupported.\(id)"))
        }
        notice = Notice(text: localized("当前版本不支持这条协作消息，已保留，请升级后查看"), isError: true)
    }

    func startDelivery(task: String, target: String, conversation: String,
                       call: Bool, client: MacGatewayClient, title: String = "跨端协作") async throws -> IOSCollabDelivery? {
        try await startDelivery(task: task, target: target, conversation: conversation, call: call, client: client,
                                title: title, preference: IOSCollabMode.preference(defaults))
    }

    func startDelivery(task: String, target: String, conversation: String, call: Bool,
                       client: MacGatewayClient, title: String = "跨端协作", preference: IOSCollabMode) async throws -> IOSCollabDelivery? {
        guard collabEnabled, await client.supportsCollabDelivery else { return nil }
        guard self.client === client, let connection, let store = collabModel?.conversationStore,
              UUID(uuidString: conversation) != nil, !target.isEmpty, target != connection.deviceId,
              !task.isEmpty else { throw MacGatewayError.invalidResponse }
        let mode = await client.collabMode(preference, owner: connection.deviceId, target: target,
            capabilities: pairedDevicesCapabilities.first { $0.deviceId == target }?.features)
        guard self.client === client else { throw CancellationError() }
        let key = call ? "device-call:\(task)" : "handoff:return:\(task)"
        let anchor: String?
        if let insert = activeCrossDeviceCardInserter {
            let id = IOSChatSync.stableID("collab-card:\(key)").toHexDashString()
            let name = pairedDevicesCapabilities.first { $0.deviceId == target }?.deviceName ?? "其他设备"
            let card = CrossDeviceCard(kind: .result, cardId: key, sourceDeviceId: target, sourceDeviceName: name,
                title: String(title.prefix(60)), status: .running, createdAt: Int64(Date().timeIntervalSince1970 * 1000),
                payload: .init(targetLabel: name))
            guard let uuid = KotlinUuid.companion.parseOrNull(uuidString: conversation),
                  await insert(card, conversation),
                  let message = try await store.storage.fetchNodesByMessageId(id: uuid, messageIds: [id]).first?.second?.currentMessage,
                  ChatCrossDeviceCardMetadata.card(for: message)?.cardId == key,
                  self.client === client else { throw MacGatewayError.invalidResponse }
            anchor = id
        } else {
            anchor = try await store.collabAnchor(conversation)
        }
        let row = IOSCollabDelivery(taskId: task, eventId: "execute:\(task)",
            origin: .init(deviceId: connection.deviceId, conversationId: conversation,
                          anchorMessageId: anchor, originLedgerId: anchor == nil ? nil : "local:\(conversation.lowercased())"),
            executor: target, owner: connection.deviceId,
            aliases: .init(callId: call ? task : nil, roundtripId: call ? nil : task), deliveryMode: mode.rawValue)
        try await store.bindAlias(.init(realm: collabRealm, aliasType: call ? "call_id" : "roundtrip_id",
            aliasValue: task, taskId: task, originDeviceId: connection.deviceId, targetConversationId: conversation, anchorMessageId: anchor))
        guard self.client === client else { throw CancellationError() }
        return row
    }

    func rejectDelivery(_ row: IOSCollabDelivery) async {
        clearCenterExpectation(row)
        let key = row.aliases.callId == nil ? "handoff:return:\(row.taskId)" : "device-call:\(row.taskId)"
        await collabModel?.updateCrossDeviceCardStatus(cardId: key, status: .failed,
                                                      targetConversationIdHex: row.origin.conversationId)
    }

    /// Use the task's persisted protocol even when the current capability switch has changed.
    /// SSE and inbox data only signal availability. The negotiated result comes from the owner GET.
    func resolveDelivery(task: String, type: String, source: String, conversation: String,
                         event: String, negotiated: Bool, version: Int32 = 1,
                         deliveryID: String? = nil, recovery: String? = nil) async throws -> IOSCollabDelivery {
        guard let connection, let store = collabModel?.conversationStore, let client,
              !task.isEmpty, !source.isEmpty, UUID(uuidString: conversation) != nil else {
            throw MacGatewayError.invalidResponse
        }
        let realm = collabRealm
        let device = connection.deviceId
        let alias = try await store.alias(realm: realm, type: type, value: task)
        let original = alias?.taskId ?? task
        var row: IOSCollabDelivery
        if negotiated {
            guard endpointRole == .cloud else { throw MacGatewayError.invalidResponse }
            row = try await client.delivery(task: task, version: version, workItem: type == "work_item_id")
            if !row.supported {
                retainUnsupported(row, id: task)
                throw MacGatewayError.invalidResponse
            }
            if row.deliveryMode != "raw" {
                try row.validate(device: device, source: source, conversation: conversation, task: original)
                guard self.client === client, deliveryID == nil || row.deliveryId == deliveryID else {
                    throw MacGatewayError.invalidResponse
                }
                try await settleCenterDelivery(row)
                // Non-raw results never enter the legacy body, voice or attachment paths.
                throw IOSCollabConflict.detailOnly
            }
            guard row.committed, row.messageKind == "raw_result",
                  deliveryID == nil || deliveryID == row.deliveryId,
                  type != "roundtrip_id" || row.aliases.roundtripId == task,
                  type != "call_id" || row.aliases.callId == task else { throw MacGatewayError.invalidResponse }
            if type == "work_item_id" {
                guard row.resultRef == "dialogue:\(event)" else { throw MacGatewayError.invalidResponse }
            }
        } else {
            guard version == 1, deliveryID == nil else { throw MacGatewayError.invalidResponse }
            row = IOSCollabDelivery(taskId: original, eventId: event,
                origin: .init(deviceId: device, conversationId: conversation), executor: source,
                owner: device, aliases: .init(), realm: realm, messageKind: "raw_result",
                deliveryId: "local:\(realm):\(original)", state: "committed", resultRef: recovery)
        }
        try row.validate(device: device, source: source, conversation: conversation,
                         task: type == "work_item_id" ? row.taskId : original)
        guard self.client === client, !Task.isCancelled else { throw CancellationError() }
        let binding = IOSCollabAlias(realm: realm, aliasType: type, aliasValue: task, taskId: row.taskId,
            originDeviceId: device, targetConversationId: conversation, anchorMessageId: row.origin.anchorMessageId)
        try await store.bindAlias(binding)
        if let work = row.aliases.workItemId, type != "work_item_id" {
            try await store.bindAlias(.init(realm: realm, aliasType: "work_item_id", aliasValue: work,
                taskId: row.taskId, originDeviceId: device, targetConversationId: conversation, anchorMessageId: row.origin.anchorMessageId))
        }
        if let packet = row.aliases.handoffId {
            try await store.bindAlias(.init(realm: realm, aliasType: "handoff_id", aliasValue: packet,
                taskId: row.taskId, originDeviceId: device, targetConversationId: conversation, anchorMessageId: row.origin.anchorMessageId))
        }
        row.visibleMessageId = nil
        row.cardMessageId = nil
        return row
    }

    func commitDelivery(_ receipt: IOSCollabDelivery, key: String, source: String, conversation: String,
                        text: String, label: String, images: [String], files: [CrossDeviceCardAttachment],
                        status: CrossDeviceCard.Status) async throws -> IOSCollabProjection {
        guard let client, let device = connection?.deviceId, let model = collabModel,
              let store = model.conversationStore, let delivery = receipt.deliveryId,
              receipt.supported, receipt.committed, (receipt.deliveryMode == "raw" && receipt.messageKind == "raw_result") ||
                (receipt.deliveryMode == "summary" && receipt.messageKind == "final") ||
                (receipt.deliveryMode == "silent" && (receipt.messageKind == "receipt" ||
                    (delivery.hasPrefix("local:") && receipt.messageKind == "raw_result")))
        else { throw MacGatewayError.invalidResponse }
        var row = receipt
        if row.result == nil { row.result = .string(text) }
        if status == .failed, row.phase != "cancelled" { row.phase = "failed" }
        // Preserve the sealed origin for the server ACK. SQLite only accepts a local
        // message UUID as the anchor, whereas dialogue uses a cloud ledger event ID.
        if row.resultRef?.hasPrefix("dialogue:") == true {
            row.origin.anchorMessageId = nil
            // The native alias was already bound to its cloud event ID by resolveDelivery.
            row.aliases.workItemId = nil
        }
        let realm = collabRealm
        let received = try await store.receiveDelivery(row, realm: realm, device: device, source: source, conversation: conversation)
        guard self.client === client, !Task.isCancelled else { throw CancellationError() }
        var result: IOSCollabProjection
        // For a final event KMP returns "received" until it is projected. If a
        // progress row already existed when a newer version won, KMP completes
        // this event and returns that old binding ("waiting") instead of "superseded".
        if received.status == "waiting", row.committed, row.messageKind == "raw_result" {
            store.storage.recordCollabActivity(name: "duplicate_suppressed")
            return IOSCollabProjection(status: "superseded", deliveryId: delivery, visibleMessageId: nil,
                                       inserted: false, cardUpdated: false)
        }
        if received.complete {
            store.storage.recordCollabActivity(name: "duplicate_suppressed")
            result = received
        } else {
            result = try await store.projectDelivery(row, key: key, text: text, label: label,
                images: images, files: files, status: status, model: model,
                verifiedDevice: device, source: source, conversation: conversation, realm: realm)
        }
        guard self.client === client, result.complete else { throw MacGatewayError.invalidResponse }
        // A silent delivery may project successfully without touching a chat node.
        if result.status == "orphaned" || (!received.complete && result.status == "projected") ||
            result.inserted == true || result.cardUpdated == true {
            collabBoardRevision &+= 1
        }
        if result.status == "projected" {
            if delivery.hasPrefix("local:") {
                try await store.storage.acknowledgeCollabDelivery(realm: realm, deliveryId: delivery)
                result.status = "acked"
            } else {
                // A dropped ACK is a pending projection. Never replay a model or a voice action for it.
                do {
                    try await confirmDelivery(receipt, store: store, client: client)
                    result.status = "acked"
                } catch { notice = Notice(text: localized("结果已保存，连接恢复后会继续确认"), isError: false) }
            }
        }
        return result
    }

    /// The owner supplies a persisted request ID for the whole lease. A reconnect
    /// can finish an existing preparation but cannot claim when negotiation is off.
    func advanceReport(_ action: MacGatewayClient.ReportAction, row: IOSCollabDelivery,
                       requestID: String? = nil, answerRef: String? = nil) async throws -> IOSCollabDelivery {
        guard let client, endpointRole == .cloud, let device = connection?.deviceId,
              row.owner == device, row.origin.deviceId == device, row.supported,
              action != .claim || collabEnabled else { throw MacGatewayError.invalidResponse }
        do {
            let response = try await client.transition(action, row: row, requestID: requestID, answerRef: answerRef)
            guard self.client === client else { throw CancellationError() }
            return response
        } catch IOSCollabConflict.staleClaim {
            collabModel?.conversationStore?.storage.recordCollabActivity(name: "stale_claim_rejected")
            throw IOSCollabConflict.staleClaim
        }
    }

    func confirmDelivery(_ row: IOSCollabDelivery, store: IOSConversationStore, client: MacGatewayClient) async throws {
        guard let id = row.deliveryId, self.client === client, row.owner == connection?.deviceId,
              row.committed else { throw MacGatewayError.invalidResponse }
        var updated = row
        if updated.state == "committed" { updated = try await advanceReport(.project, row: updated) }
        if updated.state == "projected" { updated = try await advanceReport(.ack, row: updated) }
        guard updated.state == "acked", self.client === client else { throw MacGatewayError.invalidResponse }
        try await store.storage.acknowledgeCollabDelivery(realm: row.realm, deliveryId: id)
    }

    func resumeCollabDeliveries(onlyCalls: Set<String>? = nil) async {
        guard !resumingCollab, let client, let connection, let store = collabModel?.conversationStore else { return }
        resumingCollab = true
        defer { resumingCollab = false }
        let realm = collabRealm
        let device = connection.deviceId
        let calls = CrossDevicePendingCall.load(from: defaults, deviceId: device)
        let requests = PendingDeviceReply.load(defaults)
        guard let pending = try? await store.pendingDeliveries(realm: realm) else { return }
        var queried = Set<String>()
        for item in pending where onlyCalls?.contains(item.taskId) != false {
            guard self.client === client, !Task.isCancelled else { return }
            do {
                if item.deliveryId.hasPrefix("local:") {
                    if item.state == "projected" {
                        try await store.storage.acknowledgeCollabDelivery(realm: realm, deliveryId: item.deliveryId)
                    } else if item.deliveryMode == "silent" {
                        // A local receipt can predate the cloud handshake. Never re-resolve it as a new raw task.
                        guard let detail = try await store.localCollabDetail(actor: device, task: item.taskId,
                            version: item.resultVersion), detail.owner == device, detail.deliveryId == item.deliveryId,
                            !detail.aliasConflict, detail.historyOnly != true else { continue }
                        let call = detail.branches?.first?.callId != nil || item.eventId.hasPrefix("result:")
                        let key = (call ? "device-call:" : "handoff:return:") + item.taskId
                        let row = IOSCollabDelivery(taskId: item.taskId, eventId: item.eventId, origin: detail.origin,
                            executor: item.sourceDeviceId, owner: device, aliases: .init(), realm: realm,
                            revision: item.revision, resultVersion: item.resultVersion, messageKind: item.messageKind,
                            deliveryMode: "silent", deliveryId: item.deliveryId, state: "committed", resultRef: item.payloadRef,
                            phase: detail.phase)
                        _ = try await commitDelivery(row, key: key, source: item.sourceDeviceId,
                            conversation: item.targetConversationId, text: "", label: "其他设备",
                            images: [], files: [], status: detail.terminalCardStatus)
                    } else if let ref = item.payloadRef {
                        if let packet = try? JSONDecoder().decode(IOSHandoffItem.self, from: Data(ref.utf8)) {
                            _ = await receiveReturnResultHandoff(packet)
                        } else if let receipt = try? JSONDecoder().decode(CrossDeviceInboxCallReceipt.self, from: Data(ref.utf8)) {
                            _ = await writeBackCrossDeviceCall(receipt, now: receipt.createdAtMs ?? 0)
                        }
                    }
                    continue
                }
                queried.insert(item.taskId)
                let row = try await client.delivery(task: item.taskId, version: item.resultVersion)
                guard row.deliveryId == item.deliveryId, self.client === client else { continue }
                try row.validate(device: device, source: item.sourceDeviceId,
                                 conversation: item.targetConversationId, task: item.taskId)
                if item.state == "projected", row.deliveryMode == "raw" {
                    try await confirmDelivery(row, store: store, client: client)
                } else { try await recoverResult(row) }
            } catch { continue }
        }
        // Also cover a lost POST response or a crash before the first receipt.
        let issued = Set(calls.filter { $0.value.negotiatedDelivery == true }.keys)
            .union(requests.filter { $0.value.negotiatedDelivery == true }.keys)
        for task in issued where !queried.contains(task) && onlyCalls?.contains(task) != false {
            guard self.client === client, !Task.isCancelled else { return }
            if let json = try? await store.storage.collabViewState(realm: realm, participantId: device, taskId: task),
               let view = try? JSONDecoder().decode(IOSCollabItem.self, from: Data(json.utf8)),
               view.historyOnly == true || view.aliasConflict { continue }
            guard let row = try? await client.delivery(task: task), self.client === client, row.owner == device else { continue }
            try? await recoverResult(row)
        }
    }

    private func recoverResult(_ row: IOSCollabDelivery) async throws {
        guard row.supported else { retainUnsupported(row, id: row.taskId); return }
        if row.deliveryMode != "raw" {
            try await settleCenterDelivery(row)
            return
        }
        guard row.committed, let result = row.result else { return }
        let data = try JSONEncoder().encode(result)
        if row.aliases.roundtripId == row.taskId {
            var packet = try JSONDecoder().decode(IOSHandoffItem.self, from: data)
            guard packet.resolvedRoundtripKey == row.taskId else { return }
            packet.deliveryId = row.deliveryId
            packet.resultVersion = row.resultVersion
            _ = await receiveReturnResultHandoff(packet)
        } else if row.aliases.callId == row.taskId {
            let receipt = try JSONDecoder().decode(CrossDeviceInboxCallReceipt.self, from: data)
            guard receipt.callId == row.taskId else { return }
            _ = await writeBackCrossDeviceCall(receipt, now: receipt.createdAtMs ?? Int64(Date().timeIntervalSince1970 * 1000))
        }
    }
}

extension MacGatewayStore {
    /// Historical backfill is deliberately local. An interrupted pass restarts from
    /// stable message IDs. The per-message transaction, not a sync cursor, records completion.
    func reconcileCollabHistory(store: IOSConversationStore, batchSize: Int32 = 80) async throws {
        guard let connection, endpointRole == .cloud else { return }
        let flag = syncPreference("collab.history.v1")
        let epoch = store.importEpoch
        guard !defaults.bool(forKey: flag), reconciledCollabScope != flag else { return }
        reconciledCollabScope = flag
        defer { reconciledCollabScope = nil }
        let device = connection.deviceId
        await store.awaitFullSummariesLoadedIfNeeded()
        guard store.didLoadSummaries else { return }
        for summary in store.allSummaries {
            var before = Int64.max
            repeat {
                try Task.checkCancellation()
                guard store.acceptsImportEpoch(epoch), self.connection?.deviceId == device else { throw CancellationError() }
                let page = try await store.storage.loadOlderNodes(id: summary.id, beforeSeq: before, limit: batchSize)
                for node in page.nodes {
                    try Task.checkCancellation()
                    let message = node.currentMessage
                    guard message.role == .assistant else { continue }
                    let card = ChatCrossDeviceCardMetadata.card(for: message)
                    guard let key = ChatCrossDeviceAttributionMetadata.dedupeKey(for: message)
                        ?? (card?.status == .done || card?.status == .failed ? card?.cardId : nil) else { continue }
                    guard let task = IOSCollabItem.taskKey(key) else { continue }
                    let type = key.hasPrefix("device-call:") ? "call_id" :
                        (key.hasPrefix("handoff:return:") ? "roundtrip_id" : "work_item_id")
                    let source = IOSCollabItem.historySource(key: key, card: card, actor: device)
                    let id = message.id.toHexDashString()
                    let conversation = summary.id.toHexDashString()
                    let row = IOSCollabDelivery(taskId: task, eventId: "history:\(id)",
                        origin: .init(deviceId: device, conversationId: conversation), executor: source,
                        owner: device, aliases: .init(), messageKind: "raw_result",
                        deliveryId: "local:cloud:\(task)", state: "committed",
                        createdAtMs: IOSCollabItem.historyTime(message, card: card), visibleMessageId: id)
                    guard try await store.projection(row) == nil else { continue }
                    let alias = IOSCollabAlias(realm: "cloud", aliasType: type, aliasValue: task, taskId: task,
                        originDeviceId: device, targetConversationId: conversation)
                    do { try await store.bindAlias(alias) }
                    catch MacGatewayError.invalidResponse { continue }
                    _ = try await store.storage.reconcileCollabDelivery(json: row.json(), verifiedRealm: "cloud",
                        verifiedSource: source, localDevice: device, verifiedConversation: conversation)
                    try await store.storage.acknowledgeCollabDelivery(realm: "cloud", deliveryId: "local:cloud:\(task)")
                }
                guard page.hasOlder, page.firstSeq < before else { break }
                before = page.firstSeq
                await Task.yield()
            } while true
        }
        try Task.checkCancellation()
        guard store.acceptsImportEpoch(epoch), self.connection?.deviceId == device else { throw CancellationError() }
        defaults.set(true, forKey: flag)
        collabBoardRevision &+= 1
    }
}
