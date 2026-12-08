import SwiftUI

// 「安静的星核」活动岛：核（ThinkingOrb 六态）/ 壳（IslandEdgeGlow 辉光）/ 文（标题微光）
// 三层各一个运动系统。设计与验收见 docs/ACTIVITY_ISLAND_REDESIGN.md。

struct ChatActivityIslandState: Equatable {
    enum Kind: Equatable {
        case title
        case waiting
        case thinking
        case generating
        case tool
        case image
        case awaitingUser
    }

    let kind: Kind
    let title: String
    let detail: String?
    let systemImage: String
    let isActive: Bool
    let tint: ChatActivityIslandTint
    /// 仅工具态：与消息内 Tool part 的稳定 id 对齐，用于失败 terminalHold 匹配。
    let toolID: String?

    /// 仅包含真正参与视觉切换的字段。detail 只用于无障碍，不应触发胶囊重排或动画。
    var visualKey: String {
        [
            "\(kind)",
            title,
            systemImage,
            isActive ? "active" : "idle",
            "\(tint)"
        ].joined(separator: "|")
    }

    static func conversationTitle(_ title: String) -> ChatActivityIslandState {
        ChatActivityIslandState(
            kind: .title,
            title: title,
            detail: nil,
            systemImage: "text.bubble",
            isActive: false,
            tint: .neutral,
            toolID: nil
        )
    }

    static func activity(
        kind: Kind,
        title: String,
        detail: String? = nil,
        systemImage: String,
        tint: ChatActivityIslandTint,
        toolID: String? = nil
    ) -> ChatActivityIslandState {
        ChatActivityIslandState(
            kind: kind,
            title: title,
            detail: detail,
            systemImage: systemImage,
            isActive: true,
            tint: tint,
            toolID: toolID
        )
    }

    /// terminalHold 用的失败副本：失败事实必须出现在单行标题，原工具名留给无障碍摘要。
    func failedCopy() -> ChatActivityIslandState {
        ChatActivityIslandState(
            kind: kind,
            title: IOSAppLocalization.string("未完成", defaultValue: "未完成"),
            detail: title,
            systemImage: systemImage,
            isActive: true,
            tint: .red,
            toolID: toolID
        )
    }
}

enum ChatActivityIslandTint: Equatable {
    case neutral
    case accent
    case amber
    case cyan
    case green
    case red
    case indigo

    var color: Color {
        switch self {
        case .neutral: AmberTheme.muted
        case .accent: AmberTheme.accent
        case .amber: AmberTheme.accentAmber
        case .cyan: AmberTheme.accentCyan
        case .green: AmberTheme.accentGreen
        case .red: AmberTheme.accentRed
        case .indigo: AmberTheme.accentIndigo
        }
    }

    /// 辉光 hue 样式的颜色源（十六进制，供纯值 spec 使用）。
    func glowHex(dark: Bool) -> UInt {
        switch self {
        case .neutral: 0x6E6254
        case .accent: UInt(AmberThemeRuntime.shared.resolvedAccentHex(dark: dark))
        case .amber: 0xD98324
        case .cyan: 0x2AA0BC
        case .green: 0x3DA35D
        case .red: 0xC8402F
        case .indigo: 0x5856D6
        }
    }
}

// MARK: - Pure mapping（单元测试直接打这里，不实例化视图）

enum ChatActivityIslandMapping {
    /// 六态全上岗：工具按语义映射到闲置的 searching/solving/shaping。
    static func orbState(kind: ChatActivityIslandState.Kind, systemImage: String) -> OrbState? {
        switch kind {
        case .waiting, .awaitingUser:
            return .listening
        case .thinking:
            return .working
        case .generating:
            return .composing
        case .image:
            return .shaping
        case .tool:
            if systemImage == "magnifyingglass" || systemImage.hasPrefix("globe") {
                return .searching
            }
            if systemImage == "photo.on.rectangle" {
                return .shaping
            }
            return .solving
        case .title:
            return nil
        }
    }

