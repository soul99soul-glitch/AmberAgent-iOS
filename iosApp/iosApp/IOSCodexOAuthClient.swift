import Foundation

/// Native Swift port of the Android `OpenAICodexOAuth` device-authorization flow
/// (`ai/.../provider/providers/openai/OpenAICodexOAuth.kt`).
///
/// iOS chat requests run through the KMP `OpenAIKmpProvider`, so this client does
/// NOT make chat calls — it only performs the OAuth dance (device login + token
/// refresh) and persists tokens in the Keychain side-table. At request time the
/// resolved access token is injected into the codex `ProviderSetting` as the
/// bearer (see codex bearer resolution in the chat path), and `accountId` is sent
/// as the `ChatGPT-Account-Id` header.
///
/// The flow (mirrors the official Codex CLI device auth):
///   1. `requestDeviceCode()` → POST `/api/accounts/deviceauth/usercode`, returns a
///      short user code + the verification URL `auth.openai.com/codex/device`.
///   2. User opens the URL in a browser, enters the code, signs in with ChatGPT.
///   3. `pollDeviceCode(_:)` polls `/api/accounts/deviceauth/token` until the auth
///      server hands back an `authorization_code` + `code_verifier` (PKCE pair is
///      generated server-side), then exchanges it for tokens.
///   4. `getValidAccessToken(forceRefresh:)` returns a cached token or refreshes.
enum IOSCodexOAuthConstants {
    static let clientId = "app_EMoamEEZ73f0CkXaXp7hrann"
    static let issuer = "https://auth.openai.com"
    static let deviceVerificationUrl = issuer + "/codex/device"
    static let chatGptBackendBaseUrl = "https://chatgpt.com/backend-api"
    static let codexBackendBaseUrl = "https://chatgpt.com/backend-api/codex"
    // The Codex model catalog is filtered by client_version. Keep this aligned
    // with a current Codex catalog version when new models are released.
    static let clientVersion = "0.155.0"
    static let originator = "amberagent_android"
    /// Synthetic model id for the codex image model (matches Android
    /// `CODEX_OAUTH_IMAGE_MODEL_ID`); generation runs via the Responses
    /// `image_generation` tool, not a real `/images/generations` endpoint.
    static let imageModelId = "codex-oauth-image"

    static let refreshSkewMillis: Int64 = 2 * 60 * 1000
    static let deviceLoginTimeoutMillis: Int64 = 15 * 60 * 1000
    static let fallbackTokenLifetimeMillis: Int64 = 45 * 60 * 1000
}

struct IOSCodexAuthTokens: Codable, Equatable {
    let accessToken: String
    let refreshToken: String
    let expiresAtMillis: Int64
    var accountId: String?
    var email: String?
    var planType: String?
    var idToken: String?
}

struct IOSCodexDeviceAuthorization: Equatable {
    let verificationUrl: String
    let userCode: String
    let intervalSeconds: Int
    let deviceAuthId: String
}

struct IOSCodexOAuthError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Thread-safe JSON credential store backed by `IOSCredentialSideTable` with an
/// in-memory decoded cache keyed by provider id.
final class IOSCachedCredentialStore<Value: Codable>: @unchecked Sendable {
    private let lock = NSLock()
    private let keyBuilder: (String) -> String
    private var cache: [String: (raw: String, value: Value)] = [:]

    init(keyBuilder: @escaping (String) -> String) {
        self.keyBuilder = keyBuilder
    }

    func key(for id: String) -> String { keyBuilder(id) }

    func load(id: String) -> Value? {
        lock.lock()
        defer { lock.unlock() }
        return loadLocked(id: id)
    }

    @discardableResult
    func save(id: String, value: Value) -> Bool {
        guard let raw = Self.encode(value) else { return false }
        lock.lock()
        defer { lock.unlock() }
        return storeLocked(id: id, value: value, raw: raw)
    }

    func clear(id: String) {
        lock.lock()
        defer { lock.unlock() }
        cache.removeValue(forKey: id)
        IOSCredentialSideTable.delete(key: keyBuilder(id))
    }

