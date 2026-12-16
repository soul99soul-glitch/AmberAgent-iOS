import AppIntents
import SwiftUI
import WidgetKit

/// 灵动岛 v3 配色：颜色只用来表达状态，其余一律是白色的不同透明度。
enum AgentIslandPalette {
    static let primary = Color.white
    static let secondary = Color.white.opacity(0.66)
    // 0.40 在黑底上只有约 3.7:1，低于 4.5:1；0.50 约 5.3:1，仍与二级拉开层次。
    static let tertiary = Color.white.opacity(0.50)
    static let line = Color.white.opacity(0.12)
    static let well = Color.white.opacity(0.07)
    static let accent = Color(red: 0.787, green: 0.612, blue: 0.328)
    static let ok = Color(red: 0.45, green: 0.869, blue: 0.642)
    static let danger = Color(red: 0.957, green: 0.482, blue: 0.454)
}

extension AgentActivityKeylineRole {
    var color: Color {
        switch self {
        case .attention: AgentIslandPalette.accent
        case .failure: AgentIslandPalette.danger.opacity(0.45)
        }
    }
}

private extension AgentPhoneControlActivityPhase {
    var color: Color {
        switch self {
        case .failed: AgentIslandPalette.danger
        case .outcomeUnknown: AgentIslandPalette.accent
        case .paused: AgentIslandPalette.accent
        case .waitingForModel, .pausing, .resuming, .stopped: AgentIslandPalette.secondary
        default: AgentIslandPalette.primary
        }
    }
}

private func copy(_ key: String, _ state: AgentActivityAttributes.ContentState) -> String {
    AgentActivityCopy.text("agent.activity.\(key)", languageCode: state.languageCode)
}

/// 计时与时刻文本跟随 App 语言，而不是系统语言，避免和其余文案混排。
private func activityLocale(_ state: AgentActivityAttributes.ContentState) -> Locale {
    state.languageCode.map(Locale.init(identifier:)) ?? .current
}

/// 完成用时是格式化好的字符串，`.environment(\.locale)` 管不到，需在格式化时指定语言。
private func elapsedText(_ seconds: TimeInterval, _ state: AgentActivityAttributes.ContentState) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3_600
        ? .hourMinuteSecond(padHourToLength: 1)
        : .minuteSecond(padMinuteToLength: 1)).locale(activityLocale(state)))
}

// MARK: - 标志

/// 不带底板的 Amber 标志。失联时褪成灰色，不再像报错。
struct AgentActivityMark: View {
    var size: CGFloat
    var faded = false

    var body: some View {
        Image("AmberMark")
            .resizable()
            .scaledToFit()
            .frame(width: size, height: size)
            .grayscale(faded ? 1 : 0)
            .opacity(faded ? 0.42 : 1)
            .accessibilityHidden(true)
    }
}

/// 最小态：标志外一圈细环表示运行/待确认，右下角徽标表示完成/失败。
struct AgentActivityMinimalMark: View {
    let phase: AgentActivityPhase
    var phoneControlPhase: AgentPhoneControlActivityPhase? = nil

    /// 跟随 App 语言；失联读"暂停"，与界面一致。
    static func accessibilityLabel(state: AgentActivityAttributes.ContentState, phase: AgentActivityPhase) -> String {
        let presentation = state.presentation
        let status = switch phase {
        case .running: presentation.localizedStageTitle(languageCode: state.languageCode)
        case .reconnecting: copy("sub.reconnecting", state)
        case .stale: copy("status.paused", state)
        case .waitingForUser: copy("sub.waiting", state)
        case .completed: copy("sub.completed", state)
        case .failed: presentation.requiresPhoneOutcomeReview
            ? AgentPhoneControlActivityPhase.outcomeUnknown.localizedTitle(languageCode: state.languageCode)
            : copy("sub.failed", state)
        case .cancelled: copy("sub.cancelled", state)
        }
        return "\(presentation.kind.localizedTitle(languageCode: state.languageCode)), \(status)"
    }