    /// 转速即状态语言；terminalHold 覆盖为静态红边光。
    static func glowSpec(
        for state: ChatActivityIslandState,
        terminalHold: Bool,
        dark: Bool = false
    ) -> IslandGlowSpec? {
        if terminalHold {
            return .terminal(hex: ChatActivityIslandTint.red.glowHex(dark: dark))
        }
        switch state.kind {
        case .title:
            return nil
        case .waiting:
            return .spectral(rotationPeriod: 8, breathing: false)
        case .thinking:
            return .spectral(rotationPeriod: 14, breathing: false)
        case .generating:
            return .spectral(rotationPeriod: 20, breathing: true)
        case .tool, .image:
            return .hue(hex: state.tint.glowHex(dark: dark))
        case .awaitingUser:
            return .hue(hex: ChatActivityIslandTint.amber.glowHex(dark: dark))
        }
    }

    /// 词边界截断：超长时优先在 ≥60% 处的最近空白/标点截断，避免切出半词；
    /// 找不到边界则硬切（原行为）。截断后清掉尾随的空白与标点。
    static func compactText(_ raw: String, limit: Int) -> String {
        let compacted = raw
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard compacted.count > limit else { return compacted }
        let prefix = compacted.prefix(limit)
        let boundaryFloor = max(1, Int((Double(limit) * 0.6).rounded(.down)))
        let boundaryChars = Set<Character>([
            " ", "　", "，", "。", "、", "；", "：", ",", ".", ";", ":", "—", "-", "·", "/"
        ])
        var cutIndex: String.Index?
        var index = prefix.startIndex
        var position = 0
        while index < prefix.endIndex {
            if boundaryChars.contains(prefix[index]), position + 1 >= boundaryFloor {
                cutIndex = index
            }
            index = prefix.index(after: index)
            position += 1
        }
        let trailing = CharacterSet.whitespaces
            .union(CharacterSet(charactersIn: "，。、；：,.;:—-·/"))
        guard let cutIndex else {
            return String(prefix)
        }
        return String(prefix[prefix.startIndex..<cutIndex])
            .trimmingCharacters(in: trailing)
    }
}

// MARK: - Presentation（settle / terminalHold 的唯一权威）

enum ChatIslandPresentation: Equatable {
    case idle(ChatActivityIslandState)
    case active(ChatActivityIslandState)
    case settling(active: ChatActivityIslandState, fallback: ChatActivityIslandState, until: TimeInterval)
    case terminalHold(active: ChatActivityIslandState, fallback: ChatActivityIslandState, until: TimeInterval)

    /// 当前渲染用状态：停留期仍渲染被持有的 active 态。
    var displayedState: ChatActivityIslandState {
        switch self {
        case .idle(let state), .active(let state):
            state
        case .settling(let state, _, _), .terminalHold(let state, _, _):
            state
        }
    }

    var holdDeadline: TimeInterval? {
        switch self {
        case .settling(_, _, let until), .terminalHold(_, _, let until):
            until
        case .idle, .active:
            nil
        }
    }

    var isSettling: Bool {
        if case .settling = self { return true }
        return false
    }

    var isTerminalHold: Bool {
        if case .terminalHold = self { return true }
        return false
    }

    /// 停留期 orb 冻结（静帧），不再播放形变。
    var isFrozen: Bool {
        isSettling || isTerminalHold
    }
}

enum ChatIslandPresentationReducer {
    static let settleDuration: TimeInterval = 0.4
    static let terminalHoldDuration: TimeInterval = 2.0