    func compareAndSave(id: String, expected: Value, updated: Value) -> IOSCodexAuthStore.RefreshCommitResult where Value: Equatable {
        guard let raw = Self.encode(updated) else { return .storeFailed }
        lock.lock()
        defer { lock.unlock() }
        guard loadLocked(id: id) == expected else { return .credentialsChanged }
        return storeLocked(id: id, value: updated, raw: raw) ? .saved : .storeFailed
    }

    private func loadLocked(id: String) -> Value? {
        guard let raw = IOSCredentialSideTable.load(key: keyBuilder(id)) else {
            cache.removeValue(forKey: id)
            return nil
        }
        if let cached = cache[id], cached.raw == raw {
            return cached.value
        }
        guard let data = raw.data(using: .utf8),
              let decoded = try? JSONDecoder().decode(Value.self, from: data) else {
            cache.removeValue(forKey: id)
            return nil
        }
        cache[id] = (raw, decoded)
        return decoded
    }

    private func storeLocked(id: String, value: Value, raw: String) -> Bool {
        let saved = IOSCredentialSideTable.store(key: keyBuilder(id), value: raw)
        if saved { cache[id] = (raw, value) } else { cache.removeValue(forKey: id) }
        return saved
    }

    private static func encode(_ value: Value) -> String? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}

/// Shared OAuth wire/JWT/HTTP helpers used by Codex, Antigravity, and Grok clients.
enum IOSOAuthSupport {
    static func nowMillis() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func jwtPayload(_ jwt: String) -> [String: Any]? {
        let segments = jwt.split(separator: ".", omittingEmptySubsequences: false)
        guard segments.count >= 2,
              let data = Data(base64URLEncoded: String(segments[1])),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return obj
    }

    static func oauthErrorCode(_ body: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        return (obj["error"] as? String).nonBlank
    }

    static func safeOAuthError(_ body: Data) -> String {
        guard !body.isEmpty else { return "" }
        if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            if let v = obj["error_description"] as? String { return v }
            if let v = obj["error"] as? String { return v }
            if let v = obj["message"] as? String { return v }
        }
        return String((String(data: body, encoding: .utf8) ?? "").prefix(240))
    }

    static func formattedError(_ prefix: String, status: Int, body: Data) -> String {
        let detail = safeOAuthError(body)
        return detail.isEmpty ? "\(prefix): HTTP \(status)" : "\(prefix): \(detail)"
    }

    static func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
    }

    static func isTransientTransport(_ error: URLError) -> Bool {
        switch error.code {
        case .networkConnectionLost, .timedOut, .cannotConnectToHost,
             .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet,
             .secureConnectionFailed:
            return true
        default:
            return false
        }
    }

    static func dataWithRetry(
        session: URLSession,
        for request: URLRequest,
        attempts: Int = 3,
        fallbackError: () -> Error
    ) async throws -> (Data, URLResponse) {
        var lastError: Error?
        for attempt in 0..<max(attempts, 1) {
            do {
                return try await session.data(for: request)
            } catch let error as URLError where isTransientTransport(error) {
                lastError = error
                if attempt < attempts - 1 {
                    try await Task.sleep(nanoseconds: 800_000_000)
                }
            }
        }
        throw lastError ?? fallbackError()
    }

    static func postForm(
        session: URLSession,
        url: String,
        form: String,
        originator: String? = nil,
        retry: Bool = true,
        fallbackError: () -> Error
    ) async throws -> (Data, Int) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let originator { request.setValue(originator, forHTTPHeaderField: "originator") }
        request.httpBody = form.data(using: .utf8)
        let (data, urlResponse) = retry
            ? try await dataWithRetry(session: session, for: request, fallbackError: fallbackError)
            : try await session.data(for: request)
        return (data, (urlResponse as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func extractModelArray(from data: Data) -> [Any]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) else { return nil }
        if let obj = root as? [String: Any] {
            return (obj["data"] as? [Any]) ?? (obj["models"] as? [Any])
        }
        return root as? [Any]
    }
}

extension Data {
    func base64URLEncodedString() -> String {
        base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(base64URLEncoded value: String) {
        var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        self.init(base64Encoded: base64)
    }
}

/// Keychain-backed token store (one record per provider id), reusing the generic
/// `IOSCredentialSideTable` so codex tokens live alongside other iOS credentials.
enum IOSCodexAuthStore {
    enum RefreshCommitResult: Equatable {
        case saved
        case storeFailed
        case credentialsChanged
    }

