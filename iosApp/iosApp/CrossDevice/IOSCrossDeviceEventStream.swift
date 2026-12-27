import Foundation
import UIKit

// MARK: - Phase 2 §2.2 SSE Real-Time Event Stream Models & Parser

enum CrossDeviceEventStreamState: Equatable, Sendable {
    case stopped
    case connecting
    case connected
    case reconnecting
    case fallbackPolling
}

struct CrossDeviceSSEFrame: Equatable, Sendable {
    var id: String?
    var event: String?
    var data: String
}

/// Incremental line-by-line parser for standard `text/event-stream` frames.
struct CrossDeviceSSEFrameParser: Sendable {
    private var currentId: String?
    private var currentEvent: String?
    private var dataLines: [String] = []

    enum LineOutcome: Equatable, Sendable {
        case none
        case heartbeat(String)
        case frame(CrossDeviceSSEFrame)
    }

    mutating func feed(line rawLine: String) -> LineOutcome {
        let line = rawLine.hasSuffix("\r") ? String(rawLine.dropLast()) : rawLine
        if line.isEmpty {
            return flush()
        }
        if line.hasPrefix(":") {
            let comment = String(line.dropFirst()).trimmingCharacters(in: .whitespaces)
            return .heartbeat(comment)
        }
        let field: String
        let value: String
        if let colon = line.firstIndex(of: ":") {
            field = String(line[..<colon])
            var rest = line[line.index(after: colon)...]
            if rest.first == " " { rest = rest.dropFirst() }
            value = String(rest)
        } else {
            field = line
            value = ""
        }
        switch field {
        case "id":
            if !value.contains("\0") { currentId = value }
        case "event":
            currentEvent = value
        case "data":
            dataLines.append(value)
        default:
            break
        }
        return .none
    }

    mutating func flush() -> LineOutcome {
        defer {
            currentEvent = nil
            dataLines.removeAll(keepingCapacity: true)
        }
        guard !dataLines.isEmpty else { return .none }
        let frame = CrossDeviceSSEFrame(
            id: currentId,
            event: currentEvent,
            data: dataLines.joined(separator: "\n")
        )
        return .frame(frame)
    }
}

/// Frozen §2.2 event envelope.
struct CrossDeviceEventEnvelope: Equatable, Sendable {
    let eventSeq: Int64
    let eventId: String
    let type: String
    let occurredAtMs: Int64
    let conversationId: String?
    let payloadData: Data

    static func decode(from frame: CrossDeviceSSEFrame) -> CrossDeviceEventEnvelope? {
        guard let rawData = frame.data.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: rawData) as? [String: Any] else {
            return nil
        }
        let seqFromJson = (json["eventSeq"] as? NSNumber)?.int64Value
        let seqFromId = frame.id.flatMap(Int64.init)
        let eventSeq = seqFromJson ?? seqFromId ?? 0
        let eventId = (json["eventId"] as? String) ?? frame.id ?? ""
        let type = (json["type"] as? String) ?? frame.event ?? ""
        guard !type.isEmpty else { return nil }
        let occurredAtMs = (json["occurredAtMs"] as? NSNumber)?.int64Value
            ?? Int64(Date().timeIntervalSince1970 * 1_000)
        let conversationId = (json["conversationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedConversationId = (conversationId?.isEmpty == false) ? conversationId : nil

        let payloadData: Data
        if let payloadObj = json["payload"], !(payloadObj is NSNull),
           JSONSerialization.isValidJSONObject(payloadObj),
           let serialized = try? JSONSerialization.data(withJSONObject: payloadObj) {
            payloadData = serialized
        } else {
            payloadData = Data("{}".utf8)
        }
        return CrossDeviceEventEnvelope(
            eventSeq: eventSeq,
            eventId: eventId,
            type: type,
            occurredAtMs: occurredAtMs,
            conversationId: resolvedConversationId,
            payloadData: payloadData
        )
    }
}

enum CrossDeviceSSEBackoff {
    static let defaultSchedule: [Double] = [1, 2, 4, 8, 15]

    /// Computes exponential reconnect delay (`1s -> 2s -> 4s -> 8s -> 15s`) with ±20% jitter.
    static func delaySeconds(
        attempt: Int,
        schedule: [Double] = defaultSchedule,
        jitterUnit: Double? = nil
    ) -> Double {
        let safeSchedule = schedule.isEmpty ? defaultSchedule : schedule
        let clampedIndex = min(max(0, attempt), safeSchedule.count - 1)
        let base = max(0.01, safeSchedule[clampedIndex])
        let unit = jitterUnit ?? Double.random(in: -1.0...1.0)
        let clampedUnit = min(1.0, max(-1.0, unit))
        return max(0.01, base * (1.0 + 0.2 * clampedUnit))
    }
}

// MARK: - Event Payloads

private struct CrossDeviceApprovalResolvedPayload: Decodable, Sendable {
    var id: String
    var status: String
    var originConversationId: String? = nil
    var actorDeviceId: String? = nil
    var conversationId: String? = nil
    var toolCallId: String? = nil
}

private struct CrossDeviceIdOnlyPayload: Decodable, Sendable {
    var id: String
}

private struct CrossDeviceDialogueProcessPayload: Decodable, Sendable {
    var conversationId: String? = nil
    var workItemId: String? = nil
    var host: String? = nil
    var statusText: String
    var updatedAtMs: Int64? = nil
}

private struct CrossDeviceSyncHintPayload: Decodable, Sendable {
    var domain: String
    var revision: Int64? = nil
}

private struct CrossDeviceStreamResetPayload: Decodable, Sendable {
    var reason: String? = nil
    var latestEventSeq: Int64? = nil
}

private struct CrossDeviceDeviceCallCompletedPayload: Decodable, Sendable {
    var callId: String
    var status: String
    var result: CrossDeviceJSONValue? = nil
    var error: CrossDeviceCallError? = nil
    var targetDeviceId: String? = nil
    var targetDeviceName: String? = nil
    var tool: String? = nil
    var createdAtMs: Int64? = nil
}

// MARK: - MacGatewayStore Phase 2 §2.2 SSE Integration

extension MacGatewayStore {
    var isCrossDeviceEventStreamConnected: Bool {
        endpointRole == .cloud && crossDeviceEventStreamState == .connected
    }