    static func stateChanged(
        prev: ChatIslandPresentation,
        next: ChatActivityIslandState,
        failedToolID: String?,
        now: TimeInterval,
        reduceMotion: Bool
    ) -> ChatIslandPresentation {
        // 新活跃态永远立即接管，打断 settle/hold。
        if next.isActive {
            return .active(next)
        }
        switch prev {
        case .settling(let held, _, let until), .terminalHold(let held, _, let until):
            // 停留期间标题刷新（如会话标题更新）：保留截止时刻，仅更新回落态。
            if case .settling = prev {
                return .settling(active: held, fallback: next, until: until)
            }
            return .terminalHold(active: held, fallback: next, until: until)
        case .active(let state):
            // 刚展示的工具失败（含图片类）：红色静态边光停留 2s，再退回标题。
            if (state.kind == .tool || state.kind == .image),
               let toolID = state.toolID,
               toolID == failedToolID {
                return .terminalHold(
                    active: state.failedCopy(),
                    fallback: next,
                    until: now + terminalHoldDuration
                )
            }
            // 有 orb 的活跃态安静退场 0.4s；reduceMotion 直落。
            if !reduceMotion,
               ChatActivityIslandMapping.orbState(kind: state.kind, systemImage: state.systemImage) != nil {
                return .settling(active: state, fallback: next, until: now + settleDuration)
            }
            return .idle(next)
        case .idle:
            return .idle(next)
        }
    }

    static func timeout(prev: ChatIslandPresentation, now: TimeInterval) -> ChatIslandPresentation {
        switch prev {
        case .settling(_, let fallback, let until) where until <= now:
            return .idle(fallback)
        case .terminalHold(_, let fallback, let until) where until <= now:
            return .idle(fallback)
        default:
            return prev
        }
    }
}

// MARK: - View

struct ChatActivityIslandView: View {
    let presentation: ChatIslandPresentation
    var maxWidth: CGFloat = ChatTopBarLayout.islandMaxWidth
    var conversationKey: String? = nil
    var announcement: ConversationActivityNotice? = nil
    var backgroundRunningCount: Int = 0
    var capsuleScale: CGFloat = 1
    var activeSpecialistBot: SpecialistBot? = nil
    var botSlotCount: Int = 1
    var activeBotSlotIndex: Int = 0
    var personaAvatarState: AmberPersonaAvatarRuntimeState? = nil
    var personaAvatarContext: ChatTopBarPersonaAvatarContext? = nil
    var onAvatarTap: (() -> Void)? = nil
    var onAvatarFrameChange: ((CGRect) -> Void)? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @AppStorage(IOSDisplayPreferenceKeys.activityIslandEdgeGlow) private var activityIslandEdgeGlow = false

    init(presentation: ChatIslandPresentation, maxWidth: CGFloat = ChatTopBarLayout.islandMaxWidth,
         conversationKey: String? = nil, announcement: ConversationActivityNotice? = nil,
         backgroundRunningCount: Int = 0, capsuleScale: CGFloat = 1,
         activeSpecialistBot: SpecialistBot? = nil, botSlotCount: Int = 1, activeBotSlotIndex: Int = 0,
         personaAvatarState: AmberPersonaAvatarRuntimeState? = nil,
         personaAvatarContext: ChatTopBarPersonaAvatarContext? = nil,
         onAvatarTap: (() -> Void)? = nil, onAvatarFrameChange: ((CGRect) -> Void)? = nil) {
        self.presentation = presentation
        self.maxWidth = maxWidth
        self.conversationKey = conversationKey
        self.announcement = announcement
        self.backgroundRunningCount = backgroundRunningCount
        self.capsuleScale = capsuleScale
        self.activeSpecialistBot = activeSpecialistBot
        self.botSlotCount = botSlotCount
        self.activeBotSlotIndex = activeBotSlotIndex
        self.personaAvatarState = personaAvatarState
        self.personaAvatarContext = personaAvatarContext
        self.onAvatarTap = onAvatarTap
        self.onAvatarFrameChange = onAvatarFrameChange
    }

    /// 兼容既有调用（wiring canary / 预览）：纯态直接包装，无停留行为。
    init(state: ChatActivityIslandState, backgroundRunningCount: Int = 0, onAvatarTap: (() -> Void)? = nil) {
        self.presentation = state.isActive ? .active(state) : .idle(state)
        self.backgroundRunningCount = backgroundRunningCount
        self.onAvatarTap = onAvatarTap
    }