    var body: some View {
        mark
            .padding(4)
            .overlay { ring }
            .overlay(alignment: .bottomTrailing) { badge }
    }

    @ViewBuilder
    private var mark: some View {
        if phase == .running, let phoneControlPhase {
            Image(systemName: phoneControlPhase.symbolName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(phoneControlPhase.color)
                .frame(width: 20, height: 20)
        } else {
            AgentActivityMark(size: 20, faded: phase == .stale)
        }
    }

    @ViewBuilder
    private var ring: some View {
        switch phase {
        case .running, .reconnecting:
            if phase == .running, let phoneControlPhase, !phoneControlPhase.isExecuting {
                Circle().stroke(AgentIslandPalette.line, lineWidth: 1.5)
            } else {
                // 设计稿：上、右两段四分之一弧，一实一淡，表示"在转"而不是进度百分比。
                ZStack {
                    Circle().trim(from: 0, to: 0.25)
                        .stroke(AgentIslandPalette.primary, lineWidth: 1.5)
                    Circle().trim(from: 0.25, to: 0.5)
                        .stroke(Color.white.opacity(0.3), lineWidth: 1.5)
                }
                .rotationEffect(.degrees(-90))
            }
        case .waitingForUser:
            Circle().stroke(AgentIslandPalette.accent, lineWidth: 1.5)
        case .stale, .completed, .failed, .cancelled:
            EmptyView()
        }
    }

    @ViewBuilder
    private var badge: some View {
        switch phase {
        case .completed:
            badgeView(symbol: "checkmark", fill: AgentIslandPalette.ok)
        case .failed:
            badgeView(symbol: phoneControlPhase == .outcomeUnknown ? "questionmark" : "exclamationmark",
                      fill: phoneControlPhase == .outcomeUnknown ? AgentIslandPalette.accent : AgentIslandPalette.danger)
        case .running, .reconnecting, .waitingForUser, .stale, .cancelled:
            EmptyView()
        }
    }

    private func badgeView(symbol: String, fill: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 6.5, weight: .black))
            .foregroundStyle(.black)
            .frame(width: 11, height: 11)
            .background(fill, in: Circle())
            // 2pt 黑色外环画在填充之外，保持 11pt 实心徽标（描边居中会吃掉填充）。
            .padding(2)
            .background(.black, in: Circle())
    }
}

// MARK: - 右侧：时间 + 说明

