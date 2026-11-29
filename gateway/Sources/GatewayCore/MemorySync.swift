import Foundation

/// C-MEM-V1 cross-device memory sync wire types and shared policy helpers.
/// Matches `cloud-daemon` `/v2/memory/changes` and `/v2/memory/batch` JSON contracts.
public enum MemorySyncContract {
    public static let maxBatchOps = 50
    public static let maxBatchBytes = 128 * 1024
    public static let maxChangesLimit = 200
    public static let maxContentLength = 8_000
    public static let localTombstoneRetentionMs: Int64 = 30 * 24 * 60 * 60 * 1_000

    public static let syncableScopes: Set<String> = ["core", "long_term"]
    public static let syncableKinds: Set<String> = ["user", "feedback", "project", "reference", "routine", "note"]

    public static func isEligible(scope: String, kind: String, localOnly: Bool, content: String) -> Bool {
        guard !localOnly else { return false }
        guard syncableScopes.contains(scope.lowercased()), syncableKinds.contains(kind.lowercased()) else {
            return false
        }
        return !isSensitiveMemoryContent(content)
    }

    public static func isSensitiveMemoryContent(_ content: String) -> Bool {
        let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lowered = trimmed.lowercased()
        if lowered.contains("<redacted>")
            || lowered.contains("[redacted]")
            || trimmed.contains("«已脱敏»")
            || trimmed.contains("__MASKED_BY_AMBERAGENT_IOS__")
        {
            return true
        }
        let patterns = [
            #"(?i)(password|passwd|secret|api[_\s-]?key|access[_\s-]?token|refresh[_\s-]?token|private[_\s-]?key|webhook[_\s-]?secret|bot[_\s-]?token|app[_\s-]?secret|验证码|otp|口令|密码|银行卡|身份证)"#,
            #"\bsk-[A-Za-z0-9_\-]{12,}"#,
            #"\b(?:gh[pousr]_[A-Za-z0-9]{12,}|glpat-[A-Za-z0-9_\-]{12,}|xox[abprs]-[A-Za-z0-9\-]{10,})"#,
            #"\b(?:AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{24,})"#,
            #"\beyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}"#,
            #"whsec_[0-9a-f]{64}"#,
            #"(?i)\b(?:Bearer|Basic)\s+[A-Za-z0-9._~+/=\-]{8,}"#,
        ]
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern),
               regex.firstMatch(in: trimmed, range: range) != nil
            {
                return true
            }
        }
        return false
    }
}

public struct SyncMemoryRecord: Codable, Equatable, Sendable {
    public var uid: String
    public var rev: Int64
    public var scope: String
    public var kind: String
    public var content: String
    public var pinned: Bool
    public var archived: Bool
    public var deleted: Bool
    public var expiresAt: Int64?
    public var confidence: Double
    public var createdAtMs: Int64
    public var updatedAtMs: Int64
    public var originDeviceId: String

    public init(
        uid: String,
        rev: Int64 = 0,
        scope: String,
        kind: String,
        content: String,
        pinned: Bool = false,
        archived: Bool = false,
        deleted: Bool = false,
        expiresAt: Int64? = nil,
        confidence: Double = 1.0,
        createdAtMs: Int64 = 0,
        updatedAtMs: Int64 = 0,
        originDeviceId: String = ""
    ) {
        self.uid = uid
        self.rev = rev
        self.scope = scope
        self.kind = kind
        self.content = content
        self.pinned = pinned
        self.archived = archived
        self.deleted = deleted
        self.expiresAt = expiresAt
        self.confidence = confidence
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.originDeviceId = originDeviceId
    }

    private enum CodingKeys: String, CodingKey {
        case uid, rev, scope, kind, content, pinned, archived, deleted
        case expiresAt, confidence, createdAtMs, updatedAtMs, originDeviceId
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uid = try c.decode(String.self, forKey: .uid)
        rev = try c.decodeIfPresent(Int64.self, forKey: .rev) ?? 0
        scope = try c.decodeIfPresent(String.self, forKey: .scope) ?? "long_term"
        kind = try c.decodeIfPresent(String.self, forKey: .kind) ?? "note"
        content = try c.decodeIfPresent(String.self, forKey: .content) ?? ""
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        archived = try c.decodeIfPresent(Bool.self, forKey: .archived) ?? false
        deleted = try c.decodeIfPresent(Bool.self, forKey: .deleted) ?? false
        expiresAt = try c.decodeIfPresent(Int64.self, forKey: .expiresAt)
        confidence = try c.decodeIfPresent(Double.self, forKey: .confidence) ?? 1.0
        createdAtMs = try c.decodeIfPresent(Int64.self, forKey: .createdAtMs) ?? 0
        updatedAtMs = try c.decodeIfPresent(Int64.self, forKey: .updatedAtMs) ?? createdAtMs
        originDeviceId = try c.decodeIfPresent(String.self, forKey: .originDeviceId) ?? ""
    }
}

public struct MemoryChangesResponse: Codable, Equatable, Sendable {
    public var items: [SyncMemoryRecord]
    public var nextRev: Int64
    public var hasMore: Bool
    public var resetRequired: Bool

    public init(
        items: [SyncMemoryRecord],
        nextRev: Int64,
        hasMore: Bool,
        resetRequired: Bool = false
    ) {
        self.items = items
        self.nextRev = nextRev
        self.hasMore = hasMore
        self.resetRequired = resetRequired
    }

    private enum CodingKeys: String, CodingKey {
        case items, nextRev, hasMore, resetRequired
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        items = try c.decodeIfPresent([SyncMemoryRecord].self, forKey: .items) ?? []
        nextRev = try c.decodeIfPresent(Int64.self, forKey: .nextRev) ?? 0
        hasMore = try c.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        resetRequired = try c.decodeIfPresent(Bool.self, forKey: .resetRequired) ?? false
    }
}

public struct MemoryBatchOp: Codable, Equatable, Sendable {
    public var opId: String
    public var uid: String
    public var baseRev: Int64
    public var op: String
    public var record: SyncMemoryRecord?

    public init(
        opId: String,
        uid: String,
        baseRev: Int64,
        op: String,
        record: SyncMemoryRecord? = nil
    ) {
        self.opId = opId
        self.uid = uid
        self.baseRev = baseRev
        self.op = op
        self.record = record
    }
}

public struct MemoryBatchRequest: Codable, Equatable, Sendable {
    public var ops: [MemoryBatchOp]

    public init(ops: [MemoryBatchOp]) {
        self.ops = ops
    }
}

public struct MemoryBatchOpResult: Codable, Equatable, Sendable {
    public var opId: String
    public var uid: String
    public var status: String
    public var rev: Int64
    public var canonicalUid: String?
    public var current: SyncMemoryRecord?
    public var reason: String?

    public init(
        opId: String,
        uid: String,
        status: String,
        rev: Int64,
        canonicalUid: String? = nil,
        current: SyncMemoryRecord? = nil,
        reason: String? = nil
    ) {
        self.opId = opId
        self.uid = uid
        self.status = status
        self.rev = rev
        self.canonicalUid = canonicalUid
        self.current = current
        self.reason = reason
    }
}

public struct MemoryBatchResponse: Codable, Equatable, Sendable {
    public var results: [MemoryBatchOpResult]
    public var memoryRev: Int64

    public init(results: [MemoryBatchOpResult], memoryRev: Int64) {
        self.results = results
        self.memoryRev = memoryRev
    }
}