    private var state: ChatActivityIslandState {
        announcement.map { ChatActivityIslandState.conversationTitle($0.title) } ?? presentation.displayedState
    }

    private var glintActive: Bool {
        guard state.isActive, !presentation.isFrozen, !reduceMotion else { return false }
        switch state.kind {
        case .waiting, .thinking, .generating:
            return true
        case .title, .tool, .image, .awaitingUser:
            return false
        }
    }

    private var personaMood: AmberAgentPersonaMood {
        if state.kind == .awaitingUser {
            return .needsInput
        }
        if presentation.isTerminalHold || state.tint == .red {
            return .blocked
        }
        if let personaAvatarState {
            return personaAvatarState.mood
        }
        return (state.isActive || backgroundRunningCount > 0) ? .running : .idle
    }

    private var personaMotionSlot: AmberPersonaMotionSlot {
        if state.kind == .awaitingUser || presentation.isTerminalHold || state.tint == .red {
            return .idle
        }
        if let personaAvatarState {
            return personaAvatarState.motionSlot
        }
        return AmberPersonaMotionSlot.resolve(
            from: presentation,
            backgroundRunningCount: backgroundRunningCount
        )
    }

    var body: some View {
        ZStack(alignment: .top) {
            // Layer 0 (Background): Independent Status Capsule — sits slightly behind the avatar's bottom edge
            // so the avatar gently intrudes onto the top of the capsule without occluding the portrait.
            islandContent
                .padding(.horizontal, 13)
                .padding(.top, 2)
                .frame(height: state.kind == .title ? 30 : 32)
                .fixedSize(horizontal: true, vertical: false)
                .background { glowUnderlay }
                .modifier(ChatActivityIslandGlass())
                .background {
                    #if DEBUG
                    if ChatTopBarLayout.onCapsuleFrameForTesting != nil {
                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            ChatTopBarLayout.onCapsuleFrameForTesting?($0, state.title)
                        }
                    }
                    #endif
                }
                .contentShape(Capsule())
                .scaleEffect(x: reduceMotion ? 1 : capsuleScale, y: 1)
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.22),
                    value: state.visualKey
                )
                .frame(width: maxWidth, height: ChatTopBarLayout.islandCapsuleHeight, alignment: .center)
                .padding(.top, ChatTopBarLayout.islandCapsuleTopOffset)
                .zIndex(0)

            // Layer 1 (Foreground): Fixed Top Avatar Anchor — rendered in front of the status capsule with
            // an 8pt bottom intrusion, locked to top-center of `maxWidth` so it never shifts on width changes.
            // Shadow is cast by an explicit static circular shadowPath layer behind the medallion so animated
            // avatar frames never recompute an offscreen alpha-mask shadow every tick.
            avatarMedallionView
                .background {
                    StaticCircularShadowLayerView(
                        color: UIColor.black.withAlphaComponent(0.10),
                        radius: 3.5,
                        offset: CGSize(width: 0, height: 1.5)
                    )
                    .allowsHitTesting(false)
                }
                .background {
                    #if DEBUG
                    if ChatTopBarLayout.onAvatarFrameForTesting != nil {
                        Color.clear.onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                            ChatTopBarLayout.onAvatarFrameForTesting?($0)
                        }
                    }
                    #endif
                }
                .frame(width: ChatTopBarLayout.avatarDiameter, height: ChatTopBarLayout.avatarDiameter)
                .background {
                    if let onAvatarFrameChange {
                        Color.clear
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { rect in
                                onAvatarFrameChange(rect)
                            }
                    }
                }
                .frame(width: maxWidth, height: ChatTopBarLayout.avatarDiameter, alignment: .top)
                .transaction { transaction in
                    transaction.animation = nil
                }
                .zIndex(1)

            // Pagination dots shown strictly when >=1 Specialist Bot exists (zero UI change at 0 bots).
            if botSlotCount > 1 {
                HStack(spacing: 5) {
                    ForEach(0..<botSlotCount, id: \.self) { index in
                        let isActive = index == activeBotSlotIndex
                        Circle()
                            .fill(AmberTheme.foreground.opacity(isActive ? 0.55 : 0.18))
                            .frame(width: isActive ? 5 : 4, height: isActive ? 5 : 4)
                    }
                }
                .padding(.top, ChatTopBarLayout.islandCapsuleTopOffset + ChatTopBarLayout.islandCapsuleHeight + 2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
                .accessibilityIdentifier("chat.topBar.botPaginationDots")
                .zIndex(2)
            }
        }
        .frame(width: maxWidth, height: ChatTopBarLayout.islandHeight, alignment: .top)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(accessibilitySummary))
    }

    @ViewBuilder
    private var medallionContent: some View {
        if let activeSpecialistBot {
            SpecialistBotTopMedallionView(
                emoji: activeSpecialistBot.avatarEmoji,
                diameter: ChatTopBarLayout.avatarDiameter,
                isRunning: state.isActive || backgroundRunningCount > 0
            )
        } else if let personaAvatarContext {
            ChatActivityIslandPersonaAvatarLeaf(
                context: personaAvatarContext,
                fallbackMood: personaMood,
                fallbackSlot: personaMotionSlot,
                isIslandBlocked: presentation.isTerminalHold || state.tint == .red,
                isIslandAwaitingUser: state.kind == .awaitingUser,
                diameter: ChatTopBarLayout.avatarDiameter
            )
        } else {
            AmberAgentPersonaMedallionView(
                mood: personaMood,
                diameter: ChatTopBarLayout.avatarDiameter,
                motionSlotOverride: personaMotionSlot
            )
        }
    }

    @ViewBuilder
    private var avatarMedallionView: some View {
        if let onAvatarTap {
            Button(action: onAvatarTap) {
                medallionContent
                    .contentShape(Circle())
            }
            .buttonStyle(AmberCircularAvatarPressStyle())
            .accessibilityIdentifier("chat.topBar.personaAvatarButton")
            .accessibilityLabel(
                Text(
                    activeSpecialistBot != nil
                        ? IOSAppLocalization.string("编辑专职 Bot", defaultValue: "编辑专职 Bot")
                        : IOSAppLocalization.string("形象人设", defaultValue: "形象人设")
                )
            )
        } else {
            medallionContent
                .allowsHitTesting(false)
        }
    }

    private var accessibilitySummary: String {
        if let announcement {
            return "\(announcement.title)，\(announcement.kind.statusTitle)"
        }
        if let detail = state.detail, !detail.isEmpty {
            return "\(state.title)，\(detail)"
        } else {
            return state.title
        }
    }

    @ViewBuilder
    private var glowUnderlay: some View {
        if activityIslandEdgeGlow,
           let spec = ChatActivityIslandMapping.glowSpec(
            for: state,
               terminalHold: presentation.isTerminalHold,
               dark: colorScheme == .dark
        ) {
            IslandEdgeGlowView(
                spec: spec,
                isPaused: presentation.isFrozen
            )
                .padding(-IslandGlowCanvasView.canvasMargin)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder
    private var islandContent: some View {
        if let announcement {
            HStack(spacing: 5) {
                Text("◉").foregroundStyle(announcement.kind.tint).fixedSize()
                Text(announcement.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(announcement.kind.statusTitle)
                    .foregroundStyle(announcement.kind.tint)
                    .fixedSize()
                    .layoutPriority(1)
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(AmberTheme.foreground)
            .frame(width: max(0, maxWidth - 26))
        } else {
            regularIslandContent
        }
    }

    private var regularIslandContent: some View {
        HStack(spacing: 7) {
            if let orb = ChatActivityIslandMapping.orbState(
                kind: state.kind,
                systemImage: state.systemImage
            ) {
                // awaitingUser 刻意冻结：核停下来等你，是全岛唯一「不动」的活跃态。
                ThinkingOrbView(
                    state: orb,
                    size: 24,
                    preset: .small,
                    paused: presentation.isFrozen || state.kind == .awaitingUser
                )
                .frame(width: 24, height: 24)
                .transition(.opacity)
            } else if state.kind == .title && backgroundRunningCount > 0 {
                Circle()
                    .fill(AmberTheme.accent)
                    .frame(width: 6, height: 6)
            }

            ZStack {
                HStack(spacing: 4) {
                    Text(state.title)
                        .font(.system(size: 12.2, weight: .semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                // Cap long titles only; short titles stay content-width (no min stretch).
                .frame(maxWidth: min(ChatTopBarLayout.islandTitleMaxWidth,
                                     max(0, maxWidth - 26 - (state.kind == .title ? (backgroundRunningCount > 0 ? 12 : 0) : 33))),
                       alignment: .leading)
                .contentTransition(.opacity)
                .modifier(IslandTitleGlint(isActive: glintActive))
                .id(conversationKey)
                .transition(reduceMotion ? .opacity : .asymmetric(
                    insertion: .move(edge: .trailing).combined(with: .opacity),
                    removal: .move(edge: .leading).combined(with: .opacity)
                ))
            }
            .clipped()
            .animation(reduceMotion ? .easeInOut(duration: 0.18) : .easeInOut(duration: 0.25), value: conversationKey)
        }
        // Intrinsic HStack size = orb + title (+ spacing); parent fixedSize locks it.
        .fixedSize(horizontal: true, vertical: false)
    }
}

private struct StaticCircularShadowLayerView: UIViewRepresentable {
    let color: UIColor
    let radius: CGFloat
    let offset: CGSize

    func makeUIView(context: Context) -> StaticCircularShadowUIView {
        StaticCircularShadowUIView()
    }

    func updateUIView(_ view: StaticCircularShadowUIView, context: Context) {
        view.configure(color: color, radius: radius, offset: offset)
    }
}

private final class StaticCircularShadowUIView: UIView {
    private var lastBounds: CGRect = .zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        layer.masksToBounds = false
    }

    required init?(coder: NSCoder) { nil }

    func configure(color: UIColor, radius: CGFloat, offset: CGSize) {
        layer.shadowColor = color.cgColor
        layer.shadowOpacity = 1
        layer.shadowRadius = radius
        layer.shadowOffset = offset
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds != lastBounds else { return }
        lastBounds = bounds
        layer.shadowPath = CGPath(ellipseIn: bounds, transform: nil)
    }
}

// MARK: - Glass

private struct ChatActivityIslandGlass: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            // Single-layer Liquid Glass with a light tint pad (no stacked .ultraThinMaterial backdrop).
            content
                .background(AmberTheme.glass.opacity(0.16), in: Capsule())
                .glassEffect(.regular, in: Capsule())
                .overlay {
                    Capsule()
                        .strokeBorder(AmberTheme.border.opacity(0.28), lineWidth: 0.5)
                        .allowsHitTesting(false)
                }
        } else {
            content
                .background {
                    Capsule().fill(.ultraThinMaterial)
                        .overlay {
                            Capsule()
                                .stroke(AmberTheme.border.opacity(0.28), lineWidth: 0.5)
                        }
                }
                .shadow(color: .black.opacity(0.06), radius: 12, y: 4)
        }
    }
}

// MARK: - Title glint（生成微光：只在 AI 三态挂载，终态立即摘除）

private struct IslandTitleGlint: ViewModifier {
    let isActive: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        if isActive {
            content.overlay {
                GeometryReader { proxy in
                    let bandWidth = max(proxy.size.width * 0.3, 14)
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .white.opacity(0.55), location: 0.5),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: bandWidth)
                    .phaseAnimator([false, true]) { band, phase in
                        band.offset(x: phase ? proxy.size.width + bandWidth : -bandWidth)
                    } animation: { _ in
                        .linear(duration: 2.4)
                    }
                }
                .mask(content)
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// Circular press feedback with zero rectangular highlight box.
struct AmberCircularAvatarPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .overlay {
                Circle()
                    .fill(AmberTheme.foreground.opacity(configuration.isPressed ? 0.08 : 0))
                    .allowsHitTesting(false)
            }
            .contentShape(Circle())
            .scaleEffect(configuration.isPressed ? 0.94 : 1.0)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Circular emoji medallion rendered in the top bar when a local Specialist Bot is active.
struct SpecialistBotTopMedallionView: View {
    let emoji: String
    var diameter: CGFloat = ChatTopBarLayout.avatarDiameter
    var isRunning: Bool = false

    var body: some View {
        let resolvedEmoji: String = {
            let trimmed = emoji.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? SpecialistBotStore.defaultAvatarEmoji : trimmed
        }()
        ZStack {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay {
                    Circle().fill(AmberTheme.glass.opacity(0.22))
                }
            Text(verbatim: resolvedEmoji)
                .font(.system(size: diameter * 0.44))
                .lineLimit(1)
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay {
            Circle()
                .strokeBorder(
                    isRunning ? AmberTheme.accent.opacity(0.75) : AmberTheme.border.opacity(0.36),
                    lineWidth: isRunning ? 1.8 : 0.75
                )
        }
        .accessibilityHidden(true)
    }
}

/// Isolated leaf view that observes live task/tool state and timeline scrolling exclusively
/// for the top-bar persona avatar, preventing `ChatView`, `ChatTopBarView`, and `ChatActivityIslandView`
/// from invalidating on tool ticks, `runActivityRevision`, or scroll phase changes.
private struct ChatActivityIslandPersonaAvatarLeaf: View {
    let context: ChatTopBarPersonaAvatarContext
    let fallbackMood: AmberAgentPersonaMood
    let fallbackSlot: AmberPersonaMotionSlot
    let isIslandBlocked: Bool
    let isIslandAwaitingUser: Bool
    let diameter: CGFloat

    private struct RawSignal: Equatable {
        let slot: AmberPersonaMotionSlot
        let isExplicitHandoff: Bool
        let immediateIdle: Bool
    }

    @State private var stabilizer = AmberPersonaMotionStabilizer(
        initialSlot: .idle,
        now: ProcessInfo.processInfo.systemUptime
    )

    var body: some View {
        let runtime = ChatView.resolvePersonaAvatarState(context: context)
        let resolvedMood: AmberAgentPersonaMood = {
            if isIslandAwaitingUser { return .needsInput }
            if isIslandBlocked { return .blocked }
            return runtime.mood
        }()
        let rawSlot: AmberPersonaMotionSlot = {
            if isIslandAwaitingUser || isIslandBlocked { return .idle }
            return runtime.motionSlot
        }()
        let signal = RawSignal(
            slot: rawSlot,
            isExplicitHandoff: context.isPresentingRemoteScreenPeek,
            immediateIdle: resolvedMood == .needsInput || resolvedMood == .blocked
        )
        let isScrolling = context.timelineScrollActivity.isTimelineScrolling

        AmberAgentPersonaMedallionView(
            mood: resolvedMood,
            diameter: diameter,
            motionSlotOverride: stabilizer.displayedSlot,
            isScrollPaused: isScrolling
        )
        .onChange(of: signal, initial: true) { _, next in
            stabilizer.update(
                raw: next.slot,
                isExplicitHandoff: next.isExplicitHandoff,
                immediateIdle: next.immediateIdle,
                now: ProcessInfo.processInfo.systemUptime
            )
        }
        .task(id: stabilizer.pending) {
            guard let pending = stabilizer.pending else { return }
            let remaining = pending.deadline - ProcessInfo.processInfo.systemUptime
            if remaining > 0 {
                try? await Task.sleep(for: .seconds(remaining))
            }
            guard !Task.isCancelled else { return }
            stabilizer.tick(now: ProcessInfo.processInfo.systemUptime)
        }
    }
}
