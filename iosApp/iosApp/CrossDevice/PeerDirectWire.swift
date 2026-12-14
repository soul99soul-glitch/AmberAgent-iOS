import Foundation

// MARK: - §4 Unified Wire Protocol Errors & Limits

enum PeerDirectWireError: Error, Equatable, Sendable {
    case messageTooLarge // WS close 1009
    case protocolError(String) // WS close 1002

    var webSocketCloseCode: UInt16 {
        switch self {
        case .messageTooLarge: 1009
        case .protocolError: 1002
        }
    }
}

enum PeerDirectWireLimits {
    static let maxTextFrameBytes = 131_072
    static let maxRequestOrResultBytes = 65_536
    static let maxToolSpecsBytes = 16 * 1024
    static let maxScreenFramePayloadBytes = 524_288
    static let maxTransferChunkBytes = 65_536
    static let maxTransferSizeBytes: Int64 = 536_870_912 // 512 MiB
    static let binaryHeaderBytes = 48
    static let maxSafeJSONInt: Int64 = 9_007_199_254_740_991
    static let maxSeq: UInt32 = 4_294_967_295
}

// MARK: - §4.1 Text Frames (All 14 Frozen Types)

enum PeerDirectFeature: String, Codable, Equatable, Hashable, Sendable {
    case rpc
    case transfer
    case screen
}

enum PeerDirectPlatform: String, Codable, Equatable, Hashable, Sendable {
    case ios
    case android
}

enum PeerDirectRPCStage: String, Codable, Equatable, Hashable, Sendable {
    case accepted
    case running
}

enum PeerDirectScreenUnsubscribeReason: String, Codable, Equatable, Hashable, Sendable {
    case hidden
    case stop
    case ended
    case denied
    case timeout
    case unavailable
}

enum PeerDirectTransferKind: String, Codable, Equatable, Hashable, Sendable {
    case file
    case screenshot
}

enum PeerDirectTransferAckState: String, Codable, Equatable, Hashable, Sendable {
    case ready
    case received
    case committed
}

enum PeerDirectTransferCancelCode: String, Codable, Equatable, Hashable, Sendable {
    case cancelled
    case denied
    case invalid
    case noSpace = "no_space"
    case checksum
    case timeout
    case conflict
    case busy
}

struct PeerDirectHelloFrame: Equatable, Sendable {
    var v: Int = 1
    var from: String
    var to: String
    var nonce: String
    var platform: PeerDirectPlatform
    var name: String
    var features: [PeerDirectFeature]
    var tools: [String]
    var consent: [String: Bool]
    var toolSpecs: [CrossDeviceJSONValue]? = nil
}

struct PeerDirectHelloAckFrame: Equatable, Sendable {
    var nonce: String
    var sig: String
}

struct PeerDirectRPCRequestFrame: Equatable, Sendable {
    var invocationId: String
    var deadlineAt: Int64
    var request: CrossDeviceCallRequest
}

struct PeerDirectRPCProgressFrame: Equatable, Sendable {
    var invocationId: String
    var stage: PeerDirectRPCStage
    var runId: String? = nil
}

struct PeerDirectRPCResponseFrame: Equatable, Sendable {
    var invocationId: String
    var response: CrossDeviceCallResponse
    var transferId: String? = nil
}

struct PeerDirectScreenSubscribeFrame: Equatable, Sendable {
    var streamId: String
    var runId: String
    var invocationId: String
    var maxEdgePx: Int
    var maxFps: Int
}

struct PeerDirectScreenAckFrame: Equatable, Sendable {
    var streamId: String
    var seq: UInt32
}

struct PeerDirectScreenUnsubscribeFrame: Equatable, Sendable {
    var streamId: String
    var reason: PeerDirectScreenUnsubscribeReason
}

struct PeerDirectTransferInitFrame: Equatable, Sendable {
    var transferId: String
    var kind: PeerDirectTransferKind
    var filename: String
    var mimeType: String
    var sizeBytes: Int64
    var sha256: String
    var invocationId: String? = nil
}

struct PeerDirectTransferAckFrame: Equatable, Sendable {
    var transferId: String
    var state: PeerDirectTransferAckState
    var nextOffset: Int64
}

struct PeerDirectTransferCommitFrame: Equatable, Sendable {
    var transferId: String
}

struct PeerDirectTransferCancelFrame: Equatable, Sendable {
    var transferId: String
    var code: PeerDirectTransferCancelCode
}

enum PeerDirectTextFrame: Equatable, Sendable {
    case hello(PeerDirectHelloFrame, rawUTF8: Data)
    case helloAck(PeerDirectHelloAckFrame)
    case ping(seq: UInt32)
    case pong(seq: UInt32)
    case rpcRequest(PeerDirectRPCRequestFrame)
    case rpcProgress(PeerDirectRPCProgressFrame)
    case rpcResponse(PeerDirectRPCResponseFrame)
    case screenSubscribe(PeerDirectScreenSubscribeFrame)
    case screenAck(PeerDirectScreenAckFrame)
    case screenUnsubscribe(PeerDirectScreenUnsubscribeFrame)
    case transferInit(PeerDirectTransferInitFrame)
    case transferAck(PeerDirectTransferAckFrame)
    case transferCommit(PeerDirectTransferCommitFrame)
    case transferCancel(PeerDirectTransferCancelFrame)
}

// MARK: - §4.3 Binary Frames (48-Byte Fixed Header + Payload)

enum PeerDirectBinaryKind: UInt8, Equatable, Sendable {
    case screenFrame = 1
    case transferChunk = 2
}

