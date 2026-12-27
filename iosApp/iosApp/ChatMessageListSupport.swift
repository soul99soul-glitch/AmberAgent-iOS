import SwiftUI
import UIKit
import Shared
import SwiftStreamingMarkdown

extension EnvironmentValues {
    /// Children resolved asynchronously (e.g. cloud speech) inherit a live row's one-shot entrance.
    @Entry var chatLiveEntranceKey: String? = nil
}

enum ChatLayout {
    static let assistantPartSpacing: CGFloat = 9
    static let assistantTextPadding: CGFloat = 14
    static let contentHorizontalInset: CGFloat = 18
    static let timelineHorizontalInset: CGFloat = 16
    static let userMaxWidth: CGFloat = 319
    static let userMessageRowVerticalPadding: CGFloat = 7
    static let followBottomGap: CGFloat = 96
    /// 用户真实拖拽/惯性结束在底部附近时恢复自动跟随的意图阈值。
    /// 它必须大于 `bottomStickThreshold`：后者只描述物理 true-bottom，不能混用。
    static let nearBottomResumeThreshold = followBottomGap
    static let bottomStickThreshold: CGFloat = 40
    /// 内容底部的静止留白：会话定位与回到底部时，最后一条气泡与输入框之间的
    /// 舒适间距。配合时间线内容层的 `.padding(.bottom)` 使用，两者相加才是可见间隙；
    /// 现取 12：贴得近但不死贴输入框边缘。
    static let bottomRestGap: CGFloat = 12
    /// 内容最底部的不可见锚点 id:定位到它(而非最后一条气泡)即停在「带留白的内容底」。
    static let bottomAnchorID = "chat-bottom-rest-anchor"
    /// 流式消息离底部足够远时冻结渲染,避免用户看历史时为不可见的新 token 重排 Markdown。
    static let liveRenderingLODMinDistance: CGFloat = 700
    static let liveRenderingLODScreenFactor: CGFloat = 1.15
}

struct ChatAssistantStack<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: ChatLayout.assistantPartSpacing) {
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension EnvironmentValues {
    @Entry var chatBotAvatarURL: URL? = nil
}

struct ChatAgentName: View {
    @Environment(\.chatBotAvatarURL) private var botAvatarURL
    @Environment(\.chatAgentReactionBotEmoji) private var botEmoji
    var sourceSuffix: String? = nil
    var syncedChat = false
    @Environment(\.chatAgentDisplayNameOverride) private var displayNameOverride
    private var agentName: Bool { IOSChatRenderPreferences.shared.agentName }

    nonisolated static func displayLabel(base: String, sourceSuffix: String?, syncedChat: Bool = false) -> String {
        let trimmedBase = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedBase = trimmedBase.isEmpty ? AgentSoulStore.defaultDisplayName : trimmedBase
        guard let suffix = sourceSuffix?.trimmingCharacters(in: .whitespacesAndNewlines),
              !suffix.isEmpty else {
            return resolvedBase
        }
        return resolvedBase + (syncedChat ? " · " : "·") + suffix
    }

    var body: some View {
        if agentName {
            HStack(spacing: 5) {
                if let botEmoji {
                    SpecialistBotAvatarView(url: botAvatarURL, emoji: botEmoji, diameter: 16)
                }
                Text(Self.displayLabel(base: displayNameOverride ?? AgentSoulStore.shared.displayName, sourceSuffix: sourceSuffix, syncedChat: syncedChat))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AmberTheme.muted)
            }
            .padding(.leading, 4)
        }
    }
}

/// The same trailing alignment and width budget for local and cloud user messages.
struct ChatUserMessageRow<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) { self.content = content() }

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 56)
            VStack(alignment: .trailing, spacing: 4) { content }
                .frame(maxWidth: ChatLayout.userMaxWidth, alignment: .trailing)
        }
    }
}

struct ChatUserBubble: View {
    let text: String
    private var fontScale: Double { IOSChatRenderPreferences.shared.fontScale }
    private var chatFont: String { IOSChatRenderPreferences.shared.chatFont }
    @ScaledMetric(relativeTo: .body) private var scaledBodyPointSize: CGFloat = IOSChatFont.defaultBodyPointSize

    private var boundedScale: Double {
        IOSChatFont.clampedScale(fontScale)
    }

    private var selectedFont: IOSChatFont {
        IOSChatFont(rawValue: chatFont) ?? .default
    }

    /// 用户气泡沿用原先的 `radiusXLarge` 语义；自定义组件只覆盖气泡槽，
    /// 不能因为卡片圆角也开放了就意外跟随 `cardRadius`。
    private static var userBubbleRadius: CGFloat {
        if let radius = AmberThemeRuntime.shared.design?.components?.bubbleRadius {
            return CGFloat(radius)
        }
        switch AmberThemeRuntime.shared.bubbleChrome {
        case .standard: return 18
        case .soft: return 22
        case .crisp: return 14
        }
    }

    static var bubbleShape: UnevenRoundedRectangle {
        UnevenRoundedRectangle(
            topLeadingRadius: userBubbleRadius,
            bottomLeadingRadius: userBubbleRadius,
            bottomTrailingRadius: 6,
            topTrailingRadius: userBubbleRadius,
            style: .continuous
        )
    }

