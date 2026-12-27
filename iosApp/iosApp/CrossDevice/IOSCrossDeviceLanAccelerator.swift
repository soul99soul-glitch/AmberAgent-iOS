import Foundation

// MARK: - Phase 2 §3.3 LAN Acceleration Data-Plane Client (Files > 8 MiB & Low-Latency Screen Peek)

enum CrossDeviceLanAccelError: LocalizedError, Equatable, Sendable {
    case unavailable
    case fileTooLargeForCloud
    case fileExceedsLanLimit
    case unauthorized
    case expired
    case failed

    var errorDescription: String? {
        switch self {
        case .fileTooLargeForCloud:
            return "文件超过 8 MB，请在与 Mac 处于同一局域网时重试"
        case .fileExceedsLanLimit:
            return "单文件大小超过 512 MB 上限"
        case .unavailable, .unauthorized, .expired, .failed:
            return "局域网直连暂不可用"
        }
    }
}

extension MacGatewayClient {
    /// Phase 2 §3.3: Requests a short-lived one-time LAN data-plane ticket from the cloud control plane.
    func requestLanTicket(
        targetDeviceId: String,
        request: CrossDeviceLanTicketRequest
    ) async throws -> CrossDeviceLanTicketResponse {
        let encodedId = targetDeviceId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? targetDeviceId
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let body = try encoder.encode(request)
        let response = try await requestData("POST", "/v2/devices/\(encodedId)/lan-ticket", bodyData: body, slow: false)
        switch response.status {
        case 200..<300:
            return try JSONDecoder().decode(CrossDeviceLanTicketResponse.self, from: response.data)
        case 401:
            throw MacGatewayError.unauthorized
        case 404 where Self.extractErrorMessage(from: response.data) == "device_not_found":
            throw CrossDeviceLanAccelError.unavailable
        case 404:
            throw MacGatewayError.notFound
        default:
            throw CrossDeviceLanAccelError.unavailable
        }
    }
}

/// Strictly data-plane-only LAN client (port 47823 self-signed HTTPS with SPKI pinning & 1.5s connect timeout).
/// Never performs pairing, device token validation, approvals, or control-plane RPCs.
struct IOSCrossDeviceLanAccelerator: Sendable {
    typealias RawTransport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    typealias UploadFileTransport = @Sendable (URLRequest, URL) async throws -> (Data, URLResponse)

    static let maxLanFileBytes: Int64 = 512 * 1024 * 1024
    static let connectTimeoutSeconds: TimeInterval = 1.5

    let rawTransport: RawTransport?
    let uploadFileTransport: UploadFileTransport?

    init(
        rawTransport: RawTransport? = nil,
        uploadFileTransport: UploadFileTransport? = nil
    ) {
        self.rawTransport = rawTransport
        self.uploadFileTransport = uploadFileTransport
    }

    func fetchScreenFrame(
        ticket: CrossDeviceLanTicketResponse,
        maxEdgePx: Int = 1280
    ) async throws -> Data {
        guard ticket.lanAccel.enabled, !ticket.lanAccel.addresses.isEmpty else {
            throw CrossDeviceLanAccelError.unavailable
        }
        let encodedTicket = ticket.ticketId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ticket.ticketId
        let path = "/lan/v1/screen/\(encodedTicket)?maxEdgePx=\(min(max(256, maxEdgePx), 2048))"
        let (data, status) = try await performRequest(
            method: "GET",
            path: path,
            ticket: ticket,
            headers: ["Accept": "image/jpeg"],
            body: nil,
            uploadFileURL: nil
        )
        try validateStatus(status)
        guard !data.isEmpty else { throw CrossDeviceLanAccelError.failed }
        return data
    }

