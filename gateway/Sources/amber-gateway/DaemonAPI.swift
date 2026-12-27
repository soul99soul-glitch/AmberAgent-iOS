import Foundation
import GatewayCore
import GatewayPush
import GatewayTransport

/// Phone-facing HTTPS API (design doc 5.1). Runs on the daemon queue, so it reads and mutates the
/// registry directly.
extension Daemon {
    struct StatusResponse: Encodable {
        struct Gateway: Encodable { var id: String; var name: String }
        struct Device: Encodable { var id: String; var name: String; var pushRegistered: Bool }
        struct Session: Encodable {
            var key: String
            var agent: AgentKind
            var subject: String
            /// Opening words of the first prompt; the phone shows it in place of `subject` when present.
            var summary: String?
            var origin: SessionOrigin
            var host: String?
            var state: TaskState
            var waitReason: WaitReason?
            var abnormal: Bool
            var monitored: Bool
            var updatedAt: Date
            /// Amber scheduled runs waiting on a tool call: what the phone shows and answers.
            var conversationId: String?
            var pendingApproval: PendingApproval?
            var sourceRefs: [String]?
            var sourcePaths: [String]?
        }
        struct PendingApproval: Encodable {
            var toolCallId: String
            var tool: String
            var detail: String?
            var highRisk: Bool
            var summary: String?
            var targetDeviceName: String?
            var riskLevel: String?
            var targetDevice: String?
            var targetSummary: String?
            var diffPreview: String?
            var requiresLocalApproval: Bool?
            var conversationId: String?
            var workItemId: String?
        }

        var gateway: Gateway
        var device: Device
        var serverTime: Date
        var health: HealthSnapshot?
        var synaraURL: String?
        var soulRevision: Int64
        var sessions: [Session]
    }

    static let statusSessionLimit = 50
    static let maxDialogueBodyBytes = 100_000
    static let maxDialogueAttachmentBodyBytes = AmberControl.maxDialogueRequestBytes
    static let supportedDialogueFeatures: Set<String> = ["attachments-v1"]

