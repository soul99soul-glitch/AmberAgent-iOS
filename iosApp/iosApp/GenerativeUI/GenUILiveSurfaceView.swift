import SwiftUI
@preconcurrency import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// MARK: - In-Memory Bounded Live State & Snapshot Cache (Never Persisted to DB, §2.4 & §3.2)

@MainActor
final class GenUILiveRuntimeStateStore {
    static let shared = GenUILiveRuntimeStateStore()
    static let maxCachedStates = 32

    struct Key: Hashable {
        let conversationID: String
        let branchNodeID: String
        let messageID: String
        let surfaceID: String
        let revision: Int
    }

    private var exportedStates: [Key: String] = [:]
    private var order: [Key] = []
    private var closingExports: [Key: (id: UUID, task: Task<Void, Never>)] = [:]

    func saveState(_ json: String, for key: Key) {
        guard !json.isEmpty, json.utf8.count <= GenUIMCPAppsBridgeScript.maxExportedStateBytes else { return }
        if exportedStates[key] == nil {
            order.append(key)
            if order.count > Self.maxCachedStates {
                let evicted = order.removeFirst()
                exportedStates.removeValue(forKey: evicted)
            }
        }
        exportedStates[key] = json
    }

    func state(for key: Key) async -> String? {
        await closingExports[key]?.task.value
        return exportedStates[key]
    }

    func exportClosingState(for key: Key, from bridge: GenUIMCPAppsBridgeController) -> Task<Void, Never> {
        let id = UUID()
        bridge.stopAcceptingBusinessMessages()
        let task = Task { @MainActor in
            let state = await bridge.exportState()
            await bridge.finishResourceTeardown()
            guard self.closingExports[key]?.id == id else { return }
            if let state { self.saveState(state, for: key) }
            self.closingExports.removeValue(forKey: key)
        }
        closingExports[key] = (id, task)
        return task
    }
}

// MARK: - Scoped Historical Row Dirty Marking (§3.1)

@MainActor
private func markLiveRowDirty(_ layoutInvalidationID: String?, remeasureOnChildUpdate: Bool = true) {
    #if !os(macOS)
    guard let layoutInvalidationID, !layoutInvalidationID.isEmpty else { return }
    ChatTimelineRowLayoutInvalidation.markRowDirty(
        layoutInvalidationID,
        remeasureOnChildUpdate: remeasureOnChildUpdate
    )
    #endif
}

// MARK: - Dual-Platform Inline Live Surface View (§3.1, §3.2, §3.3)

