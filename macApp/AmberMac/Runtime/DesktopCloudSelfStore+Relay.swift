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

    struct DeviceRenameResult: Equatable {
        var ok: Bool
        var deviceId: String
        var name: String?
        var errorMessage: String?
    }

    func refreshPairedDevicesCapabilities() async {
        guard let client, !fetchingRoster else { return }
        let revision = rosterRevision
        fetchingRoster = true
        defer { if self.client === client, revision == rosterRevision { fetchingRoster = false } }
        let previous = deviceListState
        if previous != .loaded { deviceListState = .loading }
        do {
            let list = try await client.fetchDeviceCapabilities(fullRoster: true, negotiate: collabEnabled)
            guard self.client === client, revision == rosterRevision else { return }
            if pairedDevicesCapabilities != list { pairedDevicesCapabilities = list }
            deviceListState = .loaded
        } catch {
            guard self.client === client, revision == rosterRevision, !forgetIfRevoked(error) else { return }
            deviceListState = Task.isCancelled ? previous : .failed
        }
    }

    func authorizesBlockRequester(_ call: DesktopDeviceCallItem) async -> Bool {
        guard deviceToolConsent.macRunTask, let client, let connection, !Task.isCancelled else { return false }
        // Ordinary gateway calls rely on authenticated mailbox delivery. Peer redelivery
        // additionally identifies the requester, so recheck pairing against the active gateway.
        guard let peer = call.requesterDeviceId else { return true }
        guard !peer.isEmpty, peer != connection.deviceId,
              let peers = try? await client.fetchDeviceCapabilities(negotiate: collabEnabled) else { return false }
        return self.client === client && deviceToolConsent.macRunTask && !Task.isCancelled
            && peers.contains(where: { $0.deviceId == peer })
    }

    /// Invalidate in-flight roster reads before they can restore a removed peer.
    func discardRemovedPeer(_ deviceId: String) {
        rosterRevision &+= 1
        fetchingRoster = false
        pairedDevicesCapabilities.removeAll { $0.deviceId == deviceId }
    }

    func removeDevice(deviceId: String) async {
        guard let client, let connection, removingDeviceID == nil else { return }
        guard deviceId != connection.deviceId else {
            notice = Notice(text: "移除本机请使用「断开连接」。", isError: true)
            return
        }
        removingDeviceID = deviceId
        defer { if self.client === client { removingDeviceID = nil } }
        do {
            try await client.removeDevice(deviceId: deviceId)
            guard self.client === client else { return }
            discardRemovedPeer(deviceId)
            notice = nil
            await refreshPairedDevicesCapabilities()
        } catch {
            guard self.client === client, !forgetIfRevoked(error), !Task.isCancelled else { return }
            let message: String
            if case DesktopCloudError.server(let text) = error { message = text }
            else { message = "移除设备失败，请重试。" }
            notice = Notice(text: message, isError: true)
        }
    }

    @discardableResult
    func renameDevice(deviceId: String, name: String) async -> DeviceRenameResult {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= DesktopCloudClient.maxDeviceNameLength else {
            return DeviceRenameResult(
                ok: false,
                deviceId: deviceId,
                name: nil,
                errorMessage: "设备名称需为 1 到 64 个字符"
            )
        }
        guard let client else {
            return DeviceRenameResult(
                ok: false,
                deviceId: deviceId,
                name: nil,
                errorMessage: "请先连接 Amber 云端后再重命名设备"
            )
        }
        do {
            let response = try await client.renameDevice(deviceId: deviceId, name: trimmed)
            guard self.client === client else {
                return DeviceRenameResult(
                    ok: false,
                    deviceId: deviceId,
                    name: nil,
                    errorMessage: "云端连接已切换，请重试"
                )
            }
            let sanitized = response.name.trimmingCharacters(in: .whitespacesAndNewlines)
            let effectiveName = sanitized.isEmpty ? trimmed : sanitized
            if let idx = pairedDevicesCapabilities.firstIndex(where: { $0.deviceId == deviceId }) {
                var updated = pairedDevicesCapabilities
                updated[idx].deviceName = effectiveName
                if updated != pairedDevicesCapabilities {
                    pairedDevicesCapabilities = updated
                }
            }
            await refreshPairedDevicesCapabilities()
            return DeviceRenameResult(ok: true, deviceId: deviceId, name: effectiveName, errorMessage: nil)
        } catch {
            guard self.client === client else {
                return DeviceRenameResult(
                    ok: false,
                    deviceId: deviceId,
                    name: nil,
                    errorMessage: "云端连接已切换，请重试"
                )
            }
            let revoked = forgetIfRevoked(error)
            let message = Self.userFacingRenameDeviceErrorMessage(for: error, revoked: revoked)
            return DeviceRenameResult(ok: false, deviceId: deviceId, name: nil, errorMessage: message)
        }
    }

    static func userFacingRenameDeviceErrorMessage(for error: Error, revoked: Bool = false) -> String {
        if revoked {
            return "当前设备登录状态已失效，请重新配对后再试"
        }
        if let cloudError = error as? DesktopCloudError {
            switch cloudError {
            case .unauthorized:
                return "当前设备登录状态已失效，请重新配对后再试"
            case .notFound, .taskNotFound:
                return "未找到该设备或当前云端暂不支持重命名"
            case .unreachable:
                return "暂时无法连接 Amber 云端，请检查网络后重试"
            case .certificateMismatch, .importKeyChanged:
                return "云端连接验证异常，请重新配对后再试"
            case .remoteHighRiskApprovalSuspended:
                return "暂无权限修改该设备名称"
            case .conflict, .envelopeExpired, .server, .invalidResponse:
                return "重命名设备失败，请稍后重试"
            }
        }
        return "重命名设备失败，请稍后重试"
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
                let revision = rosterRevision
                let snapshots = try await client.fetchDeviceCapabilities(fullRoster: true, negotiate: collabEnabled)
                guard self.client === client, revision == rosterRevision else {
                    return encodeResult(["ok": false, "error": "connection_changed", "message": "云端连接已变更，请重新获取设备列表。"])
                }
                pairedDevicesCapabilities = snapshots
                let entries: [DesktopDeviceListEntryWithSpecs] = snapshots.map { item in
                    DesktopDeviceListEntryWithSpecs(
                        deviceId: item.deviceId,
                        name: item.deviceName,
                        platform: item.platform,
                        online: item.live,
                        pushReachable: item.pushReachable,
                        lastActiveAt: item.updatedAtMs,
                        capabilities: item.tools,
                        toolSpecs: item.toolSpecs,
                        lanAccel: item.lanAccel
                    )
                }.sorted { lhs, rhs in
                    if lhs.presenceRank != rhs.presenceRank { return lhs.presenceRank < rhs.presenceRank }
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
                // Only watch_video owns this query. Do not start a card or register a pending receipt.
                if tool == "video.watch" {
                    return encodeResult(["ok": false, "callId": "", "status": "failed", "result": NSNull(),
                        "error": ["code": "use_watch_video", "message": "请直接使用 watch_video 查看视频。"]])
                }
                if tool == "mac_run_task" || tool == "block_run",
                   egressAuthorization?.consume(name: name, arguments: argumentsJSON, conversationId: conversationId, target: deviceId, pairingDeviceId: connection?.deviceId) != true {
                    return encodeResult(["ok": false, "status": tool == "block_run" ? "denied" : "pending_confirmation", "error": "egress_authorization_required"])
                }
                var rawArgs = (args["arguments"] as? [String: Any]) ?? [:]
                let authorizedClient = activeCloudClient
                if tool == "block_run" {
                    guard DesktopRemoteBlockRequest(rawArgs) != nil else {
                        return encodeResult(["ok": false, "status": "failed", "error": "invalid_args"])
                    }
                    let depth = DesktopBlockStack.frames.count + 1
                    guard depth <= DesktopBlockStack.maxDepth else {
                        return encodeResult(["ok": false, "status": "denied", "error": "depth_exceeded"])
                    }
                    rawArgs["depth"] = depth
                    guard authorizedClient != nil, let connection, deviceId != connection.deviceId,
                          let target = pairedDevicesCapabilities.first(where: { $0.deviceId == deviceId }),
                          target.tools.contains(tool), target.consent[tool] != false else {
                        return encodeResult(["ok": false, "status": "denied", "error": "block_unavailable"])
                    }
                }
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

                if tool == "block_run", Task.isCancelled || authorizedClient !== activeCloudClient {
                    await finishLocalOrchestrationStep(handle: stepHandle, response: nil, errorMessage: "任务已取消或配对已变更")
                    return encodeResult(["ok": false, "status": "denied", "error": "authorization_expired"])
                }
                let result = await invokeRemoteDeviceCall(
                    deviceId: deviceId,
                    tool: tool,
                    arguments: jsonArgs,
                    waitSeconds: 20,
                    conversationId: conversationId,
                    step: stepHandle
                )
                switch result {
                case .success(let callResponse):
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: callResponse,
                        errorMessage: callResponse.error?.message
                    )
                    if tool == "block_run", !["completed", "ok"].contains(callResponse.status) {
                        let code = callResponse.error?.code ?? callResponse.status
                        let status = DesktopBlockFailure.failureStatus(for: code)
                            ?? DesktopBlockFailure.failureStatus(for: callResponse.status) ?? "failed"
                        return encodeResult(["ok": false, "callId": callResponse.callId, "status": status,
                            "error": ["code": code, "message": callResponse.error?.message ?? "等待设备回执，请勿重复执行"]])
                    }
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
                    if tool == "block_run" { return encodeResult(["ok": false, "status": "failed", "error": "unsupported"]) }
                    return encodeResult(["callId": "", "status": "failed", "result": NSNull(), "error": ["code": "unsupported", "message": "当前云端版本暂不支持直接调用其他设备"]])
                case .failure:
                    let message = tool == "block_run" ? "无法确认设备执行结果，请勿重复执行" : "暂时无法联系目标设备，请重试"
                    await finishLocalOrchestrationStep(
                        handle: stepHandle,
                        response: nil,
                        errorMessage: message
                    )
                    if tool == "block_run" {
                        return encodeResult(["ok": false, "status": "outcome_unknown", "error": "call_failed", "message": message])
                    }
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

            case DesktopCrossDevicePhase2ToolNames.sendToDevice:
                guard let message = (args["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !message.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "请提供要发给目标设备的明确消息内容（message）。"])
                }
                guard let client else {
                    return encodeResult(["ok": false, "error": "cloud_not_paired", "message": "当前尚未连接 Amber 云端，无法给其他设备发消息。"])
                }
                if pairedDevicesCapabilities.isEmpty {
                    await refreshPairedDevicesCapabilities()
                }
                let selfId = connection?.deviceId
                let otherPaired = pairedDevicesCapabilities.filter { $0.deviceId != selfId }
                let deviceEntries: [[String: Any]] = otherPaired.map { dev in
                    [
                        "deviceId": dev.deviceId,
                        "deviceName": dev.deviceName,
                        "platform": dev.platform,
                        "live": dev.live,
                    ]
                }
                let explicitId = (args["deviceId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let targetDevice: DesktopCloudClient.PairedDeviceCapabilitiesSnapshot
                if let explicitId, !explicitId.isEmpty {
                    guard let matched = otherPaired.first(where: { $0.deviceId == explicitId }) else {
                        return encodeResult([
                            "ok": false,
                            "error": "unknown_device",
                            "message": "找不到指定的已配对设备，请从下方列表中选择精确的 deviceId 后重试。",
                            "devices": deviceEntries
                        ])
                    }
                    targetDevice = matched
                } else if otherPaired.count == 1 {
                    targetDevice = otherPaired[0]
                } else if otherPaired.isEmpty {
                    return encodeResult([
                        "ok": false,
                        "error": "no_paired_devices",
                        "message": "当前账号下还没有其他已配对的设备。",
                        "devices": []
                    ])
                } else {
                    return encodeResult([
                        "ok": false,
                        "error": "target_required",
                        "message": "当前配对了多台设备，请从下方列表中选择精确的 deviceId 后重试。",
                        "devices": deviceEntries
                    ])
                }
                guard let conversationId = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !conversationId.isEmpty else {
                    return encodeResult(["ok": false, "error": "missing_conversation", "message": "请先打开一个对话再给其他设备发消息。"])
                }
                // H-01: Require explicit host authorization bound to this conversation and target device
                // BEFORE reading any conversation history, uploading attachments, or posting to cloud.
                guard egressAuthorization?.consume(
                    name: name,
                    arguments: argumentsJSON,
                    conversationId: conversationId,
                    target: targetDevice.deviceId,
                    pairingDeviceId: selfId
                ) == true else {
                    return encodeResult([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标设备与发送内容后，才能发送给其他设备。"
                    ])
                }
                let includeContext = (args["includeContext"] as? Bool) ?? false
                let roundtripId = "rt_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased())"
                let rawAttachmentIDs = ((args["attachmentIds"] as? [String]) ?? [])
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                var uploadedAttachments: [CrossDeviceHandoffAttachment] = []
                for ref in rawAttachmentIDs.prefix(4) {
                    let expanded = (ref as NSString).expandingTildeInPath
                    if FileManager.default.fileExists(atPath: expanded) {
                        let url = URL(fileURLWithPath: expanded)
                        if let data = try? Data(contentsOf: url), !data.isEmpty,
                           Int64(data.count + CrossDeviceRoundtripAttachment.relayText.utf8.count) <= RelayStore.maxItemBytes {
                            let filename = url.lastPathComponent
                            let mimeType = Self.mimeTypeForFilename(filename)
                            let kind = mimeType.lowercased().hasPrefix("image/") ? "image" : "file"
                            if let meta = try? await client.createRelayItem(
                                RelayItemCreateRequest(
                                    kind: kind,
                                    targetDeviceId: targetDevice.deviceId,
                                    mimeType: mimeType,
                                    filename: filename,
                                    text: CrossDeviceRoundtripAttachment.relayText,
                                    dataBase64: data.base64EncodedString(),
                                    ttlSeconds: RelayStore.defaultTTLSeconds
                                ), taskId: roundtripId
                            ) {
                                uploadedAttachments.append(CrossDeviceHandoffAttachment(
                                    relayId: meta.id,
                                    mimeType: mimeType,
                                    name: filename
                                ))
                            }
                        }
                    } else if let existing = try? await client.getRelayItem(id: ref) {
                        uploadedAttachments.append(CrossDeviceHandoffAttachment(
                            relayId: existing.id,
                            mimeType: existing.mimeType,
                            name: existing.filename ?? "attachment"
                        ))
                    }
                }
                var handoffMessages: [CrossDeviceHandoffMessage] = []
                var continuity: HandoffContinuityPacket? = nil
                if includeContext {
                    let recentContext = await activeConversationRecentContextProvider?(conversationId, 6) ?? []
                    handoffMessages.append(contentsOf: recentContext.prefix(6))
                    continuity = activeConversationContinuityProvider?(conversationId, String(message.prefix(1_000)))
                }
                let boundedMessage = String(message.prefix(4_000))
                handoffMessages.append(CrossDeviceHandoffMessage(
                    role: "user",
                    text: boundedMessage,
                    attachments: uploadedAttachments.isEmpty ? nil : uploadedAttachments
                ))
                let start: DesktopCollabDelivery?
                do {
                    start = try await startDelivery(task: roundtripId, source: targetDevice.deviceId,
                                                    conversation: conversationId, call: false, client: client)
                } catch { return encodeResult(["ok": false, "error": "delivery_unavailable"]) }
                PendingDeviceReply.track(.init(conversationId: conversationId, target: targetDevice.deviceId,
                                               negotiatedDelivery: start != nil), id: roundtripId, defaults: defaults)
                let request = DesktopPhase2HandoffCreateRequest(
                    kind: .continue,
                    roundtripId: roundtripId,
                    autoReturn: true,
                    host: "local",
                    targetDeviceId: targetDevice.deviceId,
                    targetConversationId: nil,
                    sourceDeviceName: DesktopCloudSelfStore.deviceName,
                    sourceConversationId: conversationId,
                    title: String(message.prefix(120)),
                    summary: String(message.prefix(800)),
                    messages: handoffMessages,
                    pendingTask: String(message.prefix(1_000)),
                    continuity: continuity
                )
                guard let created = await createPhase2ConversationHandoff(request, delivery: start) else {
                    if start != nil { return encodeResult(["ok": false, "error": "outcome_unknown", "message": "正在核对发出状态，请勿重复发送。"]) }
                    _ = PendingDeviceReply.claim(id: roundtripId, conversationId: conversationId,
                                                 source: targetDevice.deviceId, defaults: defaults)
                    return encodeResult(["ok": false, "error": "send_failed", "message": "暂时无法发给 \(targetDevice.deviceName)，请确认已连接 Amber 云端后重试。"])
                }
                let serverID = created.roundtripId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let resolvedRoundtripId = serverID.isEmpty ? roundtripId : serverID
                if resolvedRoundtripId != roundtripId,
                   PendingDeviceReply.claim(id: roundtripId, conversationId: conversationId,
                                            source: targetDevice.deviceId, defaults: defaults) {
                    PendingDeviceReply.track(.init(conversationId: conversationId, target: targetDevice.deviceId),
                                             id: resolvedRoundtripId, defaults: defaults)
                }
                if let start, let resolvedInserter, activeCloudClient === client {
                    let card = CrossDeviceCard(kind: .result, cardId: DesktopRemoteDelivery.rawReturn(start.taskId).messageID,
                        sourceDeviceId: start.executor, sourceDeviceName: targetDevice.deviceName, title: request.title,
                        status: .running, createdAt: created.createdAtMs, payload: .init(targetLabel: targetDevice.deviceName))
                    _ = await resolvedInserter(card, conversationId)
                }
                return encodeResult([
                    "ok": true,
                    "roundtripId": resolvedRoundtripId,
                    "handoffId": created.id,
                    "targetDeviceId": targetDevice.deviceId,
                    "targetDeviceName": targetDevice.deviceName,
                    "awaitingReply": true,
                    "message": start?.deliveryMode == "silent" ? "对端正在执行，结果可在「任务 → 跨端与来信」查看。"
                        : start?.deliveryMode == "summary" ? "对端正在执行，汇总会返回当前对话。"
                        : VoiceCallRuntimeRegistry.shared.isActive(forConversationId: conversationId)
                        ? "对端正在执行，回执会自动推送到当前通话。"
                        : "对端正在执行，回执会自动返回当前对话。"
                ])

            case CrossDeviceToolNames.delegateTo:
                guard let rawTarget = (args["target"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                      rawTarget == "cloud",
                      let task = (args["task"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !task.isEmpty else {
                    return encodeResult(["ok": false, "error": "invalid_args", "message": "delegate_to 仅支持 target=\"cloud\" 和非空 task；给其他已配对设备（含 Mac）发消息请使用 send_to_device。"])
                }
                guard let conversationId, !conversationId.isEmpty else {
                    return encodeResult(["ok": false, "error": "missing_conversation", "message": "请先打开一个对话再委派任务"])
                }
                // H-01: Require explicit host authorization bound to this conversation and cloud target
                // BEFORE emitting delegation text.
                guard egressAuthorization?.consume(name: name, arguments: argumentsJSON,
                    conversationId: conversationId, target: connection?.gatewayId, pairingDeviceId: connection?.deviceId) == true else {
                    return encodeResult([
                        "ok": false,
                        "status": "pending_confirmation",
                        "error": "egress_authorization_required",
                        "message": "需要确认目标端与任务内容后，才能委派到云端执行。"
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
        var result: PendingResult?
        var negotiatedDelivery: Bool?
        var resultEventId: String?
        var resultWorkId: String?
    }

    /// A retry must not depend on the terminal event still being in the server's history.
    private struct PendingResult: Codable {
        var body: String
        var outcome: String?
        var attachments: [CrossDeviceCardAttachment]
    }

    private var pendingDelegationsKey: String {
        "crossDevice.desktopDelegations.\(connection?.deviceId ?? "local")"
    }

    private func pendingDelegations(key: String) -> [String: PendingDelegation] {
        defaults.data(forKey: key).flatMap { try? JSONDecoder().decode([String: PendingDelegation].self, from: $0) } ?? [:]
    }

    func isRetryingDelegation(resultID: String) -> Bool {
        pendingDelegations(key: pendingDelegationsKey).values.contains {
            $0.result != nil && "result:\($0.target):\($0.requestId)" == resultID
        }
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
            var negotiated = false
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
                let supported = await client.supportsCollabDelivery
                guard activeCloudClient === client else { throw CancellationError() }
                let negotiate = supported && collabEnabled && collabStorage != nil
                storeDelegation(.init(requestId: requestId, conversationId: conversationId, target: target,
                    title: String(task.prefix(60)), workItemIds: [], negotiatedDelivery: negotiate), requestId: requestId, key: key)
                let receipt = try await client.submitDialogue(.init(requestId: requestId, conversationId: requestId,
                    text: task, replyTo: nil), delegation: negotiate)
                guard activeCloudClient === client, receipt.requestId == requestId else { throw DesktopCloudError.invalidResponse }
                negotiated = receipt.negotiatedDelivery == true
                workItemIds = receipt.workItemIds ?? []
            }
            storeDelegation(.init(requestId: requestId, conversationId: conversationId, target: target,
                title: String(task.prefix(60)), workItemIds: workItemIds, negotiatedDelivery: negotiated), requestId: requestId, key: key)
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
        let expectedClient = activeCloudClient
        for var pending in pendingDelegations(key: key).values {
            guard activeCloudClient === expectedClient, !Task.isCancelled else { return }
            let label = pending.target == "mac" ? "Mac" : "云端"
            let detail: String
            let outcome: String?
            var attachments: [CrossDeviceCardAttachment]
            if let result = pending.result {
                detail = result.body
                outcome = result.outcome
                attachments = result.attachments
            } else if pending.target == "mac" {
                guard let coordinator = localDialogueCoordinator, let workItemId = pending.workItemIds.first,
                      let event = coordinator.terminalResult(workItemId: workItemId) else { continue }
                pending.resultEventId = event.id
                pending.resultWorkId = event.workItemId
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
                pending.resultEventId = event.id
                pending.resultWorkId = event.workItemId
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
                var awaitingDownload = false
                for index in attachments.indices {
                    let att = attachments[index]
                    var resolvedPath = att.localPath.flatMap { FileManager.default.fileExists(atPath: $0) ? $0 : nil }
                    if (resolvedPath?.isEmpty ?? true), let relayId = att.relayId, !relayId.isEmpty,
                       let client = expectedClient,
                       let item = try? await client.getRelayItem(id: relayId) {
                        guard activeCloudClient === client, !Task.isCancelled else { return }
                        let data = item.dataBase64.flatMap { Data(base64Encoded: $0) } ?? item.text.map { Data($0.utf8) }
                        if let data, !data.isEmpty {
                            let path = Self.persistCrossDeviceMedia(data: data, mimeType: item.mimeType, preferredName: att.name)
                            if !path.isEmpty {
                                resolvedPath = path
                                attachments[index].localPath = path
                            }
                        }
                    }
                    if att.mimeType.lowercased().hasPrefix("image/"), let path = resolvedPath, !path.isEmpty {
                        images.append(DesktopMessageImage(url: path, name: att.name, title: att.name))
                    } else if let path = resolvedPath, !path.isEmpty {
                        fileLines.append(Self.crossDeviceFileReference(name: att.name, path: path))
                    } else if att.relayId?.isEmpty == false {
                        awaitingDownload = true
                        fileLines.append("📎 \(att.name)（下载失败，将重试）")
                    } else {
                        fileLines.append("📎 \(att.name)（暂无下载地址）")
                    }
                }
                guard activeCloudClient === expectedClient, !Task.isCancelled else { return }
                var body = pending.result?.body ?? DesktopToolHumanDetailFormatter.remoteAssistantBody(detail, toolName: CrossDeviceToolNames.delegateTo)
                if body.isEmpty {
                    body = outcome == nil || outcome == "completed"
                        ? (images.isEmpty && fileLines.isEmpty ? "已在\(label)完成处理。" : "已在\(label)完成处理，附带结果如下。")
                        : "在\(label)执行未能完成。"
                }
                let result = PendingResult(body: body, outcome: outcome, attachments: attachments)
                if !fileLines.isEmpty {
                    body += "\n\n" + fileLines.joined(separator: "\n")
                }
                var route = DesktopRemoteDelivery.delegation(resultID)
                if let storage = collabStorage, let device = connection?.deviceId {
                    // Preserve pending attachments until they are durable. The native dialogue uses a
                    // private request-scoped ledger. Only its recorded local owner can receive the result.
                    if awaitingDownload {
                        pending.result = result
                        storeDelegation(pending, requestId: pending.requestId, key: key)
                        continue
                    }
                    do {
                        let work = pending.resultWorkId ?? (pending.workItemIds.count == 1 ? pending.workItemIds.first : nil)
                        let row: DesktopCollabDelivery
                        if pending.negotiatedDelivery == true, let work {
                            guard let client = expectedClient else { continue }
                            row = try await client.delivery(task: work, workItem: true)
                            try row.validate(owner: device, source: "cloud", conversation: pending.requestId, task: work)
                            guard row.committed, row.messageKind == "raw_result", row.deliveryMode == "raw",
                                  row.aliases.requestId == pending.requestId, row.eventId == pending.resultEventId,
                                  row.resultRef == "dialogue:\(row.eventId)" else { continue }
                        } else {
                            row = .local(task: work ?? pending.requestId, event: pending.resultEventId ?? resultID,
                                device: device, source: pending.target, conversation: pending.conversationId,
                                aliases: .init(requestId: pending.requestId, workItemId: work))
                        }
                        if let work {
                            try await storage.bind(.init(aliasType: "work_item_id", aliasValue: work, taskId: row.taskId,
                                originDeviceId: device, targetConversationId: pending.conversationId))
                        }
                        guard activeCloudClient === expectedClient else { return }
                        route = .committed(row, key: resultID, receipt: nil, succeeded: outcome == nil || outcome == "completed")
                    } catch let unsupported as DesktopUnsupportedDelivery {
                        retainUnsupported(unsupported.data)
                        continue
                    } catch { continue }
                }
                inserted = await messageInserter(route, label, body, images, pending.conversationId)
                if awaitingDownload || (!inserted && !attachments.isEmpty) {
                    pending.result = result
                    storeDelegation(pending, requestId: pending.requestId, key: key)
                    continue
                }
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
