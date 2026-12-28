import Foundation
@preconcurrency import Shared

/// Only the authenticated gateway can assign a delivery ID. Legacy endpoints use a
/// local deterministic identity and never submit it to the cloud.
struct IOSCollabDelivery: Codable, Equatable, Sendable {
    static let feature = "collab_delivery_v1"
    static let advertised = "collab_delivery_v1,summary,collab_center_v1"
    static let headers = ["X-Amber-Features": advertised]

    struct Origin: Codable, Equatable, Sendable {
        var deviceId: String
        var conversationId: String
        var anchorMessageId: String?
        var runId: String?
        var originLedgerId: String?
    }
    struct Aliases: Codable, Equatable, Sendable {
        var requestId: String?
        var workItemId: String?
        var callId: String?
        var roundtripId: String?
        var runId: String?
        var handoffId: String?
        var originLedgerId: String?
    }
    var taskId: String
    var eventId: String
    var origin: Origin
    var executor: String
    var owner: String
    var aliases: Aliases
    var realm = "cloud"
    var revision: Int64 = 0
    var resultVersion: Int32 = 1
    var scope = "collaboration"
    var messageKind = "execute"
    var deliveryMode = "raw"
    var deliveryId: String?
    var claimEpoch: Int64?
    var leaseUntilMs: Int64?
    var claimRequestId: String?
    var state: String?
    var resultRef: String?
    var answerRef: String?
    var result: CrossDeviceJSONValue?
    var createdAtMs: Int64?
    var request: CrossDeviceJSONValue?
    var snapshot: CrossDeviceJSONValue?
    var phase: String?
    var approvalStatus: String?
    var summaryFailed: Bool?
    var missingAttachment: Bool?
    var attachmentRefs: [String]?
    var requiredFeature: String?
    var requiredVersion: Int?
    // Local SQLite fields. Never accept message identifiers from the network.
    var visibleMessageId: String?
    var cardMessageId: String?

    var committed: Bool { ["committed", "projected", "acked"].contains(state ?? "") }
    var supported: Bool {
        (requiredFeature == nil || requiredFeature == Self.feature) && (requiredVersion ?? 1) == 1
    }

    func validate(device: String, source: String, conversation: String, task: String) throws {
        guard supported, taskId == task, !task.isEmpty, !eventId.isEmpty,
              owner == device, origin.deviceId == device, executor == source, !source.isEmpty,
              UUID(uuidString: conversation) != nil, origin.conversationId.lowercased() == conversation.lowercased(),
              scope == "collaboration", resultVersion > 0, revision >= 0, (claimEpoch ?? 0) >= 0,
              ["raw", "summary", "silent"].contains(deliveryMode) else { throw MacGatewayError.invalidResponse }
    }

    func encoding<T: Encodable>(_ body: T) throws -> Data {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        var fields = try decoder.decode([String: CrossDeviceJSONValue].self, from: encoder.encode(body))
        let envelope = try decoder.decode([String: CrossDeviceJSONValue].self, from: encoder.encode(self))
        fields.merge(envelope) { _, value in value }
        return try encoder.encode(fields)
    }

    static func recoveryRef<T: Encodable>(_ payload: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(payload), as: UTF8.self)
    }

    func json() throws -> String {
        String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
    }
}

extension MacGatewayClient {
    enum ReportAction: String { case claim, renew, prepare, commit, project, ack, fail }

    func delivery(task: String, version: Int32 = 1, workItem: Bool = false) async throws -> IOSCollabDelivery {
        let key = workItem ? "workItemId" : "taskId"
        guard let id = task.addingPercentEncoding(withAllowedCharacters: .alphanumerics) else {
            throw MacGatewayError.invalidResponse
        }
        let data = try await sendData("GET", "/v2/cross-device/delivery?\(key)=\(id)&resultVersion=\(version)",
                                      headers: IOSCollabDelivery.headers)
        let row = try JSONDecoder().decode(IOSCollabDelivery.self, from: data)
        guard row.realm == "cloud", row.resultVersion == version, row.deliveryId?.isEmpty == false,
              (workItem ? row.aliases.workItemId : row.taskId) == task else { throw MacGatewayError.invalidResponse }
        return row
    }