@MainActor
struct GenUILiveSurfaceView: View {
    let surface: GenUINativeSurface
    var isPreview: Bool = false
    var isSourceMessageComplete: Bool = true
    var sourceMessageID: String? = nil
    var media = GenUIMedia()

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.genUINativeHost) private var host
    @Environment(\.genUINativeConversationID) private var conversationID
    @Environment(\.genUINativeBranchNodeID) private var branchNodeID
    @Environment(\.genUINativeBusy) private var isBusy
    @Environment(\.genUINativeActionsEnabled) private var actionsEnabled
    @Environment(\.genUILiveWidgetsEnabled) private var liveWidgetsEnabled
    @Environment(\.genUIMaxLiveHeight) private var configuredMaxLiveHeight
    @Environment(\.genUIMaxLiveChars) private var configuredMaxLiveChars
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if !os(macOS)
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    #else
    private var layoutInvalidationID: String? { nil }
    #endif

    @Namespace private var expandNamespace
    @State private var heightPolicy = GenUILiveHeightPolicy(configuredMaxHeight: 720)
    @State private var measuredHeight: CGFloat = 220
    @State private var isVisibleInScroll = true
    @State private var isExpanded = false
    @State private var userRequestedManualMount = false
    @State private var pendingConfirmation: GenUIMCPPendingMessageConfirmation?
    @State private var submitStatusMessage: String?
    @State private var submitErrorMessage: String?
    @State private var didSeedInitialHeight = false
    @State private var reloadNonce = 0
    @State private var crashMessage: String?
    @State private var presentation = GenUILivePresentation()
    @State private var restoreExpandButtonFocus = false
    @FocusState private var expandButtonFocused: Bool
    @AccessibilityFocusState private var expandButtonAccessibilityFocused: Bool

    private var livePayload: GenUILivePayload? {
        surface.live
    }

    private var themeTokens: GenUILiveThemeTokens {
        GenUILiveThemeTokens.current(isDark: colorScheme == .dark)
    }

    private var source: GenUINativeSource? {
        guard let conversationID, !conversationID.isEmpty else { return nil }
        let msgID = sourceMessageID ?? surface.sourceMessageId
        guard !msgID.isEmpty else { return nil }
        return GenUINativeSource(
            conversationID: conversationID,
            branchNodeID: branchNodeID ?? "main",
            messageID: msgID,
            surfaceID: surface.surfaceId,
            revision: surface.revision
        )
    }

    private var isReceiptPending: Bool {
        guard let host, let source else { return false }
        return host.isPending(source: source)
    }

    private var shouldAutoMountInline: Bool {
        !isPreview && (liveWidgetsEnabled || userRequestedManualMount) && crashMessage == nil
    }

    private var transitionSourceID: String {
        "genui-live-expand:\(surface.surfaceId):\(surface.revision)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerBar

            if isPreview {
                skeletonPlaceholder
            } else if let payload = livePayload {
                if let crashMessage {
                    crashedFallbackCard(message: crashMessage)
                } else if !shouldAutoMountInline {
                    disabledDegradedCard
                } else {
                    inlineLiveHost(payload: payload)
                }
            } else {
                Text(surface.fallback)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.foreground)
            }

            if !isExpanded, let pending = pendingConfirmation {
                messageConfirmationBanner(pending)
            }

            if let submitStatusMessage {
                Text(submitStatusMessage)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
            }
            if let submitErrorMessage {
                Text(submitErrorMessage)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.accentRed)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(cardBorder, lineWidth: 1)
        )
        .modifier(GenUILiveMatchedSourceModifier(id: transitionSourceID, namespace: expandNamespace))
        .onAppear {
            seedInitialHeightIfNeeded()
        }
        .onGeometryChange(for: CGFloat.self) { proxy in
            proxy.size.width
        } action: { newWidth in
            heightPolicy.updateWidth(newWidth)
        }
        #if os(macOS)
        .sheet(isPresented: $isExpanded, onDismiss: restorePresentationFocus) {
            fullscreenModal
        }
        #else
        .fullScreenCover(isPresented: $isExpanded, onDismiss: restorePresentationFocus) {
            fullscreenModal
                .modifier(GenUILiveZoomDestinationModifier(id: transitionSourceID, namespace: expandNamespace))
        }
        #endif
    }

    private var cardBackground: Color {
        #if os(macOS)
        DesktopTheme.card
        #else
        AmberTheme.surface
        #endif
    }

    private var cardBorder: Color {
        #if os(macOS)
        DesktopTheme.hairline
        #else
        AmberTheme.borderSoft
        #endif
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Label("交互模拟", systemImage: "sparkles.rectangle.stack")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(1)
            Spacer(minLength: 8)
            if heightPolicy.exceedsInlineCap && !isExpanded && shouldAutoMountInline {
                Text("可展开全屏")
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
            }
            if !isPreview, livePayload != nil, crashMessage == nil, shouldAutoMountInline {
                Button {
                    restoreExpandButtonFocus = true
                    _ = handleDisplayModeRequest(.fullscreen)
                } label: {
                    Label("全屏", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.caption.weight(.medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .focused($expandButtonFocused)
                .accessibilityFocused($expandButtonAccessibilityFocused)
                .accessibilityIdentifier("genui-live-expand-button")
            }
        }
    }

    private var skeletonPlaceholder: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(surface.fallback)
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground)
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text("正在准备离线交互画面…")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 96, alignment: .leading)
    }

    private var disabledDegradedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(surface.fallback)
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground)
            Button {
                markLiveRowDirty(layoutInvalidationID)
                userRequestedManualMount = true
            } label: {
                Label("打开离线交互预览", systemImage: "play.circle")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("genui-live-manual-open")
        }
    }

    private func crashedFallbackCard(message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(surface.fallback)
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground)
            Text(message)
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)
            Button {
                markLiveRowDirty(layoutInvalidationID)
                crashMessage = nil
                reloadNonce += 1
            } label: {
                Label("重新打开", systemImage: "arrow.clockwise")
                    .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityIdentifier("genui-live-reopen-button")
        }
    }

    private var expandedOriginPlaceholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.title3)
                .foregroundStyle(AmberTheme.muted)
            Text("正在全屏窗口中交互")
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)
        }
        .frame(maxWidth: .infinity)
        .frame(height: measuredHeight)
        .background(AmberTheme.surface2.opacity(0.6), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private func inlineLiveHost(payload: GenUILivePayload) -> some View {
        let config = GenUILiveWebHostConfiguration(
            surfaceID: surface.surfaceId,
            revision: surface.revision,
            sessionID: conversationID ?? "session",
            branchNodeID: branchNodeID ?? "main",
            sourceMessageID: sourceMessageID ?? surface.sourceMessageId,
            media: media,
            html: payload.html,
            runtimes: payload.runtime,
            fallback: surface.fallback,
            theme: themeTokens,
            isVisible: isVisibleInScroll && !isExpanded,
            isProtected: !isSourceMessageComplete || isReceiptPending || pendingConfirmation != nil || isExpanded,
            maxInlineHeight: heightPolicy.maxInlineHeight,
            maxHTMLChars: configuredMaxLiveChars,
            reloadNonce: reloadNonce
        )
        Group {
            #if os(macOS)
            GenUILiveMacWebRepresentable(
                configuration: config,
                presentation: presentation,
                onMeasuredHeight: handleMeasuredHeight(_:generation:activeGeneration:),
                onRequestDisplayMode: handleDisplayModeRequest(_:),
                onMessageConfirmation: handleIncomingMessageConfirmation(_:),
                onTerminalCrash: handleTerminalCrash(_:)
            )
            #else
            GenUILiveIOSWebRepresentable(
                configuration: config,
                presentation: presentation,
                onMeasuredHeight: handleMeasuredHeight(_:generation:activeGeneration:),
                onRequestDisplayMode: handleDisplayModeRequest(_:),
                onMessageConfirmation: handleIncomingMessageConfirmation(_:),
                onTerminalCrash: handleTerminalCrash(_:)
            )
            #endif
        }
        .frame(height: measuredHeight)
        .allowsHitTesting(!isExpanded)
        .accessibilityHidden(isExpanded)
        .overlay {
            if isExpanded { expandedOriginPlaceholder }
        }
        .onGeometryChange(for: Bool.self) { proxy in
            guard let viewport = proxy.bounds(of: .scrollView(axis: .vertical)) else { return true }
            return viewport.intersects(CGRect(origin: .zero, size: proxy.size))
        } action: { visible in
            isVisibleInScroll = visible
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var fullscreenModal: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(surface.fallback)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button("完成") {
                    _ = handleDisplayModeRequest(.inline)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                #if os(macOS)
                .keyboardShortcut(.cancelAction)
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            Divider()
            GenUILiveFullscreenRepresentable(presentation: presentation)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let pending = pendingConfirmation {
                messageConfirmationBanner(pending)
                    .padding(12)
            }
        }
        #if os(macOS)
        .frame(minWidth: 720, idealWidth: 920, minHeight: 520, idealHeight: 680)
        #endif
    }

    private func messageConfirmationBanner(_ pending: GenUIMCPPendingMessageConfirmation) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("确认将以下内容发送给助手？")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
            Text(pending.text)
                .font(.caption)
                .foregroundStyle(AmberTheme.foreground)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            if !pending.stagedModelContext.isEmpty {
                DisclosureGroup("同时发送的参数") {
                    ForEach(pending.stagedModelContext.keys.sorted(), id: \.self) { key in
                        Text("\(key)：\(pending.stagedModelContext[key]?.displayText ?? "")")
                            .font(.caption)
                    }
                }
                .font(.caption)
            }
            HStack(spacing: 8) {
                Button("取消") {
                    markLiveRowDirty(layoutInvalidationID)
                    pendingConfirmation = nil
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("确认发送") {
                    confirmAndSend(pending)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(!isSourceMessageComplete || !actionsEnabled || isBusy || isReceiptPending || host == nil || source == nil)
            }
        }
        .padding(10)
        .background(AmberTheme.surface2.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func seedInitialHeightIfNeeded() {
        guard !didSeedInitialHeight else { return }
        didSeedInitialHeight = true
        let seed = surface.initialHeight.map { CGFloat($0) }
        heightPolicy = GenUILiveHeightPolicy(
            configuredMaxHeight: configuredMaxLiveHeight,
            initialHeight: seed
        )
        measuredHeight = heightPolicy.currentHeight
    }

    private func handleMeasuredHeight(_ rawHeight: CGFloat, generation: Int, activeGeneration: Int) {
        guard !isExpanded else { return }
        if let updated = heightPolicy.applyReportedHeight(
            rawHeight,
            reportedGeneration: generation,
            activeGeneration: activeGeneration
        ) {
            // Historical row height changes MUST mark dirty BEFORE mutating SwiftUI state (§3.1)
            markLiveRowDirty(layoutInvalidationID)
            measuredHeight = updated
        }
    }

    private func handleDisplayModeRequest(_ requested: GenUIMCPDisplayMode) -> GenUIMCPDisplayMode {
        let targetExpanded = requested == .fullscreen
        if isExpanded != targetExpanded {
            markLiveRowDirty(layoutInvalidationID)
            isExpanded = targetExpanded
        }
        return isExpanded ? .fullscreen : .inline
    }

    private func restorePresentationFocus() {
        presentation.dismissFullscreen()
        if restoreExpandButtonFocus {
            restoreExpandButtonFocus = false
            expandButtonFocused = true
            expandButtonAccessibilityFocused = true
        } else {
            presentation.restoreInlineFocus()
        }
    }

    private func handleIncomingMessageConfirmation(_ confirmation: GenUIMCPPendingMessageConfirmation) -> Bool {
        guard actionsEnabled, pendingConfirmation == nil, !isReceiptPending,
              confirmation.surfaceID == surface.surfaceId, confirmation.revision == surface.revision else { return false }
        markLiveRowDirty(layoutInvalidationID)
        pendingConfirmation = confirmation
        submitErrorMessage = nil
        return true
    }

    private func handleTerminalCrash(_ message: String) {
        markLiveRowDirty(layoutInvalidationID)
        isExpanded = false
        crashMessage = message
    }

    private func confirmAndSend(_ confirmation: GenUIMCPPendingMessageConfirmation) {
        guard pendingConfirmation?.id == confirmation.id, isSourceMessageComplete, !isBusy, !isReceiptPending else { return }
        guard let host, let source else {
            submitErrorMessage = "当前会话暂不支持提交交互消息。"
            return
        }
        guard actionsEnabled else {
            submitErrorMessage = "交互卡片操作已在设置中关闭。"
            return
        }
        markLiveRowDirty(layoutInvalidationID)
        pendingConfirmation = nil
        submitErrorMessage = nil
        submitStatusMessage = "正在发送…"
        let receipt = GenUINativeEventReceipt(
            eventId: "live_\(confirmation.id.uuidString.lowercased())",
            surfaceId: surface.surfaceId,
            revision: surface.revision,
            sourceMessageId: source.messageID,
            action: "ask",
            values: confirmation.stagedModelContext,
            derived: [:]
        )
        Task { @MainActor in
            let result = await host.submitLiveMessage(
                source: source,
                surface: surface,
                receipt: receipt,
                naturalText: confirmation.text
            )
            markLiveRowDirty(layoutInvalidationID)
            switch result {
            case .started:
                submitStatusMessage = "已发送，等待助手回复…"
            case .saved:
                submitStatusMessage = "已记录。"
            case .failure(let reason):
                pendingConfirmation = confirmation
                submitStatusMessage = nil
                submitErrorMessage = reason
            }
        }
    }
}

// MARK: - Transition Modifiers (iOS 26/18+ Zoom, macOS Safe Fallback)

private struct GenUILiveMatchedSourceModifier: ViewModifier {
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            content.matchedTransitionSource(id: id, in: namespace)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if !os(macOS)
private struct GenUILiveZoomDestinationModifier: ViewModifier {
    let id: String
    let namespace: Namespace.ID

    func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content.navigationTransition(.zoom(sourceID: id, in: namespace))
        } else {
            content
        }
    }
}
#endif

// MARK: - Shared Configuration for Platform WebView Hosts

struct GenUILiveWebHostConfiguration: Equatable {
    let surfaceID: String
    let revision: Int
    let sessionID: String
    var branchNodeID: String = "main"
    var sourceMessageID: String = ""
    var media = GenUIMedia()
    let html: String
    let runtimes: [String]
    let fallback: String
    let theme: GenUILiveThemeTokens
    let isVisible: Bool
    let isProtected: Bool
    let maxInlineHeight: CGFloat
    var maxHTMLChars: Int = GenUILiveSandbox.defaultMaxLiveChars
    let reloadNonce: Int

    var stateKey: GenUILiveRuntimeStateStore.Key {
        .init(conversationID: sessionID, branchNodeID: branchNodeID, messageID: sourceMessageID,
              surfaceID: surfaceID, revision: revision)
    }
}

// MARK: - Platform WebView Hosts (Pooled, Offline Nonce CSP, Lossless Freeze/Restore, Crash Guard)

#if os(macOS)
typealias GenUILivePlatformView = NSView
typealias GenUILivePlatformHost = GenUILiveMacHostView
#else
typealias GenUILivePlatformView = UIView
typealias GenUILivePlatformHost = GenUILiveIOSHostView
#endif

@MainActor
final class GenUILivePresentation {
    private weak var inlineHost: GenUILivePlatformHost?
    private weak var fullscreenContainer: GenUILivePlatformView?

    func bind(_ host: GenUILivePlatformHost) {
        inlineHost = host
        if let fullscreenContainer { host.setFullscreenContainer(fullscreenContainer) }
    }

    func present(in container: GenUILivePlatformView) {
        fullscreenContainer = container
        inlineHost?.setFullscreenContainer(container)
    }

    func dismissFullscreen(from container: GenUILivePlatformView? = nil) {
        guard let fullscreenContainer, container == nil || container === fullscreenContainer else { return }
        self.fullscreenContainer = nil
        inlineHost?.setFullscreenContainer(nil)
    }

    func restoreInlineFocus() {
        inlineHost?.restoreInlineFocus()
    }
}

private extension WKWebView {
    func trackLiveFullscreen(_ fullscreen: Bool) {
        callAsyncJavaScript(
            "window.__amberTrackLiveFullscreen?.(fullscreen);",
            arguments: ["fullscreen": fullscreen], in: nil, in: .defaultClient, completionHandler: nil
        )
    }

    func restoreLiveInlineFocus() {
        evaluateJavaScript("window.__amberRestoreLiveInlineFocus?.();", in: nil, in: .defaultClient) { _ in }
    }
}

#if os(macOS)

private struct GenUILiveFullscreenRepresentable: NSViewRepresentable {
    let presentation: GenUILivePresentation

    func makeCoordinator() -> GenUILivePresentation { presentation }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        presentation.present(in: container)
        return container
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: GenUILivePresentation) {
        coordinator.dismissFullscreen(from: view)
    }
}

private struct GenUILiveMacWebRepresentable: NSViewRepresentable {
    let configuration: GenUILiveWebHostConfiguration
    let presentation: GenUILivePresentation
    let onMeasuredHeight: @MainActor (CGFloat, Int, Int) -> Void
    let onRequestDisplayMode: @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode
    let onMessageConfirmation: @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool
    let onTerminalCrash: @MainActor (String) -> Void

    func makeNSView(context: Context) -> GenUILiveMacHostView {
        let host = GenUILiveMacHostView(
            configuration: configuration,
            onMeasuredHeight: onMeasuredHeight,
            onRequestDisplayMode: onRequestDisplayMode,
            onMessageConfirmation: onMessageConfirmation,
            onTerminalCrash: onTerminalCrash
        )
        presentation.bind(host)
        return host
    }

    func updateNSView(_ host: GenUILiveMacHostView, context: Context) {
        host.update(
            configuration: configuration,
            onMeasuredHeight: onMeasuredHeight,
            onRequestDisplayMode: onRequestDisplayMode,
            onMessageConfirmation: onMessageConfirmation,
            onTerminalCrash: onTerminalCrash
        )
    }

    static func dismantleNSView(_ host: GenUILiveMacHostView, coordinator: ()) {
        host.close()
    }
}

@MainActor
final class GenUILiveMacHostView: NSView, DesktopWidgetWebClient, WKNavigationDelegate, WKUIDelegate {
    private let pool: DesktopWidgetWebPool
    private var configuration: GenUILiveWebHostConfiguration
    private var onMeasuredHeight: @MainActor (CGFloat, Int, Int) -> Void
    private var onRequestDisplayMode: @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode
    private var onMessageConfirmation: @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool
    private var onTerminalCrash: @MainActor (String) -> Void

    private var webView: DesktopScrollForwardingWKWebView?
    private var bridge: GenUIMCPAppsBridgeController?
    private var loadTask: Task<Void, Never>?
    private var pendingDocumentURL: URL?
    private var rendered = false
    private weak var fullscreenContainer: GenUILivePlatformView?
    private weak var inlineResponder: GenUILivePlatformView?

    private var displayMode: GenUIMCPDisplayMode {
        fullscreenContainer == nil ? .inline : .fullscreen
    }
    private var requested = false
    private var crashRecoveryAttempts = 0
    private var closing = false
    private var frozenThemeSignature: String?

    private let placeholderImageView = NSImageView()
    private let placeholderButton = NSButton()
    private let fallbackLabel = NSTextField(wrappingLabelWithString: "")

    init(
        configuration: GenUILiveWebHostConfiguration,
        pool: DesktopWidgetWebPool = .shared,
        onMeasuredHeight: @escaping @MainActor (CGFloat, Int, Int) -> Void,
        onRequestDisplayMode: @escaping @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode,
        onMessageConfirmation: @escaping @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool,
        onTerminalCrash: @escaping @MainActor (String) -> Void
    ) {
        self.pool = pool
        self.configuration = configuration
        self.onMeasuredHeight = onMeasuredHeight
        self.onRequestDisplayMode = onRequestDisplayMode
        self.onMessageConfirmation = onMessageConfirmation
        self.onTerminalCrash = onTerminalCrash
        super.init(frame: .zero)

        wantsLayer = true
        placeholderImageView.imageScaling = .scaleAxesIndependently
        placeholderImageView.isHidden = true
        addSubview(placeholderImageView)

        fallbackLabel.stringValue = configuration.fallback
        fallbackLabel.font = .systemFont(ofSize: 12.5)
        fallbackLabel.textColor = .secondaryLabelColor
        addSubview(fallbackLabel)

        placeholderButton.title = ""
        placeholderButton.isBordered = false
        placeholderButton.isTransparent = true
        placeholderButton.target = self
        placeholderButton.action = #selector(handlePlaceholderTap)
        placeholderButton.isHidden = true
        addSubview(placeholderButton)

        requestPoolSlot()
    }

    required init?(coder: NSCoder) { nil }

    var isActive: Bool {
        if closing || displayMode == .fullscreen || configuration.isProtected { return true }
        guard let webView, let responder = window?.firstResponder as? NSView else { return false }
        return responder === webView || responder.isDescendant(of: webView)
    }

    var isVisible: Bool {
        displayMode == .fullscreen || configuration.isVisible
    }

    var canSnapshot: Bool {
        rendered && webView != nil && bounds.width > 1 && bounds.height > 1
    }

    override func layout() {
        super.layout()
        if let webView, webView.superview === self { webView.frame = bounds }
        placeholderImageView.frame = bounds
        placeholderButton.frame = bounds
        fallbackLabel.frame = bounds.insetBy(dx: 12, dy: 12)
        if rendered {
            self.pool.reconcile()
        }
    }

    @objc private func handlePlaceholderTap() {
        requestPoolSlot()
    }

    func setFullscreenContainer(_ container: NSView?) {
        guard !closing, fullscreenContainer !== container else { return }
        if fullscreenContainer == nil {
            inlineResponder = nil
            if let webView, let responder = window?.firstResponder as? NSView,
               responder === webView || responder.isDescendant(of: webView) {
                inlineResponder = responder
            }
        }
        fullscreenContainer = container
        if let webView {
            webView.trackLiveFullscreen(container != nil)
            placeWebView(webView)
            bridge?.updateHostContext(makeHostContext(for: configuration))
        }
        if container != nil { requestPoolSlot() }
    }

    func restoreInlineFocus() {
        guard !closing, fullscreenContainer == nil, let webView else { return }
        if let inlineResponder, inlineResponder.window === window {
            window?.makeFirstResponder(inlineResponder)
        }
        inlineResponder = nil
        webView.restoreLiveInlineFocus()
    }

    private func placeWebView(_ webView: DesktopScrollForwardingWKWebView) {
        webView.removeFromSuperview()
        let container = fullscreenContainer ?? self
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        webView.forwardsVerticalScrollToParent = fullscreenContainer == nil
        if container === self {
            addSubview(webView, positioned: .below, relativeTo: placeholderImageView)
        } else {
            container.addSubview(webView)
        }
    }

    func update(
        configuration next: GenUILiveWebHostConfiguration,
        onMeasuredHeight: @escaping @MainActor (CGFloat, Int, Int) -> Void,
        onRequestDisplayMode: @escaping @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode,
        onMessageConfirmation: @escaping @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool,
        onTerminalCrash: @escaping @MainActor (String) -> Void
    ) {
        let old = self.configuration
        self.configuration = next
        self.onMeasuredHeight = onMeasuredHeight
        self.onRequestDisplayMode = onRequestDisplayMode
        self.onMessageConfirmation = onMessageConfirmation
        self.onTerminalCrash = onTerminalCrash

        // Cross-theme frozen snapshot invalidation (§3.2 / §3.3): clear stale-theme image to themed placeholder
        if webView == nil, let frozenSig = frozenThemeSignature, frozenSig != next.theme.themeSignature {
            placeholderImageView.image = nil
            placeholderImageView.isHidden = true
            fallbackLabel.isHidden = false
            placeholderButton.isHidden = false
            frozenThemeSignature = nil
        }

        // Theme / displayMode hot-swap without reloading document (§3.3)
        if let webView, let bridge {
            webView.appearance = NSAppearance(named: next.theme.isDark ? .darkAqua : .aqua)
            if old.theme != next.theme {
                bridge.updateHostContext(makeHostContext(for: next))
            }
            if old.stateKey != next.stateKey || old.html != next.html || old.media != next.media || old.maxHTMLChars != next.maxHTMLChars
                || old.runtimes != next.runtimes || old.reloadNonce != next.reloadNonce {
                crashRecoveryAttempts = 0
                unmount(sendTeardown: true)
                mount()
            }
        }

        let becameVisibleOrActive = (old.isVisible != next.isVisible || old.isProtected != next.isProtected)
            && (isVisible || isActive)
        if !requested || becameVisibleOrActive || old.reloadNonce != next.reloadNonce {
            requestPoolSlot()
        } else {
            self.pool.reconcile()
        }
    }

    private func requestPoolSlot() {
        requested = true
        self.pool.request(self)
    }

    func mount() {
        guard webView == nil else { return }
        let channelToken = GenUILiveSandbox.generateNonce()
        let bridge = GenUIMCPAppsBridgeController(
            sessionID: configuration.sessionID,
            surfaceID: configuration.surfaceID,
            revision: configuration.revision,
            hostContext: makeHostContext(for: configuration)
        )
        bridge.callbacks.onInitialized = { [weak self, weak bridge] in
            Task { @MainActor in
                guard let self, let bridge else { return }
                let key = self.configuration.stateKey
                if let saved = await GenUILiveRuntimeStateStore.shared.state(for: key),
                   self.bridge === bridge, !self.closing {
                    await bridge.restoreState(saved)
                }
                guard self.bridge === bridge, !self.closing else { return }
                if !self.rendered {
                    self.rendered = true
                    self.placeholderImageView.image = nil
                    self.placeholderImageView.isHidden = true
                    self.fallbackLabel.isHidden = true
                    self.placeholderButton.isHidden = true
                    self.frozenThemeSignature = nil
                    self.pool.didRender(self)
                }
            }
        }
        bridge.callbacks.onSizeChanged = { [weak self, weak bridge] height, gen in
            guard let self, let bridge, self.fullscreenContainer == nil else { return }
            self.onMeasuredHeight(height, gen, bridge.activeGeneration)
        }
        bridge.callbacks.onRequestDisplayMode = { [weak self] mode in
            self?.onRequestDisplayMode(mode) ?? .inline
        }
        bridge.callbacks.onMessageRequested = { [weak self] confirmation in
            self?.onMessageConfirmation(confirmation) ?? false
        }
        bridge.callbacks.onLiveStateSynced = { [weak self] stateJSON in
            guard let self else { return }
            GenUILiveRuntimeStateStore.shared.saveState(stateJSON, for: self.configuration.stateKey)
        }

        let config = GenUILiveSandbox.makeWebViewConfiguration(runtimes: configuration.runtimes, media: configuration.media)
        // Register handler strictly in `.defaultClient` (isolated from page world, §3.3)
        config.userContentController.addScriptMessageHandler(
            bridge,
            contentWorld: .defaultClient,
            name: GenUIMCPAppsBridgeScript.handlerName
        )
        config.userContentController.addUserScript(
            GenUIMCPAppsBridgeScript.defaultClientRelayUserScript(channelToken: channelToken)
        )

        let wv = DesktopScrollForwardingWKWebView(frame: bounds, configuration: config)
        wv.setValue(false, forKey: "drawsBackground")
        wv.appearance = NSAppearance(named: configuration.theme.isDark ? .darkAqua : .aqua)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        self.webView = wv
        self.bridge = bridge
        placeWebView(wv)
        loadValidatedDocument(into: wv, bridge: bridge, channelToken: channelToken)
    }

    private func loadValidatedDocument(
        into webView: WKWebView,
        bridge: GenUIMCPAppsBridgeController,
        channelToken: String
    ) {
        let outcome = GenUILiveSandbox.prepareInlineDocument(
            rawHTML: configuration.media.materialize(configuration.html),
            runtimes: configuration.runtimes,
            theme: configuration.theme,
            displayMode: displayMode.rawValue,
            channelToken: channelToken,
            maxChars: configuration.maxHTMLChars
        )
        guard outcome.valid, let prepared = outcome.prepared else {
            onTerminalCrash("离线边界校验未通过（\(outcome.reason ?? "invalid")），已回退为文字摘要。")
            return
        }
        let gen = bridge.beginGeneration(for: webView)
        loadTask = Task { @MainActor [weak self, weak webView, weak bridge] in
            let rules = await GenUILiveSandbox.compiledOfflineRuleList()
            guard !Task.isCancelled, let self, let webView, let bridge,
                  self.webView === webView, bridge.activeGeneration == gen else { return }
            guard let rules else {
                self.onTerminalCrash("离线拦截规则初始化失败，已回退为文字摘要。")
                return
            }
            webView.configuration.userContentController.add(rules)
            self.pendingDocumentURL = prepared.baseURL
            if let response = HTTPURLResponse(
                url: prepared.baseURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: prepared.responseHeaders
            ) {
                webView.loadSimulatedRequest(
                    URLRequest(url: prepared.baseURL),
                    response: response,
                    responseData: Data(prepared.html.utf8)
                )
            } else {
                self.onTerminalCrash("无法构建安全离线响应。")
            }
        }
    }

    func captureSnapshot(_ completion: @escaping @MainActor (NSImage?) -> Void) {
        guard let webView, let bridge else { completion(nil); return }
        let expectedKey = configuration.stateKey
        let expectedTheme = configuration.theme
        let expectedGeneration = bridge.activeGeneration
        let snapshotBounds = webView.bounds
        guard snapshotBounds.width > 1, snapshotBounds.height > 1 else { completion(nil); return }

        Task { @MainActor [weak self, weak webView, weak bridge] in
            guard let self, let webView, let bridge,
                  self.webView === webView,
                  bridge.activeGeneration == expectedGeneration,
                  self.configuration.stateKey == expectedKey else {
                completion(nil)
                return
            }
            // Export bounded local state with short timeout before bounded bounds snapshot (§3.2)
            let exported = await bridge.exportState()
            guard self.webView === webView,
                  bridge.activeGeneration == expectedGeneration,
                  self.configuration.stateKey == expectedKey,
                  self.configuration.theme == expectedTheme,
                  !self.isActive else {
                completion(nil)
                return
            }
            if let exported {
                GenUILiveRuntimeStateStore.shared.saveState(exported, for: expectedKey)
            }
            let snapConfig = WKSnapshotConfiguration()
            // Strictly bound to current inline bounds; NEVER stretch to scrollHeight (§3.2)
            snapConfig.rect = snapshotBounds
            webView.takeSnapshot(with: snapConfig) { [weak self, weak webView, weak bridge] image, _ in
                Task { @MainActor in
                    guard let self, let webView, let bridge,
                          self.webView === webView,
                          bridge.activeGeneration == expectedGeneration,
                          self.configuration.stateKey == expectedKey,
                          self.configuration.theme == expectedTheme,
                          !self.isActive else {
                        completion(nil)
                        return
                    }
                    completion(image)
                }
            }
        }
    }

    func suspend(with image: NSImage) {
        placeholderImageView.image = image
        placeholderImageView.isHidden = false
        placeholderButton.isHidden = false
        fallbackLabel.isHidden = true
        frozenThemeSignature = configuration.theme.themeSignature
        unmount(sendTeardown: true)
    }

    private func unmount(sendTeardown: Bool) {
        loadTask?.cancel()
        loadTask = nil
        if sendTeardown {
            bridge?.sendResourceTeardown()
        }
        bridge?.invalidateCurrentGeneration()
        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: GenUIMCPAppsBridgeScript.handlerName,
                contentWorld: .defaultClient
            )
            webView.configuration.userContentController.removeAllUserScripts()
            webView.configuration.userContentController.removeAllContentRuleLists()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.stopLoading()
            webView.removeFromSuperview()
        }
        webView = nil
        bridge = nil
        pendingDocumentURL = nil
        rendered = false
        if frozenThemeSignature == nil {
            fallbackLabel.isHidden = false
        }
    }

    func close() {
        guard !closing else { return }
        closing = true
        guard let bridge, bridge.isInitializedForActiveGeneration else {
            unmount(sendTeardown: false)
            self.pool.remove(self)
            return
        }
        let key = configuration.stateKey
        let export = GenUILiveRuntimeStateStore.shared.exportClosingState(for: key, from: bridge)
        Task { @MainActor in
            await export.value
            unmount(sendTeardown: false)
            self.pool.remove(self)
        }
    }

    private func makeHostContext(for cfg: GenUILiveWebHostConfiguration) -> GenUIMCPHostContext {
        GenUIMCPHostContext(
            theme: cfg.theme,
            viewportWidth: max((fullscreenContainer ?? self).bounds.width, 320),
            safeAreaTop: 0,
            safeAreaBottom: 0,
            displayMode: displayMode,
            platform: "macos",
            surfaceID: cfg.surfaceID,
            revision: cfg.revision
        )
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate (Strict Offline Isolation & Crash Guard)

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = GenUILiveSandbox.isAllowedNavigation(
            destination: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
            shouldPerformDownload: navigationAction.shouldPerformDownload,
            navigationType: navigationAction.navigationType,
            pendingDocumentURL: pendingDocumentURL
        )
        if allowed {
            pendingDocumentURL = nil
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Recover at most once from host-cached state; never infinite reload loop (§3.2)
        guard self.webView === webView, !closing else { return }
        if crashRecoveryAttempts == 0 {
            crashRecoveryAttempts += 1
            unmount(sendTeardown: false)
            mount()
        } else {
            unmount(sendTeardown: false)
            pool.remove(self)
            onTerminalCrash("交互渲染进程已退出，已保留内容摘要。")
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }
}

#else

private struct GenUILiveFullscreenRepresentable: UIViewRepresentable {
    let presentation: GenUILivePresentation

    func makeCoordinator() -> GenUILivePresentation { presentation }

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        presentation.present(in: container)
        return container
    }

    func updateUIView(_ view: UIView, context: Context) {}

    static func dismantleUIView(_ view: UIView, coordinator: GenUILivePresentation) {
        coordinator.dismissFullscreen(from: view)
    }
}

