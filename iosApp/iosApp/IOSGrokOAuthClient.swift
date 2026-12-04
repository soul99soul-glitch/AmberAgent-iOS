import Foundation
import CryptoKit

/// Native SpaceXAI OAuth (auth.x.ai) for Grok. Same public grok-cli client
/// the desktop CLI uses: authorization-code + PKCE, loopback redirect, then a
/// Bearer token against `cli-chat-proxy.grok.com`. The browser step runs in
/// `ASWebAuthenticationSession` so passkeys / password managers work.
enum IOSGrokOAuthConstants {
    /// Public grok-cli installed-app client. Token endpoint allows `none`.
    static let clientId = "b1a00492-073a-47ea-816f-4c329264a828"
    static let authorizationEndpoint = "https://auth.x.ai/oauth2/authorize"
    static let tokenEndpoint = "https://auth.x.ai/oauth2/token"
    static let loopbackPort: UInt16 = 8787
    static let callbackPath = "/callback"
    static let redirectUri = "http://127.0.0.1:\(loopbackPort)\(callbackPath)"
    static let scope = [
        "openid",
        "profile",
        "email",
        "offline_access",
        "grok-cli:access",
        "api:access",
        "conversations:read",
        "conversations:write",
    ].joined(separator: " ")
    static let tokenAuthHeader = "xai-grok-cli"
    static let cliProxyBaseUrl = "https://cli-chat-proxy.grok.com/v1"
    static let cliProxyHost = "cli-chat-proxy.grok.com"
    static let refreshSkewMillis: Int64 = 2 * 60 * 1000
    static let fallbackTokenLifetimeMillis: Int64 = 60 * 60 * 1000
    static let fallbackModels: [(modelId: String, displayName: String)] = [
        (modelId: "grok-4.6", displayName: "Grok 4.6"),
        (modelId: "grok-4.5", displayName: "Grok 4.5"),
        (modelId: "grok-4.20-0309-reasoning", displayName: "Grok 4.20 Reasoning"),
        (modelId: "grok-build", displayName: "Grok Build"),
    ]
}

/// Identity headers the CLI chat proxy admits. Copied from grok-cli / pi-grok;
/// a mismatch yields HTTP 426.
enum IOSGrokCliProxyIdentity {
    // Synced with https://x.ai/cli/stable on 2026-10-02.
    // The proxy rejects versions below 1.0.13 with HTTP 426.
    static let clientVersion = "1.0.46"
    static let clientIdentifier = "grok-shell"
    static let clientMode = "interactive"
    static let authenticateResponse = "authenticate-response"

    static func headers(modelId: String? = nil) -> [String: String] {
        var values = [
            "User-Agent": "\(clientIdentifier)/\(clientVersion) (ios; arm64)",
            "x-grok-client-identifier": clientIdentifier,
            "x-grok-client-version": clientVersion,
            "x-grok-client-mode": clientMode,
            "X-XAI-Token-Auth": IOSGrokOAuthConstants.tokenAuthHeader,
            "x-authenticateresponse": authenticateResponse,
        ]
        if let modelId {
            let trimmed = modelId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                values["x-grok-model-override"] = trimmed
            }
        }
        return values
    }
}

struct IOSGrokOAuthTokens: Codable, Equatable {
    let accessToken: String
    let refreshToken: String?
    let expiresAtMillis: Int64
    var idToken: String?
    var email: String?
    var providerBackup: IOSGrokWebProviderBackup? = nil
}

enum IOSGrokOAuthAuthStore {
    private static let store = IOSCachedCredentialStore<IOSGrokOAuthTokens> { "grokweb.\($0).oauth" }

    static func credentialKey(providerId: String) -> String { store.key(for: providerId) }
    static func backupKey(providerId: String) -> String { "grokweb.\(providerId).oauth.backup" }
    static func load(providerId: String) -> IOSGrokOAuthTokens? { store.load(id: providerId) }

    @discardableResult
    static func save(providerId: String, tokens: IOSGrokOAuthTokens) -> Bool {
        store.save(id: providerId, value: tokens)
    }