    @State private var expanded = false

    // Bound preview work even for multi-megabyte documents. Count explicit line
    // breaks, so changing font size never changes whether a message can expand.
    static func foldedPreview(_ text: String) -> String? {
        var lines = 1
        for (index, character) in text.enumerated() {
            if character.isNewline { lines += 1 }
            if index >= 3_000 || lines > 120 {
                return String(text.prefix(600)) + "…"
            }
        }
        return nil
    }

    var body: some View {
        let preview = Self.foldedPreview(text)
        VStack(alignment: .leading, spacing: 6) {
            Text(expanded ? text : (preview ?? text))
                .font(selectedFont.font(size: scaledBodyPointSize * boundedScale))
                .lineSpacing(3.2 * boundedScale)
                .lineLimit(expanded || preview == nil ? nil : 12)
                .fixedSize(horizontal: false, vertical: true)
            if preview != nil {
                Button {
                    expanded.toggle()
                } label: {
                    Label(expanded ? "收起" : "展开全文", systemImage: expanded ? "chevron.up" : "chevron.down")
                        .font(.subheadline.weight(.semibold))
                        .padding(.vertical, 4)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
            .foregroundStyle(AmberTheme.accentInk)
            .padding(.horizontal, 15)
            .padding(.vertical, 10.5)
            .background(AmberTheme.accent, in: Self.bubbleShape)
            .overlay {
                Self.bubbleShape
                    .stroke(AmberTheme.border, lineWidth: AmberTheme.designBorderWidth)
                    .allowsHitTesting(false)
            }
            // 不在这里 cap 宽度:气泡保持内容尺寸,长按 contextMenu 的高亮平台才会贴合气泡而非
            // 撑成 300pt 灰条。宽度上限由各调用方的父容器负责(消息流是 MessageBubbleView 的 VStack)。
    }
}

struct ChatAssistantText<Content: View>: View {
    let content: Content
    private var fontScale: Double { IOSChatRenderPreferences.shared.fontScale }
    private var chatFont: String { IOSChatRenderPreferences.shared.chatFont }
    @ScaledMetric(relativeTo: .body) private var scaledBodyPointSize: CGFloat = IOSChatFont.defaultBodyPointSize

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    private var boundedScale: Double {
        IOSChatFont.clampedScale(fontScale)
    }

    private var selectedFont: IOSChatFont {
        IOSChatFont(rawValue: chatFont) ?? .default
    }

    var body: some View {
        content
            .font(selectedFont.font(size: scaledBodyPointSize * boundedScale))
            .foregroundStyle(AmberTheme.foreground)
            .lineSpacing(3.2 * boundedScale)
            .fixedSize(horizontal: false, vertical: true)
            .padding(ChatLayout.assistantTextPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(AmberTheme.border, lineWidth: 0.7)
            }
    }
}

/// 已播过入场的 live 元素 key：LazyVStack 回收后重建不会重播，只有真正新出现的元素才渐入。
@MainActor
enum ChatLiveEntranceRegistry {
    private static var revealed: Set<String> = []
    private static var order: [String] = []
    private static let capacity = 512

    static func hasRevealed(_ key: String) -> Bool { revealed.contains(key) }

    static func claim(_ key: String) -> Bool {
        guard revealed.insert(key).inserted else { return false }
        order.append(key)
        if order.count > capacity {
            revealed.remove(order.removeFirst())
        }
        return true
    }

    #if DEBUG
    static func resetForTesting() {
        revealed.removeAll()
        order.removeAll()
    }
    #endif
}

enum ChatLiveEntranceStateMachine {
    enum Phase: Equatable {
        case pending
        case hidden
        case animating
        case settled
    }

    static func isVisuallyHidden(
        phase: Phase,
        isLive: Bool,
        alreadyRevealed: Bool,
        armedLive: Bool = false
    ) -> Bool {
        switch phase {
        case .hidden:
            // Claimed and awaiting the committed-frame vsync launch:
            // never snap to settled if `isLive` flips to `false` mid-launch.
            return true
        case .pending:
            return (isLive || armedLive) && !alreadyRevealed
        case .animating, .settled:
            return false
        }
    }
}

/// Thin outer gate that avoids attaching `@Environment(\.scenePhase)`, `@Environment(\.accessibilityReduceMotion)`,
/// or render-effect layers on finalized historical rows (`isLive == false`), while latching live/armed rows
/// onto `ChatActiveLiveEntranceModifier` so their structural view identity stays stable when `isLive` flips false.
private struct ChatLiveEntranceModifier: ViewModifier {
    let key: String
    let isLive: Bool
    let ready: Bool
    let onStart: (() -> Void)?
    @State private var needsActiveHost: Bool

    init(key: String, isLive: Bool, ready: Bool, onStart: (() -> Void)?) {
        self.key = key
        self.isLive = isLive
        self.ready = ready
        self.onStart = onStart
        _needsActiveHost = State(initialValue: isLive)
    }

    func body(content: Content) -> some View {
        Group {
            if needsActiveHost || isLive {
                content
                    .modifier(ChatActiveLiveEntranceModifier(
                        key: key,
                        isLive: isLive,
                        ready: ready,
                        onStart: onStart
                    ))
            } else {
                content
            }
        }
        .onChange(of: isLive, initial: true) { _, nowLive in
            if nowLive && !needsActiveHost { needsActiveHost = true }
        }
    }
}

/// 流式过程中新出现的元素（助手气泡、分段标题、工具胶囊、云端主对话入场）统一克制高级入场：
/// 柔和淡入 + 轻微上浮 + 极轻阻尼缩放（只用 opacity/offset/scaleEffect，不改变布局高度）。
/// 等待显示帧后起播，起播后不因 `isLive` 翻 `false` 硬截断；历史与已播 key 直接终态呈现。
private struct ChatActiveLiveEntranceModifier: ViewModifier {
    private static let pendingReadinessTimeoutNanoseconds: UInt64 = 450_000_000

    let key: String
    let isLive: Bool
    let ready: Bool
    let onStart: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var phase: ChatLiveEntranceStateMachine.Phase
    @State private var armedLive: Bool
    @State private var frameToken: MarkdownEntranceFrameScheduler.Token?
    @State private var safetyTimeoutTask: Task<Void, Never>?
    @State private var didInvokeOnStart = false

    init(key: String, isLive: Bool, ready: Bool, onStart: (() -> Void)?) {
        self.key = key
        self.isLive = isLive
        self.ready = ready
        self.onStart = onStart
        _phase = State(initialValue: isLive ? .pending : .settled)
        _armedLive = State(initialValue: isLive)
    }

    func body(content: Content) -> some View {
        let effectiveLive = isLive || armedLive
        let alreadyRevealed = phase == .pending && effectiveLive && ChatLiveEntranceRegistry.hasRevealed(key)
        let isHidden = ChatLiveEntranceStateMachine.isVisuallyHidden(
            phase: phase,
            isLive: isLive,
            alreadyRevealed: alreadyRevealed,
            armedLive: armedLive
        )
        let metrics = MarkdownEntranceMotion.metrics(isHidden: isHidden, reduceMotion: reduceMotion)

        content
            .environment(\.chatLiveEntranceKey, armedLive ? key : nil)
            .opacity(metrics.opacity)
            .scaleEffect(metrics.scale, anchor: .topLeading)
            .offset(y: metrics.offsetY)
            .onAppear {
                if isLive && !armedLive && phase == .pending {
                    armedLive = true
                }
                triggerIfReady()
                if phase == .pending && armedLive && !ready {
                    armPendingReadinessSafetyTimeoutIfNeeded()
                }
            }
            .onChange(of: ready) { _, isNowReady in
                if isNowReady {
                    cancelSafetyTimeout()
                    triggerIfReady()
                }
            }
            .onChange(of: isLive) { _, live in
                if live {
                    if phase == .pending {
                        armedLive = true
                        triggerIfReady()
                        if phase == .pending && !ready {
                            armPendingReadinessSafetyTimeoutIfNeeded()
                        }
                    }
                } else if phase == .pending {
                    if ready {
                        triggerIfReady()
                    } else if armedLive {
                        // Keep armed so `onChange(of: ready)` still plays the one-shot
                        // entrance once parsing/layout lands, guarded by a 450ms ceiling.
                        armPendingReadinessSafetyTimeoutIfNeeded()
                    } else {
                        phase = .settled
                    }
                }
            }
            .onDisappear {
                cancelSafetyTimeout()
                frameToken?.cancel()
                frameToken = nil
                if phase == .hidden {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        phase = .settled
                    }
                    invokeOnStartOnce()
                }
            }
            .onChange(of: scenePhase) { _, next in
                if next == .background {
                    cancelSafetyTimeout()
                    frameToken?.cancel()
                    frameToken = nil
                    if phase == .pending || phase == .hidden || phase == .animating {
                        let wasWaitingToStart = phase == .hidden
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            phase = .settled
                        }
                        if wasWaitingToStart {
                            invokeOnStartOnce()
                        }
                    }
                }
            }
    }

    private func triggerIfReady() {
        guard phase == .pending else { return }
        guard isLive || armedLive, scenePhase != .background else {
            cancelSafetyTimeout()
            phase = .settled
            return
        }
        guard ready else { return }
        cancelSafetyTimeout()
        guard ChatLiveEntranceRegistry.claim(key) else {
            phase = .settled
            return
        }
        phase = .hidden
        frameToken?.cancel()
        let reduce = reduceMotion
        frameToken = MarkdownEntranceFrameScheduler.shared.scheduleNextFrame(
            requireDisplayTickBeforeFallback: scenePhase == .active
        ) {
            frameToken = nil
            guard phase == .hidden else { return }
            withAnimation(MarkdownEntranceMotion.animation(reduceMotion: reduce)) {
                phase = .animating
            }
            invokeOnStartOnce()
        }
    }

    private func armPendingReadinessSafetyTimeoutIfNeeded() {
        guard safetyTimeoutTask == nil, phase == .pending, !ready, scenePhase != .background else { return }
        let reduce = reduceMotion
        safetyTimeoutTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.pendingReadinessTimeoutNanoseconds)
            guard !Task.isCancelled else { return }
            safetyTimeoutTask = nil
            guard phase == .pending else { return }
            if ChatLiveEntranceRegistry.claim(key) {
                withAnimation(MarkdownEntranceMotion.animation(reduceMotion: reduce)) {
                    phase = .animating
                }
                invokeOnStartOnce()
            } else {
                phase = .settled
            }
        }
    }

    private func cancelSafetyTimeout() {
        safetyTimeoutTask?.cancel()
        safetyTimeoutTask = nil
    }

    private func invokeOnStartOnce() {
        guard !didInvokeOnStart else { return }
        didInvokeOnStart = true
        onStart?()
    }
}