private struct GenUILiveIOSWebRepresentable: UIViewRepresentable {
    let configuration: GenUILiveWebHostConfiguration
    let presentation: GenUILivePresentation
    let onMeasuredHeight: @MainActor (CGFloat, Int, Int) -> Void
    let onRequestDisplayMode: @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode
    let onMessageConfirmation: @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool
    let onTerminalCrash: @MainActor (String) -> Void

    func makeUIView(context: Context) -> GenUILiveIOSHostView {
        let host = GenUILiveIOSHostView(
            configuration: configuration,
            onMeasuredHeight: onMeasuredHeight,
            onRequestDisplayMode: onRequestDisplayMode,
            onMessageConfirmation: onMessageConfirmation,
            onTerminalCrash: onTerminalCrash
        )
        presentation.bind(host)
        return host
    }

    func updateUIView(_ host: GenUILiveIOSHostView, context: Context) {
        host.update(
            configuration: configuration,
            onMeasuredHeight: onMeasuredHeight,
            onRequestDisplayMode: onRequestDisplayMode,
            onMessageConfirmation: onMessageConfirmation,
            onTerminalCrash: onTerminalCrash
        )
    }

    static func dismantleUIView(_ host: GenUILiveIOSHostView, coordinator: ()) {
        host.close()
    }
}

