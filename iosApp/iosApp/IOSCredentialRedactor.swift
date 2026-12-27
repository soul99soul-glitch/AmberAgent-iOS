import Foundation

/// iOS-only scheme B credential redactor (parity with Android
/// `BackupSettingsRedactor`). Walks a Settings JSON tree and masks any value
/// whose key is credential-bearing (apiKey/password/secret/token/...), plus
/// header entries whose name is a credential header (Authorization/x-api-key/...).
///
/// Used on the iOS persist path (`IOSSharedSettingsStore.restoreSnapshot`) so
/// credentials never reach UserDefaults plaintext. The in-memory `Settings`
/// keeps real credentials (the running app needs them); only the persisted form
/// is redacted. Real values live in a Keychain side-table (`IOSCredentialSideTable`)
/// and are rehydrated on load. (locked_decision: iOS-only; shared
/// ProviderSetting is NOT modified.)
///
/// P0.5 ships this as the slice template for all credential classes; P2 extends
/// coverage to search/TTS/MCP/assistant-header classes.
enum IOSCredentialRedactor {
    static let mask = "__MASKED_BY_AMBERAGENT_IOS__"
    static let googleAuthorizationKeyPattern = #"(?<![A-Za-z0-9_])AQ\.[A-Za-z0-9_-]{20,}(?:\.[A-Za-z0-9_-]+)*"#
    // A separate sentinel keeps JSON-valued credentials distinguishable from
    // legacy raw strings, including strings that happen to contain valid JSON.
    private static let jsonMask = "__MASKED_BY_AMBERAGENT_IOS_JSON__"

    static let redactionMask = "[REDACTED]"

    /// 统一凭据脱敏：覆盖私钥块、Bearer、sk- 等常见前缀、URL 敏感参数与 userinfo、
    /// 以及 api_key/token/secret/password 赋值。
    static func redactCredentials(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var output = text

        // 1. PEM / OpenSSH 私钥块（含完整块与被截断的未闭合块）
        output = replacingRegex(
            #"(?is)-----BEGIN [A-Z0-9 _-]*PRIVATE KEY-----.*?-----END [A-Z0-9 _-]*PRIVATE KEY-----"#,
            in: output,
            with: redactionMask
        )
        output = replacingRegex(
            #"(?is)-----BEGIN [A-Z0-9 _-]*PRIVATE KEY-----[\s\S]*$"#,
            in: output,
            with: redactionMask
        )

        // 2. URL 中的 basic-auth user:password@host 与敏感 query/fragment 参数
        output = replacingRegex(
            #"(?i)(https?://[^/\s:@]+:)(?!\[REDACTED\])([^@\s/]+)(@)"#,
            in: output,
            with: "$1\(redactionMask)$3"
        )
        output = replacingRegex(
            #"(?i)([?&;#](?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|id[_-]?token|client[_-]?secret|token|secret|password|passwd|pwd|key|sig|signature)=)(?!\[REDACTED\])([^&#\s"'<>)\]]+)"#,
            in: output,
            with: "$1\(redactionMask)"
        )

        // 3. Authorization: Bearer <token>
        output = replacingRegex(
            #"(?i)(\bBearer\s+)(?!\[REDACTED\])[A-Za-z0-9._~+/=-]{6,}"#,
            in: output,
            with: "$1\(redactionMask)"
        )

        // 4. sk- 及常见平台密钥前缀 / JWT
        output = replacingRegex(
            #"\bsk-[A-Za-z0-9_\-]{8,}"#,
            in: output,
            with: redactionMask
        )
        output = replacingRegex(
            #"\b(?:gh[pousr]_[A-Za-z0-9]{12,}|glpat-[A-Za-z0-9_\-]{12,}|xox[abprs]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{20,}|eyJ[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,}\.[A-Za-z0-9_\-]{8,})"#,
            in: output,
            with: redactionMask
        )
        output = replacingRegex(googleAuthorizationKeyPattern, in: output, with: redactionMask)

        // 5. api_key / token / secret / password 赋值（JSON、YAML、env、shell、header）与 CLI 参数
        output = replacingRegex(
            #"(?i)(["']?\b(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|id[_-]?token|client[_-]?secret|secret[_-]?key|private[_-]?key|token|secret|password|passwd|passphrase)\b["']?\s*[:=]\s*["']?)(?!\[REDACTED\]|\*{4}|\(clear\)|\(redacted\))([^"'\s,;}\]\n]+)"#,
            in: output,
            with: "$1\(redactionMask)"
        )
        output = replacingRegex(
            #"(?i)(--(?:api[_-]?key|access[_-]?token|refresh[_-]?token|auth[_-]?token|client[_-]?secret|token|secret|password|passwd|passphrase)\s+["']?)(?!\[REDACTED\])([^"'\s,;}\]\n]+)"#,
            in: output,
            with: "$1\(redactionMask)"
        )

        return output
    }