extension View {
    func chatLiveEntrance(
        key: String,
        isLive: Bool,
        ready: Bool = true,
        onStart: (() -> Void)? = nil
    ) -> some View {
        modifier(ChatLiveEntranceModifier(key: key, isLive: isLive, ready: ready, onStart: onStart))
    }

    func chatUserSendEntrance(key: String?) -> some View {
        modifier(ChatUserSendEntranceModifier(key: key))
    }
}

/// Explicit opt-in gate for foreground user-sent bubbles (Local & Cloud Main Dialogue).
/// Only keys armed at the moment of an active user send animate once within `freshnessWindow`;
/// history loads, scroll reuse, host/tab switches, background/Watch sends, and Cloud event replays
/// never arm this gate and always render immediately in their settled state.
@MainActor
enum ChatUserSendEntranceGate {
    static let freshnessWindow: TimeInterval = 1.5
    static let settleDuration: TimeInterval = 0.32
    private static let historyCapacity = 512

    private struct Entry {
        let armedAt: TimeInterval
        var startedAt: TimeInterval?
    }

    private static var entries: [String: Entry] = [:]
    private static var insertionOrder: [String] = []

    static func arm(_ key: String, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard !key.isEmpty else { return }
        if entries[key] == nil {
            insertionOrder.append(key)
            if insertionOrder.count > historyCapacity {
                let evicted = insertionOrder.removeFirst()
                entries.removeValue(forKey: evicted)
            }
        }
        entries[key] = Entry(armedAt: now, startedAt: nil)
    }