    func uploadFile(
        ticket: CrossDeviceLanTicketResponse,
        fileURL: URL,
        mimeType: String,
        filename: String
    ) async throws {
        guard ticket.lanAccel.enabled, !ticket.lanAccel.addresses.isEmpty else {
            throw CrossDeviceLanAccelError.unavailable
        }
        let fileSize = (try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard fileSize > 0, fileSize <= Self.maxLanFileBytes else {
            throw CrossDeviceLanAccelError.fileExceedsLanLimit
        }
        let encodedTicket = ticket.ticketId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ticket.ticketId
        let (_, status) = try await performRequest(
            method: "PUT",
            path: "/lan/v1/transfers/\(encodedTicket)",
            ticket: ticket,
            headers: [
                "Content-Type": mimeType,
                "X-Amber-Filename": filename
            ],
            body: nil,
            uploadFileURL: fileURL
        )
        try validateStatus(status)
    }

    func uploadData(
        ticket: CrossDeviceLanTicketResponse,
        data: Data,
        mimeType: String,
        filename: String
    ) async throws {
        guard ticket.lanAccel.enabled, !ticket.lanAccel.addresses.isEmpty else {
            throw CrossDeviceLanAccelError.unavailable
        }
        guard !data.isEmpty, Int64(data.count) <= Self.maxLanFileBytes else {
            throw CrossDeviceLanAccelError.fileExceedsLanLimit
        }
        let encodedTicket = ticket.ticketId.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ticket.ticketId
        let (_, status) = try await performRequest(
            method: "PUT",
            path: "/lan/v1/transfers/\(encodedTicket)",
            ticket: ticket,
            headers: [
                "Content-Type": mimeType,
                "X-Amber-Filename": filename
            ],
            body: data,
            uploadFileURL: nil
        )
        try validateStatus(status)
    }

    private func validateStatus(_ status: Int) throws {
        switch status {
        case 200..<300:
            return
        case 401:
            throw CrossDeviceLanAccelError.unauthorized
        case 410:
            throw CrossDeviceLanAccelError.expired
        default:
            throw CrossDeviceLanAccelError.failed
        }
    }

    private func performRequest(
        method: String,
        path: String,
        ticket: CrossDeviceLanTicketResponse,
        headers: [String: String],
        body: Data?,
        uploadFileURL: URL?
    ) async throws -> (Data, Int) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        if ticket.expiresAtMs > 0 && nowMs >= ticket.expiresAtMs {
            throw CrossDeviceLanAccelError.expired
        }
        let session: URLSession? = (rawTransport == nil && uploadFileTransport == nil)
            ? Self.makePinnedSession(fingerprint: ticket.lanAccel.spkiFingerprint)
            : nil
        defer { session?.invalidateAndCancel() }

        let deadline = ProcessInfo.processInfo.systemUptime + Self.connectTimeoutSeconds
        var lastError: Error = CrossDeviceLanAccelError.unavailable
        for rawAddress in ticket.lanAccel.addresses {
            try Task.checkCancellation()
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { break }
            let address = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else { continue }
            let host = address.contains(":") ? "[\(address)]" : address
            guard let url = URL(string: "https://\(host):\(ticket.lanAccel.port)\(path)") else { continue }

            var request = URLRequest(url: url)
            request.httpMethod = method
            request.timeoutInterval = remaining
            request.setValue("\(ticket.ticketId).\(ticket.secret)", forHTTPHeaderField: "X-Amber-Lan-Ticket")
            for (k, v) in headers {
                request.setValue(v, forHTTPHeaderField: k)
            }
            if let body {
                request.httpBody = body
            }

            do {
                let data: Data
                let response: URLResponse
                if let uploadFileURL {
                    if let uploadFileTransport {
                        (data, response) = try await uploadFileTransport(request, uploadFileURL)
                    } else if let rawTransport {
                        let loaded = try Data(contentsOf: uploadFileURL)
                        var reqWithBody = request
                        reqWithBody.httpBody = loaded
                        (data, response) = try await rawTransport(reqWithBody)
                    } else if let session {
                        (data, response) = try await session.upload(for: request, fromFile: uploadFileURL)
                    } else {
                        throw CrossDeviceLanAccelError.unavailable
                    }
                } else if let rawTransport {
                    (data, response) = try await rawTransport(request)
                } else if let session {
                    (data, response) = try await session.data(for: request)
                } else {
                    throw CrossDeviceLanAccelError.unavailable
                }
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 401 || status == 410 || (200..<300).contains(status) {
                    return (data, status)
                }
                lastError = CrossDeviceLanAccelError.failed
            } catch {
                if Task.isCancelled { throw CancellationError() }
                lastError = error
                continue
            }
        }
        throw lastError
    }

    private static func makePinnedSession(fingerprint: String) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = connectTimeoutSeconds
        config.timeoutIntervalForResource = 120
        config.waitsForConnectivity = false
        return URLSession(
            configuration: config,
            delegate: MacGatewayPinningDelegate(fingerprint: fingerprint),
            delegateQueue: nil
        )
    }
}

// MARK: - MacGatewayStore LAN Acceleration & Cloud-Routed Mac Helpers

extension IOSPairedDeviceCapabilitiesSnapshot {
    var supportsMacTask: Bool {
        platform.lowercased() == "macos" && live && tools.contains("mac_run_task")
    }
}

extension MacGatewayStore {
    var macTaskUnavailableReason: String {
        if !hasCloudConnection { return "尚未连接 Amber 云端" }
        if !cloudFeatureAvailability.deviceCallsSupported { return "当前云端版本不支持向 Mac 派发任务" }
        if pairedDevicesCapabilities.contains(where: { $0.platform.lowercased() == "macos" && $0.live }) {
            return "在线 Mac 尚未开放任务执行能力"
        }
        return anyCloudMacDevice == nil ? "尚未配对 Mac" : "Mac 当前不在线"
    }

