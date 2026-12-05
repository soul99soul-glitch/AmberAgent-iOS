import AppKit
import Foundation
@preconcurrency import GatewayCore

@MainActor extension DesktopCloudSelfStore {
    func refreshRelayInbox(targetSelf: Bool = true) async {
        guard let client, !isRefreshingRelay else { return }
        isRefreshingRelay = true
        defer { if self.client === client { isRefreshingRelay = false } }
        do {
            let response = try await client.listRelayItems(since: 0, targetSelf: targetSelf)
            guard self.client === client else { return }
            relayInboxItems = response.items
            relayError = nil
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            relayError = error.localizedDescription
        }
    }

    func refreshPairedDevicesCapabilities() async {
        guard let client else { return }
        do {
            let list = try await client.fetchDeviceCapabilities()
            guard self.client === client else { return }
            pairedDevicesCapabilities = list
        } catch {
            guard self.client === client else { return }
            _ = forgetIfRevoked(error)
        }
    }

    func sendClipboardToRelay(targetPlatform: String? = nil, targetDeviceId: String? = nil) async {
        guard let client else {
            notice = Notice(text: "请先完成云端配对。", isError: true)
            return
        }
        let text = NSPasteboard.general.string(forType: .string) ?? ""
        guard !text.isEmpty else {
            notice = Notice(text: "当前剪贴板里没有可发送的文本。", isError: true)
            return
        }
        do {
            let meta = try await client.createRelayItem(
                RelayItemCreateRequest(
                    kind: "clipboard",
                    targetDeviceId: targetDeviceId,
                    targetPlatform: targetPlatform,
                    mimeType: "text/plain",
                    text: text,
                    ttlSeconds: RelayStore.defaultTTLSeconds
                )
            )
            guard self.client === client else { return }
            notice = Notice(text: "已发送到跨端接力（\(meta.byteSize) 字节，15 分钟内有效）", isError: false)
            await refreshRelayInbox(targetSelf: false)
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            notice = Notice(text: "跨端接力发送失败：\(error.localizedDescription)", isError: true)
        }
    }

    func receiveRelayItemToClipboard(id: String) async {
        guard let client else { return }
        do {
            let full = try await client.getRelayItem(id: id)
            guard self.client === client else { return }
            if let text = full.text, full.dataBase64 == nil || full.kind == "clipboard" {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                notice = Notice(text: "已复制到这台 Mac 的剪贴板。", isError: false)
            } else if let b64 = full.dataBase64, let data = Data(base64Encoded: b64), data.count <= RelayStore.maxItemBytes {
                let name = full.filename?.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init)
                let filename = name.flatMap { $0 == "." || $0 == ".." || $0.utf8.contains(0) ? nil : $0 } ?? "amber-drop"
                let dir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("AmberDrop", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                let fileURL = dir.appendingPathComponent(filename)
                try data.write(to: fileURL, options: .atomic)
                notice = Notice(text: "已接收文件到临时目录：\(fileURL.lastPathComponent)", isError: false)
            } else {
                throw DesktopCloudError.invalidResponse
            }
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            notice = Notice(text: "接收接力内容失败：\(error.localizedDescription)", isError: true)
        }
    }

    func deleteRelayItem(id: String) async {
        guard let client else { return }
        do {
            _ = try await client.deleteRelayItem(id: id)
            guard self.client === client else { return }
            relayInboxItems.removeAll { $0.id == id }
        } catch {
            guard self.client === client, !forgetIfRevoked(error) else { return }
            relayError = error.localizedDescription
        }
    }