@MainActor
final class GenUILiveIOSHostView: UIView, IOSWidgetPreviewClient, WKNavigationDelegate, WKUIDelegate {
    private let pool: IOSWidgetPreviewPool
    private var configuration: GenUILiveWebHostConfiguration
    private var onMeasuredHeight: @MainActor (CGFloat, Int, Int) -> Void
    private var onRequestDisplayMode: @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode
    private var onMessageConfirmation: @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool
    private var onTerminalCrash: @MainActor (String) -> Void

    private var webView: WKWebView?
    private var bridge: GenUIMCPAppsBridgeController?
    private var loadTask: Task<Void, Never>?
    private var pendingDocumentURL: URL?
    private var rendered = false
    private weak var fullscreenContainer: GenUILivePlatformView?
    private weak var inlineResponder: GenUILivePlatformView?

    private var displayMode: GenUIMCPDisplayMode {
        fullscreenContainer == nil ? .inline : .fullscreen
    }
    private var requested = false
    private var touching = false
    private var crashRecoveryAttempts = 0
    private var closing = false
    private var frozenThemeSignature: String?

    private let placeholderButton = UIButton(type: .custom)
    private let fallbackLabel = UILabel()

    init(
        configuration: GenUILiveWebHostConfiguration,
        pool: IOSWidgetPreviewPool = .shared,
        onMeasuredHeight: @escaping @MainActor (CGFloat, Int, Int) -> Void,
        onRequestDisplayMode: @escaping @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode,
        onMessageConfirmation: @escaping @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool,
        onTerminalCrash: @escaping @MainActor (String) -> Void
    ) {
        self.pool = pool
        self.configuration = configuration
        self.onMeasuredHeight = onMeasuredHeight
        self.onRequestDisplayMode = onRequestDisplayMode
        self.onMessageConfirmation = onMessageConfirmation
        self.onTerminalCrash = onTerminalCrash
        super.init(frame: .zero)

        let touchObs = GenUILiveIOSTouchObserver()
        touchObs.cancelsTouchesInView = false
        touchObs.delaysTouchesEnded = false
        touchObs.onTouch = { [weak self] down in
            guard let self, self.touching != down else { return }
            self.touching = down
            if down, self.webView != nil {
                self.requestPoolSlot()
            } else {
                self.pool.reconcile()
            }
        }
        addGestureRecognizer(touchObs)

        fallbackLabel.numberOfLines = 0
        fallbackLabel.font = .preferredFont(forTextStyle: .footnote)
        fallbackLabel.textColor = .secondaryLabel
        fallbackLabel.text = configuration.fallback
        addSubview(fallbackLabel)

        placeholderButton.imageView?.contentMode = .scaleToFill
        placeholderButton.contentHorizontalAlignment = .fill
        placeholderButton.contentVerticalAlignment = .fill
        placeholderButton.isHidden = true
        placeholderButton.accessibilityLabel = "交互模拟卡片"
        placeholderButton.addAction(UIAction { [weak self] _ in
            self?.requestPoolSlot()
        }, for: .primaryActionTriggered)
        addSubview(placeholderButton)

        requestPoolSlot()
    }