    private static let store = IOSCachedCredentialStore<IOSCodexAuthTokens> { "codex.\($0).tokens" }

    static func credentialKey(providerId: String) -> String { store.key(for: providerId) }
    static func load(providerId: String) -> IOSCodexAuthTokens? { store.load(id: providerId) }

    @discardableResult
    static func save(providerId: String, tokens: IOSCodexAuthTokens) -> Bool {
        store.save(id: providerId, value: tokens)
    }

    static func saveRefreshedTokens(
        providerId: String,
        expected: IOSCodexAuthTokens,
        refreshed: IOSCodexAuthTokens
    ) -> RefreshCommitResult {
        store.compareAndSave(id: providerId, expected: expected, updated: refreshed)
    }

    static func clear(providerId: String) { store.clear(id: providerId) }
}

/// Exposes the device-auth flow and token lookup. Each instance serializes its
/// own state, while `IOSCodexResolveCoordinator` coalesces refreshes across
/// instances that use the same provider id.
actor IOSCodexOAuthClient {
    private let providerId: String
    private let session: URLSession

    init(providerId: String, session: URLSession = .shared) {
        self.providerId = providerId
        self.session = session
    }

    nonisolated func cached() -> IOSCodexAuthTokens? {
        IOSCodexAuthStore.load(providerId: providerId)
    }

    nonisolated func logout() {
        IOSCodexAuthStore.clear(providerId: providerId)
    }

    // MARK: - Device authorization

    func requestDeviceCode() async throws -> IOSCodexDeviceAuthorization {
        let body = try JSONSerialization.data(withJSONObject: ["client_id": IOSCodexOAuthConstants.clientId])
        let (data, response) = try await postJSON(
            url: IOSCodexOAuthConstants.issuer + "/api/accounts/deviceauth/usercode",
            body: body
        )
        guard response.statusCode.isHTTPSuccess else {
            throw oauthError("设备登录请求失败", response.statusCode, data)
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let deviceAuthId = obj["device_auth_id"] as? String, !deviceAuthId.isEmpty else {
            throw IOSCodexOAuthError(message: "设备登录响应缺少 device_auth_id")
        }
        let userCode = (obj["user_code"] as? String).nonBlank
            ?? (obj["usercode"] as? String).nonBlank
            ?? ""
        let interval = Self.parseInterval(obj["interval"])
        return IOSCodexDeviceAuthorization(
            verificationUrl: IOSCodexOAuthConstants.deviceVerificationUrl,
            userCode: userCode,
            intervalSeconds: interval,
            deviceAuthId: deviceAuthId
        )
    }

    /// Polls until the user completes the browser sign-in, then exchanges the
    /// returned authorization code for tokens and persists them. Throws on
    /// timeout, hard error, or cancellation.
    func pollDeviceCode(_ authorization: IOSCodexDeviceAuthorization) async throws -> IOSCodexAuthTokens {
        let startedAt = Self.nowMillis()
        let intervalNanos = UInt64(max(authorization.intervalSeconds, 1)) * 1_000_000_000
        while Self.nowMillis() - startedAt < IOSCodexOAuthConstants.deviceLoginTimeoutMillis {
            try Task.checkCancellation()
            do {
                let body = try JSONSerialization.data(withJSONObject: [
                    "device_auth_id": authorization.deviceAuthId,
                    "user_code": authorization.userCode,
                ])
                let (data, response) = try await postJSON(
                    url: IOSCodexOAuthConstants.issuer + "/api/accounts/deviceauth/token",
                    body: body
                )
                switch response.statusCode {
                case let code where code.isHTTPSuccess:
                    let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
                    guard let authorizationCode = obj["authorization_code"] as? String,
                          let codeVerifier = obj["code_verifier"] as? String else {
                        throw IOSCodexOAuthError(message: "设备登录响应缺少授权码")
                    }
                    let tokens = try await exchangeAuthorizationCode(
                        authorizationCode: authorizationCode,
                        codeVerifier: codeVerifier
                    )
                    try Task.checkCancellation()
                    guard IOSCodexAuthStore.save(providerId: providerId, tokens: tokens) else {
                        throw IOSCodexOAuthError(message: "无法保存 Codex 登录状态，请重试。")
                    }
                    return tokens
                case 403, 404:
                    // Still pending — keep polling.
                    try await Task.sleep(nanoseconds: intervalNanos)
                case let code where code >= 500:
                    // Transient server error — back off and keep polling.
                    try await Task.sleep(nanoseconds: intervalNanos)
                default:
                    throw oauthError("设备登录轮询失败", response.statusCode, data)
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as IOSCodexOAuthError {
                // Definitive OAuth/server failure — abort.
                throw error
            } catch {
                // Transient transport error (e.g. "The network connection was lost",
                // common when a pooled connection goes stale across the poll interval
                // or over a VPN). A retry opens a fresh connection — back off and keep
                // polling instead of failing the whole login.
                try await Task.sleep(nanoseconds: intervalNanos)
            }
        }
        throw IOSCodexOAuthError(message: "设备登录超时(15 分钟未完成),请重试。")
    }

    // MARK: - Token resolution / refresh

    func getValidAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let current = IOSCodexAuthStore.load(providerId: providerId) else {
            throw IOSCodexOAuthError(message: "尚未登录 Codex,请先在服务商设置里用 ChatGPT 账号登录。")
        }
        let now = Self.nowMillis()
        if !forceRefresh, current.expiresAtMillis - IOSCodexOAuthConstants.refreshSkewMillis > now {
            return current.accessToken
        }
        return try await IOSCodexResolveCoordinator.shared.resolve(key: providerId) { [self] in
            // Another refresh may finish between the initial read and joining this flight.
            if !forceRefresh,
               let latest = IOSCodexAuthStore.load(providerId: providerId),
               latest.expiresAtMillis - IOSCodexOAuthConstants.refreshSkewMillis > Self.nowMillis() {
                return latest.accessToken
            }
            return try await refresh().accessToken
        }
    }

    private func refresh() async throws -> IOSCodexAuthTokens {
        guard let current = IOSCodexAuthStore.load(providerId: providerId) else {
            throw IOSCodexOAuthError(message: "尚未登录 Codex,请先在服务商设置里用 ChatGPT 账号登录。")
        }
        let body = try JSONSerialization.data(withJSONObject: [
            "client_id": IOSCodexOAuthConstants.clientId,
            "grant_type": "refresh_token",
            "refresh_token": current.refreshToken,
        ])
        let (data, response) = try await postJSON(
            url: IOSCodexOAuthConstants.issuer + "/oauth/token",
            body: body
        )
        try Task.checkCancellation()
        guard response.statusCode.isHTTPSuccess else {
            throw oauthError("Codex 令牌刷新失败", response.statusCode, data)
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let accessToken = (obj["access_token"] as? String).nonBlank ?? current.accessToken
        let idToken = (obj["id_token"] as? String).nonBlank ?? current.idToken
        let merged = Self.buildTokens(
            accessToken: accessToken,
            refreshToken: (obj["refresh_token"] as? String).nonBlank ?? current.refreshToken,
            idToken: idToken,
            fallback: current
        )
        switch IOSCodexAuthStore.saveRefreshedTokens(
            providerId: providerId,
            expected: current,
            refreshed: merged
        ) {
        case .saved:
            break
        case .storeFailed:
            throw IOSCodexOAuthError(message: "无法保存 Codex 刷新后的登录状态，请重试。")
        case .credentialsChanged:
            throw IOSCodexOAuthError(message: "Codex 登录状态已变更，已取消过期的令牌刷新。")
        }
        return merged
    }

    private func exchangeAuthorizationCode(
        authorizationCode: String,
        codeVerifier: String
    ) async throws -> IOSCodexAuthTokens {
        let form = IOSOAuthSupport.formEncode([
            "grant_type": "authorization_code",
            "code": authorizationCode,
            "redirect_uri": IOSCodexOAuthConstants.issuer + "/deviceauth/callback",
            "client_id": IOSCodexOAuthConstants.clientId,
            "code_verifier": codeVerifier,
        ])
        let (data, status) = try await IOSOAuthSupport.postForm(
            session: session,
            url: IOSCodexOAuthConstants.issuer + "/oauth/token",
            form: form,
            originator: IOSCodexOAuthConstants.originator,
            fallbackError: { IOSCodexOAuthError(message: "网络请求失败") }
        )
        guard status.isHTTPSuccess else {
            throw oauthError("Codex 令牌交换失败", status, data)
        }
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let accessToken = (obj["access_token"] as? String).nonBlank,
              let refreshToken = (obj["refresh_token"] as? String).nonBlank else {
            throw IOSCodexOAuthError(message: "Codex 令牌交换响应缺少 access/refresh token")
        }
        return Self.buildTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            idToken: (obj["id_token"] as? String).nonBlank,
            fallback: nil
        )
    }

    // MARK: - Model listing

    /// Bundled fallback codex chat models, used when the live `/models` fetch
    /// fails so the user always has something to pick.
    static let fallbackModels: [(modelId: String, displayName: String)] = [
        (modelId: "gpt-6-astra", displayName: "GPT-6-Astra"),
        (modelId: "gpt-5.6-sol", displayName: "GPT-5.6-Sol"),
        (modelId: "gpt-5.6-terra", displayName: "GPT-5.6-Terra"),
        (modelId: "gpt-5.6-luna", displayName: "GPT-5.6-Luna"),
        (modelId: "gpt-5.5", displayName: "gpt-5.5"),
        (modelId: "gpt-5.4", displayName: "gpt-5.4"),
        (modelId: "gpt-5.3-codex", displayName: "gpt-5.3-codex"),
        (modelId: "gpt-5.3-codex-spark", displayName: "gpt-5.3-codex-spark"),
        (modelId: "gpt-5.2", displayName: "gpt-5.2"),
        (modelId: "gpt-5.1", displayName: "gpt-5.1"),
        (modelId: "gpt-5.1-codex", displayName: "gpt-5.1-codex"),
        (modelId: "gpt-5.1-codex-max", displayName: "gpt-5.1-codex-max"),
    ]

    /// Strict variant used by model refresh and connection testing.
    func fetchCodexModelsOrThrow() async throws -> [(modelId: String, displayName: String)] {
        let token = try await getValidAccessToken()
        var attempt = try await modelsRequest(bearer: token)
        if attempt.status == 401 {
            let retry = try await getValidAccessToken(forceRefresh: true)
            attempt = try await modelsRequest(bearer: retry)
        }
        guard attempt.status.isHTTPSuccess else {
            throw IOSCodexOAuthError(message: "Codex 模型请求失败：HTTP \(attempt.status)")
        }
        let models = Self.parseModels(attempt.data)
            .filter { !$0.modelId.localizedCaseInsensitiveContains("review") }
        guard !models.isEmpty else {
            throw IOSCodexOAuthError(message: "Codex 模型响应为空或格式无效。")
        }
        return models
    }

    /// Resolve against this account's current catalog, never a pinned fallback.
    func fetchImageRoutingModel(preferredModelID: String? = nil) async throws -> String {
        let models = try await fetchCodexModelsOrThrow()
        return try Self.imageRoutingModel(availableModelIDs: models.map(\.modelId), preferredModelID: preferredModelID)
    }

    static func imageRoutingModel(availableModelIDs: [String], preferredModelID: String?) throws -> String {
        let candidates = availableModelIDs.filter {
            $0.hasPrefix("gpt-") && !$0.hasPrefix("gpt-image-")
                && !$0.localizedCaseInsensitiveContains("review")
                && !$0.localizedCaseInsensitiveContains("spark")
        }
        if let preferredModelID, candidates.contains(preferredModelID) { return preferredModelID }
        guard let model = candidates.first else {
            throw IOSCodexOAuthError(message: "当前 Codex 账号没有返回可用于生图调度的模型。请刷新模型列表后重试。")
        }
        return model
    }

    private func modelsRequest(bearer: String) async throws -> (data: Data, status: Int) {
        guard let url = URL(string: IOSCodexOAuthConstants.codexBackendBaseUrl
            + "/models?client_version=" + IOSCodexOAuthConstants.clientVersion) else {
            throw IOSCodexOAuthError(message: "Codex 模型地址无效。")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(IOSCodexOAuthConstants.originator, forHTTPHeaderField: "originator")
        if let accountId = IOSCodexAuthStore.load(providerId: providerId)?.accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        let (data, response) = try await session.data(for: request)
        return (data, (response as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func parseModels(_ data: Data) -> [(modelId: String, displayName: String)] {
        guard let array = IOSOAuthSupport.extractModelArray(from: data) else { return [] }
        return array.compactMap { item in
            guard let model = item as? [String: Any],
                  (model["visibility"] as? String) != "hide",
                  let rawId = (model["slug"] ?? model["id"]) as? String else { return nil }
            let id = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty else { return nil }
            let name = (model["display_name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            return (modelId: id, displayName: name.flatMap { $0.isEmpty ? nil : $0 } ?? id)
        }
    }

    // MARK: - HTTP helper

    private func postJSON(url: String, body: Data) async throws -> (Data, HTTPURLResponse) {
        var request = URLRequest(url: URL(string: url)!)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(IOSCodexOAuthConstants.originator, forHTTPHeaderField: "originator")
        request.httpBody = body
        let (data, urlResponse) = try await IOSOAuthSupport.dataWithRetry(
            session: session,
            for: request,
            fallbackError: { IOSCodexOAuthError(message: "网络请求失败") }
        )
        guard let http = urlResponse as? HTTPURLResponse else {
            throw IOSCodexOAuthError(message: "无效的网络响应")
        }
        return (data, http)
    }

    private func oauthError(_ prefix: String, _ status: Int, _ body: Data) -> IOSCodexOAuthError {
        IOSCodexOAuthError(message: IOSOAuthSupport.formattedError(prefix, status: status, body: body))
    }

    // MARK: - Token building / JWT

    private static func buildTokens(
        accessToken: String,
        refreshToken: String,
        idToken: String?,
        fallback: IOSCodexAuthTokens?
    ) -> IOSCodexAuthTokens {
        let accessClaims = IOSOAuthSupport.jwtPayload(accessToken)
        let idClaims = idToken.flatMap { IOSOAuthSupport.jwtPayload($0) }
        let authClaims = idClaims?["https://api.openai.com/auth"] as? [String: Any]
        let profileClaims = idClaims?["https://api.openai.com/profile"] as? [String: Any]

        let expFromToken = (accessClaims?["exp"] as? NSNumber)?.int64Value
        let now = IOSOAuthSupport.nowMillis()
        let expiresAt = expFromToken.map { $0 * 1000 }
            ?? (now + IOSCodexOAuthConstants.fallbackTokenLifetimeMillis)

        return IOSCodexAuthTokens(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAtMillis: max(expiresAt, now + IOSCodexOAuthConstants.refreshSkewMillis),
            accountId: (authClaims?["chatgpt_account_id"] as? String) ?? fallback?.accountId,
            email: (idClaims?["email"] as? String)
                ?? (profileClaims?["email"] as? String)
                ?? fallback?.email,
            planType: (authClaims?["chatgpt_plan_type"] as? String) ?? fallback?.planType,
            idToken: idToken ?? fallback?.idToken
        )
    }

    private static func nowMillis() -> Int64 { IOSOAuthSupport.nowMillis() }

    private static func parseInterval(_ raw: Any?) -> Int {
        if let n = raw as? NSNumber { return max(Int(truncating: n), 1) }
        if let s = raw as? String, let v = Int(s.trimmingCharacters(in: .whitespaces)) { return max(v, 1) }
        return 5
    }
}

private extension Int {
    var isHTTPSuccess: Bool { (200..<300).contains(self) }
}

private extension Optional where Wrapped == String {
    /// Returns the string only if present and non-blank.
    var nonBlank: String? {
        guard let self, !self.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return self
    }
}

/// 合并同一 provider 的在途 token 刷新。调用者先在
/// `getValidAccessToken()` 判断缓存是否需要刷新，普通缓存命中不会进入这里。
///
/// 非 private 且不与 OAuth 网络逻辑耦合，是为了让
/// `IOSRunSnapshotTests` 能直接实例化一份、注入可计数的闭包验证合并语义，不需要
/// 真的触发 Codex OAuth 网络请求。
actor IOSCodexResolveCoordinator {
    static let shared = IOSCodexResolveCoordinator()

    private var inFlight: [String: Task<String, Error>] = [:]

    func resolve(
        key: String,
        _ operation: @escaping @Sendable () async throws -> String
    ) async throws -> String {
        if let existing = inFlight[key] {
            return try await existing.value
        }
        let task = Task { try await operation() }
        inFlight[key] = task
        defer { inFlight[key] = nil }
        return try await task.value
    }
}