struct AgentActivityTrailingFact: View {
    let startedAt: Date
    let state: AgentActivityAttributes.ContentState
    let phase: AgentActivityPhase

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            value
                .font(.system(size: 19, weight: .semibold))
                .monospacedDigit()
                .foregroundStyle(phase == .stale ? AgentIslandPalette.secondary : AgentIslandPalette.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                // 计时文本在 WidgetKit 里会撑满提议宽度；右侧区域又会被标题压到很窄，
                // 真机上曾截成"0:…"，所以定宽。系统按两侧较宽者对称留位，每多 1pt
                // 中间标题就少 2pt：56 放得下"12:34"，"1:02:03"缩到约 0.8。
                .frame(width: 56, alignment: .trailing)
                .multilineTextAlignment(.trailing)
            Text(caption)
                .font(.system(size: 11))
                .foregroundStyle(AgentIslandPalette.tertiary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(width: 56, alignment: .trailing)
        .environment(\.locale, activityLocale(state))
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var value: some View {
        switch phase {
        case .running, .reconnecting:
            Text(startedAt, style: .timer)
        case .stale:
            // "2 分钟前"：只到分钟，不跳秒，和"暂停"的语义一致。
            // 英/俄文（"25 minutes ago"）缩到最小也放不下，改显示最后更新的时刻。
            ViewThatFits(in: .horizontal) {
                Text(.currentDate, format: .reference(
                    to: state.updatedAt,
                    allowedFields: [.minute, .hour, .day],
                    maxFieldCount: 1
                ))
                .fixedSize()
                Text(state.updatedAt, style: .time)
            }
        case .waitingForUser:
            Text(state.updatedAt, style: .timer)
        case .failed:
            Text(state.updatedAt, style: .time)
        case .completed, .cancelled:
            let seconds = max(0, state.updatedAt.timeIntervalSince(startedAt))
            Text(elapsedText(seconds, state))
        }
    }

    private var caption: String {
        switch phase {
        case .running, .reconnecting: copy("trail.elapsed", state)
        case .stale: copy("trail.lastUpdate", state)
        case .waitingForUser: copy("trail.waited", state)
        case .failed: copy("trail.interruptedAt", state)
        case .completed, .cancelled: copy("trail.duration", state)
        }
    }
}

// MARK: - 会话名 + 状态说明

struct AgentActivityHeadline: View {
    let attributes: AgentActivityAttributes
    let state: AgentActivityAttributes.ContentState
    let phase: AgentActivityPhase
    /// 锁屏是共享表面：待确认只写类别，不写具体操作。
    var isLockScreen = false
    /// 灵动岛展开态居中放在摄像头正下方；锁屏跟随标志左对齐。
    var centered = false

    private var title: String {
        attributes.conversationTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? state.presentation.kind.localizedTitle(languageCode: state.languageCode)
    }

    var body: some View {
        VStack(alignment: centered ? .center : .leading, spacing: 0) {
            Text(title)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(AgentIslandPalette.primary)
                .lineLimit(1)
            subtitle
                .font(.system(size: 13))
                .foregroundStyle(AgentIslandPalette.secondary)
                // 锁屏没有灵动岛 160pt 的高度上限，长文案（英/俄的暂停、失败说明）可换行。
                .lineLimit(isLockScreen ? 2 : 1)
                // 写不下时截尾（默认）：搜索词的开头信息量最大；
                // 省略中间会把本就截过的搜索词再挖掉一段，只剩零碎字词。
        }
        .multilineTextAlignment(centered ? .center : .leading)
        .frame(maxWidth: .infinity, alignment: centered ? .center : .leading)
        .accessibilityElement(children: .combine)
    }

    private var subtitle: Text {
        let presentation = state.presentation
        switch phase {
        case .running:
            if let countdown = presentation.phoneCountdown {
                return Text(copy("phone.countdown", state) + " ") + Text(timerInterval: countdown.deadline.addingTimeInterval(-3)...countdown.deadline,
                                            countsDown: true, showsHours: false)
            }
            if let phoneControlPhase = presentation.phoneControlPhase {
                return tinted(phoneControlPhase.localizedTitle(languageCode: state.languageCode),
                              phoneControlPhase.color, then: nil)
            }
            // 展开态这里写当前操作的具体内容，底部步骤行只写阶段，两者同时可见。
            // 锁屏是共享表面，不写搜索词、网址、文件名。
            if !isLockScreen, let detail = presentation.stepDetail,
               AgentActivityStepDetailPolicy.detailedStages.contains(presentation.stage) {
                return Text(String(format: copy("now.\(presentation.stage.rawValue)", state), detail))
            }
            return Text(copy("sub.running", state))
        case .reconnecting:
            return Text(copy("sub.reconnecting", state))
        case .stale:
            return Text(copy("sub.stale", state))
        case .cancelled:
            return Text(copy("sub.cancelled", state))
        case .waitingForUser:
            // 灵动岛只写要批准的内容本身：琥珀描边和按钮已表达"待确认"，
            // 省下前缀，命令才不会被截掉。
            if !isLockScreen, let approvalTitle = presentation.approval?.title {
                var text = AttributedString(approvalTitle)
                text.foregroundColor = AgentIslandPalette.accent
                return Text(text)
            }
            let detail = isLockScreen
                ? presentation.kind.localizedTitle(languageCode: state.languageCode)
                : presentation.approval?.title
                    ?? presentation.kind.localizedTitle(languageCode: state.languageCode)
            return tinted(copy("sub.waiting", state), AgentIslandPalette.accent, then: detail)
        case .completed:
            return tinted(
                copy("sub.completed", state),
                AgentIslandPalette.ok,
                then: presentation.metric.localizedDetailText(languageCode: state.languageCode)
            )
        case .failed:
            if presentation.requiresPhoneOutcomeReview {
                return tinted(AgentPhoneControlActivityPhase.outcomeUnknown.localizedTitle(languageCode: state.languageCode),
                              AgentIslandPalette.accent, then: nil)
            }
            let reason = presentation.failureReason.map { copy("failure.\($0.rawValue)", state) }
                ?? copy("sub.failed", state)
            return tinted(
                reason,
                AgentIslandPalette.danger,
                then: presentation.retryable == true ? copy("sub.retryable", state) : nil
            )
        }
    }

    /// 着色的状态词 + " · 说明"。用 AttributedString 拼接（Text + Text 在 iOS 26 已弃用）。
    private func tinted(_ lead: String, _ color: Color, then detail: String?) -> Text {
        var text = AttributedString(lead)
        text.foregroundColor = color
        if let detail {
            text += AttributedString(" · \(detail)")
        }
        return Text(text)
    }
}

// MARK: - 底部：步骤行 / 按钮

struct AgentActivityBody: View {
    let attributes: AgentActivityAttributes
    let state: AgentActivityAttributes.ContentState
    let phase: AgentActivityPhase
    /// 锁屏是共享表面，步骤只显示类别和数量，不显示搜索词、网址、文件名。
    var showsContent = true
    /// 锁屏红线：禁止在锁屏显示任何批准按钮，仅保留进度脉搏与安全止损控制。
    var isLockScreen = false

    private var controls: [AgentActivityInlineControl] {
        AgentActivityInlineControlPolicy.controls(
            presentation: state.presentation,
            isStale: phase == .stale,
            hasConversation: attributes.conversationId != nil,
            isLockScreen: isLockScreen
        )
    }

    var body: some View {
        if let conversationId = attributes.conversationId, !controls.isEmpty {
            AgentActivityButtons(
                attributes: attributes,
                conversationId: conversationId,
                state: state,
                controls: controls
            )
        } else if let mode = stepsMode {
            AgentActivitySteps(state: state, mode: mode, showsContent: showsContent)
        }
    }

    /// 完成/中断时列出这次做过的步骤；一步都没有就不显示，避免和状态行重复。
    private var stepsMode: AgentActivitySteps.Mode? {
        let hasFinishedSteps = !(state.presentation.recentSteps ?? []).isEmpty
        switch phase {
        case .running, .reconnecting: return .running
        case .stale: return .paused
        case .completed: return hasFinishedSteps ? .completed : nil
        case .failed: return hasFinishedSteps ? .failed : nil
        case .waitingForUser, .cancelled: return nil
        }
    }
}

/// 一行最多三步：做完的打勾，最后一项是当前一步（运行中亮起、失联时暂停）
/// 或结果（完成打绿勾、中断标红）。宽度不够时依次退到两步、一步。
struct AgentActivitySteps: View {
    enum Mode {
        case running
        case paused
        case completed
        case failed
    }

    let state: AgentActivityAttributes.ContentState
    let mode: Mode
    var showsContent = true

    var body: some View {
        let finished = Array((state.presentation.recentSteps ?? [])
            .suffix(AgentActivityStepHistoryPolicy.maxFinishedSteps))
        // 先保证步数（整体进度），再保证每步的内容：
        // 三步带内容 → 三步只写类别 → 两步带内容 → …
        ViewThatFits(in: .horizontal) {
            ForEach((0...finished.count).reversed(), id: \.self) { shown in
                row(finished: Array(finished.suffix(shown)), detailed: true).fixedSize()
                row(finished: Array(finished.suffix(shown)), detailed: false).fixedSize()
            }
            // 兜底：连当前一步都放不下时允许中间截断，不溢出胶囊。
            row(finished: [], detailed: false).truncationMode(.middle)
        }
        // 40pt 胶囊端部半径 20，内边距随之放到 16，首尾步骤不贴弧边。
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
        .background(AgentIslandPalette.well, in: Capsule())
    }

    private func text(_ key: String) -> String {
        AgentActivityCopy.text("agent.activity.\(key)", languageCode: state.languageCode)
    }

    private func finishedLabel(_ finished: AgentActivityStep, detailed: Bool) -> String {
        let stage = finished.stage.rawValue
        if finished.count > 1, AgentActivityStepDetailPolicy.countableStages.contains(finished.stage) {
            return String(format: text("doneCount.\(stage)"), finished.count)
        }
        if showsContent, detailed, let detail = finished.detail {
            return String(format: text("doneDetail.\(stage)"), detail)
        }
        return text("done.\(stage)")
    }

    /// 当前一步只写阶段名，具体内容在标题下方的副标题里。
    private var currentLabel: String {
        state.presentation.localizedStageTitle(languageCode: state.languageCode)
    }

    private func row(finished: [AgentActivityStep], detailed: Bool) -> some View {
        HStack(spacing: 8) {
            ForEach(Array(finished.enumerated()), id: \.offset) { _, finishedStep in
                step(icon: Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)),
                     text: finishedLabel(finishedStep, detailed: detailed),
                     color: AgentIslandPalette.tertiary, weight: .medium)
                connector
            }
            switch mode {
            case .running:
                if let phoneControlPhase = state.presentation.phoneControlPhase {
                    step(icon: Image(systemName: phoneControlPhase.symbolName).font(.system(size: 10)),
                         text: currentLabel, color: phoneControlPhase.color, weight: .semibold)
                } else {
                    step(icon: Circle().fill(AgentIslandPalette.primary).frame(width: 6, height: 6),
                         text: currentLabel, color: AgentIslandPalette.primary, weight: .semibold)
                }
            case .paused:
                // 阶段名带"正在"，配暂停图标自相矛盾；暂停时只写"暂停"。
                step(icon: Image(systemName: "pause.fill").font(.system(size: 9)),
                     text: text("status.paused"), color: AgentIslandPalette.secondary, weight: .medium)
            case .completed:
                step(icon: Image(systemName: "checkmark").font(.system(size: 9, weight: .heavy)),
                     text: text("status.done"), color: AgentIslandPalette.ok, weight: .semibold)
            case .failed:
                if state.presentation.requiresPhoneOutcomeReview {
                    step(icon: Image(systemName: "questionmark").font(.system(size: 9, weight: .heavy)),
                         text: AgentPhoneControlActivityPhase.outcomeUnknown.localizedCompactTitle(languageCode: state.languageCode),
                         color: AgentIslandPalette.accent, weight: .semibold)
                } else {
                    step(icon: Image(systemName: "exclamationmark").font(.system(size: 9, weight: .heavy)),
                         text: text("status.interrupted"), color: AgentIslandPalette.danger, weight: .semibold)
                }
            }
        }
        .font(.system(size: 13))
        .lineLimit(1)
    }