    static func initialProgress(
        for key: String?,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> CGFloat {
        guard let key, let entry = entries[key] else { return 1 }
        if let startedAt = entry.startedAt {
            let elapsed = max(0, now - startedAt)
            guard elapsed < settleDuration else { return 1 }
            let t = elapsed / settleDuration
            return CGFloat(1 - pow(1 - t, 3))
        }
        return (now - entry.armedAt) <= freshnessWindow ? 0 : 1
    }

    static func claimOrResume(
        _ key: String?,
        at now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> (startProgress: CGFloat, remainingFraction: Double)? {
        guard let key, var entry = entries[key] else { return nil }
        if let startedAt = entry.startedAt {
            let elapsed = max(0, now - startedAt)
            guard elapsed < settleDuration else { return nil }
            let t = elapsed / settleDuration
            let startProgress = CGFloat(1 - pow(1 - t, 3))
            return (startProgress, max(0.18, 1 - t))
        }
        guard (now - entry.armedAt) <= freshnessWindow else {
            entry.startedAt = now - settleDuration
            entries[key] = entry
            return nil
        }
        entry.startedAt = now
        entries[key] = entry
        return (0, 1.0)
    }

    static func hasStarted(_ key: String) -> Bool {
        entries[key]?.startedAt != nil
    }

    static func isArmed(_ key: String, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let entry = entries[key], entry.startedAt == nil else { return false }
        return (now - entry.armedAt) <= freshnessWindow
    }

    static func wasArmedRecently(_ key: String, at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let entry = entries[key] else { return false }
        return now - entry.armedAt <= freshnessWindow
    }

    static func resetForTesting() {
        entries.removeAll()
        insertionOrder.removeAll()
    }
}

/// iMessage-style trailing user bubble entrance (`opacity: 0 → 1`, `scale: 0.94 → 1.0` anchored at
/// `.bottomTrailing`, `offsetY: 12 → 0`). Uses render-only effects so row measurement, bottom
/// pinning, and composer spacing remain untouched, and degrades to a short opacity fade on Reduce Motion.
/// Finalized historical user bubbles bypass `@Environment(\.scenePhase)` and animation modifiers completely.
struct ChatUserSendEntranceModifier: ViewModifier {
    let key: String?
    @State private var needsActiveHost: Bool

    init(key: String?) {
        self.key = key
        let armed = key.map { ChatUserSendEntranceGate.wasArmedRecently($0) } ?? false
        _needsActiveHost = State(initialValue: armed)
    }

    static func metrics(
        progress: CGFloat,
        reduceMotion: Bool
    ) -> (opacity: Double, scale: CGFloat, offsetY: CGFloat) {
        let clamped = min(max(progress, 0), 1)
        let opacity = Double(clamped)
        guard !reduceMotion else {
            return (opacity: opacity, scale: 1.0, offsetY: 0)
        }
        let scale = 0.94 + 0.06 * clamped
        let offsetY = 12 * (1 - clamped)
        return (opacity: opacity, scale: scale, offsetY: offsetY)
    }

    func body(content: Content) -> some View {
        let armedNow = key.map { ChatUserSendEntranceGate.wasArmedRecently($0) } ?? false
        Group {
            if needsActiveHost || armedNow {
                content.modifier(ChatActiveUserSendEntranceModifier(key: key))
            } else {
                content
            }
        }
        .onChange(of: armedNow, initial: true) { _, armed in
            if armed && !needsActiveHost { needsActiveHost = true }
        }
    }
}

private struct ChatActiveUserSendEntranceModifier: ViewModifier {
    let key: String?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @State private var trackedKey: String?
    @State private var animatedProgress: CGFloat?
    @State private var frameToken: MarkdownEntranceFrameScheduler.Token?

    func body(content: Content) -> some View {
        let effectiveProgress: CGFloat = {
            if trackedKey == key, let animatedProgress {
                return animatedProgress
            }
            return ChatUserSendEntranceGate.initialProgress(for: key)
        }()
        let current = ChatUserSendEntranceModifier.metrics(progress: effectiveProgress, reduceMotion: reduceMotion)
        content
            .opacity(current.opacity)
            .scaleEffect(current.scale, anchor: .bottomTrailing)
            .offset(y: current.offsetY)
            .onAppear {
                activateIfNeeded(for: key)
            }
            .onChange(of: key) { _, newKey in
                activateIfNeeded(for: newKey)
            }
            .onDisappear {
                frameToken?.cancel()
                frameToken = nil
                if animatedProgress != 1 {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        animatedProgress = 1
                    }
                }
            }
            .onChange(of: scenePhase) { _, next in
                if next == .background {
                    frameToken?.cancel()
                    frameToken = nil
                    if animatedProgress != 1 {
                        var transaction = Transaction()
                        transaction.disablesAnimations = true
                        withTransaction(transaction) {
                            animatedProgress = 1
                        }
                    }
                }
            }
    }

    private func activateIfNeeded(for targetKey: String?) {
        guard trackedKey != targetKey || animatedProgress == nil else { return }
        frameToken?.cancel()
        frameToken = nil
        trackedKey = targetKey
        guard let claim = ChatUserSendEntranceGate.claimOrResume(targetKey) else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                animatedProgress = 1
            }
            return
        }
        var initialTransaction = Transaction()
        initialTransaction.disablesAnimations = true
        withTransaction(initialTransaction) {
            animatedProgress = claim.startProgress
        }
        let reduce = reduceMotion
        let remainingFraction = claim.remainingFraction
        // Give the hidden or resumed state a display opportunity before the spring.
        frameToken = MarkdownEntranceFrameScheduler.shared.scheduleNextFrame(
            requireDisplayTickBeforeFallback: scenePhase == .active
        ) {
            frameToken = nil
            guard trackedKey == targetKey else { return }
            let animation: Animation = reduce
                ? .easeOut(duration: 0.16 * remainingFraction)
                : .spring(response: 0.30 * remainingFraction, dampingFraction: 0.86)
            withAnimation(animation) {
                animatedProgress = 1
            }
        }
    }
}