    private var crossDeviceEventCursorKey: String {
        "crossDevice.eventCursor.\(connection?.gatewayId ?? "").\(connection?.deviceId ?? "")"
    }

    /// Starts the foreground SSE stream (`/v2/events/stream`) on the Cloud slot.
    /// When the cloud daemon returns HTTP 404 (Phase 1 cloud), degrades silently to Phase 1 10s inbox polling.
    func startForegroundCrossDeviceEventStream() {
        guard endpointRole == .cloud else { return }
        guard let client else {
            stopForegroundCrossDeviceEventStream()
            return
        }
        // Device-scoped checkpoints and whispers have their own event cursor.
        startForegroundDeviceEventsConsumer()
        guard cloudFeatureAvailability.eventStreamSupported else {
            crossDeviceEventStreamState = .fallbackPolling
            let generation = crossDeviceEventStreamGeneration
            Task { @MainActor [weak self] in
                guard let self, self.client === client, self.crossDeviceEventStreamGeneration == generation else { return }
                await self.refreshActiveCrossDeviceTasks()
                guard self.client === client, self.crossDeviceEventStreamGeneration == generation else { return }
                await self.refreshRemoteSessionCheckpoints()
                guard self.client === client, self.crossDeviceEventStreamGeneration == generation else { return }
                await self.refreshRelayInbox()
            }
            startForegroundCrossDeviceInboxPolling()
            startCloudDialoguePollingIfNeeded()
            startCloudTaskPollingIfNeeded()
            deviceToolLoop.setLongPollPaused(false)
            return
        }
        guard crossDeviceEventStreamTask == nil else { return }

        lastCrossDeviceEventSeq = defaults.object(forKey: crossDeviceEventCursorKey) as? Int64 ?? lastCrossDeviceEventSeq
        crossDeviceEventStreamGeneration &+= 1
        let generation = crossDeviceEventStreamGeneration
        crossDeviceEventStreamState = .connecting
        scheduleFallbackPollingIfReconnectStalls(generation: generation, expectedClient: client)

        crossDeviceEventStreamTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.runCrossDeviceEventStreamLoop(generation: generation, expectedClient: client)
            if self.crossDeviceEventStreamGeneration == generation {
                self.crossDeviceEventStreamTask = nil
            }
        }
    }

    /// Stops the SSE stream immediately (e.g. when entering background or unpairing).
    func stopForegroundCrossDeviceEventStream() {
        stopForegroundDeviceEventsConsumer()
        crossDeviceEventStreamGeneration &+= 1
        crossDeviceEventStreamTask?.cancel()
        crossDeviceEventStreamTask = nil
        crossDeviceEventStreamFallbackTimerTask?.cancel()
        crossDeviceEventStreamFallbackTimerTask = nil
        crossDeviceEventStreamState = .stopped
        if endpointRole == .cloud {
            deviceToolLoop.setLongPollPaused(false)
        }
    }

    /// One-shot fallback catch-up (used on foreground resume, push wake, and `stream.reset`).
    func triggerCrossDeviceFallbackSync(includeCloudDialogue: Bool = true, force: Bool = false) async {
        guard endpointRole == .cloud, let client else { return }
        await refreshActiveCrossDeviceTasks()
        guard self.client === client, !Task.isCancelled else { return }
        if cloudFeatureAvailability.crossDeviceInboxSupported {
            let needsInboxPoll = force
                || !CrossDeviceRefreshSingleFlight.shared.hasRecentCompletion(.approvals, for: self)
                || !CrossDeviceRefreshSingleFlight.shared.hasRecentCompletion(.handoffs, for: self)
            if needsInboxPoll {
                _ = await pollCrossDeviceInboxOnce()
            }
        } else {
            await refreshPendingCrossDeviceApprovals(force: force)
            await refreshIncomingHandoffs(force: force)
        }
        await refreshRemoteSessionCheckpoints(force: force)
        await refreshRelayInbox(force: force)
        if includeCloudDialogue && (isCloudMainDialogueSelected || hasActiveCloudDialogueWork) {
            _ = await pollCloudDialogueEvents(reconcileSubmissions: false)
        }
        await resumePendingRoundtripsIfNeeded(force: force)
    }