    private var connector: some View {
        Rectangle()
            .fill(Color.white.opacity(0.22))
            .frame(width: 12, height: 1)
            .accessibilityHidden(true)
    }

    private func step(icon: some View, text: String, color: Color, weight: Font.Weight) -> some View {
        HStack(spacing: 5) {
            icon.accessibilityHidden(true)
            Text(text).fontWeight(weight)
        }
        .foregroundStyle(color)
    }
}

private struct AgentActivityButtons: View {
    let attributes: AgentActivityAttributes
    let conversationId: String
    let state: AgentActivityAttributes.ContentState
    let controls: [AgentActivityInlineControl]

    var body: some View {
        HStack(spacing: 8) {
            if let approval = state.presentation.approval {
                if controls.contains(.deny) {
                    Button(intent: approvalIntent(approval, allow: false)) {
                        label(copy("control.deny", state), background: AgentIslandPalette.line,
                              foreground: AgentIslandPalette.primary, fills: false)
                    }
                }
                if controls.contains(.approve) {
                    Button(intent: approvalIntent(approval, allow: true)) {
                        label(copy("control.approveOnce", state), background: AgentIslandPalette.accent,
                              foreground: .black, fills: true)
                    }
                }
            }
            if let countdown = state.presentation.phoneCountdown, controls.contains(.humanTakeover) {
                Button(intent: IOSCancelPhoneActionIntent(runId: attributes.runId, actionId: countdown.id)) {
                    label(copy("control.cancelAction", state), background: AgentIslandPalette.danger, foreground: .white, fills: true)
                }
            }
            if controls.contains(.humanTakeover) {
                Button(intent: IOSRequestPhoneHumanTakeoverIntent(runId: attributes.runId)) {
                    label(copy("control.humanTakeover", state), background: AgentIslandPalette.line,
                          foreground: AgentIslandPalette.primary, fills: true)
                }
            }
            if controls.contains(.resumeAutomation) {
                Button(intent: IOSResumePhoneAutomationIntent(runId: attributes.runId)) {
                    label(copy("control.resumeAutomation", state), background: AgentIslandPalette.accent,
                          foreground: .black, fills: true)
                }
            }
            if controls.contains(.retry) {
                Button(intent: IOSRetryAgentRunIntent(runId: attributes.runId, conversationId: conversationId)) {
                    label(copy("control.retry", state), background: AgentIslandPalette.primary,
                          foreground: .black, fills: true)
                }
            }
        }
        .buttonStyle(.plain)
    }