    static func loadBackup(providerId: String) -> IOSGrokWebProviderBackup? {
        guard let raw = IOSCredentialSideTable.load(key: backupKey(providerId: providerId)),
              let data = raw.data(using: .utf8),
              let backup = try? JSONDecoder().decode(IOSGrokWebProviderBackup.self, from: data) else {
            return nil
        }
        return backup
    }

    @discardableResult
    static func saveBackup(providerId: String, backup: IOSGrokWebProviderBackup) -> Bool {
        guard loadBackup(providerId: providerId) == nil else { return true }
        guard let data = try? JSONEncoder().encode(backup),
              let raw = String(data: data, encoding: .utf8) else { return false }
        return IOSCredentialSideTable.store(key: backupKey(providerId: providerId), value: raw)
    }

    static func clear(providerId: String) { store.clear(id: providerId) }
    static func clearBackup(providerId: String) { IOSCredentialSideTable.delete(key: backupKey(providerId: providerId)) }
}

enum IOSGrokOAuthClients {
    private static let registry = IOSOAuthClientRegistry<IOSGrokOAuthClient, IOSGrokOAuthTokens>(
        makeClient: { IOSGrokOAuthClient(providerId: $0) },
        loadTokens: { IOSGrokOAuthAuthStore.load(providerId: $0) },
        saveTokens: { IOSGrokOAuthAuthStore.save(providerId: $0, tokens: $1) },
        clearTokens: { IOSGrokOAuthAuthStore.clear(providerId: $0) },
        tokensMatch: { $0.accessToken == $1.accessToken && $0.refreshToken == $1.refreshToken },
        mergePreserved: { merged, latest in
            merged.providerBackup = merged.providerBackup ?? latest.providerBackup
        },
        saveError: { IOSGrokOAuthError(message: "无法保存 Grok 登录状态，请重试。") }
    )

    static func shared(providerId: String) -> IOSGrokOAuthClient { registry.shared(providerId: providerId) }
    static func logout(providerId: String) { registry.logout(providerId: providerId) }
    static func generation(providerId: String) -> Int { registry.generation(providerId: providerId) }

    static func persist(
        providerId: String,
        tokens: IOSGrokOAuthTokens,
        generation: Int,
        replacing expected: IOSGrokOAuthTokens? = nil,
        startsNewSession: Bool = false
    ) throws -> IOSGrokOAuthTokens {
        try registry.persist(
            providerId: providerId,
            tokens: tokens,
            generation: generation,
            replacing: expected,
            startsNewSession: startsNewSession
        )
    }

    static func invalidate(providerId: String, generation: Int, expected: IOSGrokOAuthTokens) {
        registry.invalidate(providerId: providerId, generation: generation, expected: expected)
    }
}

struct IOSGrokOAuthError: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

enum IOSGrokOAuthPKCE {
    static func generateCodeVerifier() -> String { IOSOAuthPKCE.generateCodeVerifier() }
    static func s256Challenge(verifier: String) -> String { IOSOAuthPKCE.s256Challenge(verifier: verifier) }
    static func randomState() -> String { IOSOAuthPKCE.randomState() }

    static func buildAuthorizationURL(state: String, nonce: String, codeChallenge: String) -> URL {
        var components = URLComponents(string: IOSGrokOAuthConstants.authorizationEndpoint)!
        components.queryItems = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: IOSGrokOAuthConstants.clientId),
            URLQueryItem(name: "redirect_uri", value: IOSGrokOAuthConstants.redirectUri),
            URLQueryItem(name: "scope", value: IOSGrokOAuthConstants.scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "nonce", value: nonce),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "referrer", value: "grok-cli"),
        ]
        return components.url!
    }
}