    required init?(coder: NSCoder) { nil }

    var isInteractiveLive: Bool { true }

    var isActive: Bool {
        closing || displayMode == .fullscreen
            || configuration.isProtected
            || touching
            || placeholderButton.accessibilityElementIsFocused()
    }

    var isVisible: Bool {
        displayMode == .fullscreen || configuration.isVisible
    }

    var canSnapshot: Bool {
        rendered && webView != nil && bounds.width > 1 && bounds.height > 1
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if let webView, webView.superview === self { webView.frame = bounds }
        placeholderButton.frame = bounds
        fallbackLabel.frame = bounds.insetBy(dx: 12, dy: 12)
        if rendered {
            self.pool.reconcile()
        }
    }

    func setFullscreenContainer(_ container: UIView?) {
        guard !closing, fullscreenContainer !== container else { return }
        if fullscreenContainer == nil {
            inlineResponder = webView.flatMap(firstResponder(in:))
        }
        fullscreenContainer = container
        if let webView {
            webView.trackLiveFullscreen(container != nil)
            placeWebView(webView)
            bridge?.updateHostContext(makeHostContext(for: configuration))
        }
        if container != nil { requestPoolSlot() }
    }

    func restoreInlineFocus() {
        guard !closing, fullscreenContainer == nil, let webView else { return }
        if let inlineResponder, inlineResponder.window != nil {
            inlineResponder.becomeFirstResponder()
        }
        inlineResponder = nil
        webView.restoreLiveInlineFocus()
    }

