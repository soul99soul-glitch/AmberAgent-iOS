import SwiftUI
import Shared

/// Drives the Antigravity (Google) OAuth login for one Gemini provider.
/// Token exchange + cloudcode-pa onboarding are delegated to `IOSAntigravityOAuthClient`.
@MainActor
final class AntigravityLoginModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case requesting
        case awaitingAuthorization
        case signingIn
        case signedIn(email: String?, tier: String?)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle

    let providerId: String
    private let client: IOSAntigravityOAuthClient
    private let runner = IOSLoopbackOAuthSessionRunner()
    private var loginTask: Task<Void, Never>?

    init(providerId: String) {
        self.providerId = providerId
        self.client = IOSAntigravityOAuthClients.shared(providerId: providerId)
        if let tokens = IOSAntigravityAuthStore.load(providerId: providerId) {
            phase = .signedIn(email: tokens.email, tier: tokens.onboardedTier)
        }
    }

    var isSignedIn: Bool {
        if case .signedIn = phase { return true }
        return false
    }

    func startLogin(onSignedIn: @escaping () -> Void) {
        loginTask?.cancel()
        phase = .requesting
        let state = IOSAntigravityPKCE.randomState()
        let verifier = IOSAntigravityPKCE.generateCodeVerifier()
        let challenge = IOSAntigravityPKCE.s256Challenge(verifier: verifier)
        let url = IOSAntigravityPKCE.buildAuthorizationURL(state: state, codeChallenge: challenge)
        let config = IOSLoopbackOAuthSessionRunner.Config(
            providerLabel: "Google",
            port: 8085,
            callbackPath: "/oauth/callback",
            listenFailureMessage: "无法监听本机 8085 回调端口，请重试。",
            browserFailureMessage: "无法打开 Google 登录页，请重试。"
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

    func logout(onLoggedOut: () -> Void) {
        loginTask?.cancel()
        loginTask = nil
        runner.stop()
        client.logout()
        phase = .idle
        onLoggedOut()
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
                    _ = try await client.exchangeCode(code: code, codeVerifier: verifier)
                    let onboarded: IOSAntigravityAuthTokens?
                    do {
                        onboarded = try await client.ensureOnboarded()
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        onboarded = nil
                    }
                    try Task.checkCancellation()
                    guard IOSAntigravityAuthStore.load(providerId: providerId) != nil else { throw CancellationError() }
                    let email = onboarded?.email ?? IOSAntigravityAuthStore.load(providerId: providerId)?.email
                    let tier = onboarded?.onboardedTier ?? IOSAntigravityAuthStore.load(providerId: providerId)?.onboardedTier
                    self.phase = .signedIn(email: email, tier: tier)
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
        if let tokens = IOSAntigravityAuthStore.load(providerId: providerId) {
            phase = .signedIn(email: tokens.email, tier: tokens.onboardedTier)
        } else {
            phase = .idle
        }
    }
}

/// Antigravity (Google account) sign-in sheet for the Gemini provider.
struct AntigravityLoginView: View {
    let providerId: String
    let onAuthModeChange: (GoogleAuthMode) -> Void
    let onSignedIn: () -> Void
    let onLoggedOut: () -> Void

    @StateObject private var model: AntigravityLoginModel
    @Environment(\.dismiss) private var dismiss

    init(
        providerId: String,
        onAuthModeChange: @escaping (GoogleAuthMode) -> Void,
        onSignedIn: @escaping () -> Void,
        onLoggedOut: @escaping () -> Void
    ) {
        self.providerId = providerId
        self.onAuthModeChange = onAuthModeChange
        self.onSignedIn = onSignedIn
        self.onLoggedOut = onLoggedOut
        _model = StateObject(wrappedValue: AntigravityLoginModel(providerId: providerId))
    }

    private var sheetState: IOSOAuthLoginSheetState {
        switch model.phase {
        case .idle: .idle
        case .requesting, .awaitingAuthorization, .signingIn: .waiting("正在等待 Google 授权…")
        case .signedIn(let email, let tier):
            .signedIn(email: email, detail: tier.flatMap { $0.isEmpty ? nil : "Gemini 套餐：\($0)" })
        case .failed(let message): .failed(message)
        }
    }

    var body: some View {
        IOSOAuthLoginSheetScaffold(
            navigationTitle: "Antigravity 登录",
            heading: "用 Google 账号登录 Antigravity",
            subtitle: "Antigravity 是 Google 的 Gemini 产品。登录后无需 API Key，即可在聊天里调用 Gemini 模型。",
            footnote: "会复用 Gemini CLI 的公开 OAuth 客户端，授权范围包含 Google Cloud。",
            state: sheetState,
            onStart: {
                model.startLogin(onSignedIn: {
                    onAuthModeChange(GoogleAuthMode.antigravityOauth)
                    onSignedIn()
                })
            },
            onCancel: { model.cancelLogin() },
            onLogout: {
                model.logout(onLoggedOut: {
                    onAuthModeChange(GoogleAuthMode.apiKey)
                    onLoggedOut()
                })
            },
            onDismissDone: {
                model.cancelLogin()
                dismiss()
            }
        )
    }
}
