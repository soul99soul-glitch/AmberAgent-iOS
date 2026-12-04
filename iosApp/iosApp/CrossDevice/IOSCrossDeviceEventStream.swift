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
        guard cloudFeatureAvailability.eventStreamSupported else {
            crossDeviceEventStreamState = .fallbackPolling
            startForegroundCrossDeviceInboxPolling()
            startCloudDialoguePollingIfNeeded()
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
    func triggerCrossDeviceFallbackSync(includeCloudDialogue: Bool = true) async {
        guard endpointRole == .cloud, client != nil else { return }
        if cloudFeatureAvailability.crossDeviceInboxSupported {
            _ = await pollCrossDeviceInboxOnce()
        } else {
            await refreshPendingCrossDeviceApprovals()
            await refreshIncomingHandoffs()
        }
        if includeCloudDialogue && (isCloudMainDialogueSelected || hasActiveCloudDialogueWork) {
            _ = await pollCloudDialogueEvents(reconcileSubmissions: false)
        }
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
                stopForegroundCrossDeviceInboxPolling()
                stopCloudDialoguePolling()
                await deviceToolLoop.pauseLongPollForEventStream()
                await inboxPoll?.value
                await dialoguePoll?.value
                guard !Task.isCancelled, crossDeviceEventStreamGeneration == generation else { return }
                if needsCatchUp {
                    // A fresh stream begins at the server's current sequence. Catch up after subscribing.
                    needsCatchUp = false
                    await triggerCrossDeviceFallbackSync()
                }
                guard !Task.isCancelled, crossDeviceEventStreamGeneration == generation else { return }

                var parser = CrossDeviceSSEFrameParser()
                let halfOpenSeconds = crossDeviceEventStreamHalfOpenTimeoutSeconds
                try await consumeSSELines(lines, halfOpenTimeoutSeconds: halfOpenSeconds) { [weak self] line in
                    guard let self,
                          self.crossDeviceEventStreamGeneration == generation,
                          self.client === client else { return }
                    attempt = 0
                    switch parser.feed(line: line) {
                    case .none, .heartbeat:
                        break
                    case .frame(let frame):
                        if let envelope = CrossDeviceEventEnvelope.decode(from: frame) {
                            await self.handleCrossDeviceStreamEvent(envelope)
                        }
                    }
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
                crossDeviceEventStreamState = .fallbackPolling
                deviceToolLoop.setLongPollPaused(false)
                startForegroundCrossDeviceInboxPolling()
                startCloudDialoguePollingIfNeeded()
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
        }
    }

    /// Reads lines from the SSE stream while enforcing the §2.2 45-second half-open connection watchdog.
    private func consumeSSELines(
        _ stream: AsyncThrowingStream<String, Error>,
        halfOpenTimeoutSeconds: Double,
        onLine: @escaping @MainActor (String) async -> Void
    ) async throws {
        final class ActivityTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var lastActivity = ContinuousClock.now
            func touch() {
                lock.lock()
                lastActivity = .now
                lock.unlock()
            }
            func isExpired(timeout: Duration) -> Bool {
                lock.lock()
                let elapsed = ContinuousClock.now - lastActivity
                lock.unlock()
                return elapsed >= timeout
            }
        }

        let timeoutDuration = Duration.seconds(max(0.05, halfOpenTimeoutSeconds))
        let tracker = ActivityTracker()
        let readerTask = Task<Void, Error> {
            for try await line in stream {
                tracker.touch()
                await onLine(line)
            }
        }
        let watchdogTask = Task<Void, Never> {
            let checkStep = min(timeoutDuration, Duration.seconds(1))
            while !Task.isCancelled {
                try? await Task.sleep(for: checkStep)
                if Task.isCancelled { return }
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
        case "approval.created":
            let now = Int64(Date().timeIntervalSince1970 * 1_000)
            guard var item = try? decoder.decode(IOSPendingApprovalItem.self, from: envelope.payloadData),
                  (item.expiresAtMs ?? .max) > now else { return }
            item.endpointRole = endpointRole
            item.pairingDeviceId = connection.deviceId
            item.conversationId = item.conversationId ?? envelope.conversationId
            pendingCrossDeviceApprovals = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [item],
                existing: pendingCrossDeviceApprovals,
                isRetained: { ($0.expiresAtMs ?? .max) > now },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            if !item.isAskUser, let inserter = activeCrossDeviceCardInserter {
                let cardId = "approval:\(item.id)"
                var history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: envelope.occurredAtMs)
                if history[cardId] == nil {
                    let card = CrossDeviceCard(
                        kind: .approval,
                        cardId: cardId,
                        sourceDeviceId: item.sourceDeviceId ?? "",
                        sourceDeviceName: item.sourcePlatform.map(CrossDeviceCapabilityDisplay.platformName) ?? "其他设备",
                        title: "待你确认",
                        status: .pending,
                        createdAt: item.createdAtMs,
                        payload: CrossDeviceCardPayload(
                            requestId: item.id,
                            actionSummary: item.displayDetail,
                            riskLevel: item.riskLevel,
                            expiresAt: item.expiresAtMs,
                            requiresLocalApproval: item.requiresLocalApproval
                        )
                    )
                    if await inserter(card, item.conversationId) {
                        history[cardId] = item.expiresAtMs ?? (envelope.occurredAtMs + 900_000)
                        CrossDeviceInboxCardHistory.save(history, defaults: defaults, deviceId: connection.deviceId)
                    }
                }
            }

        case "approval.resolved":
            guard let resolved = try? decoder.decode(CrossDeviceApprovalResolvedPayload.self, from: envelope.payloadData) else { return }
            approvalRefreshGeneration += 1
            pendingCrossDeviceApprovals.removeAll { $0.id == resolved.id }
            let mappedStatus: CrossDeviceCard.Status = switch resolved.status.lowercased() {
            case "approved", "answered": .done
            case "expired": .expired
            default: .failed
            }
            await activeCrossDeviceCardStatusUpdater?("approval:\(resolved.id)", mappedStatus, resolved.conversationId ?? envelope.conversationId)

        case "handoff.created":
            guard var item = try? decoder.decode(IOSHandoffItem.self, from: envelope.payloadData) else { return }
            item.endpointRole = endpointRole
            item.pairingDeviceId = connection.deviceId
            if item.isReturnResult {
                _ = await applyReturnResultHandoff(item)
                return
            }
            incomingHandoffs = CrossDeviceInboxDeduplicator.mergeByID(
                incoming: [item],
                existing: incomingHandoffs,
                isRetained: { $0.expiresAtMs > envelope.occurredAtMs },
                orderBy: { $0.createdAtMs > $1.createdAtMs }
            )
            if let inserter = activeCrossDeviceCardInserter {
                let cardId = "handoff:in:\(item.id)"
                var history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: envelope.occurredAtMs)
                if history[cardId] == nil {
                    let card = CrossDeviceCard(
                        kind: .handoff,
                        cardId: cardId,
                        sourceDeviceId: item.sourceDeviceId,
                        sourceDeviceName: item.sourceDeviceName,
                        title: item.title?.isEmpty == false ? item.title! : "来自 \(item.sourceDeviceName) 的对话",
                        status: .pending,
                        createdAt: item.createdAtMs,
                        payload: CrossDeviceCardPayload(
                            summary: item.summary,
                            handoffId: item.id,
                            direction: "in",
                            messageCount: item.resolvedMessages.count,
                            pendingTask: item.pendingTask
                        )
                    )
                    if await inserter(card, envelope.conversationId) {
                        history[cardId] = item.expiresAtMs
                        CrossDeviceInboxCardHistory.save(history, defaults: defaults, deviceId: connection.deviceId)
                    }
                }
            }

        case "handoff.deleted":
            guard let deleted = try? decoder.decode(CrossDeviceIdOnlyPayload.self, from: envelope.payloadData) else { return }
            handoffRefreshGeneration += 1
            incomingHandoffs.removeAll { $0.id == deleted.id }

        case "relay.created":
            guard let item = try? decoder.decode(IOSRelayItemMetadata.self, from: envelope.payloadData) else { return }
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
                                                    textPreview: item.textPreview, history: history) {
                    let isVideo = item.mimeType.lowercased().hasPrefix("video/")
                    let card: CrossDeviceCard
                    if isVideo {
                        card = CrossDeviceCard(
                            kind: .screen,
                            cardId: cardId,
                            sourceDeviceId: item.sourceDeviceId,
                            sourceDeviceName: item.sourceDeviceName,
                            title: item.filename ?? "\(item.sourceDeviceName) 录屏",
                            status: .done,
                            createdAt: item.createdAtMs,
                            payload: CrossDeviceCardPayload(videoRef: item.id)
                        )
                    } else {
                        card = CrossDeviceCard(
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
                    }
                    if await inserter(card, envelope.conversationId) {
                        CrossDeviceInboxCardHistory.recordRelayCard(
                            item.id, defaults: defaults, deviceId: connection.deviceId, expiresAt: item.expiresAtMs
                        )
                    }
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
            let callItem = IOSDeviceCallItem(
                callId: callId,
                tool: tool,
                args: rawArgs.mapValues(IOSDeviceToolJSONValue.from(jsonObject:)),
                deadlineAt: deadlineAt
            )
            Task { @MainActor [weak self] in
                await self?.deviceToolLoop.handleStreamedCall(callItem)
            }

        case "device_call.completed":
            guard let completed = try? decoder.decode(CrossDeviceDeviceCallCompletedPayload.self, from: envelope.payloadData) else { return }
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
            let nextCursor = max(cloudDialogueCursor, dialogueEvent.seq)
            let page = MacGatewayCloudDialogueEventsPage(
                items: [dialogueEvent],
                nextCursor: nextCursor,
                conversationId: cloudDialogueConversationId ?? envelope.conversationId
            )
            if ingestCloudDialogueEventsPage(page, requestedAfter: cloudDialogueCursor, limit: 100, skipSoulSync: false) {
                persistCloudDialogueState()
                notifyWatchRemoteStateChanged()
            }

        case "dialogue.process":
            guard let process = try? decoder.decode(CrossDeviceDialogueProcessPayload.self, from: envelope.payloadData) else { return }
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
            lastCrossDeviceInboxCursorMs = 0
            await triggerCrossDeviceFallbackSync(includeCloudDialogue: true)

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
        default:
            break
        }
    }

    /// Phase 2 §1.3 (4): Applies an incoming `kind = "return_result"` handoff directly into the original
    /// conversation as a `crossDeviceCard(kind: .result)`, downloads referenced attachments locally,
    /// and deletes the cloud handoff item only after local persistence succeeds.
    @discardableResult
    func applyReturnResultHandoff(_ item: IOSHandoffItem) async -> Bool {
        guard item.isReturnResult, let connection, let inserter = activeCrossDeviceCardInserter,
              item.pairingDeviceId == nil || item.pairingDeviceId == connection.deviceId,
              let targetClient = slot(for: item.endpointRole).client else { return false }
        let cardId = "handoff:return:\(item.id)"
        guard returnHandoffsInFlight.insert(item.id).inserted else { return false }
        defer { returnHandoffsInFlight.remove(item.id) }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let history = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)
        if history[cardId] != nil {
            _ = try? await targetClient.deleteHandoff(id: item.id)
            return true
        }

        var downloadedAttachments: [CrossDeviceCardAttachment] = []
        for message in item.resolvedMessages {
            for attachment in message.attachments ?? [] {
                guard let full = try? await targetClient.getRelayItem(id: attachment.relayId),
                      !Task.isCancelled, client === targetClient,
                      let data = full.dataBase64.flatMap({ Data(base64Encoded: $0) }) ?? full.text.map({ Data($0.utf8) })
                else { return false }
                let path = Self.persistCrossDeviceMedia(
                    data: data,
                    mimeType: full.mimeType.isEmpty ? attachment.mimeType : full.mimeType,
                    preferredName: full.filename ?? attachment.name
                )
                guard !path.isEmpty else { return false }
                downloadedAttachments.append(.init(
                    name: attachment.name, mimeType: attachment.mimeType, sizeBytes: Int64(data.count),
                    relayId: attachment.relayId, localPath: path
                ))
            }
        }

        let detailLines = item.resolvedMessages
            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let summaryText = item.summary.trimmingCharacters(in: .whitespacesAndNewlines)
        let detailText = detailLines.isEmpty ? summaryText : detailLines.joined(separator: "\n\n")
        let sourceName = item.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "另一台设备"
            : item.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)

        let card = CrossDeviceCard(
            kind: .result,
            cardId: cardId,
            sourceDeviceId: item.sourceDeviceId,
            sourceDeviceName: sourceName,
            title: item.title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
                ? item.title!
                : "来自 \(sourceName) 的处理结果",
            status: .done,
            createdAt: item.createdAtMs,
            payload: CrossDeviceCardPayload(
                targetLabel: sourceName,
                summary: summaryText.isEmpty ? String(detailText.prefix(160)) : summaryText,
                detailText: detailText,
                attachments: downloadedAttachments.isEmpty ? nil : downloadedAttachments
            )
        )

        guard !Task.isCancelled, client === targetClient else { return false }
        let targetConvId = item.targetConversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let targetConvId, !targetConvId.isEmpty {
            if await activeCrossDeviceConversationExists?(targetConvId) == false {
                guard await inserter(card, nil) else { return false }
                notice = Notice(text: localized("原对话已不存在，来自 \(sourceName) 的结果已写入当前对话"), isError: false)
            } else {
                guard await inserter(card, targetConvId) else { return false }
            }
        } else {
            guard await inserter(card, nil) else { return false }
        }

        var updatedHistory = CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: connection.deviceId, now: nowMs)
        updatedHistory[cardId] = max(item.expiresAtMs, nowMs + 900_000)
        CrossDeviceInboxCardHistory.save(updatedHistory, defaults: defaults, deviceId: connection.deviceId)
        guard !Task.isCancelled, client === targetClient else { return false }
        _ = try? await targetClient.deleteHandoff(id: item.id)
        if client === targetClient { incomingHandoffs.removeAll { $0.id == item.id } }
        return true
    }
}
