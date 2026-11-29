import Foundation
import Observation

/// Transport seam for P3 `/v2/devices/self/*` endpoints so the long-poll loop can be unit-tested cleanly.
protocol DesktopCloudDeviceToolTransport: Sendable {
    func putDeviceCapabilities(_ payload: DesktopDeviceCapabilitiesPayload) async throws
    func pollDeviceCalls(waitSeconds: Int) async throws -> [DesktopDeviceCallItem]
    func submitDeviceCallResult(callId: String, payload: DesktopDeviceCallResultPayload) async throws -> Int
}

extension DesktopCloudClient: DesktopCloudDeviceToolTransport {}

/// Resident P3 long-poll consumer loop running inside `Amber.app`'s logged-in user session.
///
/// - Announces `PUT /v2/devices/self/capabilities` on startup, reconnect, foreground activation, and consent change.
/// - Long-polls `GET /v2/devices/self/calls?wait=25`.
/// - Executes each call via [DesktopDeviceToolExecutor] (local static L1 + local consent re-check)
///   and posts results to `POST /v2/devices/self/calls/{callId}/result`.
@MainActor @Observable final class DesktopCloudDeviceToolLoop {
    enum ConnectionState: Equatable, Sendable {
        case stopped
        case connecting
        case live
        case offline(String)
        case revoked
    }

    private(set) var state: ConnectionState = .stopped
    private(set) var handledCallsCount = 0
    private(set) var lastPollAt: Date?

    let executor: DesktopDeviceToolExecutor
    @ObservationIgnored private var transport: (any DesktopCloudDeviceToolTransport)?
    @ObservationIgnored private var loopTask: Task<Void, Never>?
    @ObservationIgnored private let appVersion: String
    @ObservationIgnored private let pollWaitSeconds: Int
    @ObservationIgnored private let backoffSeconds: TimeInterval
    @ObservationIgnored private let onRevoked: (@MainActor () -> Void)?

    init(
        executor: DesktopDeviceToolExecutor,
        appVersion: String = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "1.0",
        pollWaitSeconds: Int = 25,
        backoffSeconds: TimeInterval = 3.0,
        onRevoked: (@MainActor () -> Void)? = nil
    ) {
        self.executor = executor
        self.appVersion = appVersion
        self.pollWaitSeconds = min(max(0, pollWaitSeconds), 25)
        self.backoffSeconds = max(0.05, backoffSeconds)
        self.onRevoked = onRevoked
        executor.consentStore.onChanged = { [weak self] in
            Task { @MainActor [weak self] in
                await self?.announceCapabilities()
            }
        }
    }

    var isRunning: Bool { loopTask != nil }

    func attach(transport: any DesktopCloudDeviceToolTransport) {
        stop()
        self.transport = transport
        start()
    }

    func detach() {
        stop()
        transport = nil
    }

    func start() {
        guard loopTask == nil, transport != nil else { return }
        state = .connecting
        loopTask = Task { @MainActor [weak self] in
            await self?.runLoop()
        }
    }

    func stop() {
        loopTask?.cancel()
        loopTask = nil
        state = .stopped
    }

    func announceCapabilities() async {
        guard let transport else { return }
        let payload = executor.buildCapabilitiesPayload(appVersion: appVersion)
        do {
            try await transport.putDeviceCapabilities(payload)
        } catch DesktopCloudError.unauthorized {
            handleRevoked()
        } catch {
            // Next poll iteration will re-announce once connectivity returns.
        }
    }

    private func runLoop() async {
        var needsAnnounce = true
        while !Task.isCancelled {
            guard let transport else { break }
            do {
                if needsAnnounce {
                    let caps = executor.buildCapabilitiesPayload(appVersion: appVersion)
                    try await transport.putDeviceCapabilities(caps)
                    needsAnnounce = false
                }
                state = .live
                let items = try await transport.pollDeviceCalls(waitSeconds: pollWaitSeconds)
                lastPollAt = Date()
                for item in items {
                    if Task.isCancelled { break }
                    let resultPayload = await executor.execute(item)
                    handledCallsCount += 1
                    do {
                        let statusCode = try await transport.submitDeviceCallResult(callId: item.callId, payload: resultPayload)
                        // 200 ok/replay, 409 cancelled, 410 expired, 404 unknown/cross-device, 400 invalid: all terminal.
                        _ = statusCode
                    } catch DesktopCloudError.unauthorized {
                        handleRevoked()
                        return
                    } catch {
                        // One best-effort retry for transient transport hiccup; server replays 200 idempotently.
                        _ = try? await transport.submitDeviceCallResult(callId: item.callId, payload: resultPayload)
                    }
                }
            } catch is CancellationError {
                break
            } catch DesktopCloudError.unauthorized {
                handleRevoked()
                return
            } catch {
                needsAnnounce = true
                state = .offline(error.localizedDescription)
                try? await Task.sleep(nanoseconds: UInt64(backoffSeconds * 1_000_000_000))
            }
        }
        if state != .revoked {
            state = .stopped
        }
        loopTask = nil
    }

    private func handleRevoked() {
        state = .revoked
        loopTask?.cancel()
        loopTask = nil
        transport = nil
        onRevoked?()
    }
}
