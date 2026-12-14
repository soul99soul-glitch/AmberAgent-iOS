import CryptoKit
import Foundation

// MARK: - §4.4 Streaming File & Single-Screenshot Transfer Engine

enum PeerDirectTransferError: LocalizedError, Equatable, Sendable {
    case invalidFile
    case fileTooLarge
    case notConnected
    case cancelled(PeerDirectTransferCancelCode)
    case checksumMismatch
    case timeout
    case commitReceiptLost(transferId: String)
    case disconnectedBeforeCommit
    case insufficientSpace
    case busy

    var errorDescription: String? {
        switch self {
        case .invalidFile: "无法读取所选文件"
        case .fileTooLarge: "单文件大小超过 512 MB 上限"
        case .notConnected, .disconnectedBeforeCommit: "请连接同一网络后重试"
        case .cancelled(.noSpace), .insufficientSpace: "对方存储空间不足"
        case .cancelled(.denied): "对方未允许接收此文件"
        case .cancelled(.checksum), .checksumMismatch: "文件校验未通过，请重试"
        case .cancelled(.conflict): "文件传输发生冲突"
        case .cancelled(.busy), .busy: "对方正在传输另一个文件，请稍后重试"
        case .cancelled(.timeout), .timeout: "文件传输超时，请重试"
        case .cancelled: "文件传输已取消"
        case .commitReceiptLost: "暂时无法确认文件是否送达，请核对后重试"
        }
    }
}

struct PeerDirectTransferReceipt: Codable, Equatable, Sendable {
    let transferId: String
    let senderDeviceId: String
    let kind: PeerDirectTransferKind
    let filename: String
    let mimeType: String
    let sizeBytes: Int64
    let sha256: String
    let invocationId: String?
    let localPath: String
    let committedAtMs: Int64
}

protocol PeerDirectByteSource: Sendable {
    var sizeBytes: Int64 { get }
    func computeSHA256Hex() throws -> String
    func readChunk(offset: Int64, maxLength: Int) throws -> Data
}

struct PeerDirectFileByteSource: PeerDirectByteSource {
    let url: URL
    let sizeBytes: Int64

    init(url: URL) throws {
        let values = try url.resourceValues(forKeys: [.fileSizeKey])
        guard let size = values.fileSize, size >= 1 else {
            throw PeerDirectTransferError.invalidFile
        }
        guard Int64(size) <= PeerDirectWireLimits.maxTransferSizeBytes else {
            throw PeerDirectTransferError.fileTooLarge
        }
        self.url = url
        self.sizeBytes = Int64(size)
    }

    func computeSHA256Hex() throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let chunk = try handle.read(upToCount: PeerDirectWireLimits.maxTransferChunkBytes), !chunk.isEmpty else {
                break
            }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func readChunk(offset: Int64, maxLength: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        return try handle.read(upToCount: maxLength) ?? Data()
    }
}

struct PeerDirectDataByteSource: PeerDirectByteSource {
    let data: Data

    var sizeBytes: Int64 { Int64(data.count) }

    init(data: Data) throws {
        guard !data.isEmpty else { throw PeerDirectTransferError.invalidFile }
        guard Int64(data.count) <= PeerDirectWireLimits.maxTransferSizeBytes else {
            throw PeerDirectTransferError.fileTooLarge
        }
        self.data = data
    }

    func computeSHA256Hex() throws -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func readChunk(offset: Int64, maxLength: Int) throws -> Data {
        let start = Int(offset)
        guard start >= 0, start < data.count else { return Data() }
        let end = min(data.count, start + maxLength)
        return Data(data[start..<end])
    }
}