actor IOSGrokOAuthClient {
    private let providerId: String
    private let session: URLSession

    init(providerId: String, session: URLSession = .shared) {
        self.providerId = providerId
        self.session = session
    }

    nonisolated func cached() -> IOSGrokOAuthTokens? {
        IOSGrokOAuthAuthStore.load(providerId: providerId)
    }

    nonisolated func logout() {
        IOSGrokOAuthClients.logout(providerId: providerId)
    }

    func fetchGrokModelsOrThrow() async throws -> [(modelId: String, displayName: String)] {
        let token = try await getValidAccessToken()
        var attempt = try await modelsRequest(bearer: token)
        if attempt.status == 401 {
            let retry = try await getValidAccessToken(forceRefresh: true)
            attempt = try await modelsRequest(bearer: retry)
        }
        guard (200..<300).contains(attempt.status) else {
            throw IOSGrokOAuthError(message: "Grok 模型请求失败：HTTP \(attempt.status)")
        }
        let models = Self.parseModels(attempt.data)
        return models.isEmpty ? IOSGrokOAuthConstants.fallbackModels : models
    }

    /// Returns a usable access token, refreshing if needed. `nil` when this
    /// provider has never completed SpaceXAI OAuth (cookie sessions still apply).
    /// Refresh/network failures throw so the chat path does not masquerade as
    /// "not signed in" while tokens are still on disk.
    func resolveAccessToken() async throws -> String? {
        guard cached() != nil else { return nil }
        return try await getValidAccessToken()
    }

    @discardableResult
    func attachProviderBackup(_ backup: IOSGrokWebProviderBackup?) throws -> IOSGrokOAuthTokens? {
        let generation = IOSGrokOAuthClients.generation(providerId: providerId)
        if let backup {
            guard IOSGrokOAuthAuthStore.saveBackup(providerId: providerId, backup: backup) else {
                throw IOSGrokOAuthError(message: "无法保存 Grok 服务商配置备份，请重试。")
            }
        }
        guard let backup, var current = cached(), current.providerBackup == nil else {
            return cached()
        }
        let expected = current
        current.providerBackup = backup
        return try IOSGrokOAuthClients.persist(
            providerId: providerId, tokens: current, generation: generation, replacing: expected
        )
    }

    func exchangeCode(code: String, codeVerifier: String) async throws -> IOSGrokOAuthTokens {
        let generation = IOSGrokOAuthClients.generation(providerId: providerId)
        let form = Self.formEncode([
            "grant_type": "authorization_code",
            "code": code,
            "code_verifier": codeVerifier,
            "redirect_uri": IOSGrokOAuthConstants.redirectUri,
            "client_id": IOSGrokOAuthConstants.clientId,
        ])
        let (data, status) = try await postForm(form: form)
        guard (200..<300).contains(status) else {
            throw oauthError("Grok OAuth 令牌交换失败", status, data)
        }
        return try IOSGrokOAuthClients.persist(
            providerId: providerId, tokens: parseTokens(data, fallback: cached()), generation: generation, startsNewSession: true
        )
    }

    func getValidAccessToken(forceRefresh: Bool = false) async throws -> String {
        guard let current = cached() else {
            throw IOSGrokOAuthError(message: "尚未登录 Grok，请先在 xAI 服务商设置里登录。")
        }
        let now = Self.nowMillis()
        if !forceRefresh, current.expiresAtMillis - IOSGrokOAuthConstants.refreshSkewMillis > now {
            return current.accessToken
        }
        return try await refresh().accessToken
    }

    @discardableResult
    func refresh() async throws -> IOSGrokOAuthTokens {
        let generation = IOSGrokOAuthClients.generation(providerId: providerId)
        guard let current = cached() else {
            throw IOSGrokOAuthError(message: "尚未登录 Grok，请先在 xAI 服务商设置里登录。")
        }
        guard let refreshToken = current.refreshToken, !refreshToken.isEmpty else {
            throw IOSGrokOAuthError(message: "Grok OAuth 没有 refresh_token，请重新登录。")
        }
        let form = Self.formEncode([
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": IOSGrokOAuthConstants.clientId,
        ])
        let (data, status) = try await postForm(form: form)
        guard (200..<300).contains(status) else {
            if Self.oauthErrorCode(data) == "invalid_grant" {
                IOSGrokOAuthClients.invalidate(providerId: providerId, generation: generation, expected: current)
            }
            throw oauthError("Grok OAuth 刷新失败", status, data)
        }
        return try IOSGrokOAuthClients.persist(
            providerId: providerId, tokens: parseTokens(data, fallback: current), generation: generation, replacing: current
        )
    }

    private func parseTokens(_ data: Data, fallback: IOSGrokOAuthTokens?) throws -> IOSGrokOAuthTokens {
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard let accessToken = (obj["access_token"] as? String)?.nonBlank else {
            throw IOSGrokOAuthError(message: "Grok OAuth 响应缺少 access_token。")
        }
        let idToken = (obj["id_token"] as? String)?.nonBlank
        let expiresInSeconds = (obj["expires_in"] as? NSNumber)?.int64Value
        let expFromToken = Self.jwtPayload(accessToken)?["exp"] as? NSNumber
        let now = Self.nowMillis()
        let expiresAt = (expFromToken.map { $0.int64Value * 1000 })
            ?? (expiresInSeconds.map { now + $0 * 1000 })
            ?? (now + IOSGrokOAuthConstants.fallbackTokenLifetimeMillis)
        return IOSGrokOAuthTokens(
            accessToken: accessToken,
            refreshToken: (obj["refresh_token"] as? String)?.nonBlank ?? fallback?.refreshToken,
            expiresAtMillis: max(expiresAt, now + IOSGrokOAuthConstants.refreshSkewMillis),
            idToken: idToken ?? fallback?.idToken,
            email: idToken.flatMap { Self.jwtPayload($0)?["email"] as? String } ?? fallback?.email,
            providerBackup: fallback?.providerBackup
        )
    }

    private func modelsRequest(bearer: String) async throws -> (data: Data, status: Int) {
        guard let url = URL(string: IOSGrokOAuthConstants.cliProxyBaseUrl + "/models") else {
            throw IOSGrokOAuthError(message: "Grok 模型地址无效。")
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (name, value) in IOSGrokCliProxyIdentity.headers() {
            request.setValue(value, forHTTPHeaderField: name)
        }
        let (data, urlResponse) = try await session.data(for: request)
        return (data, (urlResponse as? HTTPURLResponse)?.statusCode ?? 0)
    }

    static func parseModels(_ data: Data) -> [(modelId: String, displayName: String)] {
        guard let array = IOSOAuthSupport.extractModelArray(from: data) else { return [] }
        return array.compactMap { item -> (modelId: String, displayName: String)? in
            guard let object = item as? [String: Any] else { return nil }
            let rawId = (object["id"] as? String) ?? (object["model"] as? String) ?? ""
            let modelId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !modelId.isEmpty else { return nil }
            let name = ((object["name"] as? String) ?? (object["display_name"] as? String))
                .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            return (modelId: modelId, displayName: name ?? modelId)
        }
    }

    private func postForm(form: String) async throws -> (Data, Int) {
        try await IOSOAuthSupport.postForm(
            session: session,
            url: IOSGrokOAuthConstants.tokenEndpoint,
            form: form,
            retry: false,
            fallbackError: { IOSGrokOAuthError(message: "网络请求失败") }
        )
    }

    private func oauthError(_ prefix: String, _ status: Int, _ body: Data) -> IOSGrokOAuthError {
        IOSGrokOAuthError(message: IOSOAuthSupport.formattedError(prefix, status: status, body: body))
    }

    static func jwtPayload(_ jwt: String) -> [String: Any]? { IOSOAuthSupport.jwtPayload(jwt) }
    private static func oauthErrorCode(_ body: Data) -> String? { IOSOAuthSupport.oauthErrorCode(body) }
    private static func nowMillis() -> Int64 { IOSOAuthSupport.nowMillis() }
    private static func formEncode(_ params: [String: String]) -> String { IOSOAuthSupport.formEncode(params) }
}

private extension String {
    var nonBlank: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