/// Single coalesced 1Hz timer shared by live elapsed labels (`ActivityStatusLine`,
/// `ActivityDurationLabel`, `ChatReasoningCard`, `ChatAssistantPendingResponseView`).
/// Runs ONLY while at least one live UIKit label is attached to an active window and
/// immediately invalidates when the last subscriber detaches or the app enters background.
@MainActor
final class AmberSharedSecondTicker {
    static let shared = AmberSharedSecondTicker()

    private var listeners: [UUID: (Date) -> Void] = [:]
    private var timer: Timer?
    private var isBackgrounded = false

    var isTimerRunningForTesting: Bool {
        timer != nil && timer?.isValid == true
    }

    var activeSubscriberCountForTesting: Int {
        listeners.count
    }

    private init() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDidEnterBackground),
            name: UIApplication.didEnterBackgroundNotification,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )
    }

    func subscribe(_ handler: @escaping (Date) -> Void) -> UUID {
        let token = UUID()
        listeners[token] = handler
        syncTimerState()
        return token
    }

    func unsubscribe(_ token: UUID) {
        listeners.removeValue(forKey: token)
        syncTimerState()
    }

    private func syncTimerState() {
        let shouldRun = !listeners.isEmpty && !isBackgrounded
        if shouldRun {
            guard timer == nil else { return }
            let nextTimer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.fireTick()
                }
            }
            nextTimer.tolerance = 0.2
            RunLoop.main.add(nextTimer, forMode: .common)
            timer = nextTimer
        } else {
            timer?.invalidate()
            timer = nil
        }
    }

    private func fireTick() {
        guard !isBackgrounded, !listeners.isEmpty else { return }
        let now = Date()
        let snapshot = Array(listeners.values)
        for listener in snapshot {
            listener(now)
        }
    }

    @objc private func handleDidEnterBackground() {
        isBackgrounded = true
        syncTimerState()
    }

    @objc private func handleWillEnterForeground() {
        isBackgrounded = false
        syncTimerState()
        fireTick()
    }
}

