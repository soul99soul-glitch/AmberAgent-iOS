import Foundation

/// Local-only L1. The host supplies a technical problem description, never a conversation,
/// autonomous intent or private note. No MCP discovery, approvals or timers during drafting.
@MainActor struct DesktopAutonomyDevDraft {
    struct Proposal: Codable, Equatable {
        var title: String
        var problem: String
        var expectedBehavior: String
        var evidence = ""
        var affectedPlatforms: [String] = []
        var existingAlternatives: [String] = []
        var acceptanceCriteria: [String] = []
        var risk = ""

        fileprivate func sanitized() throws -> Self {
            func clean(_ text: String) -> String {
                DesktopBackgroundWork.redact(text)
                    .replacingOccurrences(of: #"(?i)(?:https?://|file:/{2}|/Users/|~/|/private/|/Volumes/)\S+|[\w.+-]+@[\w.-]+\.\w+"#,
                                          with: "[REDACTED]", options: .regularExpression)
                    .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            }
            let result = Self(title: clean(title), problem: clean(problem), expectedBehavior: clean(expectedBehavior),
                              evidence: clean(evidence), affectedPlatforms: affectedPlatforms.map(clean),
                              existingAlternatives: existingAlternatives.map(clean),
                              acceptanceCriteria: acceptanceCriteria.map(clean), risk: clean(risk))
            guard !result.title.isEmpty, !result.problem.isEmpty, !result.expectedBehavior.isEmpty else {
                throw CocoaError(.coderInvalidValue)
            }
            return result
        }

        // Changing supporting observations alone does not manufacture a second requirement.
        @MainActor fileprivate func key() throws -> String {
            let fields = [problem, expectedBehavior] + affectedPlatforms.map { $0.lowercased() }.sorted()
            return DesktopSynaraWatchMCP.digest(String(decoding: try JSONEncoder().encode(fields), as: UTF8.self))
        }
    }

    /// Host-selected, authenticated External MCP integration and explicit requirement inbox.
    /// A generic MCP server, a project URL or a task_watch binding alone is insufficient.
    struct Inbox: Codable, Equatable {
        let serverID: UUID
        let integrationID: String
        let projectID: String
        let threadID: String
    }

    struct Draft: Codable, Equatable {
        let id: String
        let proposal: Proposal
        fileprivate(set) var destination: Inbox?
        fileprivate(set) var externalID: String?
        fileprivate(set) var threadStatus: String?
    }

    enum Submission: Equatable {
        case draftOnly, denied, unknown
        case delivered(messageID: String, threadStatus: String)
    }

    private let root: URL
    init(directory: URL, identityID: UUID) {
        root = directory.appendingPathComponent("autonomy/dev-drafts/\(identityID.uuidString)", isDirectory: true)
    }

    func draft(_ proposal: Proposal) throws -> Draft {
        let safe = try proposal.sanitized()
        let key = try safe.key()
        return try update(key) { $0 ?? Draft(id: key, proposal: safe) }
    }