    /// Filter strings before JSON encoding so redaction never consumes a closing
    /// quote or a sibling field (in particular for unterminated private keys).
    static func redactToolPayload(_ fields: [String: Any]) -> [String: Any] {
        func redact(_ value: Any) -> Any {
            if let text = value as? String { return redactCredentials(text) }
            if let rows = value as? [Any] { return rows.map(redact) }
            if let object = value as? [String: Any] { return redactToolPayload(object) }
            return value
        }
        var output: [String: Any] = [:]
        for (key, value) in fields {
            output[key] = isSensitiveKey(key) ? redactionMask : redact(value)
        }
        return output
    }

    static func cachedRegex(_ pattern: String) -> NSRegularExpression? {
        CredentialRegexCache.shared.regex(pattern)
    }

    private static func replacingRegex(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = cachedRegex(pattern) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    /// Redacts credential-like tokens (Bearer tokens, key=value secrets, sk-* API keys)
    /// from free-form diagnostic or log text.
    static func redactLogText(_ raw: String) -> String {
        guard !raw.isEmpty else { return raw }
        let patterns: [(NSRegularExpression?, String)] = [
            (Self.bearerTokenRegex, "$1[REDACTED]"),
            (Self.keyValueSecretRegex, "$1[REDACTED]"),
            (Self.skApiKeyRegex, "[REDACTED]"),
        ]
        var result = raw
        for (regex, template) in patterns {
            guard let regex else { continue }
            let range = NSRange(result.startIndex..<result.endIndex, in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: template)
        }
        return result
    }

    private static let bearerTokenRegex = try? NSRegularExpression(
        pattern: #"(?i)\b(bearer\s+)[^\s"',;})]+"#
    )
    private static let keyValueSecretRegex = try? NSRegularExpression(
        pattern: #"(?i)\b((?:api[_-]?key|access[_-]?token|refresh[_-]?token|client[_-]?secret|token|secret|password|authorization)\s*[:=]\s*["']?)[^\s"',;})]+"#
    )
    private static let skApiKeyRegex = try? NSRegularExpression(
        pattern: #"\bsk-[A-Za-z0-9_-]{8,}\b"#
    )

    /// Returns a redacted copy of a Settings JSON string. Credentials are
    /// replaced with `mask`; all other content is preserved.
    static func redact(
        _ jsonString: String,
        storeCredential: ((String, String) -> Void)? = nil
    ) -> String {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return jsonString
        }
        let redacted = redactValue(object, path: "root", storeCredential: storeCredential)
        guard let result = try? JSONSerialization.data(withJSONObject: redacted, options: []) else {
            return jsonString
        }
        return String(data: result, encoding: .utf8) ?? jsonString
    }