/// Manages streaming inbound and outbound Peer Direct file & screenshot transfers (§4.4).
/// - Max 1 inbound and 1 outbound transfer per peer connection at a time.
/// - Window of at most 4 in-flight chunks (65,536 bytes each), yielding to control frames.
/// - Streaming SHA-256 verification, atomic move into private directory, 10-minute commit receipt retention.
actor PeerDirectTransferManager {
    static let chunkSize = PeerDirectWireLimits.maxTransferChunkBytes // 65,536
    static let maxWindowChunks = 4
    static let stallTimeoutMs: Int64 = 15_000
    static let commitReceiptRetentionMs: Int64 = 10 * 60 * 1_000

    private struct InboundState {
        let transferId: String
        let senderDeviceId: String
        let domainKey: String
        let kind: PeerDirectTransferKind
        let filename: String
        let mimeType: String
        let sizeBytes: Int64
        let expectedSha256: String
        let invocationId: String?
        let tempURL: URL
        let fileHandle: FileHandle
        var hasher: SHA256
        var expectedSeq: UInt32
        var writtenBytes: Int64
        var lastProgressMs: Int64
        var verifiedReadyToCommit: Bool
        var timeout: Task<Void, Never>?
    }

    private struct OutboundWaiter {
        let peerDeviceId: String
        var timeout: Task<Void, Never>?
        var disconnected = false
        var ackContinuation: CheckedContinuation<Result<PeerDirectTransferAckFrame, PeerDirectTransferError>, Never>?
        var latestAck: PeerDirectTransferAckFrame?
        var cancelledCode: PeerDirectTransferCancelCode?
    }

    private let tempDirectory: URL
    private let destinationDirectory: URL
    private let receiptsURL: URL
    private let nowMs: @Sendable () -> Int64
    private let freeSpaceProvider: @Sendable (URL) -> Int64?

    private var inboundByPeer: [String: InboundState] = [:]
    private var outboundByTransferId: [String: OutboundWaiter] = [:]
    private var activeOutboundPeerIds: Set<String> = []
    private var committedReceipts: [String: PeerDirectTransferReceipt] = [:] // key = "\(domainKey)|\(senderId)|\(transferId)"

    /// Callback invoked on receiver once a `kind == .file` transfer is atomically committed (at most once per transferId).
    var onFileCommitted: (@Sendable (PeerDirectTransferReceipt) async -> Void)?
    /// Callback invoked on receiver once a `kind == .screenshot` transfer is atomically committed.
    var onScreenshotCommitted: (@Sendable (PeerDirectTransferReceipt) async -> Void)?
    /// Authorization check before accepting inbound file or screenshot.
    var inboundAuthorizationCheck: (@Sendable (_ senderDeviceId: String, _ initFrame: PeerDirectTransferInitFrame) async -> Bool)?

    init(
        baseDirectory: URL? = nil,
        nowMs: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1_000) },
        freeSpaceProvider: @escaping @Sendable (URL) -> Int64? = PeerDirectTransferManager.defaultFreeSpaceBytes
    ) {
        let root: URL
        if let baseDirectory {
            root = baseDirectory
        } else {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            root = support.appendingPathComponent("AmberCrossDeviceMedia", isDirectory: true)
        }
        self.destinationDirectory = root
        self.tempDirectory = root.appendingPathComponent(".peer-direct-tmp", isDirectory: true)
        self.receiptsURL = root.appendingPathComponent(".peer-direct-receipts.json")
        self.nowMs = nowMs
        self.freeSpaceProvider = freeSpaceProvider
        try? FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        if let data = try? Data(contentsOf: receiptsURL),
           let loaded = try? JSONDecoder().decode([String: PeerDirectTransferReceipt].self, from: data) {
            self.committedReceipts = loaded
        }
    }

    func setCallbacks(
        onFileCommitted: (@Sendable (PeerDirectTransferReceipt) async -> Void)? = nil,
        onScreenshotCommitted: (@Sendable (PeerDirectTransferReceipt) async -> Void)? = nil,
        inboundAuthorizationCheck: (@Sendable (_ senderDeviceId: String, _ initFrame: PeerDirectTransferInitFrame) async -> Bool)? = nil
    ) {
        if let onFileCommitted { self.onFileCommitted = onFileCommitted }
        if let onScreenshotCommitted { self.onScreenshotCommitted = onScreenshotCommitted }
        if let inboundAuthorizationCheck { self.inboundAuthorizationCheck = inboundAuthorizationCheck }
    }

    static func defaultFreeSpaceBytes(at url: URL) -> Int64? {
        guard let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey]) else {
            return nil
        }
        if let important = values.volumeAvailableCapacityForImportantUsage {
            return important
        }
        return values.volumeAvailableCapacity.map(Int64.init)
    }

    static func sanitizeBasename(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PeerDirectWireCodec.isSafeFilename(trimmed) else { return nil }
        return trimmed
    }

    private func receiptKey(domainKey: String, senderDeviceId: String, transferId: String) -> String {
        "\(domainKey)|\(senderDeviceId)|\(transferId)"
    }

    func committedScreenshotReceipt(domainKey: String, senderDeviceId: String, transferId: String) -> PeerDirectTransferReceipt? {
        pruneReceipts()
        let receipt = committedReceipts[receiptKey(domainKey: domainKey, senderDeviceId: senderDeviceId, transferId: transferId)]
        return receipt?.kind == .screenshot ? receipt : nil
    }

    // MARK: - Outbound Transfer (§4.4)

    /// Streams `source` to peer over `sendText` / `sendBinary` using 64 KiB chunks and max 4 in-flight window.
    /// Returns the `transferId` once `committed(sizeBytes)` is received.
    func sendTransfer(
        peerDeviceId: String,
        transferId: String = UUID().uuidString.lowercased(),
        kind: PeerDirectTransferKind,
        filename: String,
        mimeType: String,
        source: any PeerDirectByteSource,
        invocationId: String? = nil,
        initReadyBudgetMs: Int64? = nil,
        sendText: @escaping @Sendable (PeerDirectTextFrame) async throws -> Void,
        sendBinary: @escaping @Sendable (PeerDirectBinaryFrame) async throws -> Void
    ) async throws -> String {
        guard let safeName = Self.sanitizeBasename(filename) else {
            throw PeerDirectTransferError.invalidFile
        }
        let sizeBytes = source.sizeBytes
        guard sizeBytes >= 1, sizeBytes <= PeerDirectWireLimits.maxTransferSizeBytes else {
            throw sizeBytes <= 0 ? PeerDirectTransferError.invalidFile : PeerDirectTransferError.fileTooLarge
        }
        if kind == .screenshot {
            guard mimeType == "image/jpeg", let invocationId, PeerDirectWireCodec.isValidUUIDv4(invocationId) else {
                throw PeerDirectTransferError.invalidFile
            }
        }
        // Compute SHA-256 on background before entering init/ready timeout budget (§5.1)
        let sha256 = try await Task.detached(priority: .utility) {
            try source.computeSHA256Hex()
        }.value

        guard activeOutboundPeerIds.insert(peerDeviceId).inserted else {
            throw PeerDirectTransferError.busy
        }
        outboundByTransferId[transferId] = OutboundWaiter(peerDeviceId: peerDeviceId)
        defer {
            activeOutboundPeerIds.remove(peerDeviceId)
            outboundByTransferId.removeValue(forKey: transferId)?.timeout?.cancel()
        }

        let initFrame = PeerDirectTransferInitFrame(
            transferId: transferId,
            kind: kind,
            filename: safeName,
            mimeType: mimeType,
            sizeBytes: sizeBytes,
            sha256: sha256,
            invocationId: kind == .screenshot ? invocationId : nil
        )
        try await sendText(.transferInit(initFrame))

        // Wait for ready(nextOffset=0) or committed(sizeBytes) if idempotent replay
        let readyTimeout = initReadyBudgetMs ?? Self.stallTimeoutMs
        let firstAck = try await waitForNextAck(transferId: transferId, timeoutMs: readyTimeout)
        if firstAck.state == .committed && firstAck.nextOffset == sizeBytes {
            return transferId
        }
        guard firstAck.state == .ready, firstAck.nextOffset == 0 else {
            try? await sendText(.transferCancel(PeerDirectTransferCancelFrame(transferId: transferId, code: .invalid)))
            throw PeerDirectTransferError.cancelled(.invalid)
        }

        // Stream chunks with sliding window <= 4 chunks; single writer yields between chunks
        var nextOffset: Int64 = 0
        var ackedOffset: Int64 = 0
        var seq: UInt32 = 1
        var inFlightOffsets: [Int64] = []

        while ackedOffset < sizeBytes {
            try Task.checkCancellation()
            while nextOffset < sizeBytes && inFlightOffsets.count < Self.maxWindowChunks {
                let toRead = Int(min(Int64(Self.chunkSize), sizeBytes - nextOffset))
                let chunkData = try source.readChunk(offset: nextOffset, maxLength: toRead)
                guard chunkData.count == toRead else {
                    try? await sendText(.transferCancel(PeerDirectTransferCancelFrame(transferId: transferId, code: .invalid)))
                    throw PeerDirectTransferError.invalidFile
                }
                let binary = PeerDirectBinaryFrame(
                    kind: .transferChunk,
                    id: transferId,
                    seq: seq,
                    value: UInt64(nextOffset),
                    width: 0,
                    height: 0,
                    payload: chunkData
                )
                try await sendBinary(binary)
                nextOffset += Int64(chunkData.count)
                inFlightOffsets.append(nextOffset)
                seq &+= 1
                // Yield to let control frames / preview acks interleave
                await Task.yield()
            }

            let ack = try await waitForNextAck(transferId: transferId, timeoutMs: Self.stallTimeoutMs)
            guard ack.state == .received, ack.nextOffset > ackedOffset, ack.nextOffset <= nextOffset else {
                try? await sendText(.transferCancel(PeerDirectTransferCancelFrame(transferId: transferId, code: .invalid)))
                throw PeerDirectTransferError.cancelled(.invalid)
            }
            ackedOffset = ack.nextOffset
            inFlightOffsets.removeAll { $0 <= ackedOffset }
        }

        try Task.checkCancellation()
        // All chunks received & SHA verified by receiver -> send transfer.commit
        do {
            try await sendText(.transferCommit(PeerDirectTransferCommitFrame(transferId: transferId)))
        } catch {
            // Once commit write is attempted, it may have arrived while ack was lost (§4.4 #4)
            throw PeerDirectTransferError.commitReceiptLost(transferId: transferId)
        }

        do {
            let commitAck = try await waitForNextAck(transferId: transferId, timeoutMs: Self.stallTimeoutMs)
            guard commitAck.state == .committed, commitAck.nextOffset == sizeBytes else {
                throw PeerDirectTransferError.commitReceiptLost(transferId: transferId)
            }
            return transferId
        } catch PeerDirectTransferError.disconnectedBeforeCommit, PeerDirectTransferError.timeout {
            throw PeerDirectTransferError.commitReceiptLost(transferId: transferId)
        }
    }

    func handleInboundAck(_ ack: PeerDirectTransferAckFrame, fromPeer peerDeviceId: String) {
        guard var waiter = outboundByTransferId[ack.transferId], waiter.peerDeviceId == peerDeviceId else { return }
        waiter.timeout?.cancel()
        if let cont = waiter.ackContinuation {
            waiter.ackContinuation = nil
            outboundByTransferId[ack.transferId] = waiter
            cont.resume(returning: .success(ack))
        } else {
            waiter.latestAck = ack
            outboundByTransferId[ack.transferId] = waiter
        }
    }

    func handleInboundCancel(_ cancel: PeerDirectTransferCancelFrame, fromPeer peerDeviceId: String) {
        if var waiter = outboundByTransferId[cancel.transferId], waiter.peerDeviceId == peerDeviceId {
            waiter.timeout?.cancel()
            if let cont = waiter.ackContinuation {
                waiter.ackContinuation = nil
                outboundByTransferId[cancel.transferId] = waiter
                cont.resume(returning: .failure(.cancelled(cancel.code)))
            } else {
                waiter.cancelledCode = cancel.code
                outboundByTransferId[cancel.transferId] = waiter
            }
        }
        if let inbound = inboundByPeer[peerDeviceId], inbound.transferId == cancel.transferId {
            cleanupInbound(peerDeviceId: peerDeviceId)
        }
    }

    /// Cleans up incomplete inbound temp files and fails pending outbound waiters when a peer disconnects.
    func handlePeerDisconnected(peerDeviceId: String) {
        cleanupInbound(peerDeviceId: peerDeviceId)
        for (tid, var waiter) in outboundByTransferId where waiter.peerDeviceId == peerDeviceId {
            waiter.timeout?.cancel()
            waiter.disconnected = true
            let cont = waiter.ackContinuation
            waiter.ackContinuation = nil
            outboundByTransferId[tid] = waiter
            cont?.resume(returning: .failure(.disconnectedBeforeCommit))
        }
    }

    // MARK: - Inbound Transfer Handling (§4.4)

    func handleInboundInit(
        _ frame: PeerDirectTransferInitFrame,
        senderDeviceId: String,
        domainKey: String
    ) async -> PeerDirectTextFrame {
        pruneReceipts()
        guard let safeName = Self.sanitizeBasename(frame.filename),
              frame.mimeType.wholeMatch(of: /[a-zA-Z0-9!#$&^_.+-]+\/[a-zA-Z0-9!#$&^_.+-]+/) != nil,
              frame.sizeBytes >= 1, frame.sizeBytes <= PeerDirectWireLimits.maxTransferSizeBytes,
              PeerDirectWireCodec.isValidSha256Hex(frame.sha256) else {
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .invalid))
        }
        if frame.kind == .screenshot && (frame.mimeType != "image/jpeg" || frame.invocationId == nil) {
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .invalid))
        }

        // Check existing committed receipt for duplicate init (§4.4 #3)
        let rKey = receiptKey(domainKey: domainKey, senderDeviceId: senderDeviceId, transferId: frame.transferId)
        if let existing = committedReceipts[rKey] {
            if existing.kind == frame.kind && existing.filename == safeName &&
                existing.mimeType == frame.mimeType && existing.sizeBytes == frame.sizeBytes &&
                existing.sha256 == frame.sha256 && existing.invocationId == frame.invocationId {
                return .transferAck(PeerDirectTransferAckFrame(transferId: frame.transferId, state: .committed, nextOffset: frame.sizeBytes))
            }
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .conflict))
        }

        // Check authorization
        if let check = inboundAuthorizationCheck {
            let allowed = await check(senderDeviceId, frame)
            guard allowed else {
                return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .denied))
            }
            // Re-check committed ledger after actor suspension in case an identical transfer committed concurrently.
            if let existing = committedReceipts[rKey] {
                if existing.kind == frame.kind && existing.filename == safeName &&
                    existing.mimeType == frame.mimeType && existing.sizeBytes == frame.sizeBytes &&
                    existing.sha256 == frame.sha256 && existing.invocationId == frame.invocationId {
                    return .transferAck(PeerDirectTransferAckFrame(transferId: frame.transferId, state: .committed, nextOffset: frame.sizeBytes))
                }
                return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .conflict))
            }
        }

        // If an unfinished inbound transfer exists for the same transferId, clean it and restart from 0;
        // if a different transferId is active on this peer, reject as busy.
        if let current = inboundByPeer[senderDeviceId] {
            if current.transferId == frame.transferId {
                cleanupInbound(peerDeviceId: senderDeviceId)
            } else {
                return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .busy))
            }
        }

        // Check free disk space (+ 4 MiB headroom)
        if let freeBytes = freeSpaceProvider(destinationDirectory), freeBytes < frame.sizeBytes + 4 * 1024 * 1024 {
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .noSpace))
        }

        // Create private temporary file
        let tempURL = tempDirectory.appendingPathComponent("\(UUID().uuidString).part")
        guard FileManager.default.createFile(atPath: tempURL.path, contents: nil, attributes: [
            .protectionKey: FileProtectionType.completeUntilFirstUserAuthentication
        ]), let handle = try? FileHandle(forWritingTo: tempURL) else {
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .noSpace))
        }

        inboundByPeer[senderDeviceId] = InboundState(
            transferId: frame.transferId,
            senderDeviceId: senderDeviceId,
            domainKey: domainKey,
            kind: frame.kind,
            filename: safeName,
            mimeType: frame.mimeType,
            sizeBytes: frame.sizeBytes,
            expectedSha256: frame.sha256,
            invocationId: frame.invocationId,
            tempURL: tempURL,
            fileHandle: handle,
            hasher: SHA256(),
            expectedSeq: 1,
            writtenBytes: 0,
            lastProgressMs: nowMs(),
            verifiedReadyToCommit: false
        )
        inboundByPeer[senderDeviceId]?.timeout = Task { [weak self] in
            var remaining = Self.stallTimeoutMs
            while remaining > 0 {
                do { try await Task.sleep(for: .milliseconds(remaining)) } catch { return }
                remaining = await self?.expireStalledInbound(peerId: senderDeviceId, tempURL: tempURL) ?? 0
            }
        }
        return .transferAck(PeerDirectTransferAckFrame(transferId: frame.transferId, state: .ready, nextOffset: 0))
    }

    func handleInboundChunk(
        _ frame: PeerDirectBinaryFrame,
        senderDeviceId: String
    ) -> PeerDirectTextFrame {
        guard frame.kind == .transferChunk,
              var state = inboundByPeer[senderDeviceId],
              state.transferId == frame.id else {
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.id, code: .invalid))
        }
        let now = nowMs()
        if now - state.lastProgressMs > Self.stallTimeoutMs {
            cleanupInbound(peerDeviceId: senderDeviceId)
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.id, code: .timeout))
        }
        guard frame.seq == state.expectedSeq,
              frame.value == UInt64(state.writtenBytes),
              !state.verifiedReadyToCommit,
              frame.payload.count == min(Int64(Self.chunkSize), state.sizeBytes - state.writtenBytes) else {
            cleanupInbound(peerDeviceId: senderDeviceId)
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.id, code: .invalid))
        }

        do {
            try state.fileHandle.write(contentsOf: frame.payload)
        } catch {
            cleanupInbound(peerDeviceId: senderDeviceId)
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.id, code: .noSpace))
        }
        state.hasher.update(data: frame.payload)
        state.writtenBytes += Int64(frame.payload.count)
        state.expectedSeq &+= 1
        state.lastProgressMs = now

        if state.writtenBytes == state.sizeBytes {
            let digestHex = state.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard digestHex == state.expectedSha256 else {
                cleanupInbound(peerDeviceId: senderDeviceId)
                return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.id, code: .checksum))
            }
            try? state.fileHandle.synchronize()
            try? state.fileHandle.close()
            state.verifiedReadyToCommit = true
        }

        inboundByPeer[senderDeviceId] = state
        return .transferAck(PeerDirectTransferAckFrame(transferId: state.transferId, state: .received, nextOffset: state.writtenBytes))
    }

    func handleInboundCommit(
        _ frame: PeerDirectTransferCommitFrame,
        senderDeviceId: String,
        domainKey: String
    ) async -> PeerDirectTextFrame {
        pruneReceipts()
        let rKey = receiptKey(domainKey: domainKey, senderDeviceId: senderDeviceId, transferId: frame.transferId)
        if let existing = committedReceipts[rKey] {
            return .transferAck(PeerDirectTransferAckFrame(transferId: frame.transferId, state: .committed, nextOffset: existing.sizeBytes))
        }
        guard let state = inboundByPeer[senderDeviceId],
              state.transferId == frame.transferId, state.domainKey == domainKey,
              state.verifiedReadyToCommit else {
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .invalid))
        }

        guard nowMs() - state.lastProgressMs <= Self.stallTimeoutMs else {
            cleanupInbound(peerDeviceId: senderDeviceId)
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .timeout))
        }

        // Re-verify authorization right before committing (§4.4 #3)
        if let check = inboundAuthorizationCheck {
            let initProbe = PeerDirectTransferInitFrame(
                transferId: state.transferId,
                kind: state.kind,
                filename: state.filename,
                mimeType: state.mimeType,
                sizeBytes: state.sizeBytes,
                sha256: state.expectedSha256,
                invocationId: state.invocationId
            )
            let allowed = await check(senderDeviceId, initProbe)
            guard inboundByPeer[senderDeviceId]?.tempURL == state.tempURL else {
                return .transferCancel(.init(transferId: state.transferId, code: .cancelled))
            }
            guard allowed else {
                cleanupInbound(peerDeviceId: senderDeviceId)
                return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .denied))
            }
        }

        let finalURL = uniqueDestinationURL(for: state.filename, transferId: state.transferId)
        do {
            try FileManager.default.moveItem(at: state.tempURL, to: finalURL)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: finalURL.path
            )
        } catch {
            cleanupInbound(peerDeviceId: senderDeviceId)
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .noSpace))
        }

        inboundByPeer.removeValue(forKey: senderDeviceId)?.timeout?.cancel()
        let receipt = PeerDirectTransferReceipt(
            transferId: state.transferId,
            senderDeviceId: senderDeviceId,
            kind: state.kind,
            filename: state.filename,
            mimeType: state.mimeType,
            sizeBytes: state.sizeBytes,
            sha256: state.expectedSha256,
            invocationId: state.invocationId,
            localPath: finalURL.path,
            committedAtMs: nowMs()
        )
        committedReceipts[rKey] = receipt
        guard persistReceipts() else {
            committedReceipts.removeValue(forKey: rKey)
            try? FileManager.default.removeItem(at: finalURL)
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: frame.transferId, code: .noSpace))
        }

        switch state.kind {
        case .file:
            await onFileCommitted?(receipt)
        case .screenshot:
            await onScreenshotCommitted?(receipt)
        }
        return .transferAck(PeerDirectTransferAckFrame(transferId: state.transferId, state: .committed, nextOffset: state.sizeBytes))
    }

    private func expireStalledInbound(peerId: String, tempURL: URL) -> Int64 {
        guard let state = inboundByPeer[peerId], state.tempURL == tempURL else { return 0 }
        let remaining = Self.stallTimeoutMs - (nowMs() - state.lastProgressMs)
        if remaining <= 0 { cleanupInbound(peerDeviceId: peerId) }
        return remaining
    }

    private func cleanupInbound(peerDeviceId: String) {
        guard let state = inboundByPeer.removeValue(forKey: peerDeviceId) else { return }
        state.timeout?.cancel()
        if !state.verifiedReadyToCommit {
            try? state.fileHandle.close()
        }
        try? FileManager.default.removeItem(at: state.tempURL)
    }

    private func uniqueDestinationURL(for safeFilename: String, transferId: String) -> URL {
        let candidate = destinationDirectory.appendingPathComponent(safeFilename)
        if !FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }
        let ext = (safeFilename as NSString).pathExtension
        let stem = (safeFilename as NSString).deletingPathExtension
        let shortId = String(transferId.prefix(8))
        let renamed = ext.isEmpty ? "\(stem)-\(shortId)" : "\(stem)-\(shortId).\(ext)"
        return destinationDirectory.appendingPathComponent(renamed)
    }

    private func waitForNextAck(transferId: String, timeoutMs: Int64) async throws -> PeerDirectTransferAckFrame {
        guard var waiter = outboundByTransferId[transferId] else {
            throw PeerDirectTransferError.disconnectedBeforeCommit
        }
        if let cancelled = waiter.cancelledCode {
            throw PeerDirectTransferError.cancelled(cancelled)
        }
        if let already = waiter.latestAck {
            waiter.latestAck = nil
            outboundByTransferId[transferId] = waiter
            return already
        }

        if waiter.disconnected { throw PeerDirectTransferError.disconnectedBeforeCommit }
        let effectiveTimeoutMs = max(1, timeoutMs)
        let result: Result<PeerDirectTransferAckFrame, PeerDirectTransferError> = await withCheckedContinuation { cont in
            guard var w = outboundByTransferId[transferId] else {
                cont.resume(returning: .failure(.disconnectedBeforeCommit))
                return
            }
            w.ackContinuation = cont
            w.timeout = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(Int(effectiveTimeoutMs)))
                await self?.timeoutOutboundWaiter(transferId: transferId)
            }
            outboundByTransferId[transferId] = w
        }
        return try result.get()
    }

    private func timeoutOutboundWaiter(transferId: String) {
        guard !Task.isCancelled, var waiter = outboundByTransferId[transferId], let cont = waiter.ackContinuation else { return }
        waiter.ackContinuation = nil
        outboundByTransferId[transferId] = waiter
        cont.resume(returning: .failure(.timeout))
    }

    private func pruneReceipts() {
        let now = nowMs()
        let before = committedReceipts.count
        committedReceipts = committedReceipts.filter { now - $0.value.committedAtMs < Self.commitReceiptRetentionMs }
        if committedReceipts.count != before {
            persistReceipts()
        }
    }

    @discardableResult
    private func persistReceipts() -> Bool {
        do {
            try JSONEncoder().encode(committedReceipts).write(to: receiptsURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }
}