    private func firstResponder(in view: UIView) -> UIView? {
        if view.isFirstResponder { return view }
        return view.subviews.lazy.compactMap { self.firstResponder(in: $0) }.first
    }

    private func placeWebView(_ webView: WKWebView) {
        webView.removeFromSuperview()
        let container = fullscreenContainer ?? self
        webView.frame = container.bounds
        webView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        // The transcript owns vertical scrolling in the inline presentation.
        webView.scrollView.isScrollEnabled = fullscreenContainer != nil
        container.insertSubview(webView, at: 0)
    }

    func update(
        configuration next: GenUILiveWebHostConfiguration,
        onMeasuredHeight: @escaping @MainActor (CGFloat, Int, Int) -> Void,
        onRequestDisplayMode: @escaping @MainActor (GenUIMCPDisplayMode) -> GenUIMCPDisplayMode,
        onMessageConfirmation: @escaping @MainActor (GenUIMCPPendingMessageConfirmation) -> Bool,
        onTerminalCrash: @escaping @MainActor (String) -> Void
    ) {
        let old = self.configuration
        self.configuration = next
        self.onMeasuredHeight = onMeasuredHeight
        self.onRequestDisplayMode = onRequestDisplayMode
        self.onMessageConfirmation = onMessageConfirmation
        self.onTerminalCrash = onTerminalCrash

        // Cross-theme frozen snapshot invalidation (§3.2 / §3.3)
        if webView == nil, let frozenSig = frozenThemeSignature, frozenSig != next.theme.themeSignature {
            placeholderButton.setImage(nil, for: .normal)
            fallbackLabel.isHidden = false
            placeholderButton.isHidden = false
            frozenThemeSignature = nil
        }

        // Theme / displayMode hot-swap without reloading document (§3.3)
        if webView != nil, let bridge {
            if old.theme != next.theme {
                bridge.updateHostContext(makeHostContext(for: next))
            }
            if old.stateKey != next.stateKey || old.html != next.html || old.media != next.media || old.maxHTMLChars != next.maxHTMLChars
                || old.runtimes != next.runtimes || old.reloadNonce != next.reloadNonce {
                crashRecoveryAttempts = 0
                unmount(sendTeardown: true)
                mount()
            }
        }

        let becameVisibleOrActive = (old.isVisible != next.isVisible || old.isProtected != next.isProtected)
            && (isVisible || isActive)
        if !requested || becameVisibleOrActive || old.reloadNonce != next.reloadNonce {
            requestPoolSlot()
        } else {
            self.pool.reconcile()
        }
    }