    private func runCrossDeviceEventStreamLoop(
        generation: UInt64,
        expectedClient: MacGatewayClient
    ) async {
        var attempt = 0
        var needsCatchUp = true
        while !Task.isCancelled,
              crossDeviceEventStreamGeneration == generation,
              let client = self.client,
              client === expectedClient {
            do {
                let lines = try await client.openEventStream(after: lastCrossDeviceEventSeq, deviceState: "active")
                guard !Task.isCancelled,
                      crossDeviceEventStreamGeneration == generation,
                      self.client === client else { return }

                // Cancel polling before dispatching any frames.
                let inboxPoll = crossDeviceInboxPollingTask
                let dialoguePoll = cloudDialoguePollTask
                crossDeviceEventStreamFallbackTimerTask?.cancel()
                crossDeviceEventStreamFallbackTimerTask = nil
                crossDeviceEventStreamState = .connected
                crossDeviceEventStreamReconnectRevision &+= 1
                if deviceEventsPollSupported {
                    stopForegroundCrossDeviceInboxPolling()
                } else {
                    startForegroundCrossDeviceInboxPolling()
                }
                stopCloudDialoguePolling()
                await deviceToolLoop.pauseLongPollForEventStream()
                if deviceEventsPollSupported { await inboxPoll?.value }
                await dialoguePoll?.value
                guard !Task.isCancelled, crossDeviceEventStreamGeneration == generation else { return }
                if needsCatchUp {
                    // A fresh stream begins at the server's current sequence. Catch up after subscribing.
                    needsCatchUp = false
                    await triggerCrossDeviceFallbackSync()
                } else {
                    await refreshActiveCrossDeviceTasks()
                    await refreshPendingCrossDeviceApprovals(force: true)
                }
                guard !Task.isCancelled, crossDeviceEventStreamGeneration == generation else { return }

                let halfOpenSeconds = crossDeviceEventStreamHalfOpenTimeoutSeconds
                try await Self.consumeSSELines(lines, halfOpenTimeoutSeconds: halfOpenSeconds) { [weak self] envelope in
                    guard let self,
                          self.crossDeviceEventStreamGeneration == generation,
                          self.client === client else { return }
                    attempt = 0
                    await self.handleCrossDeviceStreamEvent(envelope)
                }

                guard !Task.isCancelled,
                      crossDeviceEventStreamGeneration == generation,
                      self.client === client else { return }
                // Clean EOF from server -> reconnect with backoff.
                scheduleFallbackPollingIfReconnectStalls(generation: generation, expectedClient: client)
            } catch MacGatewayError.notFound {
                guard crossDeviceEventStreamGeneration == generation, self.client === client else { return }
                // Phase 1 cloud does not implement `/v2/events/stream`: silently degrade to 10s inbox polling.
                cloudFeatureAvailability.eventStreamSupported = false
                crossDeviceEventStreamFallbackTimerTask?.cancel()
                crossDeviceEventStreamFallbackTimerTask = nil
                // Use the same fallback startup (including checkpoints and relay) on first 404.
                startForegroundCrossDeviceEventStream()
                return
            } catch MacGatewayError.unauthorized {
                guard crossDeviceEventStreamGeneration == generation, self.client === client else { return }
                _ = forgetIfRevoked(MacGatewayError.unauthorized, for: client)
                crossDeviceEventStreamState = .stopped
                return
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled,
                      crossDeviceEventStreamGeneration == generation,
                      self.client === client else { return }
                scheduleFallbackPollingIfReconnectStalls(generation: generation, expectedClient: client)
            }

            crossDeviceEventStreamState = .reconnecting
            let delay = CrossDeviceSSEBackoff.delaySeconds(
                attempt: attempt,
                schedule: crossDeviceEventStreamReconnectBaseSeconds
            )
            attempt += 1
            try? await Task.sleep(for: .seconds(delay))
        }
    }