    /// Re-read under a local lock before every change. A failed read never resets an in-flight send.
    private func update(_ key: String, _ edit: (Draft?) throws -> Draft) throws -> Draft {
        guard key.wholeMatch(of: /[0-9a-f]{64}/) != nil else { throw CocoaError(.coderInvalidValue) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let fd = open(root.path, O_RDONLY)
        guard fd >= 0 else { throw CocoaError(.fileReadUnknown) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = root.appendingPathComponent(key + ".json")
        var prior: Draft?
        if FileManager.default.fileExists(atPath: file.path) {
            let value = try JSONDecoder().decode(Draft.self, from: Data(contentsOf: file))
            guard value.id == key, try value.proposal.key() == key else { throw CocoaError(.fileReadCorruptFile) }
            prior = value
        }
        let next = try edit(prior)
        if prior != next { try JSONEncoder().encode(next).write(to: file, options: .atomic) }
        return next
    }

    /// Explicit L2 submission only. A lost reply permanently changes subsequent calls to read-only reconciliation.
    func submit(_ id: String, inbox: Inbox?, manager: DesktopMCPManager,
                authorization: DesktopAutonomyAuthorization) async throws -> Submission {
        try authorization.check()
        let draft = try update(id) { value in
            guard let value else { throw CocoaError(.fileNoSuchFile) }
            return value
        }
        // A matching title or copied request marker cannot authenticate another integration's message.
        if let destination = draft.destination, destination != inbox || draft.externalID == nil { return .unknown }
        if let external = draft.externalID, let status = draft.threadStatus {
            return .delivered(messageID: external, threadStatus: status)
        }
        let fallback: Submission = draft.destination == nil ? .draftOnly : .unknown
        guard let inbox, [inbox.integrationID, inbox.projectID, inbox.threadID].allSatisfy({
            !$0.isEmpty && !$0.contains(where: \.isWhitespace) && DesktopBackgroundWork.redact($0) == $0
        }), let server = manager.store.servers.first(where: { $0.id == inbox.serverID }),
              server.enabled, server.transport == .stdio, manager.statusByServer[inbox.serverID] == .connected,
              zip(server.arguments, server.arguments.dropFirst()).contains(where: { $0 == "mcp" && $1 == "serve" }),
              Set(server.tools.filter(\.enabled).map(\.name)).isSuperset(of:
                    ["synara_overview", "synara_read_task"] + (draft.destination == nil ? ["synara_send_message"] : []))
        else { return fallback }

        let requestID = "amber-requirement-" + draft.id
        var publicFields = try draft.proposal.sanitized()
        publicFields.evidence = ""
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let text = requestID + "\n仅提交需求供评估，未授权开发、合并或发布。\n" +
            String(decoding: try encoder.encode(publicFields), as: UTF8.self)
        var scope = ["server_id": inbox.serverID.uuidString, "integration": inbox.integrationID,
                     "project": inbox.projectID, "thread": inbox.threadID, "requestId": requestID]
        if draft.destination == nil { scope["message"] = text }
        let approval = DesktopToolApproval(id: UUID().uuidString, name: "mcp_call_tool",
            arguments: String(decoding: try encoder.encode(scope), as: UTF8.self),
            reason: draft.destination == nil ? "向指定 Synara 线程提交一次需求并核对回执" : "核对 Synara 需求回执")
        guard try await authorization.request(approval) else { return .denied }

        func call<T: Decodable>(_ name: String, _ arguments: [String: Any]) async throws -> T {
            try authorization.check()
            guard manager.statusByServer[inbox.serverID] == .connected, manager.store.servers.contains(server) else {
                throw CancellationError()
            }
            let args = try JSONSerialization.data(withJSONObject: ["server_id": inbox.serverID.uuidString,
                                                                    "name": name, "arguments": arguments])
            let raw = try await manager.perform(name: "mcp_call_tool", argumentsJSON: String(decoding: args, as: UTF8.self))
            try authorization.check()
            let envelope = try JSONDecoder().decode(Envelope.self, from: Data(raw.utf8))
            guard envelope.isError != true, envelope.content.count == 1,
                  let part = envelope.content.first, part.type == "text" else { throw CocoaError(.coderReadCorrupt) }
            return try JSONDecoder().decode(T.self, from: Data(part.text.utf8))
        }
        func read() async throws -> DesktopSynaraWatchMCP.ThreadDetail {
            let detail: DesktopSynaraWatchMCP.ThreadDetail = try await call("synara_read_task",
                ["threadId": inbox.threadID, "messageLimit": 20, "maxMessageChars": 256])
            guard detail.projectId == inbox.projectID, detail.threadId == inbox.threadID,
                  detail.parentThreadId == nil, !detail.archived, !detail.status.isEmpty else {
                throw CocoaError(.coderReadCorrupt)
            }
            return detail
        }
        var reserved = draft.destination != nil
        do {
            let overview: Overview = try await call("synara_overview", [:])
            guard overview.integration.integrationId == inbox.integrationID,
                  overview.projects.contains(where: { $0.projectId == inbox.projectID }),
                  overview.integration.capabilities.contains("tasks:read") else { return fallback }
            var detail = try await read()
            var accepted = draft.externalID
            if !reserved {
                guard overview.integration.capabilities.contains("tasks:message") else { return .draftOnly }
                try authorization.check()
                _ = try update(id) { prior in
                    guard prior == draft else { throw CancellationError() }
                    var pending = draft
                    pending.destination = inbox
                    return pending
                }
                reserved = true
                let reply: Accepted = try await call("synara_send_message",
                    ["threadId": inbox.threadID, "requestId": requestID, "message": text])
                guard reply.threadId == inbox.threadID, Self.externalID(reply.messageId) else { return .unknown }
                accepted = reply.messageId
                _ = try update(id) { prior in
                    guard var value = prior, value.destination == inbox else { throw CancellationError() }
                    value.externalID = reply.messageId
                    return value
                }
                detail = try await read()
            }
            guard let accepted, let message = detail.messages.first(where: {
                $0.role == "user" && Self.externalID($0.messageId) &&
                    accepted == $0.messageId && $0.text.hasPrefix(requestID + "\n")
            }) else { return .unknown }
            try authorization.check()
            _ = try update(id) { prior in
                guard var value = prior, value.destination == inbox else { throw CancellationError() }
                value.externalID = message.messageId
                value.threadStatus = detail.status
                return value
            }
            return .delivered(messageID: message.messageId, threadStatus: detail.status)
        } catch {
            try authorization.check()
            return reserved ? .unknown : .draftOnly
        }
    }

    private static func externalID(_ value: String) -> Bool {
        value.wholeMatch(of: /external:[A-Za-z0-9_-]{1,192}:message/) != nil
    }
    private struct Overview: Decodable {
        struct Integration: Decodable { let integrationId: String; let capabilities: [String] }
        struct Project: Decodable { let projectId: String }
        let integration: Integration
        let projects: [Project]
    }
    private struct Accepted: Decodable { let threadId, messageId: String }
    private struct Envelope: Decodable {
        struct Part: Decodable { let type, text: String }
        let content: [Part]
        let isError: Bool?
    }
}