    private func requestPoolSlot() {
        requested = true
        self.pool.request(self)
    }

    func mount() {
        guard webView == nil else { return }
        let channelToken = GenUILiveSandbox.generateNonce()
        let bridge = GenUIMCPAppsBridgeController(
            sessionID: configuration.sessionID,
            surfaceID: configuration.surfaceID,
            revision: configuration.revision,
            hostContext: makeHostContext(for: configuration)
        )
        bridge.callbacks.onInitialized = { [weak self, weak bridge] in
            Task { @MainActor in
                guard let self, let bridge else { return }
                let key = self.configuration.stateKey
                if let saved = await GenUILiveRuntimeStateStore.shared.state(for: key),
                   self.bridge === bridge, !self.closing {
                    await bridge.restoreState(saved)
                }
                guard self.bridge === bridge, !self.closing else { return }
                if !self.rendered {
                    self.rendered = true
                    self.placeholderButton.setImage(nil, for: .normal)
                    self.placeholderButton.isHidden = true
                    self.fallbackLabel.isHidden = true
                    self.frozenThemeSignature = nil
                    self.pool.didRender(self)
                }
            }
        }
        bridge.callbacks.onSizeChanged = { [weak self, weak bridge] height, gen in
            guard let self, let bridge, self.fullscreenContainer == nil else { return }
            self.onMeasuredHeight(height, gen, bridge.activeGeneration)
        }
        bridge.callbacks.onRequestDisplayMode = { [weak self] mode in
            self?.onRequestDisplayMode(mode) ?? .inline
        }
        bridge.callbacks.onMessageRequested = { [weak self] confirmation in
            self?.onMessageConfirmation(confirmation) ?? false
        }
        bridge.callbacks.onLiveStateSynced = { [weak self] stateJSON in
            guard let self else { return }
            GenUILiveRuntimeStateStore.shared.saveState(stateJSON, for: self.configuration.stateKey)
        }

        let config = GenUILiveSandbox.makeWebViewConfiguration(runtimes: configuration.runtimes, media: configuration.media)
        config.userContentController.addScriptMessageHandler(
            bridge,
            contentWorld: .defaultClient,
            name: GenUIMCPAppsBridgeScript.handlerName
        )
        config.userContentController.addUserScript(
            GenUIMCPAppsBridgeScript.defaultClientRelayUserScript(channelToken: channelToken)
        )

        let wv = WKWebView(frame: bounds, configuration: config)
        wv.isOpaque = false
        wv.backgroundColor = .clear
        // Inline live widgets disable vertical WKScrollView scrolling so timeline pan & edge-back work (§3.2)
        wv.scrollView.bounces = false
        wv.scrollView.contentInsetAdjustmentBehavior = .never
        wv.navigationDelegate = self
        wv.uiDelegate = self
        self.webView = wv
        self.bridge = bridge
        placeWebView(wv)
        loadValidatedDocument(into: wv, bridge: bridge, channelToken: channelToken)
    }