    private func scheduleFallbackPollingIfReconnectStalls(
        generation: UInt64,
        expectedClient: MacGatewayClient
    ) {
        guard crossDeviceEventStreamFallbackTimerTask == nil else { return }
        let waitSeconds = max(0.05, crossDeviceEventStreamFallbackDelaySeconds)
        crossDeviceEventStreamFallbackTimerTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(waitSeconds))
            guard let self,
                  !Task.isCancelled,
                  self.crossDeviceEventStreamGeneration == generation,
                  self.client === expectedClient,
                  self.crossDeviceEventStreamState != .connected else { return }
            self.deviceToolLoop.setLongPollPaused(false)
            self.startForegroundCrossDeviceInboxPolling()
            self.startCloudDialoguePollingIfNeeded()
            self.startCloudTaskPollingIfNeeded()
        }
    }

    /// Reads, parses, and JSON-decodes SSE lines completely off `@MainActor`, waking `@MainActor`
    /// only for valid decoded envelopes. The §2.2 half-open watchdog sleeps for the exact remaining
    /// timeout (~45s) off `@MainActor` instead of waking every second.
    nonisolated static func consumeSSELines(
        _ stream: AsyncThrowingStream<String, Error>,
        halfOpenTimeoutSeconds: Double,
        onWatchdogWake: (@Sendable () -> Void)? = nil,
        onEnvelope: @escaping @MainActor (CrossDeviceEventEnvelope) async -> Void
    ) async throws {
        final class ActivityTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var lastActivity = ContinuousClock.now
            func touch() {
                lock.lock()
                lastActivity = .now
                lock.unlock()
            }
            func remainingUntilExpiry(timeout: Duration) -> Duration {
                lock.lock()
                let elapsed = ContinuousClock.now - lastActivity
                lock.unlock()
                return timeout - elapsed
            }
            func isExpired(timeout: Duration) -> Bool {
                remainingUntilExpiry(timeout: timeout) <= .zero
            }
        }

        let timeoutDuration = Duration.seconds(max(0.05, halfOpenTimeoutSeconds))
        let tracker = ActivityTracker()
        let readerTask = Task.detached(priority: .utility) { () throws -> Void in
            var parser = CrossDeviceSSEFrameParser()
            for try await line in stream {
                tracker.touch()
                switch parser.feed(line: line) {
                case .none, .heartbeat:
                    continue
                case .frame(let frame):
                    if let envelope = CrossDeviceEventEnvelope.decode(from: frame) {
                        await onEnvelope(envelope)
                    }
                }
            }
            try Task.checkCancellation()
        }
        let watchdogTask = Task.detached(priority: .utility) {
            while !Task.isCancelled {
                let remaining = tracker.remainingUntilExpiry(timeout: timeoutDuration)
                if remaining <= .zero {
                    onWatchdogWake?()
                    readerTask.cancel()
                    return
                }
                try? await Task.sleep(for: remaining)
                if Task.isCancelled { return }
                onWatchdogWake?()
                if tracker.isExpired(timeout: timeoutDuration) {
                    readerTask.cancel()
                    return
                }
            }
        }
        defer {
            watchdogTask.cancel()
            readerTask.cancel()
        }
        do {
            try await withTaskCancellationHandler {
                try await readerTask.value
                try Task.checkCancellation()
            } onCancel: {
                readerTask.cancel()
                watchdogTask.cancel()
            }
        } catch is CancellationError {
            if !Task.isCancelled, tracker.isExpired(timeout: timeoutDuration) {
                throw URLError(.timedOut)
            }
            throw CancellationError()
        }
    }

    // MARK: - Event Dispatch (All 15 Frozen Event Types)

    func handleCrossDeviceStreamEvent(_ envelope: CrossDeviceEventEnvelope) async {
        guard let connection, !Task.isCancelled else { return }
        let streamClient = client
        let generation = crossDeviceEventStreamGeneration
        await initialPayloadHydrationTask?.value
        guard !Task.isCancelled, crossDeviceEventStreamGeneration == generation,
              client === streamClient else { return }
        let isReset = envelope.type == "stream.reset"
        guard isReset || envelope.eventSeq == 0 || envelope.eventSeq > lastCrossDeviceEventSeq else { return }
        let decoder = JSONDecoder()
        let processedSequence: Int64
        if isReset {
            guard let reset = try? decoder.decode(CrossDeviceStreamResetPayload.self, from: envelope.payloadData),
                  let latest = reset.latestEventSeq else { return }
            processedSequence = latest
        } else {
            processedSequence = envelope.eventSeq
        }
        defer {
            if !Task.isCancelled, self.client === streamClient, crossDeviceEventStreamGeneration == generation,
               isReset || processedSequence > lastCrossDeviceEventSeq {
                lastCrossDeviceEventSeq = processedSequence
                defaults.set(processedSequence, forKey: crossDeviceEventCursorKey)
            }
        }

        switch envelope.type {
        case "chat.sync":
            chatSync.schedule(self)
        case "memory.sync":
            if cloudFullMemorySyncEnabled {
                Task { await syncCloudMemoryIfNeeded(trigger: .statusHint, observedRev: nil) }
            }
        case "approval.created":
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            guard var item = try? decoder.decode(IOSPendingApprovalItem.self, from: envelope.payloadData),
                  (item.expiresAtMs ?? .max) > now else { return }
            approvalRefreshGeneration += 1
            item.endpointRole = endpointRole
            item.pairingDeviceId = connection.deviceId
            item.conversationId = item.conversationId ?? envelope.conversationId
            pendingCrossDeviceApprovals = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [item],
                existing: pendingCrossDeviceApprovals,
                isRetained: { ($0.expiresAtMs ?? .max) > now },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            if !item.isAskUser, let inserter = activeCrossDeviceCardInserter,
               let owner = await inlineApprovalOwner(item), self.client === streamClient, !Task.isCancelled,
               pendingCrossDeviceApprovals.contains(item) {
                let cardId = "approval:\(item.id)"
                var history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: envelope.occurredAtMs)
                if history[cardId] == nil {
                    let card = makeApprovalCard(for: item, cardId: cardId)
                    if await inserter(card, owner), self.client === streamClient, !Task.isCancelled {
                        history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: envelope.occurredAtMs)
                        history[cardId] = item.expiresAtMs ?? (envelope.occurredAtMs + 900_000)
                        CrossDeviceInboxCardHistory.save(history, defaults: defaults, deviceId: connection.deviceId)
                    }
                }
            }

        case "approval.resolved", "approval.status_synced":
            guard let resolved = try? decoder.decode(CrossDeviceApprovalResolvedPayload.self, from: envelope.payloadData) else { return }
            approvalRefreshGeneration += 1
            let pending = pendingCrossDeviceApprovals.first { $0.id == resolved.id }
            let owner = pending.flatMap { approvalOwner($0) }
            if let pending { recordTaskDecision(resolved.status, item: pending) }
            pendingCrossDeviceApprovals.removeAll { $0.id == resolved.id }
            let mappedStatus: CrossDeviceCard.Status = switch resolved.status.lowercased() {
            case "approved", "answered": .done
            case "expired": .expired
            default: .failed
            }
            await activeCrossDeviceCardStatusUpdater?("approval:\(resolved.id)", mappedStatus, owner ?? resolved.originConversationId ?? resolved.conversationId ?? envelope.conversationId)

        case "handoff.created":
            // Cloud SSE can carry only an ID. The handoff DTO supplies defaults for missing fields.
            let payload = try? JSONSerialization.jsonObject(with: envelope.payloadData) as? [String: Any]
            guard payload?["expiresAtMs"] is NSNumber,
                  var item = try? decoder.decode(IOSHandoffItem.self, from: envelope.payloadData) else {
                await refreshIncomingHandoffs(force: true)
                return
            }
            item.endpointRole = endpointRole
            item.pairingDeviceId = connection.deviceId
            if item.isReturnResult {
                _ = await receiveReturnResultHandoff(item)
                return
            }
            incomingHandoffs = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [item],
                existing: incomingHandoffs,
                isRetained: { $0.expiresAtMs > envelope.occurredAtMs },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            await processAutoAcceptIncomingHandoffsIfNeeded()

        case "handoff.deleted":
            guard let deleted = try? decoder.decode(CrossDeviceIdOnlyPayload.self, from: envelope.payloadData) else { return }
            handoffRefreshGeneration += 1
            incomingHandoffs.removeAll { $0.id == deleted.id }
            removePendingReturnResultHandoff(id: deleted.id)

        case "relay.created":
            guard let item = try? decoder.decode(IOSRelayItemMetadata.self, from: envelope.payloadData),
                  item.textPreview != CrossDeviceRoundtripAttachment.relayText else { return }
            relayInboxItems = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [item],
                existing: relayInboxItems,
                isRetained: { $0.expiresAtMs > envelope.occurredAtMs },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            if (item.kind == "file" || item.kind == "image" || item.mimeType.lowercased().hasPrefix("video/")),
               let inserter = activeCrossDeviceCardInserter {
                let cardId = "file:in:\(item.id)"
                let history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: envelope.occurredAtMs)
                if history[cardId] == nil,
                   !CrossDeviceScreenRelay.isCapture(id: item.id, mimeType: item.mimeType, filename: item.filename,
                                                    textPreview: item.textPreview, history: history),
                   await inserter(Self.makeIncomingRelayCard(for: item, cardId: cardId), envelope.conversationId) {
                    CrossDeviceInboxCardHistory.recordRelayCard(
                        item.id, defaults: defaults, deviceId: connection.deviceId, expiresAt: item.expiresAtMs
                    )
                }
            }

        case "relay.deleted":
            guard let deleted = try? decoder.decode(CrossDeviceIdOnlyPayload.self, from: envelope.payloadData) else { return }
            relayInboxItems.removeAll { $0.id == deleted.id }

        case "device_call.queued":
            guard let obj = try? JSONSerialization.jsonObject(with: envelope.payloadData) as? [String: Any],
                  let callId = obj["callId"] as? String,
                  let tool = obj["tool"] as? String else { return }
            let rawArgs = (obj["args"] as? [String: Any]) ?? (obj["arguments"] as? [String: Any]) ?? [:]
            let deadlineAt = (obj["deadlineAt"] as? NSNumber)?.int64Value ?? 0
            let invocationId = (obj["invocationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let requesterDeviceId = (obj["requesterDeviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let callItem = IOSDeviceCallItem(
                callId: callId,
                tool: tool,
                args: rawArgs.mapValues(IOSDeviceToolJSONValue.from(jsonObject:)),
                deadlineAt: deadlineAt,
                invocationId: invocationId?.isEmpty == false ? invocationId : nil,
                requesterDeviceId: requesterDeviceId?.isEmpty == false ? requesterDeviceId : nil
            )
            Task { @MainActor [weak self] in
                await self?.deviceToolLoop.handleStreamedCall(callItem)
            }

        case "device_call.progress":
            guard var snapshot = try? decoder.decode(IOSCrossDeviceTaskSnapshot.self, from: envelope.payloadData) else { return }
            snapshot.conversationId = snapshot.conversationId ?? envelope.conversationId
            applyTaskProgress(snapshot)

        case "device_call.completed":
            guard let completed = try? decoder.decode(CrossDeviceDeviceCallCompletedPayload.self, from: envelope.payloadData) else { return }
            if let snapshot = try? decoder.decode(IOSCrossDeviceTaskSnapshot.self, from: envelope.payloadData) {
                applyTaskProgress(snapshot)
            }
            let owner = CrossDevicePendingCall.load(from: defaults, deviceId: connection.deviceId)[completed.callId]
            if let tool = completed.tool ?? owner?.tool {
                CrossDeviceScreenRelay.recordCallResult(completed.result, tool: tool, defaults: defaults, deviceId: connection.deviceId)
            }
            let receipt = CrossDeviceInboxCallReceipt(
                callId: completed.callId,
                targetDeviceId: completed.targetDeviceId ?? owner?.deviceId,
                targetDeviceName: completed.targetDeviceName ?? owner?.deviceName,
                tool: completed.tool ?? owner?.tool,
                status: completed.status,
                summary: completed.error?.message,
                errorMessage: completed.error?.message,
                error: completed.error,
                result: completed.result,
                createdAtMs: completed.createdAtMs ?? envelope.occurredAtMs
            )
            recentCallReceipts = Array(
                CrossDeviceInboxDeduplicator.mergeByID(
                    incoming: [receipt],
                    existing: recentCallReceipts,
                    orderBy: { ($0.createdAtMs ?? 0) > ($1.createdAtMs ?? 0) }
                ).prefix(20)
            )
            _ = await writeBackCrossDeviceCall(receipt, now: envelope.occurredAtMs)

        case "lan_ticket.issued":
            // iOS acts as LAN client (not 47823 data-plane server); accept cleanly without side effects.
            break

        case "dialogue.event":
            guard let dialogueEvent = try? decoder.decode(MacGatewayCloudDialogueEvent.self, from: envelope.payloadData) else { return }
            markScopedConversationDelegated(dialogueEvent.conversationId ?? envelope.conversationId)
            routeStreamedScopedDialogueEvent(dialogueEvent)
            // A private event is visible only through the scoped reader. It cannot
            // establish a public cursor, even when the two sequences are adjacent.
            guard !dialogueEvent.privateAudienceOnly else { return }
            while dialogueEvent.seq > cloudDialogueCursor, dialogueEvent.seq - cloudDialogueCursor > 1 {
                let previous = cloudDialogueCursor
                _ = await pollCloudDialogueEvents(reconcileSubmissions: false)
                guard self.client === streamClient, crossDeviceEventStreamGeneration == generation,
                      !Task.isCancelled else { return }
                if cloudDialogueCursor <= previous { break }
                if cloudDialogueCursor >= dialogueEvent.seq { return }
            }
            // Keep the live bubble if HTTP failed, but leave the gap recoverable.
            let nextCursor = max(cloudDialogueCursor, dialogueEvent.seq)
            let page = MacGatewayCloudDialogueEventsPage(
                items: [dialogueEvent],
                nextCursor: nextCursor,
                conversationId: cloudDialogueConversationId ?? envelope.conversationId
            )
            if ingestCloudDialogueEventsPage(page, requestedAfter: cloudDialogueCursor,
                                               advanceCursor: nextCursor - cloudDialogueCursor <= 1) {
                persistCloudDialogueState()
                notifyWatchRemoteStateChanged()
            }

        case "dialogue.process":
            guard let process = try? decoder.decode(CrossDeviceDialogueProcessPayload.self, from: envelope.payloadData) else { return }
            markScopedConversationDelegated(process.conversationId ?? envelope.conversationId)
            let trimmed = process.statusText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            if let workItemId = process.workItemId, !workItemId.isEmpty {
                var current = cloudDialogueProgressByWorkItem[workItemId]
                    ?? MacGatewayCloudDialogueWorkItemProgress(
                        workItemId: workItemId,
                        topicId: process.conversationId ?? envelope.conversationId ?? workItemId,
                        statusLine: trimmed,
                        processEventCount: 0,
                        lastEventSeq: cloudDialogueCursor,
                        outcome: nil,
                        conversationId: process.conversationId ?? envelope.conversationId
                    )
                if current.outcome == nil && !current.isStopRequested {
                    current.statusLine = trimmed
                    let millis = [process.updatedAtMs, envelope.occurredAtMs].compactMap { $0 }.first { $0 > 0 }
                    let timestamp = millis.map { Date(timeIntervalSince1970: Double($0) / 1_000) } ?? Date()
                    current.lastStreamActivityAt = max(current.lastStreamActivityAt ?? .distantPast, timestamp)
                    current.processEventCount += 1
                    cloudDialogueProgressByWorkItem[workItemId] = current
                }
            }

        case "device.presence":
            guard let snapshot = try? decoder.decode(IOSPairedDeviceCapabilitiesSnapshot.self, from: envelope.payloadData) else { return }
            if let idx = pairedDevicesCapabilities.firstIndex(where: { $0.deviceId == snapshot.deviceId }) {
                pairedDevicesCapabilities[idx] = snapshot
            } else {
                pairedDevicesCapabilities.append(snapshot)
            }
            // §1.2 & §2: SSE presence ONLY triggers an authoritative `?peerDirect=1` trust refresh; never mutates pins directly.
            Task { @MainActor [weak self] in
                await self?.refreshPairedDevicesCapabilities()
            }

        case "sync.hint":
            guard let hint = try? decoder.decode(CrossDeviceSyncHintPayload.self, from: envelope.payloadData) else { return }
            Task { @MainActor [weak self] in
                await self?.handleCrossDeviceSyncHint(domain: hint.domain, revision: hint.revision)
            }

        case "orchestration.step_updated":
            guard let card = try? decoder.decode(CrossDeviceCard.self, from: envelope.payloadData),
                  card.kind == .orchestration,
                  let inserter = activeCrossDeviceCardInserter else { return }
            _ = await inserter(card, envelope.conversationId)

        case "stream.reset":
            chatSync.schedule(self)
            lastCrossDeviceInboxCursorMs = 0
            crossDeviceEventStreamReconnectRevision &+= 1
            await triggerCrossDeviceFallbackSync(includeCloudDialogue: true, force: true)

        default:
            break
        }
    }

    private func handleCrossDeviceSyncHint(domain: String, revision: Int64?) async {
        guard endpointRole == .cloud, let client else { return }
        switch domain.lowercased() {
        case "soul":
            _ = await syncCloudSoulIfNeeded(
                observedRevision: revision,
                forcePull: revision == nil,
                soulStore: boundSoulStore ?? .shared
            )
        case "memory":
            await syncCloudMemoryIfNeeded(trigger: .statusHint, observedRev: revision)
        case "todos":
            _ = await syncCloudTodos()
        case "rules":
            await boundRuleStore.syncFromGateway(syncClient: client, accept: { self.client === client })
        case "proactive":
            _ = await pollCloudDialogueEvents(reconcileSubmissions: false)
            if self === MacGatewayStore.shared.slot(for: .cloud), self.client === client {
                await CloudProactiveStore.shared.refreshStorylines()
            }
        default:
            break
        }
    }

    private static func normalizedReturnResultConversationKey(_ conversationId: String) -> String {
        conversationId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func hasPendingReturnResultHandoffs(for conversationId: String) -> Bool {
        let key = Self.normalizedReturnResultConversationKey(conversationId)
        guard !key.isEmpty else { return false }
        return !(pendingReturnResultHandoffsByConversation[key]?.isEmpty ?? true)
    }

    private func enqueuePendingReturnResultHandoff(_ item: IOSHandoffItem, conversationKey: String) {
        let roundtripKey = item.resolvedRoundtripKey
        var queue = pendingReturnResultHandoffsByConversation[conversationKey] ?? []
        if queue.contains(where: { $0.resolvedRoundtripKey == roundtripKey }) {
            return
        }
        queue.append(item)
        pendingReturnResultHandoffsByConversation[conversationKey] = queue
    }

    private func containsPendingReturnResultHandoff(roundtripKey: String, conversationKey: String) -> Bool {
        pendingReturnResultHandoffsByConversation[conversationKey]?.contains(where: { $0.resolvedRoundtripKey == roundtripKey }) == true
    }

    private func removePendingReturnResultHandoff(roundtripKey: String, conversationKey: String) {
        guard var queue = pendingReturnResultHandoffsByConversation[conversationKey] else { return }
        queue.removeAll { $0.resolvedRoundtripKey == roundtripKey }
        if queue.isEmpty {
            pendingReturnResultHandoffsByConversation.removeValue(forKey: conversationKey)
        } else {
            pendingReturnResultHandoffsByConversation[conversationKey] = queue
        }
    }

    func removePendingReturnResultHandoff(id handoffId: String) {
        for key in Array(pendingReturnResultHandoffsByConversation.keys) {
            guard var queue = pendingReturnResultHandoffsByConversation[key] else { continue }
            let before = queue.count
            queue.removeAll { $0.id == handoffId }
            guard queue.count != before else { continue }
            if queue.isEmpty {
                pendingReturnResultHandoffsByConversation.removeValue(forKey: key)
            } else {
                pendingReturnResultHandoffsByConversation[key] = queue
            }
        }
    }

    /// Timing Gate for incoming `kind == "return_result"` handoffs:
    /// Defers persistence and cloud ACK (`DELETE /v2/handoff/{id}`) in a per-conversation in-memory FIFO
    /// queue (deduplicated by `roundtripId ?? handoffId`) while the target conversation is busy generating
    /// or still draining its foreground segmented/streaming reveal tail.
    @discardableResult
    func receiveReturnResultHandoff(_ item: IOSHandoffItem) async -> Bool {
        guard item.isReturnResult, let connection,
              item.pairingDeviceId == nil || item.pairingDeviceId == connection.deviceId,
              slot(for: item.endpointRole).client != nil else { return false }

        let returnKey = "handoff:return:\(item.resolvedRoundtripKey)"
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)
        if let task = crossDeviceTasks[item.resolvedRoundtripKey] {
            guard item.targetDeviceId == connection.deviceId, task.targetDeviceId == item.sourceDeviceId,
                  task.conversationId.lowercased() == item.targetConversationId?.lowercased() else { return false }
            finishOutgoingTask(id: task.id, status: "completed", at: item.createdAtMs)
        }
        if history[returnKey] != nil {
            return await applyReturnResultHandoff(item)
        }

        if item.targetDeviceId == connection.deviceId,
           let rawTargetConvId = item.targetConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawTargetConvId.isEmpty {
            let convKey = Self.normalizedReturnResultConversationKey(rawTargetConvId)
            if activeReturnResultConversationBusy?(rawTargetConvId) == true {
                enqueuePendingReturnResultHandoff(item, conversationKey: convKey)
                return false
            }
            if let existing = pendingReturnResultHandoffsByConversation[convKey], !existing.isEmpty {
                enqueuePendingReturnResultHandoff(item, conversationKey: convKey)
                await flushPendingReturnResultHandoffs(for: rawTargetConvId)
                return !containsPendingReturnResultHandoff(roundtripKey: item.resolvedRoundtripKey, conversationKey: convKey)
            }
        }

        return await applyReturnResultHandoff(item)
    }

    /// Flushes deferred `return_result` handoffs for `conversationId` in strict FIFO order once the
    /// conversation is no longer busy generating or revealing segmented output.
    func flushPendingReturnResultHandoffs(for conversationId: String) async {
        let trimmed = conversationId.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = Self.normalizedReturnResultConversationKey(trimmed)
        guard !key.isEmpty else { return }
        guard flushingReturnResultConversations.insert(key).inserted else { return }
        defer { flushingReturnResultConversations.remove(key) }

        while let queue = pendingReturnResultHandoffsByConversation[key], !queue.isEmpty {
            guard !Task.isCancelled else { return }
            if activeReturnResultConversationBusy?(trimmed) == true { return }
            let next = queue[0]
            let applied = await applyReturnResultHandoff(next)
            guard !Task.isCancelled else { return }
            if applied {
                removePendingReturnResultHandoff(roundtripKey: next.resolvedRoundtripKey, conversationKey: key)
            } else {
                return
            }
        }
    }

    /// Phase 2 §1.3 (4) & 2026-12-05 smooth spec §5.2: Applies an incoming `kind = "return_result"` handoff
    /// directly into the original conversation as an ordinary attributed assistant message (without card chrome
    /// and without re-polishing human prose), downloads referenced attachments locally, and deletes the cloud
    /// handoff item only after local persistence succeeds.
    @discardableResult
    func applyReturnResultHandoff(_ item: IOSHandoffItem) async -> Bool {
        let assistantInserter = activeCrossDeviceAssistantMessageInserter
        guard item.isReturnResult, let connection,
              (assistantInserter != nil || activeCrossDeviceCardInserter != nil),
              item.pairingDeviceId == nil || item.pairingDeviceId == connection.deviceId,
              let targetClient = slot(for: item.endpointRole).client else { return false }
        let returnKey = "handoff:return:\(item.resolvedRoundtripKey)"
        guard returnHandoffsInFlight.insert(returnKey).inserted else { return false }
        defer { returnHandoffsInFlight.remove(returnKey) }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)
        if history[returnKey] != nil {
            _ = try? await targetClient.deleteHandoff(id: item.id)
            if client === targetClient { incomingHandoffs.removeAll { $0.id == item.id } }
            return true
        }

        guard item.targetDeviceId == connection.deviceId,
              let targetConvId = item.targetConversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetConvId.isEmpty else {
            notice = Notice(text: localized("找不到接力的原设备或原对话，结果已保留在收件箱"), isError: true)
            return false
        }
        if let exists = await activeCrossDeviceConversationExists?(targetConvId) {
            if !exists {
                // §4.2: If A's origin conversation was deleted, safely discard and ACK without crashing or polluting other conversations.
                _ = try? await targetClient.deleteHandoff(id: item.id)
                if client === targetClient { incomingHandoffs.removeAll { $0.id == item.id } }
                return true
            }
        } else if activeCrossDeviceConversationExists != nil {
            return false
        }
        var downloadedAttachments: [CrossDeviceCardAttachment] = []
        var imageDataURLs: [String] = []
        var nonImageAttachmentLines: [String] = []
        for message in item.resolvedMessages {
            for attachment in message.attachments ?? [] {
                guard let full = try? await targetClient.getRelayItem(id: attachment.relayId),
                      !Task.isCancelled, client === targetClient,
                      let data = full.dataBase64.flatMap({ Data(base64Encoded: $0) }) ?? full.text.map({ Data($0.utf8) })
                else { return false }
                let mime = full.mimeType.isEmpty ? attachment.mimeType : full.mimeType
                let path = Self.persistCrossDeviceMedia(
                    data: data,
                    mimeType: mime,
                    preferredName: full.filename ?? attachment.name
                )
                guard !path.isEmpty else { return false }
                downloadedAttachments.append(.init(
                    name: attachment.name, mimeType: mime, sizeBytes: Int64(data.count),
                    relayId: attachment.relayId, localPath: path
                ))
                if mime.lowercased().hasPrefix("image/") {
                    imageDataURLs.append("data:\(mime);base64,\(data.base64EncodedString())")
                } else {
                    nonImageAttachmentLines.append("[附带文件：\(attachment.name)（\(path)）]")
                }
            }
        }

        let detailLines = item.resolvedMessages
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let summaryText = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        var bodyParts: [String] = []
        let primaryText = detailLines.isEmpty ? summaryText : detailLines.joined(separator: "\n\n")
        if !primaryText.isEmpty {
            bodyParts.append(item.roundtripId == nil && Self.isStructuredCrossDeviceResult(primaryText)
                ? ChatToolDetailSheet.humanizedOutputSummary(toolName: CrossDeviceToolNames.handoffToDevice, rawOutput: primaryText, failureReason: nil)
                : primaryText)
        }
        bodyParts.append(contentsOf: nonImageAttachmentLines)
        let finalText = IOSCredentialRedactor.redactCredentials(bodyParts.joined(separator: "\n\n"))
        let sourceName = item.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : item.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        guard !Task.isCancelled, client === targetClient else { return false }
        let persisted: Bool
        if let assistantInserter {
            persisted = await assistantInserter(
                returnKey,
                finalText.isEmpty ? "已从 \(sourceName) 带回结果。" : finalText,
                sourceName,
                imageDataURLs,
                downloadedAttachments.filter { !$0.mimeType.lowercased().hasPrefix("image/") },
                targetConvId
            )
        } else if let inserter = activeCrossDeviceCardInserter {
            let card = CrossDeviceCard(
                kind: .result,
                cardId: returnKey,
                sourceDeviceId: item.sourceDeviceId,
                sourceDeviceName: sourceName,
                title: item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                    ? item.title!
                    : "来自 \(sourceName) 的处理结果",
                status: .done,
                createdAt: item.createdAtMs,
                payload: CrossDeviceCardPayload(
                    targetLabel: sourceName,
                    summary: summaryText.isEmpty ? String(primaryText.prefix(160)) : summaryText,
                    detailText: primaryText,
                    attachments: downloadedAttachments.isEmpty ? nil : downloadedAttachments
                )
            )
            persisted = await inserter(card, targetConvId)
        } else {
            persisted = false
        }
        guard persisted else { return false }

        var updatedHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)
        updatedHistory[returnKey] = max(item.expiresAtMs, nowMs + 86_400_000)
        CrossDeviceInboxCardHistory.save(updatedHistory, defaults: defaults, deviceId: connection.deviceId)
        let expected = PendingDeviceReply.claim(id: item.resolvedRoundtripKey, conversationId: targetConvId,
                                                source: item.sourceDeviceId, defaults: defaults)
        let reply = CrossDeviceReply(key: returnKey, conversationId: targetConvId, source: sourceName, body: finalText)
        let wroteAnswer = assistantInserter != nil && !finalText.isEmpty
        if !VoiceCallSession.appSession.receiveDeviceReply(reply), expected, !wroteAnswer {
            continueDeviceReply?(reply)
        }
        guard !Task.isCancelled, client === targetClient else { return false }
        _ = try? await targetClient.deleteHandoff(id: item.id)
        if client === targetClient { incomingHandoffs.removeAll { $0.id == item.id } }
        return true
    }
}
