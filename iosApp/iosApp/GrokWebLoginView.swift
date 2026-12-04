import SwiftUI
import AuthenticationServices

/// Shared `ASWebAuthenticationSession` + `IOSLoopbackOAuthCallbackServer`
/// driver used by both Grok and Antigravity OAuth login flows.
@MainActor
final class IOSLoopbackOAuthSessionRunner {
    struct Config {
        let providerLabel: String
        let port: UInt16
        let callbackPath: String
        let listenFailureMessage: String
        let browserFailureMessage: String
    }

    enum Outcome {
        case authorized(code: String, verifier: String)
        case canceled
        case failed(String)
    }

    private var authSession: ASWebAuthenticationSession?
    private var loopback: IOSLoopbackOAuthCallbackServer?
    private var pendingVerifier: String?
    private var pendingState: String?
    private var acceptedCallback = false

    func start(
        config: Config,
        state: String,
        verifier: String,
        authorizationURL: URL,
        onOutcome: @escaping (Outcome) -> Void
    ) {
        stop()
        pendingVerifier = verifier
        pendingState = state
        acceptedCallback = false

        let server = IOSLoopbackOAuthCallbackServer()
        server.onCallback = { [weak self] url in
            Task { @MainActor in
                self?.handleCallback(config: config, url: url, error: nil, onOutcome: onOutcome)
            }
        }
        do {
            try server.start(port: config.port, pathPrefix: config.callbackPath)
        } catch {
            onOutcome(.failed((error as? LocalizedError)?.errorDescription ?? config.listenFailureMessage))
            return
        }
        loopback = server

        let session = ASWebAuthenticationSession(
            url: authorizationURL,
            callbackURLScheme: "http"
        ) { [weak self] callbackURL, error in
            Task { @MainActor in
                self?.handleCallback(config: config, url: callbackURL, error: error, onOutcome: onOutcome)
            }
        }
        session.presentationContextProvider = IOSWebAuthPresentationProvider.shared
        session.prefersEphemeralWebBrowserSession = false
        authSession = session
        if !session.start() {
            stop()
            onOutcome(.failed(config.browserFailureMessage))
        }
    }

    func stop() {
        authSession?.cancel()
        authSession = nil
        loopback?.stop()
        loopback = nil
        pendingVerifier = nil
        pendingState = nil
        acceptedCallback = false
    }

    private func handleCallback(
        config: Config,
        url: URL?,
        error: Error?,
        onOutcome: @escaping (Outcome) -> Void
    ) {
        if acceptedCallback { return }
        if let error {
            authSession = nil
            if (error as NSError).code == ASWebAuthenticationSessionError.canceledLogin.rawValue {
                onOutcome(.canceled)
            } else {
                onOutcome(.failed((error as NSError).localizedDescription))
            }
            return
        }
        acceptedCallback = true
        loopback?.stop()
        loopback = nil
        authSession?.cancel()
        authSession = nil

        let label = config.providerLabel
        guard let url,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let query = components.queryItems else {
            onOutcome(.failed("\(label) 授权回调无效，请重试。"))
            return
        }
        let host = components.host?.lowercased()
        let portMatches = components.port == nil || components.port == Int(config.port)
        guard (host == "localhost" || host == "127.0.0.1"),
              components.path == config.callbackPath,
              portMatches else {
            onOutcome(.failed("\(label) 授权回调地址无效，请重试。"))
            return
        }
        let values = Dictionary(uniqueKeysWithValues: query.map { ($0.name, $0.value ?? "") })
        if let errorValue = values["error"], !errorValue.isEmpty {
            onOutcome(.failed("\(label) 授权失败：\(errorValue)"))
            return
        }
        guard let code = values["code"], !code.isEmpty else {
            onOutcome(.failed("\(label) 授权回调缺少 code。"))
            return
        }
        guard values["state"] == pendingState else {
            onOutcome(.failed("\(label) 授权 state 不一致，请重新登录。"))
            return
        }
        let verifier = pendingVerifier ?? ""
        pendingVerifier = nil
        pendingState = nil
        onOutcome(.authorized(code: code, verifier: verifier))
    }
}

private final class IOSWebAuthPresentationProvider: NSObject, ASWebAuthenticationPresentationContextProviding {
    static let shared = IOSWebAuthPresentationProvider()

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        #if os(macOS)
        return NSApplication.shared.keyWindow ?? NSApplication.shared.windows.first ?? NSWindow()
        #else
        if let scene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }),
           let window = scene.windows.first(where: \.isKeyWindow) ?? scene.windows.first {
            return window
        }
        return UIWindow()
        #endif
    }
}