    private func loadValidatedDocument(
        into webView: WKWebView,
        bridge: GenUIMCPAppsBridgeController,
        channelToken: String
    ) {
        let outcome = GenUILiveSandbox.prepareInlineDocument(
            rawHTML: configuration.media.materialize(configuration.html),
            runtimes: configuration.runtimes,
            theme: configuration.theme,
            displayMode: displayMode.rawValue,
            channelToken: channelToken,
            maxChars: configuration.maxHTMLChars
        )
        guard outcome.valid, let prepared = outcome.prepared else {
            onTerminalCrash("离线边界校验未通过（\(outcome.reason ?? "invalid")），已回退为文字摘要。")
            return
        }
        let gen = bridge.beginGeneration(for: webView)
        loadTask = Task { @MainActor [weak self, weak webView, weak bridge] in
            let rules = await GenUILiveSandbox.compiledOfflineRuleList()
            guard !Task.isCancelled, let self, let webView, let bridge,
                  self.webView === webView, bridge.activeGeneration == gen else { return }
            guard let rules else {
                self.onTerminalCrash("离线拦截规则初始化失败，已回退为文字摘要。")
                return
            }
            webView.configuration.userContentController.add(rules)
            self.pendingDocumentURL = prepared.baseURL
            if let response = HTTPURLResponse(
                url: prepared.baseURL,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: prepared.responseHeaders
            ) {
                webView.loadSimulatedRequest(
                    URLRequest(url: prepared.baseURL),
                    response: response,
                    responseData: Data(prepared.html.utf8)
                )
            } else {
                self.onTerminalCrash("无法构建安全离线响应。")
            }
        }
    }

    func captureSnapshot(_ completion: @escaping @MainActor (UIImage?) -> Void) {
        guard let webView, let bridge else { completion(nil); return }
        let expectedKey = configuration.stateKey
        let expectedTheme = configuration.theme
        let expectedGeneration = bridge.activeGeneration
        let snapshotBounds = webView.bounds
        guard snapshotBounds.width > 1, snapshotBounds.height > 1 else { completion(nil); return }

        Task { @MainActor [weak self, weak webView, weak bridge] in
            guard let self, let webView, let bridge,
                  self.webView === webView,
                  bridge.activeGeneration == expectedGeneration,
                  self.configuration.stateKey == expectedKey else {
                completion(nil)
                return
            }
            let exported = await bridge.exportState()
            guard self.webView === webView,
                  bridge.activeGeneration == expectedGeneration,
                  self.configuration.stateKey == expectedKey,
                  self.configuration.theme == expectedTheme,
                  !self.isActive else {
                completion(nil)
                return
            }
            if let exported {
                GenUILiveRuntimeStateStore.shared.saveState(exported, for: expectedKey)
            }
            let snapConfig = WKSnapshotConfiguration()
            snapConfig.rect = snapshotBounds
            webView.takeSnapshot(with: snapConfig) { [weak self, weak webView, weak bridge] image, _ in
                Task { @MainActor in
                    guard let self, let webView, let bridge,
                          self.webView === webView,
                          bridge.activeGeneration == expectedGeneration,
                          self.configuration.stateKey == expectedKey,
                          self.configuration.theme == expectedTheme,
                          !self.isActive else {
                        completion(nil)
                        return
                    }
                    completion(image)
                }
            }
        }
    }

    func suspend(with image: UIImage) {
        placeholderButton.setImage(image.withRenderingMode(.alwaysOriginal), for: .normal)
        placeholderButton.isHidden = false
        fallbackLabel.isHidden = true
        frozenThemeSignature = configuration.theme.themeSignature
        unmount(sendTeardown: true)
    }

    private func unmount(sendTeardown: Bool) {
        loadTask?.cancel()
        loadTask = nil
        if sendTeardown {
            bridge?.sendResourceTeardown()
        }
        bridge?.invalidateCurrentGeneration()
        if let webView {
            webView.configuration.userContentController.removeScriptMessageHandler(
                forName: GenUIMCPAppsBridgeScript.handlerName,
                contentWorld: .defaultClient
            )
            webView.configuration.userContentController.removeAllUserScripts()
            webView.configuration.userContentController.removeAllContentRuleLists()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            webView.stopLoading()
            webView.removeFromSuperview()
        }
        webView = nil
        bridge = nil
        pendingDocumentURL = nil
        rendered = false
        if frozenThemeSignature == nil {
            fallbackLabel.isHidden = false
        }
    }

    func close() {
        guard !closing else { return }
        closing = true
        guard let bridge, bridge.isInitializedForActiveGeneration else {
            unmount(sendTeardown: false)
            self.pool.remove(self)
            return
        }
        let key = configuration.stateKey
        let export = GenUILiveRuntimeStateStore.shared.exportClosingState(for: key, from: bridge)
        Task { @MainActor in
            await export.value
            unmount(sendTeardown: false)
            self.pool.remove(self)
        }
    }

    private func makeHostContext(for cfg: GenUILiveWebHostConfiguration) -> GenUIMCPHostContext {
        GenUIMCPHostContext(
            theme: cfg.theme,
            viewportWidth: max((fullscreenContainer ?? self).bounds.width, 320),
            safeAreaTop: safeAreaInsets.top,
            safeAreaBottom: safeAreaInsets.bottom,
            displayMode: displayMode,
            platform: "ios",
            surfaceID: cfg.surfaceID,
            revision: cfg.revision
        )
    }

    // MARK: - WKNavigationDelegate & WKUIDelegate

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction,
        decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
    ) {
        let allowed = GenUILiveSandbox.isAllowedNavigation(
            destination: navigationAction.request.url,
            isMainFrame: navigationAction.targetFrame?.isMainFrame == true,
            shouldPerformDownload: navigationAction.shouldPerformDownload,
            navigationType: navigationAction.navigationType,
            pendingDocumentURL: pendingDocumentURL
        )
        if allowed {
            pendingDocumentURL = nil
            decisionHandler(.allow)
        } else {
            decisionHandler(.cancel)
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard self.webView === webView, !closing else { return }
        if crashRecoveryAttempts == 0 {
            crashRecoveryAttempts += 1
            unmount(sendTeardown: false)
            mount()
        } else {
            unmount(sendTeardown: false)
            pool.remove(self)
            onTerminalCrash("交互渲染进程已退出，已保留内容摘要。")
        }
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        nil
    }

    func webView(
        _ webView: WKWebView,
        decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo,
        type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        .deny
    }
}

private final class GenUILiveIOSTouchObserver: UIGestureRecognizer {
    var onTouch: ((Bool) -> Void)?

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { onTouch?(true) }
    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }

    override func reset() {
        super.reset()
        onTouch?(false)
    }
}

#endif