    nonisolated static func delegateTarget(_ arguments: String) -> String? {
        let args = (try? JSONSerialization.jsonObject(with: Data(arguments.utf8))) as? [String: Any]
        return (args?["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    func executeRelayAgentTool(
        name: String,
        argumentsJSON: String,
        conversationId: String? = nil,
        cardInserter: (@MainActor (CrossDeviceCard, String?) async -> Bool)? = nil,
        handoffProvider: (@MainActor (_ targetDeviceId: String?, _ pendingTask: String?) async -> CrossDeviceHandoffCreateRequest?)? = nil,
        delegateExecutor: (@MainActor (_ target: String, _ task: String, _ conversationId: String?) async -> Result<(status: CrossDeviceCard.Status, summary: String, detailText: String, attachments: [CrossDeviceCardAttachment]), Error>)? = nil,
        egressAuthorization: CrossDeviceEgressAuthorization? = nil
    ) async -> String {
        let args = (try? JSONSerialization.jsonObject(with: Data(argumentsJSON.utf8)) as? [String: Any]) ?? [:]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        let resolvedInserter = cardInserter ?? activeCrossDeviceCardInserter
        func encodeResult(_ object: [String: Any]) -> String {
            guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
                  let str = String(data: data, encoding: .utf8) else {
                return #"{"ok":false,"error":"encode_failed"}"#
            }
            return str
        }
        do {
            switch name {
            case CrossDeviceToolNames.deviceList:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前尚未连接 Amber 云端，无法获取设备列表。"])
                }
                let snapshots = try await client.fetchDeviceCapabilities()
                pairedDevicesCapabilities = snapshots
                let entries: [DesktopDeviceListEntryWithSpecs] = snapshots.map { item in
                    DesktopDeviceListEntryWithSpecs(
                        deviceId: item.deviceId,
                        name: item.deviceName,
                        platform: item.platform,
                        online: item.live,
                        lastActiveAt: item.updatedAtMs,
                        capabilities: item.tools,
                        toolSpecs: item.toolSpecs,
                        lanAccel: item.lanAccel
                    )
                }.sorted { lhs, rhs in
                    if lhs.online != rhs.online { return lhs.online && !rhs.online }
                    return lhs.lastActiveAt > rhs.lastActiveAt
                }
                guard let data = try? encoder.encode(entries), let text = String(data: data, encoding: .utf8) else {
                    return "[]"
                }
                return text

            case CrossDeviceToolNames.deviceCall:
                guard let deviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty,
                      let tool = (args["tool"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !tool.isEmpty else {
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "invalid_args", "message": "请选择要调用的设备和能力"]])
                }
                if tool == "mac_run_task",
                   egressAuthorization?.consume(name: name, arguments: argumentsJSON, conversationId: conversationId, target: deviceId, pairingDeviceId: connection?.deviceId) != true {
                    return encodeResult(["ok": false, "status": "pending_confirmation", "error": "egress_authorization_required"])
                }
                let rawArgs = (args["arguments"] as? [String: Any]) ?? [:]
                let jsonArgs = rawArgs.mapValues(CrossDeviceJSONValue.fromAny)
                let orchId = (args["orchestrationId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let orchTitle = (args["orchestrationTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let stepTitle = (args["stepTitle"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "其他设备"

                let stepHandle = await beginLocalOrchestrationStep(
                    conversationId: conversationId,
                    orchestrationId: orchId,
                    orchestrationTitle: orchTitle,
                    stepTitle: stepTitle,
                    targetDeviceId: deviceId,
                    targetDeviceName: targetName,
                    tool: tool
                )

                let result = await invokeRemoteDeviceCall(
                    deviceId: deviceId,
                    tool: tool,
                    arguments: jsonArgs,
                    waitSeconds: 20,
                    conversationId: conversationId
                )
                switch result {
                case .success(let callResponse):
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: callResponse,
                        errorMessage: callResponse.error?.message
                    )
                    let receiver = connection?.deviceId
                    let screenshotClient = activeCloudClient
                    let output = await CrossDeviceScreenRelay.materializeToolScreenshot(
                        callResponse, tool: tool, defaults: defaults, deviceId: receiver,
                        fetch: { id in
                            guard let full = try? await screenshotClient?.getRelayItem(id: id),
                                  full.id == id, full.sourceDeviceId == deviceId,
                                  receiver == nil || full.targetDeviceId == nil || full.targetDeviceId == receiver,
                                  let base64 = full.dataBase64, !Task.isCancelled else { return nil }
                            return (base64, full.mimeType, full.filename)
                        },
                        persist: { Self.persistCrossDeviceMedia(data: $0, mimeType: $1, preferredName: $2) }
                    )
                    guard let data = try? encoder.encode(output), let text = String(data: data, encoding: .utf8) else {
                        return encodeResult(["callId": callResponse.callId, "status": callResponse.status])
                    }
                    return text
                case .failure(DesktopCloudError.notFound):
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: nil,
                        errorMessage: "当前云端版本暂不支持直接调用其他设备"
                    )
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "unsupported", "message": "当前云端版本暂不支持直接调用其他设备"]])
                case .failure:
                    let message = "暂时无法联系目标设备，请重试"
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: nil,
                        errorMessage: message
                    )
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "call_failed", "message": message]])
                }

            case DesktopCrossDevicePhase2ToolNames.deviceScreenRecord:
                return await executeDeviceScreenRecordTool(
                    args: args,
                    conversationId: conversationId,
                    encodeResult: encodeResult
                )

            case CrossDeviceToolNames.deviceScreenSnapshot:
                let requested = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let normalizedDeviceId = (requested?.isEmpty == false) ? requested : nil
                guard let normalizedDeviceId else {
                    return encodeResult(["ok": false, "error": "screen_unavailable", "message": "此设备没有虚拟屏，请指定要查看的设备"])
                }
                let snapResult = await requestRemoteScreenSnapshot(deviceId: normalizedDeviceId)
                switch snapResult {
                case .success(let snap):
                    var output: [String: Any] = [
                        "ok": true, "deviceId": snap.deviceId, "deviceName": snap.deviceName,
                        "mimeType": snap.mimeType, "imageRef": snap.savedPath, "sizeBytes": snap.imageData.count
                    ]
                    if let relayId = snap.relayId {
                        output["relayId"] = relayId
                        output["duplicateScreenshotPreview"] = CrossDeviceInboxCardHistory.recordScreenRelay(
                            relayId, defaults: defaults, deviceId: connection?.deviceId, includesPreview: true
                        )
                    }
                    return encodeResult(output)
                case .failure(DesktopCloudError.notFound):
                    return encodeResult(["ok": false, "error": "unsupported", "message": "当前云端版本暂不支持远程看屏"])
                case .failure(let err):
                    return encodeResult(["ok": false, "error": "screen_failed", "message": err.localizedDescription])
                }

            case CrossDeviceToolNames.deviceSendFile:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前尚未连接 Amber 云端，无法发送文件。"])
                }
                guard let deviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !deviceId.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "缺少目标设备 deviceId"])
                }
                let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let attachmentId = (args["attachmentId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fileData: Data
                let fileName: String
                let mimeType: String
                let localPath: String?
                if let path, !path.isEmpty {
                    let expanded = (path as NSString).expandingTildeInPath
                    let url = URL(fileURLWithPath: expanded)
                    let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value ?? 0
                    guard fileSize > 0 else {
                        return encodeResult(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    let resolvedFileName = url.lastPathComponent
                    let resolvedMimeType = Self.mimeTypeForFilename(resolvedFileName)
                    // §3.3: Try LAN direct acceleration first (especially for > 8 MiB files); fallback to cloud for <= 8 MiB.
                    if let lanTicketId = await tryLanUploadFile(
                        fileURL: url,
                        targetDeviceId: deviceId,
                        filename: resolvedFileName,
                        mimeType: resolvedMimeType,
                        sizeBytes: fileSize
                    ) {
                        let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"
                        let card = CrossDeviceCard(
                            kind: .file,
                            cardId: "file:lan:\(lanTicketId)",
                            sourceDeviceId: deviceId,
                            sourceDeviceName: targetName,
                            title: resolvedFileName,
                            status: .done,
                            createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                            payload: CrossDeviceCardPayload(
                                name: resolvedFileName,
                                mimeType: resolvedMimeType,
                                sizeBytes: fileSize,
                                localPath: expanded
                            )
                        )
                        _ = await resolvedInserter?(card, conversationId)
                        return encodeResult(["ok": true, "lanTicketId": lanTicketId, "transport": "lan"])
                    }
                    guard fileSize <= Int64(RelayStore.maxItemBytes) else {
                        return encodeResult(["ok": false, "error": "file_too_large", "message": "文件超过 8 MB，请在与目标设备处于同一局域网时重试"])
                    }
                    guard let loaded = try? Data(contentsOf: url), !loaded.isEmpty else {
                        return encodeResult(["ok": false, "error": "file_not_found", "message": "找不到要发送的文件：\(url.lastPathComponent)"])
                    }
                    fileData = loaded
                    fileName = resolvedFileName
                    mimeType = resolvedMimeType
                    localPath = expanded
                } else if let attachmentId, !attachmentId.isEmpty {
                    let existing = try await client.getRelayItem(id: attachmentId)
                    guard let b64 = existing.dataBase64, let loaded = Data(base64Encoded: b64), !loaded.isEmpty else {
                        return encodeResult(["ok": false, "error": "attachment_not_found", "message": "找不到对应附件"])
                    }
                    fileData = loaded
                    fileName = existing.filename ?? "attachment"
                    mimeType = existing.mimeType
                    localPath = Self.persistCrossDeviceMedia(data: loaded, mimeType: mimeType, preferredName: fileName)
                } else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "请提供 path 或 attachmentId"])
                }
                let kind = mimeType.lowercased().hasPrefix("image/") ? "image" : "file"
                let meta = try await client.createRelayItem(
                    RelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: deviceId,
                        mimeType: mimeType,
                        filename: fileName,
                        dataBase64: fileData.base64EncodedString(),
                        ttlSeconds: RelayStore.defaultTTLSeconds
                    )
                )
                let targetName = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId })?.deviceName ?? "目标设备"
                let card = CrossDeviceCard(
                    kind: .file,
                    cardId: "file:out:\(meta.id)",
                    sourceDeviceId: deviceId,
                    sourceDeviceName: targetName,
                    title: fileName,
                    status: .done,
                    createdAt: meta.createdAtMs,
                    payload: CrossDeviceCardPayload(
                        name: fileName,
                        mimeType: mimeType,
                        sizeBytes: Int64(fileData.count),
                        relayId: meta.id,
                        localPath: localPath
                    )
                )
                _ = await resolvedInserter?(card, conversationId)
                return encodeResult(["relayId": meta.id])

            case CrossDeviceToolNames.handoffToDevice:
                let rawKind = (args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let handoffKind: DesktopHandoffKind = rawKind == DesktopHandoffKind.returnResult.rawValue ? .returnResult : .continue
                var rawDeviceId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                var targetConversationId: String? = nil
                // H-01: `return_result` MUST bind strictly to the stored origin pointer (device & conversation);
                // never allow model arguments to redirect or forge the return destination.
                if handoffKind == .returnResult {
                    guard let convHex = conversationId,
                          let convUUID = UUID(uuidString: convHex),
                          let pointer = DesktopHandoffSourcePointer.pointer(for: convUUID, defaults: defaults),
                          !pointer.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        return encodeResult(["ok": false, "error": "missing_origin", "message": "找不到接力来源，无法把结果带回原设备"])
                    }
                    rawDeviceId = pointer.sourceDeviceId.trimmingCharacters(in: .whitespacesAndNewlines)
                    let originConv = pointer.sourceConversationId.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !originConv.isEmpty else {
                        return encodeResult(["ok": false, "error": "missing_origin", "message": "找不到接力来源对话"])
                    }
                    targetConversationId = originConv
                } else if rawDeviceId?.isEmpty != false {
                    let otherOnline = pairedDevicesCapabilities.filter { $0.live && $0.deviceId != connection?.deviceId }
                    if otherOnline.count == 1 {
                        rawDeviceId = otherOnline[0].deviceId
                    } else if otherOnline.count > 1 {
                        return encodeResult(["ok": false, "error": "target_required", "message": "请选择一台设备接力"])
                    }
                }
                let targetDeviceId = (rawDeviceId?.isEmpty == false) ? rawDeviceId : nil
                let resolvedTargetConvId = (targetConversationId?.isEmpty == false) ? targetConversationId : nil
                let rawPending = (args["pendingTask"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let pendingTask = (rawPending?.isEmpty == false) ? rawPending : nil
                // H-01: Require explicit host authorization bound to this conversation, scope, and target
                // BEFORE reading local conversation history or uploading any attachments.
                guard egressAuthorization?.consume(name: name, arguments: argumentsJSON, conversationId: conversationId,
                    target: targetDeviceId, targetConversationId: resolvedTargetConvId, pairingDeviceId: connection?.deviceId) == true else {
                    return encodeResult([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标设备与发送范围后，才能发送本机对话内容。"
                    ])
                }
                let baseRequest = if let handoffProvider {
                    await handoffProvider(targetDeviceId, pendingTask)
                } else {
                    await activeConversationFullHandoffProvider?(targetDeviceId, pendingTask, conversationId, handoffKind)
                }
                guard let baseRequest else {
                    return encodeResult(["ok": false, "error": "handoff_failed", "message": "暂时无法准备对话接力内容，请重试"])
                }
                let continuity = activeConversationContinuityProvider?(conversationId, pendingTask)
                let phase2Req = DesktopPhase2HandoffCreateRequest(
                    from: baseRequest,
                    kind: handoffKind,
                    targetConversationId: resolvedTargetConvId,
                    continuity: continuity
                )
                guard let created = await createPhase2ConversationHandoff(phase2Req) else {
                    return encodeResult(["ok": false, "error": "handoff_failed", "message": "暂时无法发起对话接力，请确认已连接 Amber 云端"])
                }
                return encodeResult(["handoffId": created.id, "kind": handoffKind.rawValue])

            case CrossDeviceToolNames.delegateTo:
                guard let rawTarget = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      rawTarget == "mac" || rawTarget == "cloud",
                      let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !task.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "请提供 target（mac 或 cloud）和 task"])
                }
                let targetLabel = rawTarget == "mac" ? "Mac" : "云端"
                guard let conversationId, !conversationId.isEmpty else {
                    return encodeResult(["ok": false, "error": "missing_conversation", "message": "请先打开一个对话再委派任务"])
                }
                // H-01: Require explicit host authorization bound to this conversation and target
                // BEFORE emitting delegation text.
                guard rawTarget == "mac" || egressAuthorization?.consume(name: name, arguments: argumentsJSON,
                    conversationId: conversationId, target: connection?.gatewayId, pairingDeviceId: connection?.deviceId) == true else {
                    return encodeResult([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标端与任务内容后，才能委派到远端执行。"
                    ])
                }
                let requestId = UUID().uuidString.lowercased()
                let execOutcome: Result<(status: CrossDeviceCard.Status, summary: String, detailText: String, attachments: [CrossDeviceCardAttachment]), Error>
                if let delegateExecutor {
                    execOutcome = await delegateExecutor(rawTarget, task, conversationId)
                } else {
                    execOutcome = await submitDelegatedTask(target: rawTarget, task: task,
                        conversationId: conversationId, requestId: requestId)
                }
                switch execOutcome {
                case .success(let outcome):
                    return encodeResult([
                        "ok": outcome.status != .failed,
                        "target": rawTarget,
                        "status": outcome.status.rawValue,
                        "summary": outcome.summary,
                        "detailText": outcome.detailText,
                        "workItemId": ""
                    ])
                case .failure(let err):
                    return encodeResult(["ok": false, "error": "delegate_failed", "message": err.localizedDescription])
                }

            case CrossDeviceToolNames.relaySendToDevice:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前未配对云端，无法使用跨端快传。"])
                }
                if let path = (args["path"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !path.isEmpty,
                   let targetId = (args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String),
                   !targetId.isEmpty {
                    let aliased = encodeResult(["deviceId": targetId, "path": path])
                    return await executeRelayAgentTool(
                        name: CrossDeviceToolNames.deviceSendFile,
                        argumentsJSON: aliased,
                        conversationId: conversationId,
                        cardInserter: resolvedInserter
                    )
                }
                let kind = ((args["kind"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()).flatMap { $0.isEmpty ? nil : $0 } ?? "clipboard"
                let mimeType = ((args["mimeType"] as? String) ?? (args["mime_type"] as? String))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "text/plain"
                let text = args["text"] as? String
                let dataBase64 = (args["dataBase64"] as? String) ?? (args["data_base_64"] as? String) ?? (args["data_base64"] as? String)
                let targetDeviceId = (args["deviceId"] as? String) ?? (args["targetDeviceId"] as? String) ?? (args["target_device_id"] as? String)
                let targetPlatform = (args["targetPlatform"] as? String) ?? (args["target_platform"] as? String)
                let filename = args["filename"] as? String
                let ttlSeconds = (args["ttlSeconds"] as? Int) ?? (args["ttl_seconds"] as? Int)
                let meta = try await client.createRelayItem(
                    RelayItemCreateRequest(
                        kind: kind,
                        targetDeviceId: targetDeviceId,
                        targetPlatform: targetPlatform,
                        mimeType: mimeType,
                        filename: filename,
                        text: text,
                        dataBase64: dataBase64,
                        ttlSeconds: ttlSeconds
                    )
                )
                let metaData = try encoder.encode(meta)
                let metaObj = (try? JSONSerialization.jsonObject(with: metaData)) ?? [:]
                return encodeResult(["ok": true, "relayId": meta.id, "item": metaObj])

            case CrossDeviceToolNames.relayListInbox:
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前未配对云端，无法查看收件箱。"])
                }
                let since = (args["since"] as? NSNumber)?.int64Value ?? 0
                let targetSelf = (args["targetSelf"] as? Bool) ?? (args["target_self"] as? Bool) ?? true
                let list = try await client.listRelayItems(since: since, targetSelf: targetSelf)
                let listData = try encoder.encode(list)
                let listObj = (try? JSONSerialization.jsonObject(with: listData)) ?? [:]
                return encodeResult(["ok": true, "inbox": listObj])

            case CrossDeviceToolNames.relayReceiveItem:
                // §3: NEVER put raw dataBase64 into model context! Persist locally and insert a crossDeviceCard.
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前未配对云端，无法接收内容。"])
                }
                guard let id = (args["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "缺少接力条目 id"])
                }
                let full = try await client.getRelayItem(id: id)
                if (args["copyToClipboard"] as? Bool) == true, let text = full.text, !text.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(text, forType: .string)
                }
                let isImage = full.kind == "image" || full.mimeType.lowercased().hasPrefix("image/")
                let receivingDevice = connection?.deviceId
                let history = receivingDevice.map {
                    CrossDeviceInboxCardHistory.load(defaults: defaults, deviceId: $0, now: Int64(Date().timeIntervalSince1970 * 1_000))
                } ?? [:]
                let isCapture = CrossDeviceScreenRelay.isCapture(id: full.id, mimeType: full.mimeType, filename: full.filename,
                                                                 textPreview: full.textPreview, history: history)
                var savedLocalPath: String? = nil
                var duplicatePreview = false
                let binary = full.dataBase64.flatMap { Data(base64Encoded: $0) }
                    ?? (full.kind == "file" ? full.text.map { Data($0.utf8) } : nil)
                if let decoded = binary, !decoded.isEmpty {
                    let preferredName = full.filename ?? (isImage ? "relay-image-\(full.id.prefix(8))" : "relay-file-\(full.id.prefix(8))")
                    savedLocalPath = Self.persistCrossDeviceMedia(data: decoded, mimeType: full.mimeType, preferredName: preferredName)
                    if isCapture {
                        duplicatePreview = CrossDeviceInboxCardHistory.recordScreenRelay(
                            full.id, defaults: defaults, deviceId: receivingDevice, expiresAt: full.expiresAtMs,
                            includesPreview: isImage && savedLocalPath?.isEmpty == false
                        )
                    } else if let resolvedInserter {
                        let card = CrossDeviceCard(
                            kind: .file,
                            cardId: "file:in:\(full.id)",
                            sourceDeviceId: full.sourceDeviceId,
                            sourceDeviceName: full.sourceDeviceName,
                            title: full.filename ?? "跨设备文件",
                            status: .done,
                            createdAt: full.createdAtMs,
                            payload: CrossDeviceCardPayload(
                                name: full.filename ?? "未命名文件",
                                mimeType: full.mimeType,
                                sizeBytes: full.byteSize,
                                relayId: full.id,
                                localPath: savedLocalPath
                            )
                        )
                        if await resolvedInserter(card, conversationId) {
                            CrossDeviceInboxCardHistory.recordRelayCard(
                                full.id, defaults: defaults, deviceId: receivingDevice, expiresAt: full.expiresAtMs
                            )
                        }
                    }
                }
                if full.kind == "file", !isImage {
                    return encodeResult(["ok": true, "item": [
                        "filename": full.filename ?? "未命名文件",
                        "summary": full.textPreview ?? "原始文件已保存到对话卡片"
                    ]])
                }
                var safeItem: [String: Any] = [
                    "id": full.id,
                    "kind": full.kind,
                    "sourceDeviceId": full.sourceDeviceId,
                    "sourceDeviceName": full.sourceDeviceName,
                    "sourcePlatform": full.sourcePlatform,
                    "mimeType": full.mimeType,
                    "byteSize": full.byteSize,
                    "createdAtMs": full.createdAtMs
                ]
                if let filename = full.filename { safeItem["filename"] = filename }
                if isCapture {
                    safeItem["processScreenshot"] = true
                    safeItem["duplicateScreenshotPreview"] = duplicatePreview
                }
                if let textPreview = full.textPreview { safeItem["summary"] = textPreview }
                if let text = full.text, !text.isEmpty, full.kind == "clipboard" || full.dataBase64 == nil {
                    safeItem["text"] = String(text.prefix(8_000))
                }
                if let savedLocalPath {
                    safeItem["localPath"] = savedLocalPath
                    if isImage { safeItem["imageRef"] = savedLocalPath }
                }
                return encodeResult(["ok": true, "item": safeItem])

            default:
                return encodeResult(["ok": false, "error": "unsupported_tool"])
            }
        } catch {
            return encodeResult(["ok": false, "error": "cross_device_failed", "message": error.localizedDescription])
        }
    }

    private struct PendingDelegation: Codable {
        var requestId: String
        var conversationId: String
        var target: String
        var title: String
        var workItemIds: [String]
        var cursor: Int64 = 0
    }

    private var pendingDelegationsKey: String {
        "crossDevice.desktopDelegations.\(connection?.deviceId ?? "local")"
    }

    private func pendingDelegations(key: String) -> [String: PendingDelegation] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: PendingDelegation].self, from: $0) } ?? [:]
    }

    private func storeDelegation(_ value: PendingDelegation?, requestId: String, key: String) {
        var pending = pendingDelegations(key: key)
        pending[requestId] = value
        defaults.set(try? JSONEncoder().encode(pending), forKey: key)
    }

    private func submitDelegatedTask(target: String, task: String, conversationId: String, requestId: String)
        async -> Result<(status: CrossDeviceCard.Status, summary: String, detailText: String, attachments: [CrossDeviceCardAttachment]), Error> {
        let key = pendingDelegationsKey
        do {
            let workItemIds: [String]
            if target == "mac" {
                guard let localDialogueCoordinator else {
                    throw DesktopCloudError.server("Mac 执行服务暂不可用，请重试")
                }
                let (_, receipt) = try localDialogueCoordinator.submit(deviceId: "local", requestId: requestId,
                    text: task, kind: "message", conversationId: requestId)
                workItemIds = receipt.workItemIds
            } else {
                guard let client = activeCloudClient else {
                    throw DesktopCloudError.server("请先连接 Amber 云端")
                }
                let receipt = try await client.submitDialogue(.init(requestId: requestId, conversationId: requestId,
                    text: task, replyTo: nil))
                workItemIds = receipt.workItemIds ?? []
            }
            storeDelegation(.init(requestId: requestId, conversationId: conversationId, target: target,
                title: String(task.prefix(60)), workItemIds: workItemIds), requestId: requestId, key: key)
            let label = target == "mac" ? "Mac" : "云端"
            return .success((.running, "已交给\(label)执行，结果会回到这条对话。", task, []))
        } catch {
            return .failure(error)
        }
    }

    func pollDelegatedResults() async {
        guard !delegatedResultsPollInFlight,
              activeRemoteAssistantMessageInserter != nil || activeCrossDeviceCardInserter != nil else { return }
        delegatedResultsPollInFlight = true
        defer { delegatedResultsPollInFlight = false }
        let key = pendingDelegationsKey
        for var pending in pendingDelegations(key: key).values {
            let label = pending.target == "mac" ? "Mac" : "云端"
            let detail: String
            let outcome: String?
            let attachments: [CrossDeviceCardAttachment]
            if pending.target == "mac" {
                guard let coordinator = localDialogueCoordinator, let workItemId = pending.workItemIds.first,
                      let event = coordinator.terminalResult(workItemId: workItemId) else { continue }
                detail = event.text
                outcome = event.outcome
                attachments = (event.attachments ?? []).map {
                    .init(name: $0.filename ?? "附件", mimeType: $0.mimeType, sizeBytes: $0.byteSize, relayId: $0.relayId)
                }
            } else {
                guard let client = activeCloudClient,
                      let (page, _) = try? await client.dialoguePage(conversationID: pending.requestId, after: pending.cursor),
                      activeCloudClient === client, !Task.isCancelled else { continue }
                guard let event = page.items.last(where: { event in
                    let matches = event.causedByRequestId == pending.requestId
                        || (event.workItemId.map { pending.workItemIds.contains($0) } == true)
                    return matches && (event.kind == "task_result"
                        || (event.kind == "assistant_reply" && event.workItemId == nil && !event.id.hasPrefix("ack:")))
                }) else {
                    pending.cursor = max(pending.cursor, page.nextCursor)
                    storeDelegation(pending, requestId: pending.requestId, key: key)
                    continue
                }
                detail = event.text
                outcome = event.outcome
                attachments = (event.attachments ?? []).map {
                    .init(name: $0.filename ?? "附件", mimeType: $0.mimeType, sizeBytes: $0.byteSize, relayId: $0.relayId)
                }
            }
            let resultID = "result:\(pending.target):\(pending.requestId)"
            let inserted: Bool
            if let messageInserter = activeRemoteAssistantMessageInserter {
                var images: [DesktopMessageImage] = []
                var fileLines: [String] = []
                for att in attachments {
                    var resolvedPath = att.localPath
                    if (resolvedPath?.isEmpty ?? true), let relayId = att.relayId, !relayId.isEmpty,
                       let client = activeCloudClient,
                       let item = try? await client.getRelayItem(id: relayId) {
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
                    } else {
                        fileLines.append("📎 \(att.name)")
                    }
                }
                var body = DesktopToolHumanDetailFormatter.remoteAssistantBody(detail, toolName: CrossDeviceToolNames.delegateTo)
                if body.isEmpty {
                    body = outcome == nil || outcome == "completed"
                        ? (images.isEmpty && fileLines.isEmpty ? "已在\(label)完成处理。" : "已在\(label)完成处理，附带结果如下。")
                        : "在\(label)执行未能完成。"
                }
                if !fileLines.isEmpty {
                    body += "\n\n" + fileLines.joined(separator: "\n")
                }
                inserted = await messageInserter(resultID, label, body, images, pending.conversationId)
            } else if let inserter = activeCrossDeviceCardInserter {
                let summary = detail.isEmpty ? (attachments.isEmpty ? "执行已结束" : "已返回附件") : String(detail.prefix(160))
                let card = CrossDeviceCard(kind: .result, cardId: resultID,
                    sourceDeviceId: pending.target, sourceDeviceName: label, title: pending.title,
                    status: outcome == nil || outcome == "completed" ? .done : .failed,
                    createdAt: Int64(Date().timeIntervalSince1970 * 1_000),
                    payload: .init(targetLabel: label, summary: summary, detailText: detail,
                        attachments: attachments.isEmpty ? nil : attachments))
                inserted = await inserter(card, pending.conversationId)
            } else {
                inserted = false
            }
            if inserted {
                storeDelegation(nil, requestId: pending.requestId, key: key)
            }
        }
    }

    private static func mimeTypeForFilename(_ filename: String) -> String {
        let ext = (filename as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": return "application/pdf"
        case "docx": return "application/vnd.openxmlformats-officedocument.wordprocessingml.document"
        case "doc": return "application/msword"
        case "pptx": return "application/vnd.openxmlformats-officedocument.presentationml.presentation"
        case "xlsx": return "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "webp": return "image/webp"
        case "mp4": return "video/mp4"
        case "mov": return "video/quicktime"
        case "txt", "md": return "text/plain"
        case "json": return "application/json"
        default: return "application/octet-stream"
        }
    }
}