struct PeerDirectBinaryFrame: Equatable, Sendable {
    var kind: PeerDirectBinaryKind
    var id: String // lowercase UUIDv4 string
    var seq: UInt32
    var value: UInt64 // monotonic ms for screen, byte offset for transfer
    var width: UInt16
    var height: UInt16
    var payload: Data
}

// MARK: - §4 Strict Wire Codec (No BOM, No Duplicate Keys, Draft-07 Validated)

enum PeerDirectWireCodec {
    private static let magic: [UInt8] = [0x41, 0x50, 0x44, 0x31] // "APD1"

    // MARK: - Primitive Validators

    static func isValidId(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 128 else { return false }
        for scalar in value.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F { return false }
        }
        return true
    }

    static func isValidUUIDv4(_ value: String) -> Bool {
        guard value.count == 36 else { return false }
        let bytes = Array(value.utf8)
        for (i, b) in bytes.enumerated() {
            if i == 8 || i == 13 || i == 18 || i == 23 {
                if b != 0x2D { return false } // '-'
            } else if i == 14 {
                if b != 0x34 { return false } // '4'
            } else if i == 19 {
                if b != 0x38 && b != 0x39 && b != 0x61 && b != 0x62 { return false } // 8,9,a,b
            } else {
                let isHex = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
                if !isHex { return false }
            }
        }
        return true
    }

    static func isValidNonce(_ value: String) -> Bool {
        PeerDirectIdentityInfo.isValidSpkiSha256(value)
    }

    static func isValidSha256Hex(_ value: String) -> Bool {
        guard value.count == 64 else { return false }
        for b in value.utf8 {
            let ok = (b >= 0x30 && b <= 0x39) || (b >= 0x61 && b <= 0x66)
            if !ok { return false }
        }
        return true
    }

    static func isValidBase64Sig(_ value: String) -> Bool {
        guard !value.isEmpty, value.count <= 96 else { return false }
        var seenPad = false
        var padCount = 0
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v == 61 { // '='
                seenPad = true
                padCount += 1
                if padCount > 2 { return false }
            } else {
                if seenPad { return false }
                let ok = (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || (v >= 48 && v <= 57) || v == 43 || v == 47
                if !ok { return false }
            }
        }
        guard let decoded = Data(base64Encoded: value), !decoded.isEmpty else { return false }
        return decoded.base64EncodedString() == value
    }

    static func isSafeFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name.count <= 200 else { return false }
        if name == "." || name == ".." { return false }
        if name.contains("/") || name.contains("\\") || name.contains("\0") { return false }
        for scalar in name.unicodeScalars {
            if scalar.value <= 0x1F || scalar.value == 0x7F { return false }
        }
        return true
    }

    // MARK: - Text Frame Encoding

    static func encodeTextFrame(_ frame: PeerDirectTextFrame) throws -> Data {
        let obj: [String: Any]
        switch frame {
        case .hello(let h, _):
            var dict: [String: Any] = [
                "type": "hello",
                "v": h.v,
                "from": h.from,
                "to": h.to,
                "nonce": h.nonce,
                "platform": h.platform.rawValue,
                "name": h.name,
                "features": h.features.map(\.rawValue),
                "tools": h.tools,
                "consent": h.consent,
            ]
            if let specs = h.toolSpecs {
                dict["toolSpecs"] = specs.map(\.foundationObject)
            }
            obj = dict

        case .helloAck(let ack):
            obj = ["type": "hello_ack", "nonce": ack.nonce, "sig": ack.sig]

        case .ping(let seq):
            obj = ["type": "ping", "seq": Int64(seq)]

        case .pong(let seq):
            obj = ["type": "pong", "seq": Int64(seq)]

        case .rpcRequest(let req):
            var inner: [String: Any] = [
                "tool": req.request.tool,
                "arguments": req.request.arguments.mapValues(\.foundationObject),
                "waitSeconds": req.request.waitSeconds,
            ]
            if let conv = req.request.conversationId {
                inner["conversationId"] = conv
            }
            obj = [
                "type": "rpc.request",
                "invocationId": req.invocationId,
                "deadlineAt": req.deadlineAt,
                "request": inner,
            ]

        case .rpcProgress(let prog):
            var dict: [String: Any] = [
                "type": "rpc.progress",
                "invocationId": prog.invocationId,
                "stage": prog.stage.rawValue,
            ]
            if let runId = prog.runId { dict["runId"] = runId }
            obj = dict

        case .rpcResponse(let resp):
            let errObj: Any = resp.response.error.map { ["code": $0.code, "message": $0.message] } ?? NSNull()
            let resObj: Any = resp.response.result?.foundationObject ?? NSNull()
            var dict: [String: Any] = [
                "type": "rpc.response",
                "invocationId": resp.invocationId,
                "response": [
                    "callId": resp.response.callId,
                    "status": resp.response.status,
                    "result": resObj,
                    "error": errObj,
                ] as [String: Any],
            ]
            if let tid = resp.transferId { dict["transferId"] = tid }
            obj = dict

        case .screenSubscribe(let sub):
            obj = [
                "type": "screen.subscribe",
                "streamId": sub.streamId,
                "runId": sub.runId,
                "invocationId": sub.invocationId,
                "maxEdgePx": sub.maxEdgePx,
                "maxFps": sub.maxFps,
            ]

        case .screenAck(let ack):
            obj = ["type": "screen.ack", "streamId": ack.streamId, "seq": Int64(ack.seq)]

        case .screenUnsubscribe(let unsub):
            obj = ["type": "screen.unsubscribe", "streamId": unsub.streamId, "reason": unsub.reason.rawValue]

        case .transferInit(let initFrame):
            var dict: [String: Any] = [
                "type": "transfer.init",
                "transferId": initFrame.transferId,
                "kind": initFrame.kind.rawValue,
                "filename": initFrame.filename,
                "mimeType": initFrame.mimeType,
                "sizeBytes": initFrame.sizeBytes,
                "sha256": initFrame.sha256,
            ]
            if let invId = initFrame.invocationId { dict["invocationId"] = invId }
            obj = dict

        case .transferAck(let ack):
            obj = [
                "type": "transfer.ack",
                "transferId": ack.transferId,
                "state": ack.state.rawValue,
                "nextOffset": ack.nextOffset,
            ]

        case .transferCommit(let commit):
            obj = ["type": "transfer.commit", "transferId": commit.transferId]

        case .transferCancel(let cancel):
            obj = ["type": "transfer.cancel", "transferId": cancel.transferId, "code": cancel.code.rawValue]
        }

        guard JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes]) else {
            throw PeerDirectWireError.protocolError("encode_failed")
        }
        guard data.count <= PeerDirectWireLimits.maxTextFrameBytes else {
            throw PeerDirectWireError.messageTooLarge
        }
        return data
    }

    // MARK: - Strict Text Frame Decoding (§4.1 Draft-07 Schema)

    static func decodeTextFrame(_ data: Data) throws -> PeerDirectTextFrame {
        guard data.count <= PeerDirectWireLimits.maxTextFrameBytes else {
            throw PeerDirectWireError.messageTooLarge
        }
        // Reject UTF-8 BOM
        if data.count >= 3 && data[data.startIndex] == 0xEF &&
            data[data.index(after: data.startIndex)] == 0xBB &&
            data[data.index(data.startIndex, offsetBy: 2)] == 0xBF {
            throw PeerDirectWireError.protocolError("bom_forbidden")
        }
        // Verify valid UTF-8 and parse with strict duplicate-key & finite-number checking
        guard String(data: data, encoding: .utf8) != nil else {
            throw PeerDirectWireError.protocolError("invalid_utf8")
        }
        let parsed = try StrictJSONParser.parseObject(data: data)
        guard let type = parsed["type"]?.stringValue else {
            throw PeerDirectWireError.protocolError("missing_type")
        }

        switch type {
        case "hello":
            try requireKeys(parsed, required: ["type", "v", "from", "to", "nonce", "platform", "name", "features", "tools", "consent"], optional: ["toolSpecs"])
            guard let v = parsed["v"]?.exactInt, v == 1,
                  let from = parsed["from"]?.stringValue, isValidId(from),
                  let to = parsed["to"]?.stringValue, isValidId(to),
                  let nonce = parsed["nonce"]?.stringValue, isValidNonce(nonce),
                  let platStr = parsed["platform"]?.stringValue, let platform = PeerDirectPlatform(rawValue: platStr),
                  let name = parsed["name"]?.stringValue, !name.isEmpty, name.count <= 160,
                  let featuresArr = parsed["features"]?.arrayValue, featuresArr.count <= 3,
                  let toolsArr = parsed["tools"]?.arrayValue, toolsArr.count <= 64,
                  let consentObj = parsed["consent"]?.objectValue else {
                throw PeerDirectWireError.protocolError("invalid_hello")
            }
            var features: [PeerDirectFeature] = []
            var seenFeatures = Set<PeerDirectFeature>()
            for item in featuresArr {
                guard let s = item.stringValue, let f = PeerDirectFeature(rawValue: s), seenFeatures.insert(f).inserted else {
                    throw PeerDirectWireError.protocolError("invalid_hello_features")
                }
                features.append(f)
            }
            var tools: [String] = []
            var seenTools = Set<String>()
            for item in toolsArr {
                guard let s = item.stringValue, isValidId(s), seenTools.insert(s).inserted else {
                    throw PeerDirectWireError.protocolError("invalid_hello_tools")
                }
                tools.append(s)
            }
            var consent: [String: Bool] = [:]
            for (k, val) in consentObj {
                guard let b = val.boolValue else { throw PeerDirectWireError.protocolError("invalid_hello_consent") }
                consent[k] = b
            }
            var toolSpecs: [CrossDeviceJSONValue]? = nil
            if let specsVal = parsed["toolSpecs"] {
                guard let arr = specsVal.arrayValue, arr.count <= 64 else {
                    throw PeerDirectWireError.protocolError("invalid_hello_toolSpecs")
                }
                var converted: [CrossDeviceJSONValue] = []
                for item in arr {
                    guard case .object = item else { throw PeerDirectWireError.protocolError("invalid_hello_toolSpecs_item") }
                    converted.append(item.toCrossDeviceJSONValue())
                }
                if let encodedSpecs = try? JSONSerialization.data(withJSONObject: converted.map(\.foundationObject)),
                   encodedSpecs.count > PeerDirectWireLimits.maxToolSpecsBytes {
                    throw PeerDirectWireError.messageTooLarge
                }
                toolSpecs = converted
            }
            return .hello(
                PeerDirectHelloFrame(
                    v: v, from: from, to: to, nonce: nonce, platform: platform,
                    name: name, features: features, tools: tools, consent: consent, toolSpecs: toolSpecs
                ),
                rawUTF8: data
            )

        case "hello_ack":
            try requireKeys(parsed, required: ["type", "nonce", "sig"], optional: [])
            guard let nonce = parsed["nonce"]?.stringValue, isValidNonce(nonce),
                  let sig = parsed["sig"]?.stringValue, isValidBase64Sig(sig) else {
                throw PeerDirectWireError.protocolError("invalid_hello_ack")
            }
            return .helloAck(PeerDirectHelloAckFrame(nonce: nonce, sig: sig))

        case "ping":
            try requireKeys(parsed, required: ["type", "seq"], optional: [])
            let seq = try requireSeq(parsed["seq"])
            return .ping(seq: seq)

        case "pong":
            try requireKeys(parsed, required: ["type", "seq"], optional: [])
            let seq = try requireSeq(parsed["seq"])
            return .pong(seq: seq)

        case "rpc.request":
            try requireKeys(parsed, required: ["type", "invocationId", "deadlineAt", "request"], optional: [])
            guard let invId = parsed["invocationId"]?.stringValue, isValidUUIDv4(invId),
                  let deadlineAt = parsed["deadlineAt"]?.exactInt64, deadlineAt >= 1, deadlineAt <= PeerDirectWireLimits.maxSafeJSONInt,
                  let reqObj = parsed["request"]?.objectValue else {
                throw PeerDirectWireError.protocolError("invalid_rpc_request")
            }
            try requireKeys(reqObj, required: ["tool", "arguments", "waitSeconds"], optional: ["conversationId"])
            guard let tool = reqObj["tool"]?.stringValue, isValidId(tool),
                  let argsObj = reqObj["arguments"]?.objectValue,
                  let waitSec = reqObj["waitSeconds"]?.exactInt, (0...25).contains(waitSec) else {
                throw PeerDirectWireError.protocolError("invalid_rpc_request_body")
            }
            let convId: String?
            if let convVal = reqObj["conversationId"] {
                switch convVal {
                case .null:
                    convId = nil
                case .string(let s):
                    guard isValidId(s) else { throw PeerDirectWireError.protocolError("invalid_conversationId") }
                    convId = s
                default:
                    throw PeerDirectWireError.protocolError("invalid_conversationId")
                }
            } else {
                convId = nil
            }
            let mappedArgs = argsObj.mapValues { $0.toCrossDeviceJSONValue() }
            if let reqData = try? JSONEncoder().encode(CrossDeviceCallRequest(tool: tool, arguments: mappedArgs, waitSeconds: waitSec, conversationId: convId)),
               reqData.count > PeerDirectWireLimits.maxRequestOrResultBytes {
                throw PeerDirectWireError.messageTooLarge
            }
            return .rpcRequest(
                PeerDirectRPCRequestFrame(
                    invocationId: invId,
                    deadlineAt: deadlineAt,
                    request: CrossDeviceCallRequest(tool: tool, arguments: mappedArgs, waitSeconds: waitSec, conversationId: convId)
                )
            )

        case "rpc.progress":
            try requireKeys(parsed, required: ["type", "invocationId", "stage"], optional: ["runId"])
            guard let invId = parsed["invocationId"]?.stringValue, isValidUUIDv4(invId),
                  let stageStr = parsed["stage"]?.stringValue, let stage = PeerDirectRPCStage(rawValue: stageStr) else {
                throw PeerDirectWireError.protocolError("invalid_rpc_progress")
            }
            var runId: String? = nil
            if let rVal = parsed["runId"] {
                guard let r = rVal.stringValue, isValidId(r) else {
                    throw PeerDirectWireError.protocolError("invalid_runId")
                }
                runId = r
            }
            return .rpcProgress(PeerDirectRPCProgressFrame(invocationId: invId, stage: stage, runId: runId))

        case "rpc.response":
            try requireKeys(parsed, required: ["type", "invocationId", "response"], optional: ["transferId"])
            guard let invId = parsed["invocationId"]?.stringValue, isValidUUIDv4(invId),
                  let respObj = parsed["response"]?.objectValue else {
                throw PeerDirectWireError.protocolError("invalid_rpc_response")
            }
            var transferId: String? = nil
            if let tVal = parsed["transferId"] {
                guard let t = tVal.stringValue, isValidUUIDv4(t) else {
                    throw PeerDirectWireError.protocolError("invalid_transferId")
                }
                transferId = t
            }
            try requireKeys(respObj, required: ["callId", "status", "result", "error"], optional: [])
            guard let callId = respObj["callId"]?.stringValue, isValidUUIDv4(callId),
                  callId == invId,
                  let status = respObj["status"]?.stringValue,
                  ["pending", "completed", "failed"].contains(status),
                  let resultVal = respObj["result"],
                  let errorVal = respObj["error"] else {
                throw PeerDirectWireError.protocolError("invalid_rpc_response_body")
            }
            let parsedError: CrossDeviceCallError?
            switch errorVal {
            case .null:
                parsedError = nil
            case .object(let eObj):
                try requireKeys(eObj, required: ["code", "message"], optional: [])
                guard let code = eObj["code"]?.stringValue, !code.isEmpty, code.count <= 64,
                      let msg = eObj["message"]?.stringValue, !msg.isEmpty, msg.count <= 240 else {
                    throw PeerDirectWireError.protocolError("invalid_rpc_error")
                }
                parsedError = CrossDeviceCallError(code: code, message: msg)
            default:
                throw PeerDirectWireError.protocolError("invalid_rpc_error")
            }
            // Enforce §4.1 oneOf invariants
            switch status {
            case "pending":
                guard case .null = resultVal, parsedError == nil else {
                    throw PeerDirectWireError.protocolError("invalid_pending_response")
                }
            case "completed":
                guard parsedError == nil else {
                    throw PeerDirectWireError.protocolError("invalid_completed_response")
                }
            case "failed":
                guard case .null = resultVal, parsedError != nil else {
                    throw PeerDirectWireError.protocolError("invalid_failed_response")
                }
            default:
                throw PeerDirectWireError.protocolError("invalid_status")
            }
            let convertedResult: CrossDeviceJSONValue? = (resultVal == .null) ? nil : resultVal.toCrossDeviceJSONValue()
            if let res = convertedResult,
               let resData = try? JSONEncoder().encode(res),
               resData.count > PeerDirectWireLimits.maxRequestOrResultBytes {
                throw PeerDirectWireError.messageTooLarge
            }
            return .rpcResponse(
                PeerDirectRPCResponseFrame(
                    invocationId: invId,
                    response: CrossDeviceCallResponse(callId: callId, status: status, result: convertedResult, error: parsedError),
                    transferId: transferId
                )
            )

        case "screen.subscribe":
            try requireKeys(parsed, required: ["type", "streamId", "runId", "invocationId", "maxEdgePx", "maxFps"], optional: [])
            guard let streamId = parsed["streamId"]?.stringValue, isValidUUIDv4(streamId),
                  let runId = parsed["runId"]?.stringValue, isValidId(runId),
                  let invId = parsed["invocationId"]?.stringValue, isValidUUIDv4(invId),
                  let maxEdgePx = parsed["maxEdgePx"]?.exactInt, (360...1280).contains(maxEdgePx),
                  let maxFps = parsed["maxFps"]?.exactInt, (1...12).contains(maxFps) else {
                throw PeerDirectWireError.protocolError("invalid_screen_subscribe")
            }
            return .screenSubscribe(
                PeerDirectScreenSubscribeFrame(
                    streamId: streamId, runId: runId, invocationId: invId, maxEdgePx: maxEdgePx, maxFps: maxFps
                )
            )

        case "screen.ack":
            try requireKeys(parsed, required: ["type", "streamId", "seq"], optional: [])
            guard let streamId = parsed["streamId"]?.stringValue, isValidUUIDv4(streamId) else {
                throw PeerDirectWireError.protocolError("invalid_screen_ack")
            }
            let seq = try requireSeq(parsed["seq"])
            return .screenAck(PeerDirectScreenAckFrame(streamId: streamId, seq: seq))

        case "screen.unsubscribe":
            try requireKeys(parsed, required: ["type", "streamId", "reason"], optional: [])
            guard let streamId = parsed["streamId"]?.stringValue, isValidUUIDv4(streamId),
                  let reasonStr = parsed["reason"]?.stringValue,
                  let reason = PeerDirectScreenUnsubscribeReason(rawValue: reasonStr) else {
                throw PeerDirectWireError.protocolError("invalid_screen_unsubscribe")
            }
            return .screenUnsubscribe(PeerDirectScreenUnsubscribeFrame(streamId: streamId, reason: reason))

        case "transfer.init":
            try requireKeys(parsed, required: ["type", "transferId", "kind", "filename", "mimeType", "sizeBytes", "sha256"], optional: ["invocationId"])
            guard let tid = parsed["transferId"]?.stringValue, isValidUUIDv4(tid),
                  let kindStr = parsed["kind"]?.stringValue, let kind = PeerDirectTransferKind(rawValue: kindStr),
                  let filename = parsed["filename"]?.stringValue, !filename.isEmpty, filename.count <= 200,
                  let mimeType = parsed["mimeType"]?.stringValue, !mimeType.isEmpty, mimeType.count <= 128,
                  let sizeBytes = parsed["sizeBytes"]?.exactInt64, sizeBytes >= 1, sizeBytes <= PeerDirectWireLimits.maxTransferSizeBytes,
                  let sha256 = parsed["sha256"]?.stringValue, isValidSha256Hex(sha256) else {
                throw PeerDirectWireError.protocolError("invalid_transfer_init")
            }
            let invocationId: String?
            switch kind {
            case .file:
                guard parsed["invocationId"] == nil else {
                    throw PeerDirectWireError.protocolError("file_transfer_forbids_invocationId")
                }
                invocationId = nil
            case .screenshot:
                guard mimeType == "image/jpeg",
                      let inv = parsed["invocationId"]?.stringValue, isValidUUIDv4(inv) else {
                    throw PeerDirectWireError.protocolError("screenshot_transfer_invalid")
                }
                invocationId = inv
            }
            return .transferInit(
                PeerDirectTransferInitFrame(
                    transferId: tid, kind: kind, filename: filename, mimeType: mimeType,
                    sizeBytes: sizeBytes, sha256: sha256, invocationId: invocationId
                )
            )

        case "transfer.ack":
            try requireKeys(parsed, required: ["type", "transferId", "state", "nextOffset"], optional: [])
            guard let tid = parsed["transferId"]?.stringValue, isValidUUIDv4(tid),
                  let stateStr = parsed["state"]?.stringValue, let state = PeerDirectTransferAckState(rawValue: stateStr),
                  let nextOffset = parsed["nextOffset"]?.exactInt64, nextOffset >= 0, nextOffset <= PeerDirectWireLimits.maxTransferSizeBytes else {
                throw PeerDirectWireError.protocolError("invalid_transfer_ack")
            }
            return .transferAck(PeerDirectTransferAckFrame(transferId: tid, state: state, nextOffset: nextOffset))

        case "transfer.commit":
            try requireKeys(parsed, required: ["type", "transferId"], optional: [])
            guard let tid = parsed["transferId"]?.stringValue, isValidUUIDv4(tid) else {
                throw PeerDirectWireError.protocolError("invalid_transfer_commit")
            }
            return .transferCommit(PeerDirectTransferCommitFrame(transferId: tid))

        case "transfer.cancel":
            try requireKeys(parsed, required: ["type", "transferId", "code"], optional: [])
            guard let tid = parsed["transferId"]?.stringValue, isValidUUIDv4(tid),
                  let codeStr = parsed["code"]?.stringValue, let code = PeerDirectTransferCancelCode(rawValue: codeStr) else {
                throw PeerDirectWireError.protocolError("invalid_transfer_cancel")
            }
            return .transferCancel(PeerDirectTransferCancelFrame(transferId: tid, code: code))

        default:
            throw PeerDirectWireError.protocolError("unknown_type")
        }
    }

    private static func requireKeys(_ obj: [String: StrictJSONValue], required: [String], optional: [String]) throws {
        let allowed = Set(required + optional)
        for req in required where obj[req] == nil {
            throw PeerDirectWireError.protocolError("missing_key_\(req)")
        }
        for key in obj.keys where !allowed.contains(key) {
            throw PeerDirectWireError.protocolError("unexpected_key_\(key)")
        }
    }

    private static func requireSeq(_ value: StrictJSONValue?) throws -> UInt32 {
        guard let v = value?.exactInt64, v >= 1, v <= Int64(PeerDirectWireLimits.maxSeq) else {
            throw PeerDirectWireError.protocolError("invalid_seq")
        }
        return UInt32(v)
    }

    // MARK: - §4.3 Binary Frame Codec

    static func encodeBinaryFrame(_ frame: PeerDirectBinaryFrame) throws -> Data {
        guard let uuidBytes = uuidDisplayHexBytes(frame.id) else {
            throw PeerDirectWireError.protocolError("invalid_binary_uuid")
        }
        guard frame.seq >= 1 else {
            throw PeerDirectWireError.protocolError("invalid_binary_seq")
        }
        switch frame.kind {
        case .screenFrame:
            guard frame.payload.count >= 1, frame.payload.count <= PeerDirectWireLimits.maxScreenFramePayloadBytes,
                  frame.width > 0, frame.height > 0 else {
                throw PeerDirectWireError.protocolError("invalid_screen_binary_frame")
            }
        case .transferChunk:
            guard frame.payload.count >= 1, frame.payload.count <= PeerDirectWireLimits.maxTransferChunkBytes,
                  frame.width == 0, frame.height == 0 else {
                throw PeerDirectWireError.protocolError("invalid_transfer_binary_frame")
            }
        }
        var out = Data(capacity: PeerDirectWireLimits.binaryHeaderBytes + frame.payload.count)
        out.append(contentsOf: magic) // 0..3
        out.append(frame.kind.rawValue) // 4
        out.append(0) // 5 flags
        appendBigEndian(UInt16(PeerDirectWireLimits.binaryHeaderBytes), to: &out) // 6..7
        out.append(uuidBytes) // 8..23
        appendBigEndian(frame.seq, to: &out) // 24..27
        appendBigEndian(frame.value, to: &out) // 28..35
        appendBigEndian(UInt32(frame.payload.count), to: &out) // 36..39
        appendBigEndian(frame.width, to: &out) // 40..41
        appendBigEndian(frame.height, to: &out) // 42..43
        appendBigEndian(UInt32(0), to: &out) // 44..47 reserved
        out.append(frame.payload)
        return out
    }

    static func decodeBinaryFrame(_ data: Data) throws -> PeerDirectBinaryFrame {
        guard data.count >= PeerDirectWireLimits.binaryHeaderBytes else {
            throw PeerDirectWireError.protocolError("binary_too_short")
        }
        guard data.count <= PeerDirectWireLimits.binaryHeaderBytes + PeerDirectWireLimits.maxScreenFramePayloadBytes else {
            throw PeerDirectWireError.messageTooLarge
        }
        let bytes = [UInt8](data.prefix(PeerDirectWireLimits.binaryHeaderBytes))
        guard bytes[0] == magic[0], bytes[1] == magic[1], bytes[2] == magic[2], bytes[3] == magic[3] else {
            throw PeerDirectWireError.protocolError("invalid_magic")
        }
        guard let kind = PeerDirectBinaryKind(rawValue: bytes[4]) else {
            throw PeerDirectWireError.protocolError("invalid_binary_kind")
        }
        guard bytes[5] == 0 else {
            throw PeerDirectWireError.protocolError("invalid_binary_flags")
        }
        let headerBytes = readBigEndianUInt16(bytes, offset: 6)
        guard headerBytes == UInt16(PeerDirectWireLimits.binaryHeaderBytes) else {
            throw PeerDirectWireError.protocolError("invalid_header_bytes")
        }
        let id = formatUUIDDisplayHex(Array(bytes[8..<24]))
        guard isValidUUIDv4(id) else {
            throw PeerDirectWireError.protocolError("invalid_binary_uuidv4")
        }
        let seq = readBigEndianUInt32(bytes, offset: 24)
        guard seq >= 1 else {
            throw PeerDirectWireError.protocolError("invalid_binary_seq")
        }
        let value = readBigEndianUInt64(bytes, offset: 28)
        let payloadBytes = readBigEndianUInt32(bytes, offset: 36)
        let width = readBigEndianUInt16(bytes, offset: 40)
        let height = readBigEndianUInt16(bytes, offset: 42)
        let reserved = readBigEndianUInt32(bytes, offset: 44)
        guard reserved == 0 else {
            throw PeerDirectWireError.protocolError("nonzero_reserved")
        }
        guard Int(payloadBytes) == data.count - PeerDirectWireLimits.binaryHeaderBytes else {
            throw PeerDirectWireError.protocolError("payload_length_mismatch")
        }
        switch kind {
        case .screenFrame:
            guard payloadBytes >= 1, Int(payloadBytes) <= PeerDirectWireLimits.maxScreenFramePayloadBytes,
                  width > 0, height > 0 else {
                throw PeerDirectWireError.protocolError("invalid_screen_frame_bounds")
            }
        case .transferChunk:
            if Int(payloadBytes) > PeerDirectWireLimits.maxTransferChunkBytes {
                throw PeerDirectWireError.messageTooLarge
            }
            guard payloadBytes >= 1, width == 0, height == 0 else {
                throw PeerDirectWireError.protocolError("invalid_transfer_chunk_bounds")
            }
        }
        let payload = Data(data.dropFirst(PeerDirectWireLimits.binaryHeaderBytes))
        return PeerDirectBinaryFrame(
            kind: kind,
            id: id,
            seq: seq,
            value: value,
            width: width,
            height: height,
            payload: payload
        )
    }

    static func uuidDisplayHexBytes(_ uuid: String) -> Data? {
        guard isValidUUIDv4(uuid) else { return nil }
        let hex = uuid.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32 else { return nil }
        var out = Data(capacity: 16)
        var idx = hex.startIndex
        for _ in 0..<16 {
            let next = hex.index(idx, offsetBy: 2)
            guard let byte = UInt8(hex[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }

    private static func formatUUIDDisplayHex(_ bytes: [UInt8]) -> String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let p1 = hex.prefix(8)
        let p2 = hex.dropFirst(8).prefix(4)
        let p3 = hex.dropFirst(12).prefix(4)
        let p4 = hex.dropFirst(16).prefix(4)
        let p5 = hex.dropFirst(20).prefix(12)
        return "\(p1)-\(p2)-\(p3)-\(p4)-\(p5)"
    }

    private static func appendBigEndian(_ v: UInt16, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendBigEndian(_ v: UInt32, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func appendBigEndian(_ v: UInt64, to data: inout Data) {
        var be = v.bigEndian
        withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }

    private static func readBigEndianUInt16(_ b: [UInt8], offset: Int) -> UInt16 {
        (UInt16(b[offset]) << 8) | UInt16(b[offset + 1])
    }

    private static func readBigEndianUInt32(_ b: [UInt8], offset: Int) -> UInt32 {
        (UInt32(b[offset]) << 24) | (UInt32(b[offset + 1]) << 16) | (UInt32(b[offset + 2]) << 8) | UInt32(b[offset + 3])
    }

    private static func readBigEndianUInt64(_ b: [UInt8], offset: Int) -> UInt64 {
        var acc: UInt64 = 0
        for i in 0..<8 { acc = (acc << 8) | UInt64(b[offset + i]) }
        return acc
    }
}

// MARK: - Strict RFC 8259 JSON Parser (Rejects Duplicate Keys, Trailing Data, Non-Finite Numbers)

private enum StrictJSONValue: Equatable {
    case null
    case bool(Bool)
    case int(Int64)
    case double(Double)
    case string(String)
    case array([StrictJSONValue])
    case object([String: StrictJSONValue])

    var stringValue: String? { if case .string(let s) = self { return s }; return nil }
    var boolValue: Bool? { if case .bool(let b) = self { return b }; return nil }
    var arrayValue: [StrictJSONValue]? { if case .array(let a) = self { return a }; return nil }
    var objectValue: [String: StrictJSONValue]? { if case .object(let o) = self { return o }; return nil }
    var exactInt64: Int64? { if case .int(let i) = self { return i }; return nil }
    var exactInt: Int? { if case .int(let i) = self { return Int(exactly: i) }; return nil }

    func toCrossDeviceJSONValue() -> CrossDeviceJSONValue {
        switch self {
        case .null: .null
        case .bool(let b): .bool(b)
        case .int(let i): .int(i)
        case .double(let d): .double(d)
        case .string(let s): .string(s)
        case .array(let a): .array(a.map { $0.toCrossDeviceJSONValue() })
        case .object(let o): .object(o.mapValues { $0.toCrossDeviceJSONValue() })
        }
    }
}

private struct StrictJSONParser {
    private let bytes: [UInt8]
    private var idx: Int = 0
    private var depth: Int = 0
    private static let maxDepth = 32

    static func parseObject(data: Data) throws -> [String: StrictJSONValue] {
        var parser = StrictJSONParser(bytes: Array(data))
        parser.skipWhitespace()
        let val = try parser.parseValue()
        parser.skipWhitespace()
        guard parser.idx == parser.bytes.count else {
            throw PeerDirectWireError.protocolError("trailing_json_bytes")
        }
        guard case .object(let dict) = val else {
            throw PeerDirectWireError.protocolError("root_not_object")
        }
        return dict
    }

    private mutating func skipWhitespace() {
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 0x20 || b == 0x09 || b == 0x0A || b == 0x0D { idx += 1 } else { break }
        }
    }

    private mutating func parseValue() throws -> StrictJSONValue {
        guard idx < bytes.count else { throw PeerDirectWireError.protocolError("unexpected_eof") }
        switch bytes[idx] {
        case 0x7B: return try parseObjectValue() // '{'
        case 0x5B: return try parseArrayValue() // '['
        case 0x22: return .string(try parseString()) // '"'
        case 0x74: // 't'
            try expectLiteral([0x74, 0x72, 0x75, 0x65])
            return .bool(true)
        case 0x66: // 'f'
            try expectLiteral([0x66, 0x61, 0x6C, 0x73, 0x65])
            return .bool(false)
        case 0x6E: // 'n'
            try expectLiteral([0x6E, 0x75, 0x6C, 0x6C])
            return .null
        case 0x2D, 0x30...0x39:
            return try parseNumber()
        default:
            throw PeerDirectWireError.protocolError("unexpected_token")
        }
    }

    private mutating func expectLiteral(_ expected: [UInt8]) throws {
        guard idx + expected.count <= bytes.count else { throw PeerDirectWireError.protocolError("unexpected_eof") }
        for (offset, b) in expected.enumerated() where bytes[idx + offset] != b {
            throw PeerDirectWireError.protocolError("invalid_literal")
        }
        idx += expected.count
    }

    private mutating func parseObjectValue() throws -> StrictJSONValue {
        depth += 1
        guard depth <= Self.maxDepth else { throw PeerDirectWireError.protocolError("nesting_too_deep") }
        defer { depth -= 1 }
        idx += 1 // '{'
        skipWhitespace()
        var dict: [String: StrictJSONValue] = [:]
        if idx < bytes.count && bytes[idx] == 0x7D { // '}'
            idx += 1
            return .object(dict)
        }
        while true {
            skipWhitespace()
            guard idx < bytes.count && bytes[idx] == 0x22 else {
                throw PeerDirectWireError.protocolError("expected_object_key")
            }
            let key = try parseString()
            guard dict[key] == nil else {
                throw PeerDirectWireError.protocolError("duplicate_json_key")
            }
            skipWhitespace()
            guard idx < bytes.count && bytes[idx] == 0x3A else { // ':'
                throw PeerDirectWireError.protocolError("expected_colon")
            }
            idx += 1
            skipWhitespace()
            dict[key] = try parseValue()
            skipWhitespace()
            guard idx < bytes.count else { throw PeerDirectWireError.protocolError("unterminated_object") }
            if bytes[idx] == 0x7D { // '}'
                idx += 1
                return .object(dict)
            }
            guard bytes[idx] == 0x2C else { // ','
                throw PeerDirectWireError.protocolError("expected_comma_or_brace")
            }
            idx += 1
        }
    }

    private mutating func parseArrayValue() throws -> StrictJSONValue {
        depth += 1
        guard depth <= Self.maxDepth else { throw PeerDirectWireError.protocolError("nesting_too_deep") }
        defer { depth -= 1 }
        idx += 1 // '['
        skipWhitespace()
        var arr: [StrictJSONValue] = []
        if idx < bytes.count && bytes[idx] == 0x5D { // ']'
            idx += 1
            return .array(arr)
        }
        while true {
            skipWhitespace()
            arr.append(try parseValue())
            skipWhitespace()
            guard idx < bytes.count else { throw PeerDirectWireError.protocolError("unterminated_array") }
            if bytes[idx] == 0x5D { // ']'
                idx += 1
                return .array(arr)
            }
            guard bytes[idx] == 0x2C else {
                throw PeerDirectWireError.protocolError("expected_comma_or_bracket")
            }
            idx += 1
        }
    }

    private mutating func parseString() throws -> String {
        let start = idx
        idx += 1 // '"'
        while idx < bytes.count {
            let b = bytes[idx]
            if b == 0x22 { // '"'
                idx += 1
                let slice = Data(bytes[start..<idx])
                guard let decoded = try? JSONDecoder().decode(String.self, from: slice) else {
                    throw PeerDirectWireError.protocolError("invalid_string_escape")
                }
                return decoded
            }
            if b == 0x5C { // '\\'
                idx += 2
                continue
            }
            if b < 0x20 {
                throw PeerDirectWireError.protocolError("unescaped_control_char")
            }
            idx += 1
        }
        throw PeerDirectWireError.protocolError("unterminated_string")
    }

    private mutating func parseNumber() throws -> StrictJSONValue {
        let start = idx
        if idx < bytes.count && bytes[idx] == 0x2D { idx += 1 } // '-'
        guard idx < bytes.count else { throw PeerDirectWireError.protocolError("invalid_number") }
        if bytes[idx] == 0x30 {
            idx += 1
            if idx < bytes.count && (bytes[idx] >= 0x30 && bytes[idx] <= 0x39) {
                throw PeerDirectWireError.protocolError("leading_zero")
            }
        } else if bytes[idx] >= 0x31 && bytes[idx] <= 0x39 {
            while idx < bytes.count && (bytes[idx] >= 0x30 && bytes[idx] <= 0x39) { idx += 1 }
        } else {
            throw PeerDirectWireError.protocolError("invalid_number")
        }
        var isFloat = false
        if idx < bytes.count && bytes[idx] == 0x2E { // '.'
            isFloat = true
            idx += 1
            let fracStart = idx
            while idx < bytes.count && (bytes[idx] >= 0x30 && bytes[idx] <= 0x39) { idx += 1 }
            guard idx > fracStart else { throw PeerDirectWireError.protocolError("invalid_fraction") }
        }
        if idx < bytes.count && (bytes[idx] == 0x65 || bytes[idx] == 0x45) { // 'e' / 'E'
            isFloat = true
            idx += 1
            if idx < bytes.count && (bytes[idx] == 0x2B || bytes[idx] == 0x2D) { idx += 1 }
            let expStart = idx
            while idx < bytes.count && (bytes[idx] >= 0x30 && bytes[idx] <= 0x39) { idx += 1 }
            guard idx > expStart else { throw PeerDirectWireError.protocolError("invalid_exponent") }
        }
        guard let str = String(bytes: bytes[start..<idx], encoding: .ascii) else {
            throw PeerDirectWireError.protocolError("invalid_number")
        }
        if !isFloat, let intVal = Int64(str),
           (-PeerDirectWireLimits.maxSafeJSONInt...PeerDirectWireLimits.maxSafeJSONInt).contains(intVal) {
            return .int(intVal)
        }
        guard let dbl = Double(str), dbl.isFinite else {
            throw PeerDirectWireError.protocolError("non_finite_number")
        }
        return .double(dbl)
    }
}