/// Drives SpaceXAI OAuth for one xAI / Grok Web provider.
@MainActor
final class GrokWebLoginModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case requesting
        case awaitingAuthorization
        case signingIn
        case signedIn(email: String?)
        case failed(String)
    }

    @Published private(set) var phase: Phase
    let providerId: String
    private let providerBackup: IOSGrokWebProviderBackup?
    private let client: IOSGrokOAuthClient
    private let runner = IOSLoopbackOAuthSessionRunner()
    private var loginTask: Task<Void, Never>?

    init(providerId: String, providerBackup: IOSGrokWebProviderBackup?) {
        self.providerId = providerId
        self.providerBackup = providerBackup
        self.client = IOSGrokOAuthClients.shared(providerId: providerId)
        if Self.hasPersistedSession(providerId: providerId) {
            self.phase = .signedIn(email: IOSGrokOAuthAuthStore.load(providerId: providerId)?.email)
        } else {
            self.phase = .idle
        }
    }

    var isSignedIn: Bool {
        if case .signedIn = phase { return true }
        return false
    }

    func startLogin(onSignedIn: @escaping () -> Void) {
        loginTask?.cancel()
        phase = .requesting
        let state = IOSGrokOAuthPKCE.randomState()
        let nonce = IOSGrokOAuthPKCE.randomState()
        let verifier = IOSGrokOAuthPKCE.generateCodeVerifier()
        let challenge = IOSGrokOAuthPKCE.s256Challenge(verifier: verifier)
        let url = IOSGrokOAuthPKCE.buildAuthorizationURL(state: state, nonce: nonce, codeChallenge: challenge)
        let config = IOSLoopbackOAuthSessionRunner.Config(
            providerLabel: "Grok",
            port: IOSGrokOAuthConstants.loopbackPort,
            callbackPath: IOSGrokOAuthConstants.callbackPath,
            listenFailureMessage: "无法监听本机回调端口，请重试。",
            browserFailureMessage: "无法打开系统浏览器登录页，请重试。"
        )
        phase = .awaitingAuthorization
        runner.start(config: config, state: state, verifier: verifier, authorizationURL: url) { [weak self] outcome in
            self?.handleOutcome(outcome, onSignedIn: onSignedIn)
        }
    }

    func cancelLogin() {
        runner.stop()
        loginTask?.cancel()
        loginTask = nil
        restorePersistedPhase()
    }

    func logout(onLoggedOut: (IOSGrokWebProviderBackup?) -> Void) {
        loginTask?.cancel()
        loginTask = nil
        runner.stop()
        let backup = IOSGrokOAuthAuthStore.loadBackup(providerId: providerId)
            ?? IOSGrokOAuthAuthStore.load(providerId: providerId)?.providerBackup
            ?? IOSGrokWebAuthStore.load(providerId: providerId)?.providerBackup
            ?? providerBackup
        client.logout()
        IOSGrokOAuthAuthStore.clearBackup(providerId: providerId)
        IOSGrokWebAuthStore.clear(providerId: providerId)
        phase = .idle
        onLoggedOut(backup)
    }

    private func handleOutcome(_ outcome: IOSLoopbackOAuthSessionRunner.Outcome, onSignedIn: @escaping () -> Void) {
        switch outcome {
        case .canceled:
            restorePersistedPhase()
        case .failed(let message):
            phase = .failed(message)
        case .authorized(let code, let verifier):
            phase = .signingIn
            loginTask = Task { [client] in
                do {
                    let tokens = try await client.exchangeCode(code: code, codeVerifier: verifier)
                    _ = try await client.attachProviderBackup(self.providerBackup)
                    try Task.checkCancellation()
                    self.phase = .signedIn(email: tokens.email)
                    onSignedIn()
                } catch is CancellationError {
                    self.restorePersistedPhase()
                } catch {
                    if Task.isCancelled {
                        self.restorePersistedPhase()
                    } else {
                        self.phase = .failed((error as NSError).localizedDescription)
                    }
                }
            }
        }
    }

    private func restorePersistedPhase() {
        if Self.hasPersistedSession(providerId: providerId) {
            phase = .signedIn(email: IOSGrokOAuthAuthStore.load(providerId: providerId)?.email)
        } else {
            phase = .idle
        }
    }

    static func hasPersistedSession(providerId: String) -> Bool {
        if let tokens = IOSGrokOAuthAuthStore.load(providerId: providerId),
           !tokens.accessToken.isEmpty {
            return true
        }
        guard let session = IOSGrokWebAuthStore.load(providerId: providerId) else { return false }
        return session.isInvalidated != true
            && IOSGrokWebCookieValidator.hasSSOCookie(in: session.cookieHeader)
    }
}