    private func approvalIntent(_ approval: AgentActivityApproval, allow: Bool) -> IOSResolveAgentApprovalIntent {
        IOSResolveAgentApprovalIntent(
            runId: attributes.runId,
            conversationId: conversationId,
            requestId: approval.requestId,
            allow: allow
        )
    }

    private func label(_ text: String, background: Color, foreground: Color, fills: Bool) -> some View {
        Text(text)
            .font(.system(size: 15, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(foreground)
            .padding(.horizontal, 22)
            .frame(maxWidth: fills ? .infinity : nil, minHeight: 40)
            .background(background, in: Capsule())
    }
}

// MARK: - 紧凑态：左侧状态，右侧计时

/// 读取灵动岛是否限宽。该环境值 iOS 27 才有，更早的系统没有窄岛，按不限宽处理。
struct AgentActivityWidthLimitReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content

    var body: some View {
        if #available(iOS 27.0, *) {
            Reader(content: content)
        } else {
            content(false)
        }
    }

    @available(iOS 27.0, *)
    private struct Reader: View {
        @Environment(\.isDynamicIslandLimitedInWidth) private var isLimited
        let content: (Bool) -> Content

        var body: some View { content(isLimited) }
    }
}

/// 窄岛右侧的状态指示，和音乐的声波一样，一眼看出"在做什么、到哪了"。
/// 运行中是阶段图标外加圆环：有总数时圆环就是真实进度，没有时是与最小态同一套的两段弧；
/// 待确认和终态换成实心色块，颜色仍只用于待确认、完成、中断。左侧标志已带读屏标签，这里不重复。
struct AgentActivityNarrowIndicator: View {
    let state: AgentActivityAttributes.ContentState
    let phase: AgentActivityPhase