    /// An online macOS device connected to the paired Amber Cloud (Phase 2 C).
    var onlineCloudMacDevice: IOSPairedDeviceCapabilitiesSnapshot? {
        pairedDevicesCapabilities.first(where: \.supportsMacTask)
    }

    /// Any macOS device visible under the paired Amber Cloud (online or recently seen).
    var anyCloudMacDevice: IOSPairedDeviceCapabilitiesSnapshot? {
        pairedDevicesCapabilities.first { $0.platform.lowercased() == "macos" }
    }

    /// Phase 2 §3.4: Dual-paired users or Cloud-only users with an online Mac automatically route Mac actions through Cloud.
    var shouldRouteMacThroughCloud: Bool {
        hasCloudConnection && cloudFeatureAvailability.deviceCallsSupported && onlineCloudMacDevice != nil
    }

    func delegationTarget(_ target: String?) -> (id: String?, name: String?) {
        if target == "mac", shouldRouteMacThroughCloud, let mac = onlineCloudMacDevice {
            return (mac.deviceId, mac.deviceName)
        }
        guard target == "mac" || target == "cloud" else { return (nil, nil) }
        let connection = slot(for: target == "mac" ? .mac : .cloud).connection
        return (connection?.gatewayId, connection?.name)
    }

    /// Whether the composer & delegation surfaces can target Mac (either via Cloud Mac device or legacy direct Mac slot).
    var hasEffectiveMacTarget: Bool {
        // Keep the selected destination explicit if a Mac revokes task access between typing and sending.
        hasMacConnection || shouldRouteMacThroughCloud ||
            (hasCloudConnection && composerExecutionTarget == .mac && anyCloudMacDevice != nil)
    }

    /// Attempts a fast (1.5s cap) LAN direct screen peek before falling back to Cloud `/v2/devices/screen-peek`.
    func tryLanAcceleratedScreenPeek(
        deviceId: String?,
        maxEdgePx: Int = 1280,
        accelerator: IOSCrossDeviceLanAccelerator = IOSCrossDeviceLanAccelerator()
    ) async -> (data: Data, deviceId: String, deviceName: String)? {
        guard endpointRole == .cloud,
              cloudFeatureAvailability.lanTicketSupported,
              let client else { return nil }
        let target: IOSPairedDeviceCapabilitiesSnapshot?
        if let deviceId, !deviceId.isEmpty {
            target = pairedDevicesCapabilities.first { $0.deviceId == deviceId }
        } else {
            target = pairedDevicesCapabilities.first { $0.live && $0.lanAccel?.enabled == true && CrossDeviceCapabilityDisplay.supportsScreenSnapshot($0.tools) }
        }
        guard let target, target.lanAccel?.enabled == true else { return nil }
        do {
            let ticket = try await client.requestLanTicket(
                targetDeviceId: target.deviceId,
                request: CrossDeviceLanTicketRequest(scope: "screen_peek")
            )
            guard self.client === client else { return nil }
            let jpeg = try await accelerator.fetchScreenFrame(ticket: ticket, maxEdgePx: maxEdgePx)
            guard self.client === client, !Task.isCancelled else { return nil }
            return (jpeg, target.deviceId, target.deviceName)
        } catch MacGatewayError.notFound {
            if self.client === client {
                cloudFeatureAvailability.lanTicketSupported = false
            }
            return nil
        } catch {
            // Silent fallback to cloud channel per §3.3.
            return nil
        }
    }

    struct CrossDeviceFileTransferOutcome: Equatable, Sendable {
        var usedLanAccel: Bool
        var relayId: String?
        var ticketId: String?
        var byteSize: Int64
    }