#if !os(macOS)
enum IOSOAuthLoginSheetState {
    case idle
    case waiting(String)
    case signedIn(email: String?, detail: String?)
    case failed(String)
}

/// Shared iOS OAuth sign-in sheet layout used by Antigravity and Grok.
struct IOSOAuthLoginSheetScaffold: View {
    let navigationTitle: String
    let heading: String
    let subtitle: String
    let footnote: String?
    let state: IOSOAuthLoginSheetState
    let onStart: () -> Void
    let onCancel: () -> Void
    let onLogout: () -> Void
    let onDismissDone: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    VStack(spacing: 8) {
                        Image(systemName: "person.crop.circle.badge.checkmark")
                            .font(.system(size: 40))
                            .foregroundStyle(AmberTheme.accent)
                        Text(heading)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                        if let footnote {
                            Text(footnote)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                    }
                    content
                }
                .padding(20)
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成", action: onDismissDone)
                }
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch state {
        case .idle:
            primaryButton(title: "开始登录", action: onStart)
        case .waiting(let message):
            VStack(spacing: 12) {
                ProgressView()
                Text(message).font(.footnote).foregroundStyle(.secondary)
                Button("取消", action: onCancel).font(.footnote).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        case .signedIn(let email, let detail):
            VStack(spacing: 16) {
                VStack(spacing: 6) {
                    Label("已登录", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(.green)
                        .font(.headline)
                    if let email, !email.isEmpty { Text(email).font(.subheadline) }
                    if let detail, !detail.isEmpty {
                        Text(detail).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 16)
                .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))

                Button(role: .destructive, action: onLogout) {
                    Text("退出登录").frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
            }
        case .failed(let message):
            VStack(spacing: 14) {
                Text(message).font(.footnote).foregroundStyle(.red).multilineTextAlignment(.center)
                primaryButton(title: "重试", action: onStart)
            }
        }
    }

    private func primaryButton(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fontWeight(.semibold).frame(maxWidth: .infinity).padding(.vertical, 12)
        }
        .buttonStyle(.borderedProminent)
    }
}

struct GrokWebLoginView: View {
    let providerId: String
    let providerBackup: IOSGrokWebProviderBackup?
    let onSignedIn: () -> Void
    let onLoggedOut: (IOSGrokWebProviderBackup?) -> Void

    @StateObject private var model: GrokWebLoginModel
    @Environment(\.dismiss) private var dismiss

    init(
        providerId: String,
        providerBackup: IOSGrokWebProviderBackup?,
        onSignedIn: @escaping () -> Void,
        onLoggedOut: @escaping (IOSGrokWebProviderBackup?) -> Void
    ) {
        self.providerId = providerId
        self.providerBackup = providerBackup
        self.onSignedIn = onSignedIn
        self.onLoggedOut = onLoggedOut
        _model = StateObject(wrappedValue: GrokWebLoginModel(
            providerId: providerId,
            providerBackup: providerBackup
        ))
    }

    private var sheetState: IOSOAuthLoginSheetState {
        switch model.phase {
        case .idle: .idle
        case .requesting, .awaitingAuthorization, .signingIn: .waiting("正在等待 Grok 授权…")
        case .signedIn(let email): .signedIn(email: email, detail: nil)
        case .failed(let message): .failed(message)
        }
    }

    var body: some View {
        let footnote: String? = {
            if !model.isSignedIn { return "会打开系统浏览器完成 xAI 授权。" }
            return nil
        }()
        IOSOAuthLoginSheetScaffold(
            navigationTitle: "Grok 登录",
            heading: "用 Grok 账号登录",
            subtitle: "登录 SuperGrok / X Premium 后即可用 Grok 4.6，无需 xAI API Key。",
            footnote: footnote,
            state: sheetState,
            onStart: { model.startLogin(onSignedIn: onSignedIn) },
            onCancel: { model.cancelLogin() },
            onLogout: { model.logout(onLoggedOut: onLoggedOut) },
            onDismissDone: {
                model.cancelLogin()
                dismiss()
            }
        )
        .onDisappear { model.cancelLogin() }
    }
}
#endif