    var body: some View {
        indicator
            .frame(width: 22, height: 22)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var indicator: some View {
        switch phase {
        case .running:
            ZStack {
                if let phoneControlPhase = state.presentation.phoneControlPhase, !phoneControlPhase.isExecuting {
                    Circle().stroke(AgentIslandPalette.line, lineWidth: 2)
                } else if let fraction = state.presentation.progressFraction {
                    Circle().stroke(AgentIslandPalette.line, lineWidth: 2)
                    arc(to: max(0.04, fraction), color: AgentIslandPalette.primary)
                } else {
                    spinningArcs(AgentIslandPalette.primary)
                }
                glyph(state.presentation.phoneControlPhase?.symbolName ?? state.presentation.stage.narrowSymbolName,
                      color: state.presentation.phoneControlPhase?.color ?? AgentIslandPalette.primary)
            }
        case .reconnecting:
            ZStack {
                spinningArcs(AgentIslandPalette.secondary)
                glyph("wifi.exclamationmark", color: AgentIslandPalette.secondary)
            }
        case .waitingForUser:
            badge("hand.raised.fill", fill: AgentIslandPalette.accent)
        case .completed:
            badge("checkmark", fill: AgentIslandPalette.ok)
        case .failed:
            badge(state.presentation.requiresPhoneOutcomeReview ? "questionmark" : "exclamationmark",
                  fill: state.presentation.requiresPhoneOutcomeReview ? AgentIslandPalette.accent : AgentIslandPalette.danger)
        case .stale:
            ZStack {
                Circle().stroke(AgentIslandPalette.line, lineWidth: 2)
                glyph("pause.fill", color: AgentIslandPalette.secondary)
            }
        case .cancelled:
            ZStack {
                Circle().stroke(AgentIslandPalette.line, lineWidth: 2)
                glyph("stop.fill", color: AgentIslandPalette.secondary)
            }
        }
    }

    private func arc(to end: Double, color: Color) -> some View {
        Circle().trim(from: 0, to: end)
            .stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round))
            .rotationEffect(.degrees(-90))
    }

    /// 与最小态的圆环一致：上、右两段四分之一弧，一实一淡，表示"在转"而不是进度。
    private func spinningArcs(_ color: Color) -> some View {
        ZStack {
            arc(to: 0.25, color: color)
            Circle().trim(from: 0.25, to: 0.5)
                .stroke(Color.white.opacity(0.3), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .rotationEffect(.degrees(-90))
        }
    }

    private func glyph(_ name: String, color: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(color)
    }

    private func badge(_ name: String, fill: Color) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .black))
            .foregroundStyle(.black)
            .frame(width: 22, height: 22)
            .background(fill, in: Circle())
    }
}