/// UIKit `UILabel` driven by `AmberSharedSecondTicker` so 1Hz elapsed counters update directly
/// on the UILabel layer with 0 SwiftUI `TimelineView` / ViewGraph ticks.
@MainActor
final class AmberLiveElapsedUILabel: UILabel {
    private var textStyle: UIFont.TextStyle = .footnote
    private var fontWeight: UIFont.Weight = .medium
    private var fontDesign: UIFontDescriptor.SystemDesign = .default
    private var usesMonospacedDigits = false
    private var color: UIColor = UIColor(AmberTheme.foreground2)
    private var isLive = false
    private var formatText: (Date) -> String = { _ in "" }
    private var formatAccessibilityLabel: ((Date) -> String)?
    private var tickerToken: UUID?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        numberOfLines = 1
        lineBreakMode = .byTruncatingTail
        adjustsFontForContentSizeCategory = true
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .vertical)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitUserInterfaceStyle.self]) { (self: AmberLiveElapsedUILabel, _) in
            self.applyTypographyAndColor()
        }
    }

    required init?(coder: NSCoder) { nil }

    deinit {
        if let token = tickerToken {
            Task { @MainActor in
                AmberSharedSecondTicker.shared.unsubscribe(token)
            }
        }
    }

    func configure(
        textStyle: UIFont.TextStyle,
        weight: UIFont.Weight,
        design: UIFontDescriptor.SystemDesign,
        monospacedDigits: Bool,
        color: UIColor,
        isLive: Bool,
        compressesHorizontally: Bool,
        formatText: @escaping (Date) -> String,
        formatAccessibilityLabel: ((Date) -> String)?
    ) {
        let styleChanged = self.textStyle != textStyle
            || self.fontWeight != weight
            || self.fontDesign != design
            || self.usesMonospacedDigits != monospacedDigits
            || self.color != color

        self.textStyle = textStyle
        self.fontWeight = weight
        self.fontDesign = design
        self.usesMonospacedDigits = monospacedDigits
        self.color = color
        self.isLive = isLive
        self.formatText = formatText
        self.formatAccessibilityLabel = formatAccessibilityLabel

        setContentCompressionResistancePriority(compressesHorizontally ? .defaultLow : .required, for: .horizontal)
        setContentHuggingPriority(compressesHorizontally ? .defaultLow : .required, for: .horizontal)

        if styleChanged || font == nil {
            applyTypographyAndColor()
        }
        refreshText(at: Date())
        syncSubscription()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            applyTypographyAndColor()
            refreshText(at: Date())
        }
        syncSubscription()
    }

    func detachFromTicker() {
        if let token = tickerToken {
            AmberSharedSecondTicker.shared.unsubscribe(token)
            tickerToken = nil
        }
    }

    private func syncSubscription() {
        let shouldSubscribe = isLive && window != nil
        if shouldSubscribe {
            guard tickerToken == nil else { return }
            tickerToken = AmberSharedSecondTicker.shared.subscribe { [weak self] date in
                self?.refreshText(at: date)
            }
        } else {
            detachFromTicker()
        }
    }

    private func refreshText(at date: Date) {
        let nextText = formatText(date)
        if text != nextText {
            let previousWidth = intrinsicContentSize.width
            text = nextText
            let nextWidth = intrinsicContentSize.width
            if abs(nextWidth - previousWidth) > 0.5 {
                invalidateIntrinsicContentSize()
            }
        }
        if let formatAccessibilityLabel {
            let nextA11y = formatAccessibilityLabel(date)
            if accessibilityLabel != nextA11y {
                accessibilityLabel = nextA11y
            }
        } else if accessibilityLabel != nil {
            accessibilityLabel = nil
        }
    }

    private func applyTypographyAndColor() {
        let base = UIFont.preferredFont(forTextStyle: textStyle, compatibleWith: traitCollection)
        var descriptor = base.fontDescriptor
        if let designed = descriptor.withDesign(fontDesign) {
            descriptor = designed
        }
        var attributes: [UIFontDescriptor.AttributeName: Any] = [
            .traits: [UIFontDescriptor.TraitKey.weight: fontWeight]
        ]
        if usesMonospacedDigits {
            attributes[.featureSettings] = [[
                UIFontDescriptor.FeatureKey.type: kNumberSpacingType,
                UIFontDescriptor.FeatureKey.selector: kMonospacedNumbersSelector
            ]]
        }
        descriptor = descriptor.addingAttributes(attributes)
        font = UIFont(descriptor: descriptor, size: base.pointSize)
        textColor = color.resolvedColor(with: traitCollection)
    }
}

struct AmberLiveElapsedLabel: UIViewRepresentable {
    let textStyle: UIFont.TextStyle
    var weight: UIFont.Weight = .medium
    var design: UIFontDescriptor.SystemDesign = .default
    var monospacedDigits: Bool = false
    let color: Color
    let isLive: Bool
    var compressesHorizontally: Bool = false
    let formatText: (Date) -> String
    var formatAccessibilityLabel: ((Date) -> String)? = nil

