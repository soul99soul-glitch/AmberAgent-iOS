import AppKit
import Foundation
@preconcurrency import GatewayCore

// MARK: - Phase 2 Cross-Device Orchestration, SSE Event Routing, LAN Accel & F-lite Video Recording

@MainActor
extension CrossDeviceInboxCallReceipt {
    var desktopDelivery: CrossDeviceDelivery {
        let attachments = CrossDeviceCardAttachment.deviceCallAttachments(from: result?.objectValue)
        let video = result?.objectValue?["durationMs"] != nil && result?.objectValue?["relayId"] != nil
        return .resolve(status: status, result: result, hasAttachments: video || attachments?.isEmpty == false,
                        error: resolvedErrorMessage ?? summary)
    }

    var desktopStatus: String {
        switch desktopDelivery {
        case .waiting: "pending"
        case .failed: "failed"
        case .raw: "completed"
        }
    }
}

extension DesktopCloudSelfStore {
    // MARK: - Lifecycle

    func startPhase2Services(connection: DesktopCloudConnection, token: String) {
        startLanAccelServerIfNeeded()
        startEventStream(connection: connection, token: token)
        startDeviceEventConsumer()
        Task { @MainActor [weak self] in
            await self?.recoverDeliveries()
            await self?.macCloudBridge?.reconcile()
            await self?.refreshPeerSessionCheckpoints()
        }
        macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 1.0)
    }

    func stopPhase2Services() {
        eventStreamClient?.stop()
        eventStreamClient = nil
        sseState = .stopped
        sseFallbackTimerTask?.cancel()
        sseFallbackTimerTask = nil
        stopDeviceEventConsumer()
        deviceToolLoop?.setSSEConnected(false)
        lanAccelServer?.stop()
        lanAccelServer = nil
        macCloudBridge?.stopBoardReporting()
    }

    func startLanAccelServerIfNeeded() {
        if lanAccelServer == nil {
            let server = DesktopLanAccelServer()
            server.screenFrameProvider = { [weak self] maxEdgePx in
                await self?.deviceToolLoop?.executor.captureScreenJPEG(maxEdgePx: maxEdgePx)
            }
            server.onTransferReceived = { [weak self] ticket, savedURL, sizeBytes in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let senderName = self.pairedDevicesCapabilities.first(where: { $0.deviceId == ticket.requesterDeviceId })?.deviceName ?? "局域网设备"
                    let card = CrossDeviceCard(
                        kind: .file,
                        cardId: "file:lan:in:\(ticket.ticketId)",
                        sourceDeviceId: ticket.requesterDeviceId,
                        sourceDeviceName: senderName,
                        title: savedURL.lastPathComponent,
                        status: .done,
                        createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                        payload: CrossDeviceCardPayload(
                            name: savedURL.lastPathComponent,
                            mimeType: ticket.mimeType ?? "application/octet-stream",
                            sizeBytes: sizeBytes,
                            localPath: savedURL.path
                        )
                    )
                    _ = await self.activeCrossDeviceCardInserter?(card, nil)
                }
            }
            lanAccelServer = server
        }
        try? lanAccelServer?.start()
        deviceToolLoop?.executor.lanAccelDescriptorProvider = { [weak self] in
            self?.lanAccelServer?.currentDescriptor()
        }
    }

    func startEventStream(connection: DesktopCloudConnection, token: String) {
        guard phase2FeatureAvailability.sseSupported else { return }
        let stream = eventStreamClient ?? DesktopCloudEventStreamClient()
        stream.deviceState = NSApp?.isActive == true ? "active" : "background"
        stream.onFrame = { [weak self] frame in
            await self?.handleSSEFrame(frame) ?? false
        }
        stream.onStateChange = { [weak self] newState in
            self?.handleSSEStateChange(newState)
        }
        eventStreamClient = stream
        stream.start(connection: connection, token: token, initialSeq: stream.lastEventSeq)
    }

    func updateSSEDeviceState(active: Bool) {
        eventStreamClient?.updateDeviceState(active ? "active" : "background")
        if active, connection != nil {
            // §2.2: Returning to foreground triggers one reconcile pull.
            Task { @MainActor [weak self] in
                guard let self else { return }
                await self.pollDelegatedResults()
                await self.refreshPeerSessionCheckpoints()
                if self.cloudFeatureAvailability.crossDeviceInboxSupported {
                    _ = await self.pollCrossDeviceInboxOnce()
                } else {
                    await self.refreshPendingCrossDeviceApprovals()
                    await self.refreshIncomingHandoffs()
                }
                await self.activeRoundtripResumeHandler?()
            }
        }
    }

    private func handleSSEStateChange(_ newState: DesktopCloudEventStreamClient.ConnectionState) {
        sseState = newState
        switch newState {
        case .connected:
            Task { [weak self] in
                await self?.refreshPairedDevicesCapabilities()
                await self?.recoverDeliveries()
                try? await self?.syncCollabCenter()
                await self?.syncNoteArchives()
            }
            chatSync.schedule(self)
            if cloudFullMemorySyncEnabled, let client {
                Task { [weak self] in
                    guard let self, self.client === client, cloudFullMemorySyncEnabled else { return }
                    await syncMemoryNow()
                }
            }
            startLanAccelServerIfNeeded()
            phase2FeatureAvailability.sseSupported = true
            sseFallbackTimerTask?.cancel()
            sseFallbackTimerTask = nil
            if deviceEventsSupported {
                stopForegroundCrossDeviceInboxPolling()
            } else if NSApp?.isActive == true {
                startForegroundCrossDeviceInboxPolling()
            }
            deviceToolLoop?.setSSEConnected(true)
            macCloudBridge?.scheduleTasksSnapshotPush(delaySeconds: 0.5)
            Task { @MainActor [weak self] in
                await self?.macCloudBridge?.reconcile()
                await self?.activeRoundtripResumeHandler?()
            }
        case .unsupported404:
            phase2FeatureAvailability.sseSupported = false
            sseFallbackTimerTask?.cancel()
            sseFallbackTimerTask = nil
            deviceToolLoop?.setSSEConnected(false)
            if NSApp?.isActive == true {
                startForegroundCrossDeviceInboxPolling()
            }
        case .revoked401:
            deviceToolLoop?.setSSEConnected(false)
            if let client = activeCloudClient {
                _ = handleWave2Error(DesktopCloudError.unauthorized, for: client)
            }
        case .reconnecting, .connecting:
            deviceToolLoop?.setSSEConnected(false)
            scheduleSSEPollingFallbackIfDisconnected()
        case .stopped:
            sseFallbackTimerTask?.cancel()
            sseFallbackTimerTask = nil
            deviceToolLoop?.setSSEConnected(false)
        }
    }

    /// §2.2: If SSE remains disconnected for > 5 seconds, temporarily fall back to 10s inbox polling until SSE recovers.
    private func scheduleSSEPollingFallbackIfDisconnected() {
        guard sseFallbackTimerTask == nil else { return }
        sseFallbackTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard let self, !Task.isCancelled else { return }
            self.sseFallbackTimerTask = nil
            if self.sseState != .connected && self.activeCloudClient != nil {
                self.startForegroundCrossDeviceInboxPolling()
            }
        }
    }

    // MARK: - SSE Event Frame Dispatcher (testable directly without network)

    @discardableResult
    func handleSSEFrame(_ frame: DesktopCloudSSEFrame) async -> Bool {
        guard let rawData = frame.data.data(using: .utf8),
              let root = (try? JSONSerialization.jsonObject(with: rawData)) as? [String: Any] else {
            return true
        }
        let eventType = (root["type"] as? String) ?? frame.event
        let payloadAny = root["payload"] ?? root
        guard let payloadData = try? JSONSerialization.data(withJSONObject: payloadAny) else { return true }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let conversationId = root["conversationId"] as? String

        if let routing = try? decoder.decode(DesktopCollabRouting.self, from: payloadData), !routing.supported {
            retainUnsupported(payloadData)
            return true
        }
        switch eventType {
        case "device_call.progress":
            await receiveCollabProgress(payloadData)
        case "approval.created":
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            guard var item = try? decoder.decode(DesktopPendingApprovalItem.self, from: payloadData),
                  (item.expiresAtMs ?? .max) > now else { return true }
            approvalRefreshGeneration += 1
            if isLocalApproval(item) {
                pendingCrossDeviceApprovals.removeAll { $0.id == item.id }
                return true
            }
            item.conversationId = item.conversationId ?? conversationId
            pendingCrossDeviceApprovals = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [item],
                existing: pendingCrossDeviceApprovals,
                isRetained: { ($0.expiresAtMs ?? .max) > now },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            if !item.isAskUser {
                let card = makeApprovalCard(item)
                let deviceId = connection?.deviceId
                if let deviceId, CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: deviceId, now: now)[card.cardId] != nil {
                    return true
                }
                if await activeCrossDeviceCardInserter?(card, item.conversationId) == true,
                   let deviceId, connection?.deviceId == deviceId {
                    var history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: deviceId, now: now)
                    history[card.cardId] = item.expiresAtMs ?? (now + 900_000)
                    CrossDeviceInboxCardHistory.save(history, defaults: defaults, deviceId: deviceId)
                }
            }
            if NSApp?.isActive != true {
                _ = await notifications?.notifyCrossDeviceApproval(
                    approvalId: item.id,
                    highRisk: item.isHighRiskOrL3 || item.requiresLocalApproval,
                    conversationId: item.conversationId
                )
            }

        case "approval.resolved", "approval.status_synced":
            guard let resolved = try? decoder.decode(DesktopSSEApprovalResolvedPayload.self, from: payloadData) else { return true }
            if eventType == "approval.resolved", let bridge = macCloudBridge {
                let outcome = await bridge.consumeResolution(resolved)
                if outcome == .storageFailed || outcome == .busy { return false }
            }
            approvalRefreshGeneration += 1
            pendingCrossDeviceApprovals.removeAll { $0.id == resolved.id }
            let mappedStatus: CrossDeviceCard.Status = switch resolved.status.lowercased() {
            case "approved", "answered": .done
            case "expired": .expired
            default: .failed
            }
            await activeCrossDeviceCardStatusUpdater?("approval:\(resolved.id)", mappedStatus)

        case "handoff.created":
            // Cloud SSE can carry only an ID. Fetch the full, target-filtered record.
            guard (payloadAny as? [String: Any])?["expiresAtMs"] is NSNumber,
                  let item = try? decoder.decode(DesktopUnifiedHandoffItem.self, from: payloadData) else {
                await refreshIncomingHandoffs()
                return true
            }
            if item.isReturnResult {
                _ = await receiveReturnResultHandoff(item, notifyIfInactive: true)
                return true
            }
            handoffRefreshGeneration += 1
            if await autoAcceptIncomingHandoff(item) {
                incomingHandoffs.removeAll { $0.id == item.id }
                unifiedIncomingHandoffs.removeAll { $0.id == item.id }
            } else {
                unifiedIncomingHandoffs = CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: [item],
                    existing: unifiedIncomingHandoffs,
                    orderBy: { $0.createdAtMs > $1.createdAtMs }
                )
                incomingHandoffs = CrossDeviceInboxDeduplicator.mergeByKey(
                    incoming: [item.legacyDisplayItem],
                    existing: incomingHandoffs,
                    key: \.id,
                    orderBy: { $0.createdAtMs > $1.createdAtMs }
                )
            }
            if NSApp?.isActive != true {
                _ = await notifications?.notifyCrossDeviceHandoff(
                    handoffId: item.id,
                    sourceDeviceName: item.sourceDeviceName,
                    isReturnResult: false,
                    autoReturn: item.autoReturn
                )
            }

        case "handoff.deleted":
            guard let deleted = try? decoder.decode(DesktopSSEIdPayload.self, from: payloadData) else { return true }
            handoffRefreshGeneration += 1
            incomingHandoffs.removeAll { $0.id == deleted.id }
            unifiedIncomingHandoffs.removeAll { $0.id == deleted.id }
            removePendingReturnResultHandoff(id: deleted.id)

        case "relay.created":
            guard let fields = payloadAny as? [String: Any],
                  DesktopCloudClient.isStandaloneRelay(fields),
                  let item = try? decoder.decode(RelayItemMetadata.self, from: payloadData) else { return true }
            relayInboxItems = CrossDeviceInboxDeduplicator.mergeByKey(
                incoming: [item],
                existing: relayInboxItems,
                key: \.id,
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            let receivingDevice = connection?.deviceId
            let history = receivingDevice.map {
                CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: $0, now: Int64(Date().timeIntervalSince1970 * 1_000))
            } ?? [:]
            let cardId = "file:in:\(item.id)"
            let isCapture = CrossDeviceScreenRelay.isCapture(id: item.id, mimeType: item.mimeType, filename: item.filename,
                                                             textPreview: item.textPreview, history: history)
            if (item.kind == "file" || item.kind == "image"), !isCapture, history[cardId] == nil {
                let card = CrossDeviceCard(
                    kind: .file,
                    cardId: cardId,
                    sourceDeviceId: item.sourceDeviceId,
                    sourceDeviceName: item.sourceDeviceName,
                    title: item.filename ?? "跨设备文件",
                    status: .done,
                    createdAt: item.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        name: item.filename ?? "未命名文件",
                        mimeType: item.mimeType,
                        sizeBytes: item.byteSize,
                        relayId: item.id
                    )
                )
                if await activeCrossDeviceCardInserter?(card, conversationId) == true {
                    CrossDeviceInboxCardHistory.recordRelayCard(
                        item.id, defaults: defaults, deviceId: receivingDevice, expiresAt: item.expiresAtMs
                    )
                }
            }
            if !isCapture, NSApp?.isActive != true {
                _ = await notifications?.notifyCrossDeviceRelay(
                    relayId: item.id,
                    sourceDeviceName: item.sourceDeviceName
                )
            }

        case "relay.deleted":
            guard let deleted = try? decoder.decode(DesktopSSEIdPayload.self, from: payloadData) else { return true }
            relayInboxItems.removeAll { $0.id == deleted.id }

        case "device_call.queued":
            guard let dict = payloadAny as? [String: Any],
                  let callId = dict["callId"] as? String,
                  let tool = dict["tool"] as? String else { return true }
            let rawArgs = (dict["args"] as? [String: Any]) ?? [:]
            let deadlineAt = (dict["deadlineAt"] as? NSNumber)?.int64Value
                ?? (tool == "block_run" ? 0 : Int64(Date().timeIntervalSince1970 * 1_000) + 30_000)
            let item = DesktopDeviceCallItem(
                callId: callId,
                tool: tool,
                args: rawArgs.mapValues(AnySendableValue.from(jsonObject:)),
                deadlineAt: deadlineAt,
                requesterDeviceId: dict["requesterDeviceId"] as? String,
                originConversationId: (dict["originConversationId"] ?? dict["conversationId"]) as? String,
                workItemId: dict["workItemId"] as? String
            )
            deviceToolLoop?.enqueueFromSSE(item)

        case "device_call.cancelled":
            guard let callId = (payloadAny as? [String: Any])?["callId"] as? String, !callId.isEmpty else { return true }
            deviceToolLoop?.cancelVideoCall(callId: callId)

        case "device_call.completed":
            guard let callResp = try? decoder.decode(CrossDeviceCallResponse.self, from: payloadData) else { return true }
            let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
            var receipt = CrossDeviceInboxCallReceipt(
                callId: callResp.callId,
                status: callResp.status,
                summary: callResp.error?.message,
                error: callResp.error,
                result: callResp.result,
                createdAtMs: nowMs
            )
            receipt.status = receipt.desktopStatus
            let alreadyTerminal = recentCallReceipts.contains { $0.callId == receipt.callId && $0.status != "pending" }
            if alreadyTerminal && receipt.status == "pending" { return true }
            recentCallReceipts = Array(
                CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: [receipt],
                    existing: recentCallReceipts,
                    orderBy: { ($0.createdAtMs ?? 0) > ($1.createdAtMs ?? 0) }
                ).prefix(20)
            )
            if let connection {
                let pendingCalls = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                if let owner = pendingCalls[callResp.callId] {
                    CrossDeviceScreenRelay.recordCallResult(callResp.result, tool: owner.tool, defaults: defaults, deviceId: connection.deviceId)
                    if await insertDeviceCallReceipt(receipt, owner: owner, now: nowMs) {
                        var updated = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)
                        updated.removeValue(forKey: callResp.callId)
                        CrossDevicePendingCall.save(updated, to: defaults, deviceId: connection.deviceId)
                    }
                } else if alreadyTerminal {
                    deliveryCounts.duplicate_suppressed += 1
                }
            }

        case "lan_ticket.issued":
            guard let ticketEvent = try? decoder.decode(DesktopLanTicketIssuedEvent.self, from: payloadData) else { return true }
            startLanAccelServerIfNeeded()
            lanAccelServer?.ticketStore.register(ticketEvent)

        case "dialogue.event":
            guard let dialogueEvent = try? decoder.decode(DesktopCloudDialogueEvent.self, from: payloadData) else { return true }
            dialogueSession?.applySSEDialogueEvent(dialogueEvent)
            await pollDelegatedResults()

        case "dialogue.process":
            guard let proc = try? decoder.decode(DesktopSSEDialogueProcessPayload.self, from: payloadData) else { return true }
            liveDialogueProcessText = proc.statusText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : proc.statusText

        case "device.removed":
            guard let device = (payloadAny as? [String: Any])?["deviceId"] as? String, !device.isEmpty,
                  let connection, let client else { return true }
            if device == connection.deviceId {
                // The event is a hint. Only a 401 for the same pairing can revoke local credentials.
                Task { [weak self] in
                    guard self?.client === client else { return }
                    do { _ = try await client.status() }
                    catch { if self?.client === client { self?.forgetIfRevoked(error) } }
                }
            } else {
                discardRemovedPeer(device)
                if deviceListState == .loading {
                    Task { [weak self] in
                        guard self?.client === client else { return }
                        await self?.refreshPairedDevicesCapabilities()
                    }
                }
            }

        case "device.presence":
            guard let snap = try? decoder.decode(DesktopCloudClient.PairedDeviceCapabilitiesSnapshot.self, from: payloadData) else { return true }
            pairedDevicesCapabilities = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [snap],
                existing: pairedDevicesCapabilities,
                orderBy: { $0.updatedAtMs > $1.updatedAtMs }
            )

        case "chat.sync":
            chatSync.schedule(self)
        case "memory.sync":
            if cloudFullMemorySyncEnabled { await syncMemoryNow() }
        case "sync.hint":
            guard let hint = try? decoder.decode(DesktopSSESyncHintPayload.self, from: payloadData) else { return true }
            switch hint.domain.lowercased() {
            case "soul": await syncSoulNow()
            case "memory": if hasAnyMemorySyncEnabled { await syncMemoryNow() }
            case "todos": _ = await syncCloudTodos()
            case "rules": await refreshRules()
            case "proactive":
                await refreshProactiveSummary()
                await dialogueSession?.refreshProactiveCards()
            default: break
            }

        case "orchestration.step_updated":
            guard let orchCard = try? decoder.decode(DesktopOrchestrationCard.self, from: payloadData) else { return true }
            _ = await activeOrchestrationCardInserter?(orchCard, conversationId)

        case "stream.reset":
            await refreshPairedDevicesCapabilities()
            await macCloudBridge?.reconcile()
            chatSync.schedule(self)
            if cloudFullMemorySyncEnabled { await syncMemoryNow() }
            guard let reset = try? decoder.decode(DesktopSSEStreamResetPayload.self, from: payloadData) else { return true }
            eventStreamClient?.resetCursor(to: reset.latestEventSeq)
            if cloudFeatureAvailability.crossDeviceInboxSupported {
                _ = await pollCrossDeviceInboxOnce()
            }
            await dialogueSession?.refresh()
            if dialogueSession?.conversationID != DesktopCloudDialogueProjection.primaryConversationID {
                await dialogueSession?.refreshProactiveCards()
            }
            await refreshProactiveSummary()

        default:
            break
        }
        return true
    }

    func insertDeviceCallReceipt(_ receipt: CrossDeviceInboxCallReceipt, owner: CrossDevicePendingCall, now: Int64) async -> Bool {
        guard receipt.targetDeviceId == nil || receipt.targetDeviceId == owner.deviceId,
              receipt.tool == nil || receipt.tool == owner.tool else { return false }
        guard writingCallIds.insert(receipt.callId).inserted else {
            deliveryCounts.duplicate_suppressed += 1
            return false
        }
        let callID = receipt.callId
        defer { writingCallIds.remove(callID) }
        var receipt = receipt
        var row: DesktopCollabDelivery?
        if let ledger = collabStorage {
            do {
                var resolved = try await resolveDelivery(task: callID, type: "call_id", source: owner.deviceId,
                    conversation: owner.conversationId, event: "result:\(callID)", negotiated: owner.negotiatedDelivery)
                if resolved.deliveryMode != "raw" { return await settleSpecialDelivery(resolved) }
                if let payload = resolved.result {
                    let call = try JSONDecoder().decode(CrossDeviceCallResponse.self, from: JSONEncoder().encode(payload))
                    guard call.callId == callID else { return false }
                    resolved.missingAttachment = nil
                    if call.status == "cancelled" { resolved.phase = "cancelled" }
                    receipt = .init(callId: callID, status: call.status, error: call.error, result: call.result)
                    _ = try await ledger.receive(resolved, device: resolved.owner, source: owner.deviceId, conversation: owner.conversationId)
                }
                row = resolved
            } catch let unsupported as DesktopUnsupportedDelivery {
                retainUnsupported(unsupported.data)
                return false
            } catch { return false }
        }
        let delivery = receipt.desktopDelivery
        if case .waiting = delivery { return false }
        let succeeded = delivery.status == .done
        receipt.status = succeeded ? "completed" : "failed"
        if row == nil, let card = activeOrchestrationsByConversation[owner.conversationId],
           let step = card.payload.steps.first(where: { $0.callId == receipt.callId && $0.status == .running }) {
            await finishLocalOrchestrationStep(
                handle: .init(conversationKey: owner.conversationId, taskId: card.payload.taskId, stepId: step.stepId),
                response: .init(callId: receipt.callId, status: receipt.status, result: receipt.result, error: receipt.error),
                errorMessage: succeeded ? nil : delivery.text
            )
        }
        if owner.tool == "screen.record", receipt.status == "completed", let result = receipt.result?.objectValue {
            return await insertRemoteScreenRecording(
                callId: receipt.callId, targetId: owner.deviceId, targetName: owner.deviceName,
                result: result, conversationId: owner.conversationId, now: now
            )
        }
        if let inserter = activeRemoteAssistantMessageInserter {
            let sourceName = owner.deviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? "另一台设备"
                : owner.deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            var body = delivery.text
            var images: [DesktopMessageImage] = []
            var fileLines: [String] = []
            if let attachments = CrossDeviceCardAttachment.deviceCallAttachments(from: receipt.result?.objectValue) {
                for att in attachments {
                    var resolvedPath = att.localPath
                    if (resolvedPath?.isEmpty ?? true), let relayId = att.relayId, !relayId.isEmpty,
                       let item = await downloadDeliveryAttachment(relayId, row: row),
                       item.id == relayId, item.sourceDeviceId == owner.deviceId,
                       item.targetDeviceId == nil || item.targetDeviceId == connection?.deviceId {
                        let data = item.dataBase64.flatMap { Data(base64Encoded: $0) } ?? item.text.map { Data($0.utf8) }
                        if let data, !data.isEmpty {
                            let path = Self.persistCrossDeviceMedia(data: data, mimeType: item.mimeType, preferredName: att.name)
                            if !path.isEmpty { resolvedPath = path }
                        }
                    }
                    if att.mimeType.lowercased().hasPrefix("image/"), let path = resolvedPath, !path.isEmpty {
                        images.append(DesktopMessageImage(url: path, name: att.name, title: att.name))
                    } else if let path = resolvedPath, !path.isEmpty {
                        fileLines.append(Self.crossDeviceFileReference(name: att.name, path: path))
                    } else if row != nil, att.relayId != nil {
                        return false
                    } else {
                        fileLines.append("📎 \(att.name)")
                    }
                }
            }
            if !fileLines.isEmpty {
                body = body.isEmpty ? fileLines.joined(separator: "\n") : "\(body)\n\n\(fileLines.joined(separator: "\n"))"
            }
            guard !body.isEmpty || !images.isEmpty else { return false }
            var target = DesktopRemoteDelivery.rawCall(id: callID, succeeded: succeeded)
            if var row {
                if !images.isEmpty || !fileLines.isEmpty { row.missingAttachment = false }
                target = .committed(row, key: target.messageID, receipt: target.receiptID, succeeded: succeeded)
            }
            return await inserter(target, sourceName, body, images, owner.conversationId)
        }
        return await activeCrossDeviceCardInserter?(owner.card(for: receipt, now: now), owner.conversationId) == true
    }

    private func insertRemoteScreenRecording(
        callId: String, targetId: String, targetName: String, result: [String: CrossDeviceJSONValue],
        conversationId: String?, now: Int64
    ) async -> Bool {
        guard let relayId = result["relayId"]?.stringValue, !relayId.isEmpty,
              case .int(let durationMs) = result["durationMs"] else { return false }
        let posterRef = result["posterRef"]?.stringValue
        let card = CrossDeviceCard(
            kind: .screen, cardId: "screen:record:\(callId)", sourceDeviceId: targetId, sourceDeviceName: targetName,
            title: "\(targetName) 屏幕录制（\(max(1, Int((Double(durationMs) / 1_000).rounded()))) 秒）",
            status: .done, createdAt: now, payload: CrossDeviceCardPayload(imageRef: posterRef)
        )
        let video = DesktopScreenCardVideoPayload(videoRef: relayId, durationMs: Int(durationMs), posterRef: posterRef)
        return await activeScreenVideoCardInserter?(card, video, conversationId) == true
    }

    // MARK: - §1 Phase 2 Handoff Creation (`kind`, `targetConversationId`)

    @discardableResult
    func createPhase2ConversationHandoff(
        _ request: DesktopPhase2HandoffCreateRequest,
        delivery: DesktopCollabDelivery? = nil,
        silentNotice: Bool = false
    ) async -> DesktopUnifiedHandoffItem? {
        guard let client = activeCloudClient else {
            if !silentNotice {
                notice = .init(text: "请先连接 Amber 云端后再发送", isError: true)
            }
            return nil
        }
        do {
            let created = try await client.createPhase2Handoff(request, delivery: delivery)
            guard activeCloudClient === client, permitsDelivery(created) else { return nil }
            if let delivery {
                guard let confirmed = created.delivery, created.roundtripId == delivery.taskId,
                      confirmed.origin == delivery.origin, confirmed.executor == delivery.executor,
                      confirmed.deliveryMode == delivery.deliveryMode, confirmed.eventId == delivery.eventId else { return nil }
                if delivery.messageKind == "execute", let storage = collabStorage {
                    var confirmed = confirmed
                    confirmed.request = request.messages.last.map { .string($0.text) }
                    confirmed.attachmentRefs = request.messages.last?.attachments?.map(\.relayId)
                    _ = try await storage.receive(confirmed, device: delivery.owner, source: delivery.executor,
                                                  conversation: delivery.origin.conversationId)
                }
            }
            cloudFeatureAvailability.handoffSupported = true
            if !silentNotice && !request.autoReturn && request.roundtripId == nil {
                let msg = request.kind == DesktopHandoffKind.returnResult.rawValue
                    ? "已将处理结果带回原设备"
                    : "已发起对话接力，15 分钟内可在目标设备继续"
                notice = .init(text: msg, isError: false)
            }
            return created
        } catch DesktopCloudError.notFound {
            guard activeCloudClient === client else { return nil }
            cloudFeatureAvailability.handoffSupported = false
            return nil
        } catch {
            guard activeCloudClient === client else { return nil }
            if !handleWave2Error(error, for: client), !silentNotice {
                notice = .init(text: "暂时无法发送到目标设备，请重试", isError: true)
            }
            return nil
        }
    }

    // MARK: - §3.3 LAN File Upload Helper

    func tryLanUploadFile(
        fileURL: URL,
        targetDeviceId: String,
        filename: String,
        mimeType: String,
        sizeBytes: Int64
    ) async -> String? {
        guard let client = activeCloudClient,
              phase2FeatureAvailability.lanTicketSupported,
              let peer = pairedDevicesCapabilities.first(where: { $0.deviceId == targetDeviceId }),
              let lan = peer.lanAccel, lan.enabled else {
            return nil
        }
        do {
            let ticket = try await client.issueLanTicket(
                targetDeviceId: targetDeviceId,
                request: DesktopLanTicketRequest(
                    scope: "file_upload",
                    sizeBytes: sizeBytes,
                    mimeType: mimeType,
                    filename: filename
                )
            )
            let ok = await DesktopLanAccelClient.uploadFile(
                fileURL: fileURL,
                ticket: ticket,
                mimeType: mimeType
            )
            return ok ? ticket.ticketId : nil
        } catch DesktopCloudError.notFound {
            phase2FeatureAvailability.lanTicketSupported = false
            return nil
        } catch {
            return nil
        }
    }

    // MARK: - §4 Local Agent In-Place Orchestration Card Tracking

    struct LocalOrchestrationStepHandle {
        var conversationKey: String
        var taskId: String
        var stepId: String
    }

    func beginLocalOrchestrationStep(
        conversationId: String?,
        orchestrationId: String?,
        orchestrationTitle: String?,
        stepTitle: String?,
        targetDeviceId: String,
        targetDeviceName: String,
        tool: String
    ) async -> LocalOrchestrationStepHandle? {
        guard let conversationId, !conversationId.isEmpty else { return nil }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let existing = activeOrchestrationsByConversation[conversationId]
        let reuseExisting: Bool = {
            guard let existing else { return false }
            if let orchestrationId, !orchestrationId.isEmpty {
                return existing.payload.taskId == orchestrationId
            }
            // Reuse active card from the same recent turn window (within 3 minutes)
            return (nowMs - existing.createdAt) < 180_000
        }()

        var card: DesktopOrchestrationCard
        if reuseExisting, let existing {
            card = existing
        } else {
            let taskId = (orchestrationId?.isEmpty == false) ? orchestrationId! : "orch_\(UUID().uuidString.lowercased().prefix(12))"
            let resolvedTitle = (orchestrationTitle?.isEmpty == false)
                ? orchestrationTitle!
                : "跨设备协作 · \(CrossDeviceCapabilityDisplay.humanLabel(for: tool))"
            card = DesktopOrchestrationCard(
                cardId: taskId,
                sourceDeviceId: connection?.deviceId ?? "mac",
                sourceDeviceName: DesktopCloudSelfStore.deviceName,
                title: resolvedTitle,
                status: .running,
                createdAt: nowMs,
                payload: DesktopOrchestrationPayload(
                    taskId: taskId,
                    currentStepIndex: 0,
                    steps: [],
                    finalResult: nil
                )
            )
        }

        let stepIndex = card.payload.steps.count
        let stepId = "s\(stepIndex + 1)"
        let resolvedStepTitle = (stepTitle?.isEmpty == false)
            ? stepTitle!
            : "\(targetDeviceName) · \(CrossDeviceCapabilityDisplay.humanLabel(for: tool))"
        let step = DesktopOrchestrationStep(
            stepId: stepId,
            title: resolvedStepTitle,
            targetDeviceId: targetDeviceId,
            targetDeviceName: targetDeviceName,
            tool: tool,
            status: .running,
            callId: nil,
            outputSummary: nil,
            relayId: nil
        )
        card.payload.steps.append(step)
        card.payload.currentStepIndex = stepIndex
        card.status = .running
        if let orchestrationTitle, !orchestrationTitle.isEmpty {
            card.title = orchestrationTitle
        }
        activeOrchestrationsByConversation[conversationId] = card
        _ = await activeOrchestrationCardInserter?(card, conversationId)
        return LocalOrchestrationStepHandle(conversationKey: conversationId, taskId: card.payload.taskId, stepId: stepId)
    }

    func finishLocalOrchestrationStep(
        handle: LocalOrchestrationStepHandle?,
        response initialResponse: CrossDeviceCallResponse?,
        errorMessage: String?
    ) async {
        guard let handle, var card = activeOrchestrationsByConversation[handle.conversationKey],
              card.payload.taskId == handle.taskId,
              let idx = card.payload.steps.firstIndex(where: { $0.stepId == handle.stepId }) else {
            return
        }
        if let initialResponse, initialResponse.status == "pending",
           card.payload.steps[idx].callId == initialResponse.callId { return }
        var response = initialResponse
        if let initialResponse, initialResponse.status == "pending",
           let receipt = recentCallReceipts.first(where: { $0.callId == initialResponse.callId && $0.status != "pending" }) {
            response = .init(callId: receipt.callId, status: receipt.status, result: receipt.result, error: receipt.error)
        }
        Self.updateOrchestration(&card, index: idx, response: response, errorMessage: errorMessage)
        activeOrchestrationsByConversation[handle.conversationKey] = card
        _ = await activeOrchestrationCardInserter?(card, handle.conversationKey)
    }

    static func updateOrchestration(_ card: inout DesktopOrchestrationCard, index idx: Int,
                                    response: CrossDeviceCallResponse?, errorMessage: String?) {
        let succeeded = response != nil && (response?.status == "completed" || response?.status == "ok")
        let pending = response?.status == "pending"
        if let call = response?.callId, !call.isEmpty { card.payload.steps[idx].callId = call }
        let cancelled = response?.status == "cancelled"
        card.payload.steps[idx].status = pending ? .running : (succeeded ? .done : cancelled ? .cancelled : .failed)
        let summaryText: String = {
            if let errorMessage = errorMessage ?? response?.error?.message, !errorMessage.isEmpty { return errorMessage }
            if let obj = response?.result?.objectValue {
                for key in ["summary", "output", "text", "message"] {
                    if let s = obj[key]?.stringValue, !s.isEmpty { return String(s.prefix(160)) }
                }
            }
            if cancelled { return "已取消" }
            return pending ? "等待目标设备完成" : (succeeded ? "已完成" : "调用未完成")
        }()
        card.payload.steps[idx].outputSummary = summaryText
        if let relayId = response?.result?.objectValue?["relayId"]?.stringValue, !relayId.isEmpty {
            card.payload.steps[idx].relayId = relayId
        }

        let anyRunning = card.payload.steps.contains { $0.status == .running || $0.status == .pending || $0.status == .waitingApproval }
        let anyFailed = card.payload.steps.contains { $0.status == .failed || $0.status == .cancelled }
        if anyRunning {
            card.status = .running
        } else if anyFailed {
            card.status = .failed
            card.payload.finalResult = DesktopOrchestrationFinalResult(summary: summaryText, attachments: nil)
        } else {
            card.status = .done
            let attachments: [CrossDeviceHandoffAttachment] = card.payload.steps.compactMap { step -> CrossDeviceHandoffAttachment? in
                guard let relayId = step.relayId, !relayId.isEmpty else { return nil }
                return CrossDeviceHandoffAttachment(relayId: relayId, mimeType: "application/octet-stream", name: "\(step.title) 产物")
            }
            card.payload.finalResult = DesktopOrchestrationFinalResult(
                summary: summaryText,
                attachments: attachments.isEmpty ? nil : attachments
            )
        }
    }

    // MARK: - F-lite `device_screen_record` Agent Tool

    func executeDeviceScreenRecordTool(
        args: [String: Any],
        conversationId: String?,
        encodeResult: ([String: Any]) -> String
    ) async -> String {
        let requestedDeviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let seconds = DesktopScreenRecorder.clampedSeconds((args["seconds"] as? NSNumber)?.intValue)
        let isLocal = requestedDeviceId == nil || requestedDeviceId!.isEmpty || requestedDeviceId == connection?.deviceId

        if isLocal {
            do {
                let output = try await localScreenRecorder.record(seconds: seconds, promptPermissionOnSpot: true)
                let card = CrossDeviceCard(
                    kind: .screen,
                    cardId: "screen:record:\(UUID().uuidString.lowercased())",
                    sourceDeviceId: connection?.deviceId ?? "mac",
                    sourceDeviceName: DesktopCloudSelfStore.deviceName,
                    title: "\(DesktopCloudSelfStore.deviceName) 屏幕录制（\(max(1, Int((Double(output.durationMs) / 1_000.0).rounded()))) 秒）",
                    status: .done,
                    createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                    payload: CrossDeviceCardPayload(imageRef: output.posterPath)
                )
                let videoPayload = DesktopScreenCardVideoPayload(
                    videoRef: output.videoPath,
                    durationMs: output.durationMs,
                    posterRef: output.posterPath
                )
                _ = await activeScreenVideoCardInserter?(card, videoPayload, conversationId)
                return encodeResult([
                    "ok": true,
                    "localPath": output.videoPath,
                    "posterRef": output.posterPath ?? "",
                    "durationMs": output.durationMs,
                    "sizeBytes": output.sizeBytes,
                ])
            } catch DesktopScreenRecordError.permissionDenied {
                return encodeResult([
                    "ok": false, "error": "permission_denied",
                    "message": DesktopScreenRecordError.permissionDenied.localizedDescription,
                ])
            } catch {
                return encodeResult([
                    "ok": false,
                    "error": "screen_record_failed",
                    "message": "暂时无法录制 Mac 屏幕，请重试",
                ])
            }
        }

        // Remote device recording via `POST /v2/devices/{deviceId}/calls` (`screen.record`)
        guard let targetId = requestedDeviceId, !targetId.isEmpty else {
            return encodeResult(["ok": false, "error": "invalid_args", "message": "缺少目标设备"])
        }
        var callArgs: [String: CrossDeviceJSONValue] = ["seconds": .int(Int64(seconds))]
        if let selfId = connection?.deviceId {
            callArgs["targetDeviceId"] = .string(selfId)
        }
        let outcome = await invokeRemoteDeviceCall(
            deviceId: targetId,
            tool: "screen.record",
            arguments: callArgs,
            waitSeconds: min(25, seconds + 10),
            conversationId: conversationId
        )
        switch outcome {
        case .success(let resp):
            if resp.status == "pending" {
                return encodeResult(["ok": true, "status": "pending", "message": "录屏申请已送出，完成后会发回当前对话"])
            }
            guard resp.status == "completed" || resp.status == "ok",
                  let obj = resp.result?.objectValue,
                  let relayId = obj["relayId"]?.stringValue, !relayId.isEmpty,
                  case .int(let durationMs) = obj["durationMs"],
                  case .int(let sizeBytes) = obj["sizeBytes"] else {
                return encodeResult(["ok": false, "error": "screen_record_failed", "message": "目标设备未能完成录屏"])
            }
            let posterRef = obj["posterRef"]?.stringValue
            let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == targetId })?.deviceName ?? "其他设备"
            _ = await insertRemoteScreenRecording(
                callId: resp.callId, targetId: targetId, targetName: targetName, result: obj,
                conversationId: conversationId, now: Int64(Date().timeIntervalSince1970 * 1_000)
            )
            var resultObj: [String: Any] = [
                "ok": true,
                "relayId": relayId,
                "durationMs": durationMs,
                "sizeBytes": sizeBytes,
            ]
            if let posterRef, !posterRef.isEmpty { resultObj["posterRef"] = posterRef }
            return encodeResult(resultObj)

        case .failure(DesktopCloudError.notFound):
            return encodeResult(["ok": false, "error": "unsupported", "message": "当前云端版本暂不支持远程录屏"])
        case .failure:
            return encodeResult(["ok": false, "error": "screen_record_failed", "message": "暂时无法向目标设备申请录屏，请重试"])
        }
    }
}