    /// Replaces mask sentinels with their Keychain value. Missing values become
    /// empty strings so the persistence placeholder can never enter runtime.
    static func rehydrate(
        _ jsonString: String,
        loadCredential: (String) -> String?
    ) -> String {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return jsonString
        }
        return rehydratedJSON(object, original: jsonString, loadCredential: loadCredential)
    }

    #if os(iOS)
    /// Older installations stored provider and search keys by ID. Prefer those refs,
    /// falling back to the generic path in the same credential walk as headers and bodies.
    static func decodeSettings<Snapshot>(
        _ json: String,
        loadCredential: (String) -> String?,
        decode: (String) throws -> Snapshot
    ) throws -> (snapshot: Snapshot, hasPlaintextAPIKey: Bool) {
        guard let data = json.data(using: .utf8),
              var root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (try decode(json), false)
        }
        var hasPlaintext = false
        for group in ["providers", "searchServices"] {
            guard var rows = root[group] as? [[String: Any]] else { continue }
            for index in rows.indices {
                guard let key = rows[index]["apiKey"] as? String, !key.isEmpty else { continue }
                guard key == mask else {
                    hasPlaintext = true
                    continue
                }
                guard let id = rows[index]["id"] as? String else { continue }
                let ref = group == "providers"
                    ? IOSCredentialSideTable.providerApiKey(providerId: id.lowercased())
                    : IOSCredentialSideTable.searchServiceApiKey(serviceId: id.lowercased())
                if let value = loadCredential(ref) { rows[index]["apiKey"] = value }
            }
            root[group] = rows
        }
        let hydrated = rehydratedJSON(root, original: json) { path in
            loadCredential(IOSCredentialSideTable.settingsPath(path))
        }
        do {
            return (try decode(hydrated), hasPlaintext)
        } catch {
            // Keep the usable configuration and typed API keys if an incompatible generic
            // Keychain value prevents decoding, matching the legacy two-stage load.
            let typed = try JSONSerialization.data(withJSONObject: root)
            return (try decode(String(decoding: typed, as: UTF8.self)), hasPlaintext)
        }
    }
    #endif

    private static func rehydratedJSON(
        _ object: Any, original jsonString: String, loadCredential: (String) -> String?
    ) -> String {
        let hydrated = rehydrateValue(object, path: "root", loadCredential: loadCredential)
        guard let result = try? JSONSerialization.data(withJSONObject: hydrated, options: []) else {
            return jsonString
        }
        return String(data: result, encoding: .utf8) ?? jsonString
    }

    /// Returns the exact side-table paths represented by credential-bearing
    /// values in this Settings JSON. Stable item IDs/names are used instead of
    /// array offsets so deletion can remove only refs owned by the deleted item.
    static func activeCredentialPaths(in jsonString: String) -> Set<String> {
        guard let data = jsonString.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return []
        }
        var paths = Set<String>()
        collectCredentialPaths(object, path: "root", into: &paths)
        return paths
    }

    // MARK: - tree walk

    private static func redactValue(
        _ value: Any,
        path: String,
        storeCredential: ((String, String) -> Void)?
    ) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, val) in dict {
                let lowerKey = key.lowercased()
                let childPath = "\(path).\(key)"
                if isSensitiveKey(key) {
                    out[key] = redactSensitiveValue(
                        val,
                        path: childPath,
                        storeCredential: storeCredential
                    )
                } else if lowerKey == "headers" || lowerKey == "customheaders" || lowerKey == "custombodies" {
                    // Bodies use exact credential keys: max_tokens is a request
                    // option, whereas prefixed credential headers remain supported.
                    out[key] = redactHeaderCollection(
                        val,
                        path: childPath,
                        isBody: lowerKey == "custombodies",
                        storeCredential: storeCredential
                    )
                } else {
                    out[key] = redactValue(
                        val,
                        path: childPath,
                        storeCredential: storeCredential
                    )
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.enumerated().map { index, item in
                redactValue(
                    item,
                    path: arrayItemPath(base: path, index: index, item: item),
                    storeCredential: storeCredential
                )
            }
        }
        return value
    }

    private static func redactHeaderCollection(
        _ value: Any,
        path: String,
        isBody: Bool,
        storeCredential: ((String, String) -> Void)?
    ) -> Any {
        if let array = value as? [Any] {
            return array.enumerated().map { index, item in
                redactHeaderEntry(
                    item,
                    path: arrayItemPath(base: path, index: index, item: item),
                    isBody: isBody,
                    storeCredential: storeCredential
                )
            }
        }
        return redactValue(value, path: path, storeCredential: storeCredential)
    }

    private static func redactHeaderEntry(
        _ value: Any,
        path: String,
        isBody: Bool,
        storeCredential: ((String, String) -> Void)?
    ) -> Any {
        if let dict = value as? [String: Any] {
            let name = (dict["first"] as? String)
                ?? (dict["name"] as? String)
                ?? (dict["key"] as? String)
            if isBody ? isSensitiveBodyName(name) : isSensitiveHeaderName(name) {
                var out = dict
                for key in ["second", "value"] where out[key] != nil {
                    out[key] = redactSensitiveValue(
                        out[key]!,
                        path: "\(path).\(key)",
                        storeCredential: storeCredential
                    )
                }
                return out
            }
        }
        return redactValue(value, path: path, storeCredential: storeCredential)
    }

    private static func redactSensitiveValue(
        _ value: Any,
        path: String,
        storeCredential: ((String, String) -> Void)?
    ) -> Any {
        guard let string = value as? String else {
            guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
                  let json = String(data: data, encoding: .utf8) else { return mask }
            storeCredential?(path, json)
            return jsonMask
        }
        guard !string.isEmpty else { return string }
        guard string != mask, string != jsonMask else { return string }
        storeCredential?(path, string)
        return mask
    }

    private static func rehydrateSensitiveValue(
        _ value: Any,
        path: String,
        loadCredential: (String) -> String?
    ) -> Any {
        guard let string = value as? String, string == mask || string == jsonMask else { return value }
        guard let stored = loadCredential(path) else { return "" }
        guard string == jsonMask else { return stored }
        guard let data = stored.data(using: .utf8),
              let decoded = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else { return "" }
        return decoded
    }

    private static func rehydrateValue(
        _ value: Any,
        path: String,
        loadCredential: (String) -> String?
    ) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (key, val) in dict {
                let lowerKey = key.lowercased()
                let childPath = "\(path).\(key)"
                if isSensitiveKey(key) {
                    out[key] = rehydrateSensitiveValue(val, path: childPath, loadCredential: loadCredential)
                } else if lowerKey == "headers" || lowerKey == "customheaders" || lowerKey == "custombodies" {
                    out[key] = rehydrateHeaderCollection(
                        val, path: childPath, isBody: lowerKey == "custombodies", loadCredential: loadCredential
                    )
                } else {
                    out[key] = rehydrateValue(val, path: childPath, loadCredential: loadCredential)
                }
            }
            return out
        }
        if let array = value as? [Any] {
            return array.enumerated().map { index, item in
                rehydrateValue(
                    item,
                    path: arrayItemPath(base: path, index: index, item: item),
                    loadCredential: loadCredential
                )
            }
        }
        return value
    }

    private static func rehydrateHeaderCollection(
        _ value: Any,
        path: String,
        isBody: Bool,
        loadCredential: (String) -> String?
    ) -> Any {
        guard let array = value as? [Any] else {
            return rehydrateValue(value, path: path, loadCredential: loadCredential)
        }
        return array.enumerated().map { index, item in
            let itemPath = arrayItemPath(base: path, index: index, item: item)
            guard let dict = item as? [String: Any] else {
                return rehydrateValue(item, path: itemPath, loadCredential: loadCredential)
            }
            let name = (dict["first"] as? String)
                ?? (dict["name"] as? String)
                ?? (dict["key"] as? String)
            let sensitive = isBody ? isSensitiveBodyName(name) : isSensitiveHeaderName(name)
            guard sensitive || isBody else {
                return rehydrateValue(dict, path: itemPath, loadCredential: loadCredential)
            }
            var out = dict
            if !sensitive {
                for (key, value) in dict {
                    out[key] = rehydrateValue(value, path: "\(itemPath).\(key)", loadCredential: loadCredential)
                }
            }
            // Older releases also masked ordinary body options such as max_tokens.
            // Restore their existing refs without classifying new values as secrets.
            for key in ["second", "value"] where out[key] != nil {
                out[key] = rehydrateSensitiveValue(out[key]!, path: "\(itemPath).\(key)", loadCredential: loadCredential)
            }
            return out
        }
    }

    private static func arrayItemPath(base: String, index: Int, item: Any) -> String {
        guard let dict = item as? [String: Any] else { return "\(base)[\(index)]" }
        let identity = (dict["id"] as? String)
            ?? (dict["name"] as? String)
            ?? (dict["first"] as? String)
            ?? (dict["key"] as? String)
        // Include the index so two items sharing the same identity (e.g. two custom
        // headers both named "X-Api-Key") do NOT collapse onto one side-table path —
        // which would overwrite the first credential and cross-contaminate both
        // fields on rehydrate. JSONSerialization preserves array order, so the index
        // is stable across the redact→rehydrate round-trip on the same JSON.
        return "\(base)[\(identity ?? String(index))#\(index)]"
    }

    private static func collectCredentialPaths(_ value: Any, path: String, into paths: inout Set<String>) {
        if let dict = value as? [String: Any] {
            for (key, item) in dict {
                let lowerKey = key.lowercased()
                let childPath = "\(path).\(key)"
                if isSensitiveKey(key) {
                    if (item as? String) != "" {
                        paths.insert(childPath)
                    }
                } else if lowerKey == "headers" || lowerKey == "customheaders" || lowerKey == "custombodies",
                          let array = item as? [Any] {
                    for (index, entry) in array.enumerated() {
                        let entryPath = arrayItemPath(base: childPath, index: index, item: entry)
                        guard let fields = entry as? [String: Any] else {
                            collectCredentialPaths(entry, path: entryPath, into: &paths)
                            continue
                        }
                        let name = (fields["first"] as? String)
                            ?? (fields["name"] as? String)
                            ?? (fields["key"] as? String)
                        if lowerKey == "custombodies" ? isSensitiveBodyName(name) : isSensitiveHeaderName(name) {
                            for valueKey in ["second", "value"] {
                                if let value = fields[valueKey], (value as? String) != "" {
                                    paths.insert("\(entryPath).\(valueKey)")
                                }
                            }
                        } else {
                            collectCredentialPaths(fields, path: entryPath, into: &paths)
                            if lowerKey == "custombodies" {
                                for valueKey in ["second", "value"] {
                                    if let string = fields[valueKey] as? String, string == mask || string == jsonMask {
                                        paths.insert("\(entryPath).\(valueKey)")
                                    }
                                }
                            }
                        }
                    }
                } else {
                    collectCredentialPaths(item, path: childPath, into: &paths)
                }
            }
            return
        }
        if let array = value as? [Any] {
            for (index, item) in array.enumerated() {
                collectCredentialPaths(
                    item,
                    path: arrayItemPath(base: path, index: index, item: item),
                    into: &paths
                )
            }
        }
    }

    /// Returns the masked sentinel if `headerName` is a credential-bearing
    /// header (Authorization/x-api-key/…), else the value unchanged. Used by the
    /// MCP config store to redact per-server header dicts before persisting.
    static func redactHeaderValue(headerName: String, value: String) -> String {
        isSensitiveHeaderName(headerName) ? mask : value
    }

    /// True if `headerName` is a credential-bearing header. Public so stores can
    /// decide whether to route a header value through the Keychain side-table.
    static func isHeaderSensitive(_ headerName: String) -> Bool {
        isSensitiveHeaderName(headerName)
    }

    // MARK: - key classification (parity with Android BackupSettingsRedactor)

    private static func isSensitiveKey(_ rawKey: String) -> Bool {
        let normalized = rawKey.lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        return [
            "apikey", "password", "secret", "secretaccesskey",
            "clientsecret", "accesstoken", "refreshtoken", "token",
            "bearertoken", "authorization", "privatekey",
        ].contains(normalized)
    }

    private static func isSensitiveHeaderName(_ rawName: String?) -> Bool {
        let normalized = (rawName ?? "").lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        guard !normalized.isEmpty else { return false }
        // Substring match over the same sensitive term set as isSensitiveKey, so
        // prefixed header names are covered too (X-Access-Token, Api-Token,
        // X-Secret), not just bare exact forms. Body options use exact keys.
        return Self.sensitiveHeaderMarkers.contains { normalized.contains($0) }
    }

    private static func isSensitiveBodyName(_ rawName: String?) -> Bool {
        let name = rawName ?? ""
        if isSensitiveKey(name) { return true }
        let normalized = name.lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
        return [
            "cookie", "setcookie", "credential", "xapikey", "xauthkey",
            "xauthtoken", "xaccesstoken", "apitoken", "proxyauthorization",
        ].contains(normalized)
    }

    /// Substring markers for credential-bearing header names. Covers the old
    /// exact list (authorization/proxy-authorization, x-api-key/api-key, x-auth-key,
    /// x-auth-token via "token", cookie/set-cookie) plus the isSensitiveKey terms
    /// that were previously missing (token/secret/password/privatekey/credential).
    private static let sensitiveHeaderMarkers = [
        "authorization", "apikey", "xauthkey", "cookie",
        "password", "secret", "token", "privatekey", "credential",
    ]
}

private final class CredentialRegexCache: @unchecked Sendable {
    static let shared = CredentialRegexCache()
    private let lock = NSLock()
    private var cache: [String: NSRegularExpression] = [:]

    func regex(_ pattern: String) -> NSRegularExpression? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cache[pattern] { return cached }
        guard let compiled = try? NSRegularExpression(pattern: pattern) else { return nil }
        cache[pattern] = compiled
        return compiled
    }
}