    func makeUIView(context: Context) -> AmberLiveElapsedUILabel {
        let label = AmberLiveElapsedUILabel()
        label.configure(
            textStyle: textStyle,
            weight: weight,
            design: design,
            monospacedDigits: monospacedDigits,
            color: UIColor(color),
            isLive: isLive,
            compressesHorizontally: compressesHorizontally,
            formatText: formatText,
            formatAccessibilityLabel: formatAccessibilityLabel
        )
        return label
    }

    func updateUIView(_ label: AmberLiveElapsedUILabel, context: Context) {
        label.configure(
            textStyle: textStyle,
            weight: weight,
            design: design,
            monospacedDigits: monospacedDigits,
            color: UIColor(color),
            isLive: isLive,
            compressesHorizontally: compressesHorizontally,
            formatText: formatText,
            formatAccessibilityLabel: formatAccessibilityLabel
        )
    }

    static func dismantleUIView(_ uiView: AmberLiveElapsedUILabel, coordinator: ()) {
        uiView.detachFromTicker()
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: AmberLiveElapsedUILabel, context: Context) -> CGSize? {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        let measured = uiView.sizeThatFits(CGSize(width: maxWidth, height: .greatestFiniteMagnitude))
        let width = proposal.width.map { min(measured.width, $0) } ?? measured.width
        return CGSize(width: ceil(width), height: ceil(measured.height))
    }
}

struct ChatAssistantPendingResponseView: View {
    @State private var startedAt = Date()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    /// Overridable so callers with a richer phase model (e.g. Novel's quickStart streaming
    /// disclosure) can distinguish "still waiting" from "already generating" without a
    /// second bespoke placeholder view. Defaults to the original Chat/Council copy so every
    /// existing call site keeps its exact prior text.
    var label: (Int) -> String = ChatAssistantPendingResponseView.defaultLabel

    nonisolated static func defaultLabel(elapsed: Int) -> String {
        elapsed >= 2 ? "正在等待模型响应 \(elapsed) 秒" : "正在连接模型"
    }