private extension AgentActivityStage {
    /// 窄岛圆环里的阶段图标，只在运行中用到；其余阶段由指示本身的形态表达。
    var narrowSymbolName: String {
        switch self {
        case .preparing: "ellipsis"
        case .thinking: "sparkle"
        case .searching: "magnifyingglass"
        case .readingSources: "books.vertical.fill"
        case .readingWeb: "globe"
        case .generating: "pencil"
        case .generatingImage: "photo.fill"
        case .organizing: "list.bullet"
        case .readingDocument: "doc.text.fill"
        case .updatingMemory: "brain.head.profile"
        case .runningTool: "wrench.and.screwdriver.fill"
        case .waitingForConfirmation: "hand.raised.fill"
        case .reconnecting: "wifi.exclamationmark"
        case .stale: "pause.fill"
        case .completed: "checkmark"
        case .failed: "exclamationmark"
        case .cancelled: "stop.fill"
        }
    }
}

/// 紧凑态左侧：当前状态。颜色只在待确认、完成、中断时出现。
struct AgentActivityCompactStatus: View {
    let state: AgentActivityAttributes.ContentState
    let phase: AgentActivityPhase

    var body: some View {
        HStack(spacing: 4) {
            icon
            Text(title)
        }
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(color)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        // 固定与右侧计时同宽（52pt）：系统提议更宽时取上限，长文案缩字而不撑宽，左右对称。
        .frame(maxWidth: 52, alignment: .leading)
        .padding(.leading, 4)
    }

