import Foundation

enum MiniAppFailure: LocalizedError {
    case denied, invalid, busy, notFound, conflict, storage
    case alreadyExists([IOSMiniAppRecord])
    case replay(IOSMiniAppRecord)

    var errorDescription: String? {
        switch self {
        case .denied: "denied"
        case .invalid: "invalid_arguments"
        case .busy: "busy"
        case .notFound: "not_found"
        case .conflict: "conflict"
        case .storage: "storage_error"
        case .alreadyExists(let apps):
            "already_exists " + apps.map { "\($0.title) (\($0.id))" }.joined(separator: "、")
        case .replay(let app): "已创建 \(app.title) (\(app.id))"
        }
    }

    static func code(_ error: Error) -> String {
        switch error {
        case let failure as MiniAppFailure: failure.localizedDescription
        case IOSMiniAppStoreError.sharedValueTooLarge, IOSMiniAppStoreError.sharedNamespaceFull: "quota_exceeded"
        case IOSMiniAppStoreError.invalidSharedKey, IOSMiniAppStoreError.invalidOutput,
             is MiniAppHtmlValidator.ValidationError, is DecodingError: "invalid_arguments"
        case IOSMiniAppStoreError.staleVersion: "conflict"
        default: "storage_error"
        }
    }
}

typealias MiniAppFields = [String: IOSMiniAppJSONValue]

extension IOSMiniAppJSONValue {
    fileprivate func redactedForTool(key: String? = nil) -> Self {
        if let key, IOSCredentialRedactor.isHeaderSensitive(key) {
            return .string(IOSCredentialRedactor.redactionMask)
        }
        switch self {
        case .string(let text):
            return .string(IOSCredentialRedactor.redactCredentials(text))
        case .array(let items):
            return .array(items.map { $0.redactedForTool() })
        case .object(let fields):
            return .object(fields.reduce(into: MiniAppFields()) { result, field in
                result[field.key] = field.value.redactedForTool(key: field.key)
            })
        default:
            return self
        }
    }

    var dataType: String {
        switch self {
        case .object: "object"
        case .array: "array"
        case .string: "string"
        case .number: "number"
        case .bool: "boolean"
        case .null: "null"
        }
    }

    func jsonText() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }
}

extension IOSMiniAppRepository {
    func allowedStores(_ app: IOSMiniAppRecord, policy: IOSMiniAppBridgePolicy) -> [String] {
        ["sharedStore", "storage"].filter {
            policy.miniAppEnabled && ($0 == "storage" ? policy.storageEnabled : policy.sharedStoreEnabled)
                && app.permissions.contains($0) && grantDecision(appId: app.id, permission: $0) != .deny
        }
    }

    // Offsets count Unicode scalars, so a page never splits UTF-8.
    func chunk(_ text: String, offset: IOSMiniAppJSONValue?) throws -> MiniAppFields {
        let start: Int
        if let offset {
            guard case .number(let value) = offset, let index = Int(exactly: value), index >= 0 else {
                throw MiniAppFailure.invalid
            }
            start = index
        } else { start = 0 }
        let scalars = text.unicodeScalars
        guard start <= scalars.count else { throw MiniAppFailure.invalid }
        let piece = scalars.dropFirst(start).prefix(1200)
        let next = start + piece.count
        return ["offset": .number(Double(start)), "chunk": .string(String(piece)),
                "nextOffset": next < scalars.count ? .number(Double(next)) : .null]
    }

    private func entry(_ key: String, _ value: IOSMiniAppJSONValue?, offset: IOSMiniAppJSONValue? = nil,
                       forPage: Bool) throws -> MiniAppFields {
        var result: MiniAppFields = ["key": .string(key), "found": .bool(value != nil), "etag": .string("absent")]
        guard let value else { return result }
        // CAS always compares the original. Only agent reads use the sanitized representation.
        let raw = try value.jsonText()
        result["etag"] = .string(sha256(raw))
        let visible = forPage ? value : value.redactedForTool(key: key)
        let text = try (visible == value ? raw : visible.jsonText())
        if !forPage && (text.utf8.count > 5000 || offset != nil) {
            result["segmented"] = .bool(true)
            result.merge(try chunk(text, offset: offset)) { _, new in new }
        } else {
            result["value"] = visible
        }
        return result
    }