    private static func negotiatedDialogueFeatures(for request: HTTPRequest) -> String? {
        guard request.headers["x-amber-dialogue-version"] == "1",
              let raw = request.headers["x-amber-dialogue-features"] else {
            return nil
        }
        let requested = Set(
            raw.split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let negotiated = requested.intersection(supportedDialogueFeatures)
        return negotiated.isEmpty ? nil : negotiated.sorted().joined(separator: ",")
    }

    private enum PreparedDialogueBody {
        case ok(rawBody: String, auditBody: [String: Any], attachmentFingerprint: String?)
        case error(HTTPResponse)
    }

    private func prepareDialogueBody(
        request: HTTPRequest,
        device: PairedDevice,
        allowAttachments: Bool
    ) -> PreparedDialogueBody {
        if allowAttachments {
            guard request.body.count <= Self.maxDialogueAttachmentBodyBytes else {
                return .error(.error(413, "payload_too_large"))
            }
        } else {
            guard request.body.count <= Self.maxDialogueBodyBytes else {
                return .error(.error(400, "invalid_request"))
            }
        }
        guard !request.body.contains(0),
              var object = (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any],
              object["text"] == nil || object["text"] is String else {
            return .error(.error(400, "invalid_request"))
        }
        var attachmentFingerprint: String?
        if let rawAttachments = object.removeValue(forKey: "attachments"), !(rawAttachments is NSNull) {
            guard let attList = rawAttachments as? [[String: Any]], attList.count <= 6 else {
                return .error(.error(400, "invalid_attachment"))
            }
            if !attList.isEmpty && !allowAttachments {
                return .error(.error(400, "attachments_not_supported"))
            }
            var resolved: [([String: Any], RelayItemCreateRequest?)] = []
            var totalBytes: Int64 = 0
            for att in attList {
                let caption = (att["caption"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let relayId = (att["relayId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let filename = (att["filename"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var entry: [String: Any]
                var inline: RelayItemCreateRequest?
                if let relayId, !relayId.isEmpty {
                    guard let item = relayStore.get(id: relayId, device: device), item.kind != "clipboard" else {
                        return .error(.error(400, "attachment_relay_not_found"))
                    }
                    entry = [
                        "relayId": item.id,
                        "mimeType": item.mimeType,
                        "byteSize": item.byteSize,
                    ]
                    entry["filename"] = filename.flatMap { $0.isEmpty ? nil : String($0.unicodeScalars.prefix(200)) } ?? item.filename
                    entry["dataBase64"] = item.dataBase64
                    entry["text"] = item.text
                    totalBytes += item.byteSize
                } else {
                    guard let b64 = (att["dataBase64"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !b64.isEmpty,
                          let mime = (att["mimeType"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                          RelayStore.isValidMimeType(mime),
                          let bytes = RelayStore.payloadByteSize(base64: b64) else {
                        return .error(.error(400, "invalid_attachment"))
                    }
                    totalBytes += bytes
                    entry = ["mimeType": mime, "byteSize": bytes, "dataBase64": b64]
                    inline = RelayItemCreateRequest(
                        kind: mime.lowercased().hasPrefix("image/") ? "image" : "file",
                        mimeType: mime,
                        filename: filename,
                        dataBase64: b64,
                        ttlSeconds: RelayStore.maxTTLSeconds
                    )
                }
                guard totalBytes <= RelayStore.maxItemBytes else { return .error(.error(413, "attachment_too_large")) }
                if let caption, !caption.isEmpty { entry["caption"] = String(caption.unicodeScalars.prefix(300)) }
                resolved.append((entry, inline))
            }
            if !resolved.isEmpty {
                let options: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
                guard let original = try? JSONSerialization.data(withJSONObject: attList, options: options) else {
                    return .error(.error(400, "invalid_attachment"))
                }
                attachmentFingerprint = Secrets.sha256(String(decoding: original, as: UTF8.self))
                var resolvedList: [[String: Any]] = []
                for (var entry, inline) in resolved {
                    if let inline {
                        switch relayStore.create(sourceDeviceId: device.id, sourceDeviceName: device.name,
                                                 sourcePlatform: device.platform.rawValue, request: inline) {
                        case .created(let meta):
                            entry["relayId"] = meta.id
                            entry["filename"] = meta.filename
                        case .invalid(let status, let error):
                            return .error(.error(status, status == 413 ? "attachment_too_large" : error))
                        }
                    }
                    resolvedList.append(entry)
                }
                object["attachments"] = resolvedList
            }
        }
        if attachmentFingerprint == nil, request.body.count > Self.maxDialogueBodyBytes {
            return .error(.error(413, "payload_too_large"))
        }
        guard let encoded = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            return .error(.error(400, "invalid_request"))
        }
        let auditBody = object.filter { $0.key == "requestId" || $0.key == "conversationId" }
        return .ok(rawBody: String(decoding: encoded, as: UTF8.self), auditBody: auditBody, attachmentFingerprint: attachmentFingerprint)
    }

    func handleAPI(_ request: HTTPRequest, respond: @escaping (HTTPResponse) -> Void) {
        func decodeBody() -> [String: Any] {
            (try? JSONSerialization.jsonObject(with: request.body)) as? [String: Any] ?? [:]
        }
        if request.method == "POST", request.path == "/v1/pair" {
            return respond(pair(decodeBody()))
        }
        let found: PairedDevice?
        do {
            found = try request.bearerToken.flatMap { try devices.device(forToken: $0) }
        } catch {
            // A 401 would make every phone drop its pairing over a file that may be fixable.
            return respond(.error(500, "devices.json 无法解析: \(error)"))
        }
        guard var device = found else {
            return respond(.error(401, "unauthorized"))
        }
        let now = Date()
        if now.timeIntervalSince(device.lastSeenAt) > 60 {
            device.lastSeenAt = now
            updateDevice(device.id) { $0.lastSeenAt = now }
        }

        let negotiatedFeatures = Self.negotiatedDialogueFeatures(for: request)
        let parsesOwnBody = request.path == "/v2/relay/items" || request.path == "/v2/relay" ||
            request.path == "/v2/handoff" ||
            request.path == "/v2/devices/self/checkpoint" ||
            request.path == "/v2/dialogue/messages" ||
            request.path.hasPrefix("/v2/work-items/") ||
            request.path.hasPrefix("/v2/approvals/")
        let body = parsesOwnBody ? [:] : decodeBody()

        switch (request.method, request.path) {
        case ("GET", "/v1/status"):
            respond(status(for: device, now: now))
        case ("GET", "/v2/devices/self/events"):
            handleDeviceEvents(request, device: device, respond: respond)
        case ("PUT", "/v2/devices/self/checkpoint"):
            handlePutDeviceCheckpoint(request, device: device, respond: respond)
        case ("GET", "/v2/devices/checkpoints"):
            let list = checkpointStore.listOthers(excludingDeviceId: device.id)
            guard let data = try? JSONEncoder().encode(list) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data, headers: ["Cache-Control": "no-store"]))
        case ("POST", "/v2/relay/items"), ("POST", "/v2/relay"):
            guard let createReq = try? JSONDecoder().decode(RelayItemCreateRequest.self, from: request.body) else {
                return respond(.error(400, "invalid_relay_payload"))
            }
            switch relayStore.create(
                sourceDeviceId: device.id,
                sourceDeviceName: device.name,
                sourcePlatform: device.platform.rawValue,
                request: createReq
            ) {
            case .created(let meta):
                audit.record("relay-item-create", [
                    "device": device.id,
                    "itemId": meta.id,
                    "kind": meta.kind,
                    "byteSize": String(meta.byteSize)
                ])
                deviceEventHub.publish(
                    type: DeviceEventType.relayCreated,
                    sourceDeviceId: device.id,
                    sourceDeviceName: device.name,
                    sourcePlatform: device.platform.rawValue,
                    targetDeviceId: meta.targetDeviceId,
                    targetPlatform: meta.targetPlatform,
                    entityId: meta.id,
                    payload: [
                        "id": .string(meta.id),
                        "kind": .string(meta.kind),
                        "mimeType": .string(meta.mimeType),
                        "byteSize": .int(meta.byteSize),
                    ]
                )
                guard let data = try? JSONEncoder().encode(meta) else {
                    return respond(.error(500, "encode_failed"))
                }
                respond(HTTPResponse(status: 201, body: data))
            case .invalid(let status, let err):
                respond(.error(status, err))
            }
        case ("GET", "/v2/relay/items"):
            let params = request.queryParameters
            let sinceMs: Int64
            if let rawSince = params["since"], !rawSince.isEmpty {
                guard let parsed = Int64(rawSince), parsed >= 0 else {
                    return respond(.error(400, "invalid_since"))
                }
                sinceMs = parsed
            } else {
                sinceMs = 0
            }
            let targetSelfRaw = params["targetSelf"]?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let targetSelf = targetSelfRaw == "true" || targetSelfRaw == "1"
            let list = relayStore.list(
                deviceId: device.id,
                platform: device.platform.rawValue,
                sinceMs: sinceMs,
                targetSelf: targetSelf
            )
            guard let data = try? JSONEncoder().encode(list) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data))
        case ("GET", let path) where path.hasPrefix("/v2/relay/items/"):
            let rawId = String(path.dropFirst("/v2/relay/items/".count))
            guard !rawId.isEmpty, !rawId.contains("/"),
                  let itemId = rawId.removingPercentEncoding, !itemId.isEmpty, itemId.utf16.count <= 128,
                  let item = relayStore.get(id: itemId, device: device) else {
                return respond(.error(404, "relay_item_not_found"))
            }
            guard let data = try? JSONEncoder().encode(item) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data))
        case ("DELETE", let path) where path.hasPrefix("/v2/relay/items/"):
            let rawId = String(path.dropFirst("/v2/relay/items/".count))
            guard !rawId.isEmpty, !rawId.contains("/"),
                  let itemId = rawId.removingPercentEncoding, !itemId.isEmpty, itemId.utf16.count <= 128,
                  relayStore.delete(id: itemId, device: device) else {
                return respond(.error(404, "relay_item_not_found"))
            }
            audit.record("relay-item-delete", ["device": device.id, "itemId": itemId])
            let payload = RelayItemDeleteResponse(deleted: true, id: itemId)
            guard let data = try? JSONEncoder().encode(payload) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data))
        case ("POST", "/v1/push-token"):
            respond(registerPushToken(body, device: device))
        case ("POST", "/v1/unpair"):
            do {
                try devices.update { $0.removeAll { $0.id == device.id } }
            } catch {
                return respond(.error(500, "\(error)"))
            }
            audit.record("unpair", ["device": device.id, "name": device.name])
            log("device \(device.id) unpaired itself")
            respond(.json(200, [:]))
        case ("POST", "/v1/test-push"):
            guard device.pushToken != nil else { return respond(.error(409, "设备尚未上报推送 token")) }
            let intent = PushIntent(kind: .test, subject: "test", createdAt: now)
            deliver(intent, to: [device]) { results in
                switch results.first?.result {
                case .delivered: respond(.json(200, ["delivered": true]))
                case .invalidToken(let reason): respond(.error(502, "推送 token 已失效: \(reason)"))
                case .failed(let reason): respond(.error(502, reason))
                case nil: respond(.error(500, "no result"))
                }
            }
        case ("POST", "/v1/amber/decision"):
            guard let key = body["sessionKey"] as? String, key.hasPrefix("amber:"), let call = body["toolCallId"] as? String,
                  let allow = body["allow"] as? Bool
            else { return respond(.error(400, "需要 sessionKey、toolCallId 与 allow")) }
            var auditFields: [String: String] = [
                "device": device.id,
                "task": key,
                "run": String(key.dropFirst("amber:".count)),
                "toolCallId": call,
                "allow": String(allow),
                "decision": allow ? "allow" : "deny"
            ]
            if let tool = registry.sessions[key]?.waitingTool ?? (body["tool"] as? String), !tool.isEmpty {
                auditFields["tool"] = tool
            }
            audit.record("amber-decision", auditFields)
            forwardToAmber(.init(action: .decide, sessionKey: key, toolCallId: call, allow: allow, deviceName: device.name,
                deviceId: device.id, approvalProof: .init(platform: device.platform, headers: request.headers))) { [weak self] response in
                if (200..<300).contains(response.status) {
                    self?.deviceEventHub.publish(
                        type: DeviceEventType.approvalResolved,
                        sourceDeviceId: device.id,
                        sourceDeviceName: device.name,
                        sourcePlatform: device.platform.rawValue,
                        entityId: call,
                        payload: [
                            "id": .string(call),
                            "status": .string(allow ? "approved" : "denied"),
                        ]
                    )
                }
                respond(response)
            }
        case ("GET", "/v1/amber/board"):
            forwardToAmber(.init(action: .board, deviceName: device.name), respond: respond)
        case ("GET", "/v2/approvals/pending"):
            forwardRawJSONToAmber(.init(action: .pendingApprovals, deviceName: device.name, deviceId: device.id), respond: respond)
        case ("POST", let path) where path.hasPrefix("/v2/approvals/") && path.hasSuffix("/resolve"):
            let rawSegment = String(path.dropFirst("/v2/approvals/".count).dropLast("/resolve".count))
            guard !rawSegment.isEmpty, !rawSegment.contains("/"),
                  let approvalId = rawSegment.removingPercentEncoding, !approvalId.isEmpty, approvalId.utf16.count <= 256,
                  !approvalId.contains("/"), !approvalId.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
                return respond(.error(400, "invalid_approval_id"))
            }
            guard request.body.count <= 32_768 else { return respond(.error(413, "resolve_payload_too_large")) }
            guard !request.body.contains(0),
                  let rawText = String(data: request.body, encoding: .utf8) else {
                return respond(.error(400, "invalid_resolve_request"))
            }
            audit.record("amber-approval-resolve", ["device": device.id, "approvalId": approvalId])
            forwardRawJSONToAmber(
                .init(action: .resolveApproval, deviceName: device.name, deviceId: device.id, rawBody: rawText, approvalId: approvalId,
                      approvalProof: .init(platform: device.platform, headers: request.headers))
            ) { [weak self] response in
                if (200..<300).contains(response.status) {
                    let resolvedStatus = ((try? JSONSerialization.jsonObject(with: response.body)) as? [String: Any])?["status"] as? String ?? "resolved"
                    self?.deviceEventHub.publish(
                        type: DeviceEventType.approvalResolved,
                        sourceDeviceId: device.id,
                        sourceDeviceName: device.name,
                        sourcePlatform: device.platform.rawValue,
                        entityId: approvalId,
                        payload: [
                            "id": .string(approvalId),
                            "status": .string(resolvedStatus),
                        ]
                    )
                }
                respond(response)
            }
        case ("POST", "/v2/handoff"):
            guard request.body.count <= HandoffStore.maxHttpBodyBytes else {
                return respond(.error(413, "handoff_payload_too_large"))
            }
            guard let createReq = try? JSONDecoder().decode(HandoffCreateRequest.self, from: request.body) else {
                return respond(.error(400, "invalid_handoff_payload"))
            }
            switch handoffStore.create(
                sourceDeviceId: device.id,
                sourceDeviceName: device.name,
                sourcePlatform: device.platform.rawValue,
                request: createReq
            ) {
            case .created(let item):
                audit.record("handoff-create", ["device": device.id, "handoffId": item.id, "host": item.host])
                var eventPayload: [String: JSONValue] = [
                    "id": .string(item.id),
                    "summary": .string(String(item.summary.prefix(240))),
                    "host": .string(item.host),
                ]
                if let title = item.title { eventPayload["title"] = .string(title) }
                if let kind = item.kind { eventPayload["kind"] = .string(kind) }
                if let targetConversationId = item.targetConversationId {
                    eventPayload["targetConversationId"] = .string(targetConversationId)
                }
                if let mode = item.continuity?.mode { eventPayload["mode"] = .string(mode) }
                deviceEventHub.publish(
                    type: DeviceEventType.handoffCreated,
                    sourceDeviceId: device.id,
                    sourceDeviceName: device.name,
                    sourcePlatform: device.platform.rawValue,
                    targetDeviceId: item.targetDeviceId,
                    targetPlatform: item.targetPlatform,
                    entityId: item.id,
                    payload: eventPayload
                )
                guard let data = try? JSONEncoder().encode(item) else {
                    return respond(.error(500, "encode_failed"))
                }
                respond(HTTPResponse(status: 201, body: data))
            case .invalid(let status, let err):
                respond(.error(status, err))
            }
        case ("GET", "/v2/handoff/latest"):
            let params = request.queryParameters
            let sinceMs: Int64
            if let rawSince = params["since"], !rawSince.isEmpty {
                guard let parsed = Int64(rawSince), parsed >= 0 else {
                    return respond(.error(400, "invalid_since"))
                }
                sinceMs = parsed
            } else {
                sinceMs = 0
            }
            let list = handoffStore.listLatestForTarget(deviceId: device.id, platform: device.platform.rawValue, sinceMs: sinceMs)
            guard let data = try? JSONEncoder().encode(list) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data))
        case ("DELETE", let path) where path.hasPrefix("/v2/handoff/"):
            let rawId = String(path.dropFirst("/v2/handoff/".count))
            guard !rawId.isEmpty, !rawId.contains("/"),
                  let handoffId = rawId.removingPercentEncoding, !handoffId.isEmpty, handoffId.utf16.count <= 128,
                  handoffStore.delete(id: handoffId, device: device) else {
                return respond(.error(404, "handoff_not_found"))
            }
            audit.record("handoff-delete", ["device": device.id, "handoffId": handoffId])
            let payload = HandoffDeleteResponse(deleted: true, id: handoffId)
            guard let data = try? JSONEncoder().encode(payload) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data))
        case ("GET", "/v2/soul"):
            forwardSoulToAmber(.init(action: .getSoul, deviceName: device.name), respond: respond)
        case ("PUT", "/v2/soul"):
            let payloadData = request.body.isEmpty ? Data("{}".utf8) : request.body
            guard let soulPut = try? JSONDecoder().decode(AmberControl.SoulPutRequest.self, from: payloadData) else {
                return respond(.error(400, "请求格式无法解析"))
            }
            audit.record("amber-soul-put", ["device": device.id, "source": soulPut.source ?? "remote"])
            forwardSoulToAmber(.init(action: .putSoul, deviceName: device.name, soulPut: soulPut), respond: respond)
        case ("POST", "/v2/dialogue/messages"):
            submitDialogue(request, device: device, action: .dialogueMessage, auditEvent: "amber-dialogue-message",
                           features: negotiatedFeatures, respond: respond)
        case ("POST", let path) where path.hasPrefix("/v2/work-items/"):
            let suffix = String(path.dropFirst("/v2/work-items/".count))
            let parts = suffix.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
            guard parts.count == 2, !parts[0].isEmpty,
                  let workItemId = parts[0].removingPercentEncoding, !workItemId.isEmpty else {
                return respond(.error(404, "not found"))
            }
            switch parts[1] {
            case "inputs":
                submitDialogue(request, device: device, action: .dialogueFollowup, workItemId: workItemId,
                               auditEvent: "amber-dialogue-followup", features: negotiatedFeatures, respond: respond)
            case "stop":
                submitDialogue(request, device: device, action: .dialogueStop, workItemId: workItemId,
                               auditEvent: "amber-dialogue-stop", features: negotiatedFeatures, respond: respond)
            default:
                respond(.error(404, "not found"))
            }
        case ("GET", let path) where path.hasPrefix("/v2/dialogue/receipts/"):
            let rawSegment = String(path.dropFirst("/v2/dialogue/receipts/".count))
            guard !rawSegment.isEmpty, !rawSegment.contains("/"),
                  let requestId = rawSegment.removingPercentEncoding, !requestId.isEmpty else {
                return respond(.error(404, "not found"))
            }
            let dialogueVersion = request.headers["x-amber-dialogue-version"]
            forwardDialogueToAmber(
                .init(action: .dialogueReceipt, deviceName: device.name, deviceId: device.id,
                      dialogueVersion: dialogueVersion, dialogueFeatures: negotiatedFeatures, requestId: requestId),
                respond: respond
            )
        case ("GET", "/v2/dialogue/events"), ("GET", "/v2/dialogue/timeline"):
            let params = request.queryParameters
            let after: Int64
            if let rawAfter = params["after"] {
                guard let parsed = Int64(rawAfter), parsed >= 0 else {
                    return respond(.error(400, "invalid_cursor"))
                }
                after = parsed
            } else {
                after = 0
            }
            let limit: Int
            if let rawLimit = params["limit"] {
                guard let parsed = Int(rawLimit), (1...100).contains(parsed) else {
                    return respond(.error(400, "invalid_cursor"))
                }
                limit = parsed
            } else {
                limit = 100
            }
            let dialogueVersion = request.headers["x-amber-dialogue-version"]
            forwardDialogueToAmber(
                .init(action: .dialogueEvents, deviceName: device.name, deviceId: device.id,
                      dialogueVersion: dialogueVersion, dialogueFeatures: negotiatedFeatures, after: after, limit: limit),
                respond: respond
            )
        case ("GET", "/v1/amber/schedules"):
            forwardToAmber(.init(action: .listSchedules, deviceName: device.name), respond: respond)
        case ("POST", "/v1/amber/schedules"):
            guard let data = try? JSONSerialization.data(withJSONObject: body),
                  let draft = try? GatewayJSON.decoder().decode(AmberControl.ScheduleDraft.self, from: data)
            else { return respond(.error(400, "需要 name、prompt 与 rule")) }
            audit.record("amber-schedule-create", ["device": device.id, "name": draft.name])
            forwardToAmber(.init(action: .createSchedule, draft: draft, deviceName: device.name), respond: respond)
        case ("POST", let path) where path.hasPrefix("/v1/amber/schedules/"):
            let parts = path.dropFirst("/v1/amber/schedules/".count).split(separator: "/").map(String.init)
            guard parts.count == 2, let id = parts[0].removingPercentEncoding else { return respond(.error(404, "not found")) }
            switch parts[1] {
            case "enabled":
                guard let enabled = body["enabled"] as? Bool else { return respond(.error(400, "需要 enabled 布尔值")) }
                audit.record("amber-schedule-enabled", ["device": device.id, "schedule": id, "enabled": String(enabled)])
                forwardToAmber(.init(action: .setScheduleEnabled, scheduleId: id, enabled: enabled, deviceName: device.name), respond: respond)
            case "run":
                audit.record("amber-schedule-run", ["device": device.id, "schedule": id])
                forwardToAmber(.init(action: .runSchedule, scheduleId: id, deviceName: device.name), respond: respond)
            default:
                respond(.error(404, "not found"))
            }
        case ("POST", let path) where path.hasPrefix("/v1/tasks/") && path.hasSuffix("/monitor"):
            let raw = path.dropFirst("/v1/tasks/".count).dropLast("/monitor".count)
            guard let key = String(raw).removingPercentEncoding, let monitored = body["monitored"] as? Bool else {
                return respond(.error(400, "需要 monitored 布尔值"))
            }
            guard registry.setMonitored(key, monitored) else { return respond(.error(404, "任务不存在")) }
            persist()
            updatePendingTimer()
            audit.record("monitor", ["device": device.id, "task": key, "monitored": String(monitored)])
            respond(.json(200, ["monitored": monitored]))
        default:
            respond(.error(404, "not found"))
        }
    }

    private func pair(_ body: [String: Any]) -> HTTPResponse {
        guard let secret = body["secret"] as? String,
              let platform = (body["platform"] as? String).flatMap(DevicePlatform.init(rawValue:))
        else { return .error(400, "需要 secret 与 platform（ios / android / harmony）") }
        guard let data = try? Data(contentsOf: paths.pairing),
              let ticket = try? GatewayJSON.decoder().decode(PairingTicket.self, from: data),
              ticket.expiresAt.timeIntervalSince(Date()) > 0, ticket.secretHash == Secrets.sha256(secret)
        else { return .error(403, "配对码无效或已过期，请在 Mac 上重新运行 amber-gateway pair") }
        // Single use: burn the ticket before issuing anything.
        try? FileManager.default.removeItem(at: paths.pairing)

        let name = String((body["deviceName"] as? String ?? platform.rawValue).prefix(64))
        let token = Secrets.random(bytes: 32)
        let device = PairedDevice(id: UUID().uuidString.lowercased(), name: name, platform: platform,
                                  tokenHash: Secrets.sha256(token), pairedAt: Date())
        do {
            try devices.update { $0.append(device) }
        } catch {
            return .error(500, "无法保存设备: \(error)")
        }
        audit.record("pair", ["device": device.id, "name": name, "platform": platform.rawValue])
        log("paired device \(device.id) [\(name), \(platform.rawValue)]")
        return .json(200, ["deviceId": device.id, "token": token, "gatewayId": identity.id, "gatewayName": identity.name])
    }

    private func status(for device: PairedDevice, now: Date) -> HTTPResponse {
        let sessions = registry.sessions.values
            .sorted { ($0.isOpen ? 1 : 0, $0.updatedAt.timeIntervalSince1970) > ($1.isOpen ? 1 : 0, $1.updatedAt.timeIntervalSince1970) }
            .prefix(Self.statusSessionLimit)
            .map {
                StatusResponse.Session(key: $0.key, agent: $0.agent, subject: Registry.subject(for: $0), summary: $0.generatedTitle ?? $0.summary, origin: $0.origin,
                                       host: $0.host, state: $0.state, waitReason: $0.waitReason, abnormal: $0.abnormal,
                                       monitored: $0.monitored, updatedAt: $0.updatedAt,
                                       conversationId: $0.remoteConversationId, pendingApproval: Self.pendingApproval($0), sourceRefs: $0.sourceRefs, sourcePaths: $0.sourcePaths)
            }
        let response = StatusResponse(
            gateway: .init(id: identity.id, name: identity.name),
            device: .init(id: device.id, name: device.name, pushRegistered: device.pushToken != nil),
            serverTime: now,
            health: registry.health,
            synaraURL: config.synaraURL,
            soulRevision: Self.readSoulRevision(paths: paths),
            sessions: Array(sessions)
        )
        guard let data = try? GatewayJSON.encoder().encode(response) else { return .error(500, "encode failed") }
        return HTTPResponse(status: 200, body: data)
    }

    private static func readSoulRevision(paths: GatewayPaths) -> Int64 {
        guard let text = try? String(contentsOf: paths.soulRevision, encoding: .utf8) else { return 0 }
        return Int64(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
    }

    private static func dialogueAuditFields(device: PairedDevice, body: [String: Any], workItemId: String? = nil, version: String?) -> [String: String] {
        var fields = ["device": device.id, "version": version == "1" ? "1" : "legacy"]
        // IDs are arbitrary client strings. A digest preserves correlation without logging their contents.
        for (key, value) in [("requestId", body["requestId"] as? String),
                             ("conversationId", body["conversationId"] as? String), ("workItemId", workItemId)] {
            if let value, !value.isEmpty { fields[key + "Hash"] = Secrets.sha256(value) }
        }
        return fields
    }

    private func submitDialogue(_ request: HTTPRequest, device: PairedDevice, action: AmberControl.Action,
                                workItemId: String? = nil, auditEvent: String, features: String?,
                                respond: @escaping (HTTPResponse) -> Void) {
        let version = request.headers["x-amber-dialogue-version"]
        let allowAttachments = action != .dialogueStop && features == "attachments-v1"
        switch prepareDialogueBody(request: request, device: device, allowAttachments: allowAttachments) {
        case .error(let error):
            respond(error)
        case .ok(let rawBody, let auditBody, let attachmentFingerprint):
            // A pre-attachment Amber.app cannot decode these actions and therefore cannot accept a text-only turn.
            let forwardedAction = if attachmentFingerprint == nil { action }
                else if action == .dialogueMessage { AmberControl.Action.dialogueMessageWithAttachments }
                else { AmberControl.Action.dialogueFollowupWithAttachments }
            audit.record(auditEvent, Self.dialogueAuditFields(device: device, body: auditBody, workItemId: workItemId, version: version))
            forwardDialogueToAmber(.init(action: forwardedAction, deviceName: device.name, deviceId: device.id,
                dialogueVersion: version, dialogueFeatures: features, workItemId: workItemId, rawBody: rawBody,
                attachmentFingerprint: attachmentFingerprint), respond: respond)
        }
    }

    private func forwardDialogueToAmber(_ request: AmberControl.Request, respond: @escaping (HTTPResponse) -> Void) {
        var identified = request
        identified.gatewayId = identity.id
        let request = identified
        let socket = paths.amberSocket.path
        let queue = queue
        DispatchQueue.global(qos: .userInitiated).async {
            let maxResponse = request.action == .dialogueEvents ? Int.max : UnixSocketServer.maxMessageSize
            let encoder = GatewayJSON.encoder()
            encoder.outputFormatting.insert(.withoutEscapingSlashes)
            guard let payload = try? encoder.encode(request) else {
                return queue.async { respond(.error(400, "invalid_request")) }
            }
            let limit = request.attachmentFingerprint == nil ? UnixSocketServer.maxMessageSize : AmberControl.maxDialogueRequestBytes
            guard payload.count <= limit else {
                return queue.async { respond(.error(413, "payload_too_large")) }
            }
            let reply = UnixSocketClient.request(payload, to: socket, timeout: AmberControl.timeout, maxResponse: maxResponse)
            queue.async {
                guard let reply, let decoded = try? GatewayJSON.decoder().decode(AmberControl.Response.self, from: reply) else {
                    if FileManager.default.fileExists(atPath: socket) {
                        return respond(.error(503, "未收到 Mac 执行器的完整回执，请按原请求 ID 核对"))
                    }
                    return respond(.error(503, "Amber 未运行：在 Mac 上打开 Amber 后重试"))
                }
                let responseHeaders = decoded.dialogueFeatures.map { ["X-Amber-Dialogue-Features": $0] } ?? [:]
                if request.attachmentFingerprint != nil && decoded.status < 500 && responseHeaders.isEmpty {
                    return respond(.error(400, "attachments_not_supported"))
                }
                if let rawJSON = decoded.rawJSON {
                    return respond(HTTPResponse(status: decoded.status, body: Data(rawJSON.utf8), headers: responseHeaders))
                }
                guard decoded.status < 300 else {
                    return respond(.error(decoded.status, decoded.error ?? "internal_error", headers: responseHeaders))
                }
                respond(.error(500, "empty_response", headers: responseHeaders))
            }
        }
    }

    private func forwardRawJSONToAmber(_ request: AmberControl.Request, respond: @escaping (HTTPResponse) -> Void) {
        let socket = paths.amberSocket.path
        let queue = queue
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = (try? GatewayJSON.encoder().encode(request))
                .flatMap { UnixSocketClient.request($0, to: socket, timeout: AmberControl.timeout) }
            queue.async {
                guard let reply, let decoded = try? GatewayJSON.decoder().decode(AmberControl.Response.self, from: reply) else {
                    return respond(.error(503, "Amber 未运行：在 Mac 上打开 Amber 后重试"))
                }
                if let rawJSON = decoded.rawJSON {
                    return respond(HTTPResponse(status: decoded.status, body: Data(rawJSON.utf8)))
                }
                guard decoded.status < 300 else {
                    if decoded.requiresLocalApproval != nil || decoded.riskLevel != nil || decoded.targetDevice != nil || decoded.targetSummary != nil {
                        var payload: [String: Any] = ["error": decoded.error ?? "操作未完成"]
                        if let code = decoded.code { payload["code"] = code }
                        if let requiresLocalApproval = decoded.requiresLocalApproval { payload["requiresLocalApproval"] = requiresLocalApproval }
                        if let riskLevel = decoded.riskLevel { payload["riskLevel"] = riskLevel }
                        if let targetDevice = decoded.targetDevice { payload["targetDevice"] = targetDevice }
                        if let targetSummary = decoded.targetSummary { payload["targetSummary"] = targetSummary }
                        if let diffPreview = decoded.diffPreview { payload["diffPreview"] = diffPreview }
                        return respond(.json(decoded.status, payload))
                    }
                    return respond(.error(decoded.status, decoded.error ?? "操作未完成"))
                }
                respond(.error(500, "empty_response"))
            }
        }
    }

    private func forwardSoulToAmber(_ request: AmberControl.Request, respond: @escaping (HTTPResponse) -> Void) {
        let socket = paths.amberSocket.path
        let queue = queue
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = (try? GatewayJSON.encoder().encode(request))
                .flatMap { UnixSocketClient.request($0, to: socket, timeout: AmberControl.timeout) }
            queue.async {
                guard let reply, let decoded = try? GatewayJSON.decoder().decode(AmberControl.Response.self, from: reply) else {
                    return respond(.error(503, "Amber 未运行：在 Mac 上打开 Amber 后重试"))
                }
                guard decoded.status < 300 else { return respond(.error(decoded.status, decoded.error ?? "操作未完成")) }
                guard let soul = decoded.soul, let encoded = try? JSONEncoder().encode(soul) else {
                    return respond(.error(500, "无法编码形象人设状态"))
                }
                respond(HTTPResponse(status: decoded.status, body: encoded))
            }
        }
    }

    /// The Amber app owns scheduled tasks; it answers on its own socket while running. Done off the daemon queue
    /// so a slow app never stalls hooks, then the reply is relayed as-is.
    private func forwardToAmber(_ request: AmberControl.Request, respond: @escaping (HTTPResponse) -> Void) {
        let socket = paths.amberSocket.path
        let queue = queue
        DispatchQueue.global(qos: .userInitiated).async {
            let reply = (try? GatewayJSON.encoder().encode(request))
                .flatMap { UnixSocketClient.request($0, to: socket, timeout: AmberControl.timeout) }
            queue.async {
                guard let reply, let decoded = try? GatewayJSON.decoder().decode(AmberControl.Response.self, from: reply) else {
                    return respond(.error(503, "Amber 未运行：在 Mac 上打开 Amber 后重试"))
                }
                guard decoded.status < 300 else {
                    if decoded.requiresLocalApproval != nil || decoded.riskLevel != nil || decoded.targetDevice != nil || decoded.targetSummary != nil {
                        var payload: [String: Any] = ["error": decoded.error ?? "操作未完成"]
                        if let code = decoded.code { payload["code"] = code }
                        if let requiresLocalApproval = decoded.requiresLocalApproval { payload["requiresLocalApproval"] = requiresLocalApproval }
                        if let riskLevel = decoded.riskLevel { payload["riskLevel"] = riskLevel }
                        if let targetDevice = decoded.targetDevice { payload["targetDevice"] = targetDevice }
                        if let targetSummary = decoded.targetSummary { payload["targetSummary"] = targetSummary }
                        if let diffPreview = decoded.diffPreview { payload["diffPreview"] = diffPreview }
                        return respond(.json(decoded.status, payload))
                    }
                    return respond(.error(decoded.status, decoded.error ?? "操作未完成"))
                }
                respond(HTTPResponse(status: decoded.status, body: reply))
            }
        }
    }

    static func pendingApproval(_ rec: SessionRecord) -> StatusResponse.PendingApproval? {
        guard rec.agent == .amber, rec.state == .waiting, rec.waitReason == .permission,
              let id = rec.waitingToolCallId, let tool = rec.waitingTool else { return nil }
        let highRisk = rec.waitingHighRisk ?? true
        return .init(
            toolCallId: id,
            tool: tool,
            detail: rec.waitingDetail,
            highRisk: highRisk,
            summary: rec.waitingTargetSummary,
            targetDeviceName: rec.waitingTargetDevice,
            riskLevel: rec.waitingRiskLevel ?? (highRisk ? "L3" : "L2"),
            targetDevice: rec.waitingTargetDevice,
            targetSummary: rec.waitingTargetSummary,
            diffPreview: rec.waitingDiffPreview,
            requiresLocalApproval: rec.waitingRequiresLocalApproval ?? highRisk,
            conversationId: rec.remoteConversationId, workItemId: rec.workItemId
        )
    }

    private func registerPushToken(_ body: [String: Any], device: PairedDevice) -> HTTPResponse {
        guard let token = body["token"] as? String, !token.isEmpty, token.count <= 4096,
              token.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ":_-.+/=".contains($0)) })
        else { return .error(400, "token 非法") }
        let environment = (body["environment"] as? String).flatMap(PushEnvironment.init(rawValue:))
        if device.platform == .ios, environment == nil {
            return .error(400, "iOS 需要 environment（sandbox / production）")
        }
        do {
            // Re-pairing the same phone leaves an older record holding this token; keep only this one.
            try devices.update { list in
                for i in list.indices where list[i].pushToken == token { list[i].pushToken = nil }
                if let i = list.firstIndex(where: { $0.id == device.id }) {
                    list[i].pushToken = token
                    list[i].pushEnvironment = environment
                }
            }
        } catch {
            return .error(500, "无法保存推送 token: \(error)")
        }
        log("push token registered for \(device.id) (\(device.platform.rawValue)\(environment.map { ", \($0.rawValue)" } ?? ""))")
        return .json(200, [:])
    }

    private func handleDeviceEvents(
        _ request: HTTPRequest,
        device: PairedDevice,
        respond: @escaping (HTTPResponse) -> Void
    ) {
        let params = request.queryParameters
        let sinceSeq: Int64
        if let rawSince = params["sinceSeq"], !rawSince.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = Int64(rawSince), parsed >= 0 else {
                return respond(.error(400, "invalid_sinceSeq"))
            }
            sinceSeq = parsed
        } else {
            sinceSeq = 0
        }

        let waitSeconds: Int
        if let rawWait = params["wait"], !rawWait.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let parsed = Int(rawWait), (0...DeviceEventHub.maxWaitSeconds).contains(parsed) else {
                return respond(.error(400, "invalid_wait"))
            }
            waitSeconds = parsed
        } else {
            waitSeconds = DeviceEventHub.defaultWaitSeconds
        }

        let acceptHeader = (request.headers["accept"] ?? "").lowercased()
        let formatParam = (params["format"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let wantsSSE = acceptHeader.contains("text/event-stream") || formatParam == "sse"

        deviceEventHub.waitForEvents(
            deviceId: device.id,
            platform: device.platform.rawValue,
            sinceSeq: sinceSeq,
            waitSeconds: waitSeconds,
            callbackQueue: queue
        ) { [weak self] response in
            guard let self else { return respond(.error(503, "gateway_unavailable")) }
            do {
                guard try request.bearerToken.flatMap({ try self.devices.device(forToken: $0) })?.id == device.id else {
                    return respond(.error(401, "unauthorized"))
                }
            } catch {
                return respond(.error(500, "device_registry_unavailable"))
            }
            if wantsSSE {
                respond(HTTPResponse(
                    status: 200,
                    body: DeviceEventHub.formatSSE(response),
                    headers: [
                        "Content-Type": "text/event-stream; charset=utf-8",
                        "Cache-Control": "no-cache",
                    ]
                ))
                return
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(response) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data, headers: ["Cache-Control": "no-store"]))
        }
    }

    private func handlePutDeviceCheckpoint(
        _ request: HTTPRequest,
        device: PairedDevice,
        respond: @escaping (HTTPResponse) -> Void
    ) {
        guard request.body.count <= DeviceCheckpointStore.maxHttpBodyBytes else {
            return respond(.error(413, "checkpoint_payload_too_large"))
        }
        guard let putReq = try? JSONDecoder().decode(DeviceSessionCheckpointPutRequest.self, from: request.body) else {
            return respond(.error(400, "invalid_checkpoint_payload"))
        }
        switch checkpointStore.upsert(
            deviceId: device.id,
            deviceName: device.name,
            platform: device.platform.rawValue,
            request: putReq
        ) {
        case .saved(let checkpoint):
            audit.record("device-checkpoint-put", ["device": device.id])
            var eventPayload: [String: JSONValue] = [
                "deviceId": .string(checkpoint.deviceId),
                "summary": .string(String(checkpoint.summary.prefix(240))),
                "updatedAtMs": .int(checkpoint.updatedAtMs),
            ]
            if let title = checkpoint.title { eventPayload["title"] = .string(title) }
            if let status = checkpoint.continuity?.activeTaskStatus { eventPayload["activeTaskStatus"] = .string(status) }
            deviceEventHub.publish(
                type: DeviceEventType.handoffCheckpoint,
                sourceDeviceId: device.id,
                sourceDeviceName: device.name,
                sourcePlatform: device.platform.rawValue,
                entityId: checkpoint.deviceId,
                payload: eventPayload
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(checkpoint) else {
                return respond(.error(500, "encode_failed"))
            }
            respond(HTTPResponse(status: 200, body: data))
        case .invalid(let status, let err):
            respond(.error(status, err))
        }
    }

    func updateDevice(_ id: String, _ change: (inout PairedDevice) -> Void) {
        do {
            try devices.update { list in
                if let i = list.firstIndex(where: { $0.id == id }) { change(&list[i]) }
            }
        } catch {
            log("devices.json write failed: \(error)")
        }
    }
}