    /// Phase 2 §3.3 & Peer Direct §4.4/§5.1: Sends a file to `deviceId`.
    /// Tries Peer Direct streaming (up to 512 MiB, works offline!) BEFORE requiring Cloud client or legacy 47823 LAN ticket.
    func sendFileWithLanFallback(
        deviceId: String,
        fileURL: URL? = nil,
        data: Data? = nil,
        filename: String,
        mimeType: String,
        accelerator: IOSCrossDeviceLanAccelerator = IOSCrossDeviceLanAccelerator()
    ) async throws -> CrossDeviceFileTransferOutcome {
        let byteSize: Int64
        if let fileURL, let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 0 {
            byteSize = Int64(size)
        } else if let data, !data.isEmpty {
            byteSize = Int64(data.count)
        } else {
            throw MacGatewayError.server(localized("无法读取所选文件，请重试"))
        }
        guard byteSize <= IOSCrossDeviceLanAccelerator.maxLanFileBytes else {
            throw CrossDeviceLanAccelError.fileExceedsLanLimit
        }

        let requiresLan = byteSize > Int64(MacGatewayClient.relayMaxDecodedBytes)
        let isPeerDirectTarget = endpointRole == .cloud && (
            peerDirectReadyDeviceIds.contains(deviceId)
                || peerDirectTrustedPeers.contains(where: { $0.deviceId == deviceId })
        )
        if isPeerDirectTarget {
            let source: (any PeerDirectByteSource)? = if let fileURL {
                try? PeerDirectFileByteSource(url: fileURL)
            } else if let data {
                try? PeerDirectDataByteSource(data: data)
            } else {
                nil
            }
            if let source {
                do {
                    let directOutcome = try await peerDirectRouter.sendFileDirect(
                        targetDeviceId: deviceId,
                        source: source,
                        filename: filename,
                        mimeType: mimeType
                    )
                    return CrossDeviceFileTransferOutcome(
                        usedLanAccel: true,
                        relayId: nil,
                        ticketId: directOutcome.transferId,
                        byteSize: directOutcome.byteSize
                    )
                } catch let transferErr as PeerDirectTransferError {
                    switch transferErr {
                    case .commitReceiptLost, .cancelled, .fileTooLarge, .invalidFile:
                        // §4.4 #4: After commit sent or explicit rejection, NEVER fall back to Cloud relay.
                        throw transferErr
                    default:
                        if requiresLan {
                            throw MacGatewayError.server(localized("请连接同一网络后重试"))
                        }
                        // ≤ 8 MiB disconnected before commit: fall through to Cloud relay below (never chain old 1.5s LAN ticket).
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    if requiresLan {
                        throw MacGatewayError.server(localized("请连接同一网络后重试"))
                    }
                }
            }
        }

        guard endpointRole == .cloud, let client else {
            throw MacGatewayError.server(localized(requiresLan ? "请连接同一网络后重试" : "请先连接 Amber 云端后再发送文件"))
        }

        let targetDevice = pairedDevicesCapabilities.first { $0.deviceId == deviceId }
        // §5.1: Do not chain legacy 1.5s LAN ticket probe after Peer Direct timeout.
        let canAttemptLan = !isPeerDirectTarget
            && cloudFeatureAvailability.lanTicketSupported
            && (requiresLan || targetDevice?.lanAccel?.enabled == true)

        if canAttemptLan {
            do {
                let ticket = try await client.requestLanTicket(
                    targetDeviceId: deviceId,
                    request: CrossDeviceLanTicketRequest(
                        scope: "file_upload",
                        sizeBytes: byteSize,
                        mimeType: mimeType,
                        filename: filename
                    )
                )
                guard self.client === client else { throw CancellationError() }
                if let fileURL {
                    try await accelerator.uploadFile(ticket: ticket, fileURL: fileURL, mimeType: mimeType, filename: filename)
                } else if let data {
                    try await accelerator.uploadData(ticket: ticket, data: data, mimeType: mimeType, filename: filename)
                }
                return CrossDeviceFileTransferOutcome(
                    usedLanAccel: true,
                    relayId: nil,
                    ticketId: ticket.ticketId,
                    byteSize: byteSize
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch MacGatewayError.notFound {
                if self.client === client {
                    cloudFeatureAvailability.lanTicketSupported = false
                }
                if requiresLan {
                    throw CrossDeviceLanAccelError.fileTooLargeForCloud
                }
            } catch {
                if requiresLan {
                    throw CrossDeviceLanAccelError.fileTooLargeForCloud
                }
                // ≤ 8 MiB falls back silently to cloud relay below.
            }
        } else if requiresLan {
            throw CrossDeviceLanAccelError.fileTooLargeForCloud
        }

        try Task.checkCancellation()
        guard self.client === client else { throw CancellationError() }
        let payloadData: Data
        if let data {
            payloadData = data
        } else if let fileURL, let loaded = try? Data(contentsOf: fileURL), !loaded.isEmpty {
            payloadData = loaded
        } else {
            throw MacGatewayError.server(localized("无法读取所选文件，请重试"))
        }
        let kind = mimeType.lowercased().hasPrefix("image/") ? "image" : "file"
        let meta = try await client.createRelayItem(
            IOSRelayItemCreateRequest(
                kind: kind,
                targetDeviceId: deviceId,
                mimeType: mimeType,
                filename: filename,
                dataBase64: payloadData.base64EncodedString(),
                ttlSeconds: 900
            )
        )
        return CrossDeviceFileTransferOutcome(
            usedLanAccel: false,
            relayId: meta.id,
            ticketId: nil,
            byteSize: Int64(payloadData.count)
        )
    }
}