    var body: some View {
        let isLive = scenePhase == .active && !isUnderlyingSheetPresented
        ChatAssistantStack {
            ChatAgentName()
            HStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(AmberTheme.accentAmber)

                if isLive {
                    AmberLiveElapsedLabel(
                        textStyle: .footnote,
                        weight: .medium,
                        design: .default,
                        monospacedDigits: true,
                        color: AmberTheme.foreground2,
                        isLive: true,
                        compressesHorizontally: false,
                        formatText: { date in
                            label(Int(max(0, date.timeIntervalSince(startedAt))))
                        }
                    )
                } else {
                    let elapsed = Int(max(0, Date().timeIntervalSince(startedAt)))
                    Text(label(elapsed))
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground2)
                }

                TypingDots()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(
                AmberTheme.surface,
                in: RoundedRectangle(cornerRadius: 17, style: .continuous)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct ContextCompactTimelineMarker: View {
    let state: ChatContextCompactState

    private var isCustomEpisodeMarker: Bool {
        state.status == .completed && state.customCompletedTitle != nil
    }

    private var title: String {
        switch state.status {
        case .planning:
            return "准备压缩上下文"
        case .compacting:
            return "正在压缩上下文"
        case .completed:
            return state.customCompletedTitle ?? "上下文已压缩"
        case .failed:
            return "上下文压缩失败"
        case .idle:
            return ""
        }
    }

    private var icon: String {
        switch state.status {
        case .completed:
            return "checkmark.circle"
        case .failed:
            return "exclamationmark.triangle"
        default:
            return "shippingbox"
        }
    }

    private var tint: Color {
        if isCustomEpisodeMarker {
            return AmberTheme.muted
        }
        switch state.status {
        case .completed:
            return AmberTheme.accent
        case .failed:
            return .red
        default:
            return .blue
        }
    }

    private var preview: String {
        let text = state.summary
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.count > 220 else { return text }
        return String(text.prefix(220)) + "..."
    }

    var body: some View {
        VStack(spacing: 7) {
            HStack(spacing: 10) {
                Rectangle()
                    .fill(AmberTheme.border.opacity(isCustomEpisodeMarker ? 0.38 : 0.55))
                    .frame(height: 0.5)
                HStack(spacing: 6) {
                    if !isCustomEpisodeMarker {
                        Image(systemName: icon)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(tint)
                    }
                    Text(title)
                        .font(isCustomEpisodeMarker ? .caption.weight(.medium) : .footnote.weight(.semibold))
                        .foregroundStyle(tint)
                        .lineLimit(1)
                    if state.isActive {
                        TypingDots()
                    }
                }
                .fixedSize(horizontal: true, vertical: false)
                Rectangle()
                    .fill(AmberTheme.border.opacity(isCustomEpisodeMarker ? 0.38 : 0.55))
                    .frame(height: 0.5)
            }

            // 完成态已经由固定分隔线表达；摘要留给失败态诊断，避免完成后再占一块多行区域。
            if state.status != .completed, !preview.isEmpty {
                Text(preview)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(3)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.horizontal, 24)
            }
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .combine)
    }
}

/// UIKit `CADisplayLink` + `CGContext` canvas for the 3-dot typing indicator.
/// Zero SwiftUI `TimelineView` / ViewGraph cost; automatically pauses on background,
/// reduce motion, occlusion, or off-screen scroll.
@MainActor
final class TypingDotsCanvasView: AmberDisplayLinkCanvasView {
    private var mutedColor: UIColor = UIColor(AmberTheme.muted)
    private var isDark = false

    override var intrinsicContentSize: CGSize {
        CGSize(width: 20, height: 8)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        // Match the original SwiftUI Canvas on 3x displays, including when paused.
        if window != nil, traitCollection.displayScale > 0 { contentScaleFactor = traitCollection.displayScale }
    }

    func configure(mutedColor: UIColor, paused: Bool, reduceMotion: Bool, dark: Bool) {
        let colorChanged = self.mutedColor != mutedColor || isDark != dark
        let pausedChanged = isPaused != paused
        let motionChanged = isReduceMotion != reduceMotion

        self.mutedColor = mutedColor
        self.isDark = dark
        self.isPaused = paused
        self.isReduceMotion = reduceMotion

        if pausedChanged || motionChanged {
            updateDisplayLinkRunning()
            setNeedsDisplay()
        } else if colorChanged {
            setNeedsDisplay()
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext(), bounds.width > 0, bounds.height > 0 else { return }
        let resolvedMuted = mutedColor.resolvedColor(with: traitCollection)
        let timestamp: TimeInterval = (isPaused || isReduceMotion) ? 0 : Date.timeIntervalSinceReferenceDate
        Self.drawDots(
            in: ctx,
            size: bounds.size,
            timestamp: timestamp,
            reduceMotion: isReduceMotion,
            mutedColor: resolvedMuted
        )
    }

    static func dotOpacity(index: Int, timestamp: TimeInterval, reduceMotion: Bool) -> Double {
        if reduceMotion { return 0.55 }
        let raw = (timestamp * 1.8 + Double(index) * 0.28).truncatingRemainder(dividingBy: 1)
        let phase = raw >= 0 ? raw : raw + 1
        return 0.25 + 0.55 * (0.5 + 0.5 * sin(phase * .pi * 2))
    }

    static func drawDots(
        in ctx: CGContext,
        size: CGSize,
        timestamp: TimeInterval,
        reduceMotion: Bool,
        mutedColor: UIColor
    ) {
        let dotSize: CGFloat = 4
        let spacing: CGFloat = 3
        let totalWidth = dotSize * 3 + spacing * 2
        let startX = (size.width - totalWidth) * 0.5
        let y = (size.height - dotSize) * 0.5

        for index in 0..<3 {
            let alpha = dotOpacity(index: index, timestamp: timestamp, reduceMotion: reduceMotion)
            let x = startX + CGFloat(index) * (dotSize + spacing)
            ctx.setFillColor(mutedColor.withAlphaComponent(alpha).cgColor)
            ctx.fillEllipse(in: CGRect(x: x, y: y, width: dotSize, height: dotSize))
        }
    }
}

private struct TypingDotsCanvasRepresentable: UIViewRepresentable {
    let mutedColor: Color
    let isPaused: Bool
    let reduceMotion: Bool
    let isDark: Bool

    func makeUIView(context: Context) -> TypingDotsCanvasView {
        let view = TypingDotsCanvasView()
        view.configure(
            mutedColor: UIColor(mutedColor),
            paused: isPaused,
            reduceMotion: reduceMotion,
            dark: isDark
        )
        return view
    }

    func updateUIView(_ view: TypingDotsCanvasView, context: Context) {
        view.configure(
            mutedColor: UIColor(mutedColor),
            paused: isPaused,
            reduceMotion: reduceMotion,
            dark: isDark
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: TypingDotsCanvasView, context: Context) -> CGSize? {
        CGSize(width: 20, height: 8)
    }
}

struct TypingDots: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented
    @Environment(\.colorScheme) private var colorScheme
    @State private var isViewportVisible = true

    private var isPaused: Bool {
        reduceMotion || scenePhase != .active || isUnderlyingSheetPresented || !isViewportVisible
    }

    var body: some View {
        TypingDotsCanvasRepresentable(
            mutedColor: AmberTheme.muted,
            isPaused: isPaused,
            reduceMotion: reduceMotion,
            isDark: colorScheme == .dark
        )
        .frame(width: 20, height: 8)
        .onGeometryChange(for: Bool?.self) { proxy in
            ChatGeneratedImageDotPlaceholder.isVisibleInViewport(
                size: proxy.size,
                vertical: proxy.bounds(of: .scrollView(axis: .vertical)),
                horizontal: proxy.bounds(of: .scrollView(axis: .horizontal))
            )
        } action: { visible in
            if let visible, isViewportVisible != visible {
                isViewportVisible = visible
            }
        }
    }
}