    func transition(_ action: ReportAction, row: IOSCollabDelivery, requestID: String? = nil,
                    answerRef: String? = nil) async throws -> IOSCollabDelivery {
        struct Command: Encodable {
            let taskId: String, resultVersion: Int32, deliveryId: String, claimEpoch: Int64
            let claimRequestId: String?, answerRef: String?
        }
        guard let id = row.deliveryId, let epoch = row.claimEpoch, epoch >= 0, epoch < Int64.max,
              row.realm == "cloud", row.supported,
              action == .project || action == .ack || (row.deliveryMode == "summary" && requestID?.isEmpty == false)
        else { throw MacGatewayError.invalidResponse }
        let command = Command(taskId: row.taskId, resultVersion: row.resultVersion, deliveryId: id,
                              claimEpoch: epoch, claimRequestId: requestID, answerRef: answerRef)
        let response = try await requestData("POST", "/v2/cross-device/delivery/\(action.rawValue)",
            bodyData: try JSONEncoder().encode(command), headers: IOSCollabDelivery.headers)
        if response.status == 409 { throw IOSCollabConflict.staleClaim }
        guard (200..<300).contains(response.status) else { throw Self.mappedHTTPError(from: response) }
        let updated = try JSONDecoder().decode(IOSCollabDelivery.self, from: response.data)
        guard updated.deliveryId == id, updated.taskId == row.taskId, updated.resultVersion == row.resultVersion,
              updated.origin == row.origin, updated.owner == row.owner, updated.executor == row.executor,
              updated.realm == row.realm, updated.deliveryMode == row.deliveryMode, updated.supported,
              updated.claimEpoch == (action == .claim ? epoch + 1 : epoch),
              action == .fail ? updated.state == "ready" && updated.claimRequestId == nil : requestID == nil || updated.claimRequestId == requestID else { throw MacGatewayError.invalidResponse }
        return updated
    }
}

struct IOSCollabDispatchRejection: Error {
    let reason: MacGatewayError
}

enum IOSCollabConflict: Error { case staleClaim, detailOnly }

struct IOSCollabAlias: Codable {
    let realm: String, aliasType: String, aliasValue: String, taskId: String
    let originDeviceId: String, targetConversationId: String
    var anchorMessageId: String?
}

struct IOSCollabProjection: Decodable {
    var status: String
    let deliveryId: String
    let visibleMessageId: String?
    let inserted: Bool?
    let cardUpdated: Bool?
    var complete: Bool { ["projected", "acked", "orphaned", "superseded"].contains(status) }
}

struct IOSPendingDelivery: Decodable {
    let eventId: String, deliveryMode: String, messageKind: String
    let revision: Int64
    let taskId: String, deliveryId: String, state: String, sourceDeviceId: String, targetConversationId: String
    let resultVersion: Int32
    let payloadRef: String?
}

extension IOSConversationStore {
    func bindAlias(_ alias: IOSCollabAlias) async throws {
        let json = String(decoding: try JSONEncoder().encode(alias), as: UTF8.self)
        guard try await storage.bindCollabAlias(json: json).boolValue else { throw MacGatewayError.invalidResponse }
    }

    func alias(realm: String, type: String, value: String) async throws -> IOSCollabAlias? {
        guard let raw = try await storage.resolveCollabAlias(realm: realm, type: type, value: value) else { return nil }
        return try JSONDecoder().decode(IOSCollabAlias.self, from: Data(raw.utf8))
    }

    func projection(_ row: IOSCollabDelivery) async throws -> IOSCollabProjection? {
        guard let json = try await storage.collabProjection(realm: row.realm, taskId: row.taskId,
                                                          resultVersion: row.resultVersion) else { return nil }
        return try JSONDecoder().decode(IOSCollabProjection.self, from: Data(json.utf8))
    }

    func pendingDeliveries(realm: String) async throws -> [IOSPendingDelivery] {
        let json = try await storage.pendingCollabDeliveries(realm: realm, limit: 200)
        return try JSONDecoder().decode([IOSPendingDelivery].self, from: Data(json.utf8))
    }

    func receiveDelivery(_ row: IOSCollabDelivery, realm: String, device: String,
                         source: String, conversation: String) async throws -> IOSCollabProjection {
        let json = try await storage.receiveCollabEvent(json: row.json(), verifiedRealm: realm, verifiedSource: source,
            localDevice: device, verifiedConversation: conversation)
        return try JSONDecoder().decode(IOSCollabProjection.self, from: Data(json.utf8))
    }

    func collabCounts() throws -> [String: Int64] {
        try JSONDecoder().decode([String: Int64].self, from: Data(storage.collabDiagnostics().utf8))
    }
}