    func queryData(id: String, stores: [String], keysOnly: Bool, args: MiniAppFields,
                   forPage: Bool = false) throws -> MiniAppFields {
        try checkReady(id)
        let key = args["key"]?.stringValue
        let prefix = args["prefix"]?.stringValue
        if !keysOnly {
            guard stores.count == 1, (args["key"] == nil) != (args["prefix"] == nil), (key == nil) != (prefix == nil) else { throw MiniAppFailure.invalid }
            if let key {
                guard try validateSharedKey(key) == key else { throw MiniAppFailure.invalid }
                let value = try currentValue(id, stores[0], key)
                return try entry(key, value, offset: args["offset"], forPage: forPage)
            }
            guard let prefix, try validateSharedKey(prefix) == prefix else { throw MiniAppFailure.invalid }
        }
        let cursor = args["cursor"]?.stringValue ?? ""
        var items: [IOSMiniAppJSONValue] = []
        var bytes = 0
        var last = ""
        for store in stores.sorted() {
            for row in dataRows(id, store: store).sorted(by: { $0.key < $1.key }) {
                let position = store + "/" + row.key
                guard position > cursor, row.key.hasPrefix(prefix ?? "") else { continue }
                var item: MiniAppFields = ["store": .string(store), "key": .string(row.key), "type": .string(row.value.dataType)]
                if !keysOnly {
                    item = try entry(row.key, row.value, forPage: forPage)
                    if item["segmented"] != nil {
                        item["chunk"] = nil
                        item["nextOffset"] = nil
                    }
                }
                let encoded = IOSMiniAppJSONValue.object(item)
                bytes += encoded.byteCount
                if !items.isEmpty && bytes > (forPage ? 64000 : 6000) {
                    return ["items": .array(items), "nextCursor": .string(last)]
                }
                items.append(encoded)
                last = position
            }
        }
        return ["items": .array(items), "nextCursor": .null]
    }

    private func currentValue(_ id: String, _ store: String, _ key: String) throws -> IOSMiniAppJSONValue? {
        try store == "storage" ? storageGet(appId: id, key: key) : sharedGet(appId: id, namespace: nil, key: key)
    }

    func mutateData(id: String, store: String, args: MiniAppFields, forPage: Bool = false) throws -> MiniAppFields {
        try checkReady(id)
        guard ["storage", "sharedStore"].contains(store), let key = args["key"]?.stringValue,
              try validateSharedKey(key) == key, let op = args["op"]?.stringValue else { throw MiniAppFailure.invalid }
        let old = try currentValue(id, store, key)
        let match = args["ifMatch"]?.stringValue
        let next: IOSMiniAppJSONValue?
        switch op {
        case "append":
            guard let value = args["value"] else { throw MiniAppFailure.invalid }
            guard old == nil || old == value else { throw MiniAppFailure.conflict }
            next = value
        case "delete", "patch", "upsert":
            guard old != nil || op == "upsert" else { throw MiniAppFailure.notFound }
            let tag = try old.map { sha256(try $0.jsonText()) } ?? "absent"
            guard match == tag else { throw MiniAppFailure.conflict }
            if op == "delete" {
                next = nil
            } else if op == "patch" {
                guard case .object(var object) = old, case .object(let fields) = args["value"] else {
                    throw MiniAppFailure.invalid
                }
                object.merge(fields) { _, new in new }
                next = .object(object)
            } else {
                guard let value = args["value"] else { throw MiniAppFailure.invalid }
                next = value
            }
        default: throw MiniAppFailure.invalid
        }
        if old != next {
            if let next {
                if store == "storage" { try storageSet(appId: id, key: key, value: next) }
                else { try sharedSet(appId: id, namespace: nil, key: key, value: next) }
            } else if store == "storage" {
                try storageRemove(appId: id, key: key)
            } else {
                try sharedRemove(appId: id, namespace: nil, key: key)
            }
        }
        let saved = try currentValue(id, store, key)
        guard saved == next else { throw MiniAppFailure.storage }
        var result = try entry(key, saved, forPage: forPage)
        result["ok"] = .bool(true)
        result["changed"] = .bool(old != saved)
        result["appId"] = .string(id)
        result["store"] = .string(store)
        result["op"] = .string(op)
        return result
    }
}