    private var title: String {
        switch phase {
        case .running:
            state.presentation.localizedCompactStageTitle(languageCode: state.languageCode)
        case .reconnecting: copy("status.reconnecting", state)
        case .stale: copy("status.paused", state)
        case .waitingForUser: copy("status.confirm", state)
        case .completed: copy("status.done", state)
        case .failed: state.presentation.requiresPhoneOutcomeReview
            ? AgentPhoneControlActivityPhase.outcomeUnknown.localizedCompactTitle(languageCode: state.languageCode)
            : copy("status.interrupted", state)
        case .cancelled: copy("status.stopped", state)
        }
    }

    private var color: Color {
        switch phase {
        case .running: state.presentation.phoneControlPhase?.color ?? AgentIslandPalette.primary
        case .waitingForUser: AgentIslandPalette.accent
        case .completed: AgentIslandPalette.ok
        case .failed: state.presentation.requiresPhoneOutcomeReview ? AgentIslandPalette.accent : AgentIslandPalette.danger
        case .reconnecting, .stale, .cancelled: AgentIslandPalette.secondary
        }
    }

    @ViewBuilder
    private var icon: some View {
        switch phase {
        case .waitingForUser:
            Circle().fill(AgentIslandPalette.accent).frame(width: 6, height: 6)
        case .completed:
            Image(systemName: "checkmark").font(.system(size: 11, weight: .heavy))
        case .failed:
            Image(systemName: state.presentation.requiresPhoneOutcomeReview ? "questionmark" : "exclamationmark")
                .font(.system(size: 11, weight: .heavy))
        case .stale:
            Image(systemName: "pause.fill").font(.system(size: 10))
        case .running, .reconnecting, .cancelled:
            EmptyView()
        }
    }
}

/// 紧凑态右侧：计时。运行中走字，待确认计等待时长，终态和失联定格在总用时。
struct AgentActivityCompactTimer: View {
    let startedAt: Date
    let state: AgentActivityAttributes.ContentState
    let phase: AgentActivityPhase

    var body: some View {
        value
            .font(.system(size: 15, weight: .semibold))
            .monospacedDigit()
            .foregroundStyle(phase == .running || phase == .waitingForUser
                ? AgentIslandPalette.primary
                : AgentIslandPalette.secondary)
            .lineLimit(1)
            .minimumScaleFactor(0.7)
            // 计时文本理想宽度不定，固定宽度防止挤占左侧状态。
            .frame(width: 52, alignment: .trailing)
            .multilineTextAlignment(.trailing)
            // 与左侧状态的 4pt 对称。
            .padding(.trailing, 4)
            .environment(\.locale, activityLocale(state))
    }

    @ViewBuilder
    private var value: some View {
        switch phase {
        case .running, .reconnecting:
            Text(startedAt, style: .timer)
        case .waitingForUser:
            Text(state.updatedAt, style: .timer)
        case .stale, .completed, .failed, .cancelled:
            let seconds = max(0, state.updatedAt.timeIntervalSince(startedAt))
            Text(elapsedText(seconds, state))
        }
    }
}

// MARK: - 锁屏

struct LockScreenAgentActivityView: View {
    let attributes: AgentActivityAttributes
    let state: AgentActivityAttributes.ContentState
    let isStale: Bool

    private var phase: AgentActivityPhase {
        state.presentation.displayPhase(isStale: isStale)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
                AgentActivityMark(size: 28, faded: phase == .stale)
                AgentActivityHeadline(attributes: attributes, state: state, phase: phase, isLockScreen: true)
                AgentActivityTrailingFact(startedAt: attributes.startedAt, state: state, phase: phase)
                    .fixedSize()
                    .layoutPriority(1)
            }
            AgentActivityBody(attributes: attributes, state: state, phase: phase, showsContent: false, isLockScreen: true)
        }
        .padding(14)
        .overlay {
            if phase == .waitingForUser {
                ContainerRelativeShape()
                    .strokeBorder(AgentIslandPalette.accent.opacity(0.5), lineWidth: 1)
            }
        }
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }
}
