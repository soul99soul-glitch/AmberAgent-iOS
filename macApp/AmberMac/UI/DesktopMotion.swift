import AppKit
import SwiftUI

/// The Amber mark. Breathes softly on the empty state; five quick taps release a drop of resin
/// that falls and settles — a small reward for the curious.
struct DesktopAmberMark: View {
    let size: CGFloat
    @Binding var taps: Int
    var breathes = false
    @Environment(\.desktopWindowVisible) private var windowVisible
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var glow = false
    @State private var drop = false
    @State private var wobble = false
    @State private var lastTap = Date.distantPast

    private var mark: some View {
        Group {
            if let nsImage = NSImage(named: "AmberMark") {
                Image(nsImage: nsImage).resizable().interpolation(.high)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            } else {
                DesktopAmberEmblem(size: size)
            }
        }
    }

    var body: some View {
        Group {
            if breathes {
                mark.background {
                    Canvas { context, bounds in
                        guard let symbol = context.resolveSymbol(id: 0) else { return }
                        context.addFilter(.shadow(color: DesktopTheme.honey, radius: size * 0.35, y: size * 0.05,
                            options: .shadowOnly))
                        context.draw(symbol, at: CGPoint(x: bounds.width / 2, y: bounds.height / 2))
                    } symbols: {
                        mark.tag(0)
                    }
                    .frame(width: size * 4, height: size * 4)
                    .drawingGroup()
                    .opacity(glow ? 0.85 : 0.25)
                    .allowsHitTesting(false)
                }
            } else {
                mark.shadow(color: DesktopTheme.honey.opacity(0.25), radius: size * 0.14, y: size * 0.05)
            }
        }
        .rotationEffect(.degrees(wobble ? -8 : 0), anchor: .bottom)
            .overlay(alignment: .bottom) {
                Circle()
                    .fill(RadialGradient(colors: [DesktopTheme.accent, DesktopTheme.honey], center: .init(x: 0.35, y: 0.3), startRadius: 0, endRadius: size * 0.12))
                    .frame(width: size * 0.18, height: size * 0.22)
                    .offset(y: drop ? size * 1.4 : -size * 0.2)
                    .scaleEffect(drop ? 1 : 0.4)
                    .opacity(drop ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .onChange(of: breathes && windowVisible && !reduceMotion, initial: true) { _, active in
                withAnimation(active ? .easeInOut(duration: 2.4).repeatForever(autoreverses: true) : nil) {
                    glow = active
                }
            }
            .onTapGesture {
                taps = Date().timeIntervalSince(lastTap) < 0.6 ? taps + 1 : 1
                lastTap = Date()
                withAnimation(.spring(response: 0.18, dampingFraction: 0.3)) { wobble = true }
                withAnimation(.spring(response: 0.3, dampingFraction: 0.5).delay(0.12)) { wobble = false }
                if taps >= 5 {
                    taps = 0
                    drop = false
                    withAnimation(.easeIn(duration: 0.9)) { drop = true }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.1) { drop = false }
                }
            }
            .accessibilityHidden(true)
    }
}

/// Unified entrance transition for every newly appearing element in the chat transcript.
/// Paint-only (opacity + subtle upward offset): layout sees the final frame from the first frame,
/// so scrolling and surrounding rows never jump. History, reuse, and in-place updates never replay.
struct DesktopBubbleEntrance: ViewModifier {
    enum Style {
        static let duration: Double = 0.28
        static let reducedDuration: Double = 0.16
        static let offsetY: CGFloat = 8
        static let initialOpacity: Double = 0

        static func animation(reduceMotion: Bool) -> Animation {
            reduceMotion
                ? .easeOut(duration: reducedDuration)
                : .timingCurve(0.16, 1.0, 0.3, 1.0, duration: duration)
        }
    }

    let ticket: DesktopBubbleArrivals.Ticket?
    let part: DesktopBubbleArrivals.Part
    init(_ ticket: DesktopBubbleArrivals.Ticket?, part: DesktopBubbleArrivals.Part = .row) {
        self.ticket = ticket
        self.part = part
    }

    static func initialOffset(for part: DesktopBubbleArrivals.Part, reduceMotion: Bool) -> CGFloat {
        reduceMotion ? 0 : Style.offsetY
    }

    func body(content: Content) -> some View {
        if let ticket {
            content.modifier(DesktopActiveBubbleEntrance(ticket: ticket, part: part))
        } else {
            content
        }
    }
}

private struct DesktopActiveBubbleEntrance: ViewModifier {
    let ticket: DesktopBubbleArrivals.Ticket
    let part: DesktopBubbleArrivals.Part
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var visible: Bool

    init(ticket: DesktopBubbleArrivals.Ticket, part: DesktopBubbleArrivals.Part) {
        self.ticket = ticket
        self.part = part
        _visible = State(initialValue: !ticket.pending(part))
    }

    func body(content: Content) -> some View {
        let startY = DesktopBubbleEntrance.initialOffset(for: part, reduceMotion: reduceMotion)
        let entering = !visible
        content
            // Move only the rendered element. The scroll follower sees its final frame throughout.
            .opacity(entering ? DesktopBubbleEntrance.Style.initialOpacity : 1)
            .offset(y: entering ? startY : 0)
            .onAppear {
                guard !visible else { return }
                guard ticket.claim(part) else { visible = true; return }
                // Commit the initial opacity/offset frame before starting the entrance curve so
                // AppKit/SwiftUI never coalesces insertion and target state into a single snap.
                let reduce = reduceMotion
                DispatchQueue.main.async {
                    var transaction = Transaction(animation: DesktopBubbleEntrance.Style.animation(reduceMotion: reduce))
                    transaction.disablesAnimations = false
                    withTransaction(transaction) {
                        visible = true
                    }
                }
            }
    }
}

/// While a reply streams in, a soft Claude Desktop warm-gray shimmer travels along its leading edge.
struct DesktopStreamingEdge: ViewModifier {
    @Environment(\.desktopWindowVisible) private var windowVisible
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .leading) {
            Group {
                if active {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: reduceMotion || !windowVisible)) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let phase: CGFloat = reduceMotion ? 0.5 : CGFloat(0.5 * (1.0 - cos(t * .pi / 1.6)))
                        GeometryReader { proxy in
                            let barHeight = min(proxy.size.height, max(24, proxy.size.height * 0.35))
                            Rectangle()
                                .fill(LinearGradient(colors: [.clear, DesktopTheme.inkTertiary.opacity(0.38), .clear], startPoint: .top, endPoint: .bottom))
                                .frame(width: 1.5, height: barHeight)
                                .offset(y: phase * max(0, proxy.size.height - barHeight))
                        }
                    }
                    .frame(width: 1.5)
                    .offset(x: -16)
                    .transition(.opacity)
                }
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: active)
        }
    }
}

/// Segmented switcher: a paper chip slides under the chosen option (replaces the system segmented picker,
/// which jumps without motion and paints a solid accent block).
struct DesktopSegmented<Value: Hashable>: View {
    let options: [(value: Value, title: String)]
    @Binding var selection: Value
    var expands = false
    @Namespace private var chip
    @State private var hovered: Value?
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.value) { option in
                let selected = option.value == selection
                Button {
                    withAnimation(.spring(response: 0.32, dampingFraction: 0.82)) { selection = option.value }
                } label: {
                    Text(option.title)
                        .font(.system(size: 13, weight: selected ? .medium : .regular))
                        .foregroundStyle(selected ? DesktopTheme.ink : (hovered == option.value ? DesktopTheme.inkSecondary : DesktopTheme.inkTertiary))
                        .lineLimit(1)
                        .padding(.horizontal, 14)
                        .frame(maxWidth: expands ? .infinity : nil)
                        .frame(height: 26)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(DesktopTheme.card)
                                    .shadow(color: .black.opacity(0.08), radius: 1.5, y: 1)
                                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(DesktopTheme.hairline))
                                    .matchedGeometryEffect(id: "chip", in: chip)
                            }
                        }
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .onHover { hovered = $0 ? option.value : (hovered == option.value ? nil : hovered) }
                .accessibilityAddTraits(selected ? [.isSelected] : [])
            }
        }
        .padding(2)
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(DesktopTheme.hairline))
        .opacity(enabled ? 1 : 0.5)
        .fixedSize(horizontal: !expands, vertical: true)
    }
}

/// Tab content swap: the incoming page drifts in from the side of the chosen tab.
struct DesktopTabTransition: ViewModifier {
    let forward: Bool
    func body(content: Content) -> some View {
        content.transition(.asymmetric(
            insertion: .opacity.combined(with: .offset(x: forward ? 14 : -14)),
            removal: .opacity))
    }
}

/// Live strip above the composer while a council / sub-agent run started from the composer works.
struct DesktopCollaborationProgress: View {
    let run: DesktopCollaborationRun
    let onOpen: () -> Void
    let onStop: () -> Void

    private var active: DesktopCollaborationOutput? { run.outputs.last { $0.status == .running } }
    private var done: Int { run.outputs.filter { $0.status.isTerminal }.count }

    var body: some View {
        HStack(spacing: 12) {
            if run.isCouncil {
                DesktopPulse()
            } else if let member = active ?? run.outputs.first {
                DesktopPixelAgentIcon(name: member.name, size: 32, running: active != nil)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(run.isCouncil ? "模型议会进行中" : active.map { "\(DesktopPixelAgent.displayName($0.name))在帮你查" } ?? "小队准备出发")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(DesktopTheme.ink)
                Text(run.isCouncil
                    ? active.map { "\($0.name) 正在发言" } ?? (run.outputs.isEmpty ? "主持人正在安排席位…" : "正在综合结论…")
                    : run.objective)
                    .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeOut(duration: 0.2), value: active?.id)
            }
            Spacer(minLength: 8)
            if !run.outputs.isEmpty {
                Text("\(done)/\(run.outputs.count)").font(.system(size: 12).monospacedDigit()).foregroundStyle(DesktopTheme.inkTertiary)
            }
            Button("查看", action: onOpen).buttonStyle(.desktopActionPill)
            Button("停止", action: onStop).buttonStyle(.desktopActionPill)
        }
        .padding(.horizontal, 14)
        .frame(height: 48)
        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 10))
        .background(DesktopTheme.glow(RoundedRectangle(cornerRadius: 10)))
    }
}

/// Streaming text: characters past `settled` fade (and lift 3pt) in over `duration`. Glyphs already shown draw as-is,
/// so only the arriving tail animates and nothing earlier flickers.
struct DesktopStreamingFade: TextRenderer, Animatable {
    /// Number of characters that were visible before this update.
    var settled: Int
    /// 0 → 1 as the new tail appears.
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        let total = layout.reduce(0) { lines, line in lines + line.reduce(0) { $0 + $1.count } }
        let tail = max(1, total - settled)
        var index = 0
        for line in layout {
            let count = line.reduce(0) { $0 + $1.count }
            if count <= settled - index {
                context.draw(line)
                index += count
                continue
            }
            for run in line {
                if run.count <= settled - index {
                    context.draw(run)
                    index += run.count
                    continue
                }
                for glyph in run {
                    let position = index
                    index += 1
                    guard position >= settled else { context.draw(glyph); continue }
                    // Stagger across the tail with pure opacity (no vertical offset) so lines never bob while streaming.
                    let local = min(1, max(0, progress * 1.6 - Double(position - settled) / Double(tail) * 0.6))
                    var copy = context
                    copy.opacity = local
                    copy.draw(glyph)
                }
            }
        }
    }
}

/// Applies the fade to a paragraph-like Text while its message streams; static otherwise.
struct DesktopStreamingTextModifier: ViewModifier {
    let text: String
    let active: Bool
    let visibleCount: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var shownVisibleCount = 0
    @State private var settled = 0
    @State private var progress = 1.0
    @State private var shown = ""

    func body(content: Content) -> some View {
        Group {
            if active || progress < 1 {
                content.textRenderer(DesktopStreamingFade(settled: active ? settled : .max, progress: active ? progress : 1))
            } else {
                content
            }
        }
        .onChange(of: text, initial: true) { old, new in
            guard active, new.count > shown.count, new.hasPrefix(shown) else {
                shown = new; shownVisibleCount = visibleCount; settled = active ? visibleCount : 0; progress = 1; return
            }
            // Boundary in rendered characters (markdown markers removed, a formula draws as one image).
            settled = shownVisibleCount
            shown = new
            shownVisibleCount = visibleCount
            progress = 0
            withAnimation(.easeOut(duration: reduceMotion ? 0.1 : 0.35)) { progress = 1 }
        }
    }
}

/// Claude Desktop style soft warm-gray shimmer across active thinking/status labels:
/// a gentle luminance wave that never glares or changes color saturation.
struct DesktopSoftShimmer: ViewModifier {
    @Environment(\.desktopWindowVisible) private var windowVisible
    let active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        if active && !reduceMotion && windowVisible {
            content
                .overlay {
                    TimelineView(.animation(minimumInterval: 1.0 / 24.0)) { context in
                        let cycle = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                        let phase = CGFloat(-0.6 + 1.8 * cycle)
                        GeometryReader { proxy in
                            LinearGradient(
                                colors: [.clear, DesktopTheme.ink.opacity(0.45), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: max(36, proxy.size.width * 0.55))
                            .offset(x: phase * proxy.size.width * 1.6)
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

/// Thinking card: a fixed-height window while it streams (growth scrolls inside, never pushes the answer),
/// softly folds when the answer begins, and toggles with an eased height change.
struct DesktopReasoningCard: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let reasoning: String
    let thinking: Bool
    let streaming: Bool
    let autoExpand: Bool
    let defaultExpanded: Bool
    let font: Font
    /// Owned by the transcript per message, so the choice survives the row being swapped for a placeholder.
    @Binding var expanded: Bool?
    @State private var hovering = false

    private var isExpanded: Bool { expanded ?? (thinking ? autoExpand : defaultExpanded) }
    private var maxHeight: CGFloat { streaming ? 180 : 320 }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(reduceMotion ? nil : .smooth(duration: 0.28)) { expanded = !isExpanded }
            } label: {
                HStack(spacing: 6) {
                    DesktopReasoningGlyph(thinking: thinking)
                    Text(thinking ? "正在思考…" : "思考过程")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(hovering || isExpanded ? DesktopTheme.inkSecondary : DesktopTheme.inkTertiary)
                        .modifier(DesktopSoftShimmer(active: thinking))
                        .contentTransition(.opacity)
                    Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering || isExpanded ? DesktopTheme.hover : DesktopTheme.paperDeep.opacity(0.65))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .accessibilityLabel(isExpanded ? "收起思考过程" : "展开思考过程")

            ScrollViewReader { proxy in
                ScrollView(.vertical) {
                    Text(streaming ? Self.visibleTail(reasoning) : reasoning)
                        .font(font)
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineSpacing(4)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 6)
                        .id("reasoning-end")
                }
                .defaultScrollAnchor(.bottom)
                .scrollIndicators(.never)
                .frame(maxHeight: maxHeight)
                .fixedSize(horizontal: false, vertical: true)
                .mask {
                    LinearGradient(stops: [.init(color: .clear, location: 0), .init(color: .black, location: 0.08),
                        .init(color: .black, location: 0.92), .init(color: streaming ? .clear : .black, location: 1)],
                        startPoint: .top, endPoint: .bottom)
                }
                .padding(.leading, 12)
                .overlay(alignment: .leading) { Rectangle().fill(DesktopTheme.hairlineStrong).frame(width: 1) }
                .padding(.top, 4)
                .onChange(of: reasoning) { if streaming { proxy.scrollTo("reasoning-end", anchor: .bottom) } }
            }
            // Height collapses to zero instead of removing the view, so folding is an eased ramp, not a jump.
            .frame(maxHeight: isExpanded ? .infinity : 0, alignment: .top)
            .opacity(isExpanded ? 1 : 0)
            .clipped()
        }
        .onChange(of: thinking) { _, now in
            // Let the transcript reconcile the final height once.
            if !now, autoExpand, expanded == nil, !defaultExpanded {
                expanded = false
            }
        }
    }
}

extension DesktopReasoningCard {
    /// While streaming, the card is a 180pt bottom-anchored window that re-scrolls to the end on every chunk, so only
    /// the tail can ever be seen. Laying out just the tail keeps each chunk's cost flat instead of growing with the
    /// whole chain of thought; the full text returns when the stream ends. Cuts at a line break so wrapping matches.
    static func visibleTail(_ reasoning: String, limit: Int = 2400) -> String {
        guard reasoning.count > limit else { return reasoning }
        let tail = reasoning.suffix(limit)
        guard let newline = tail.firstIndex(of: "\n") else { return String(tail) }
        return String(tail[tail.index(after: newline)...])
    }
}

/// Follow-the-tail motor. Tracks the live bottom offset without fighting SwiftUI layout:
/// - Small incremental growth (<= 44pt) snaps cleanly in one step (zero spring oscillation).
/// - Larger segmented block arrivals glide smoothly toward the live bottom without overshooting.
/// - Never latches a stale max target above the real bottom when heights settle/collapse.
/// - Stops immediately when the user scrolls away.
@MainActor final class DesktopScrollFollower {
    struct Geometry: Equatable {
        var offset: CGFloat
        var bottom: CGFloat
        var atBottom: Bool { bottom - offset <= 2 }

        static func measure(_ geometry: ScrollGeometry) -> Self {
            // ScrollPosition.y starts at zero. SwiftUI already excludes both margins from containerSize.
            .init(offset: geometry.contentOffset.y + geometry.contentInsets.top,
                  bottom: max(0, geometry.contentSize.height - geometry.containerSize.height))
        }
    }

    private var target: CGFloat = 0
    private var virtual: CGFloat?
    private var velocity: CGFloat = 0
    private var timer: Timer?
    private var write: ((CGFloat) -> Void)?
    private var lastTick = ContinuousClock.now
    private var pendingSnap: UUID?

    func update(target newTarget: CGFloat, actual: CGFloat, following: Bool, reduceMotion: Bool, refreshRate: Int, write: @escaping (CGFloat) -> Void) {
        guard following else { stop(); return }
        self.write = write
        let clampedTarget = max(0, newTarget)
        target = clampedTarget

        let delta = clampedTarget - actual
        // Deadband avoids subpixel layout feedback loops.
        if abs(delta) <= 1.0 {
            stop()
            return
        }

        // Small single-line / incremental growth or height contraction: coalesce onto one async non-animated snap
        // so scrollPosition is never mutated re-entrantly inside onScrollGeometryChange.
        if reduceMotion || delta < 0 || (timer == nil && delta <= 44) {
            timer?.invalidate(); timer = nil
            virtual = clampedTarget
            velocity = 0
            scheduleSnap()
            return
        }

        // A queued small correction must never inherit a later glide's destination.
        if pendingSnap != nil {
            pendingSnap = nil
            virtual = nil
        }
        if timer == nil || virtual == nil {
            virtual = actual
            velocity = 0
        } else if let current = virtual {
            if actual > current + 1.0 { virtual = actual }
            if current > clampedTarget { virtual = clampedTarget; velocity = 0 }
        }

        guard timer == nil, abs(target - (virtual ?? actual)) > 1.0 else { return }
        lastTick = .now
        let tickHz = Double(min(120, max(1, refreshRate)))
        let timer = Timer(timeInterval: 1.0 / tickHz, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate(); timer = nil
        pendingSnap = nil
        virtual = nil; velocity = 0; target = 0; write = nil
    }

    private func scheduleSnap() {
        guard pendingSnap == nil else { return }
        let token = UUID()
        pendingSnap = token
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingSnap == token else { return }
            self.pendingSnap = nil
            guard let write = self.write else { return }
            let destination = self.target
            self.virtual = destination
            self.velocity = 0
            write(destination)
        }
    }

    func tick(now: ContinuousClock.Instant = .now) {
        guard let current = virtual, let write else { stop(); return }
        let dt = min(1.0 / 30, max(1.0 / 120, (now - lastTick) / .seconds(1)))
        lastTick = now
        let distance = target - current
        if distance <= 1.0 {
            write(target)
            timer?.invalidate(); timer = nil
            virtual = target; velocity = 0
            return
        }
        // Critically damped glide: ω = 2/τ with τ ≈ 70ms — smooth for large segmented blocks, never overshoots.
        let omega: CGFloat = 2 / 0.07
        // Analytic step keeps the same decay at 60/120 Hz and after a delayed tick.
        let decay = exp(-omega * dt)
        let slope = omega * distance - velocity
        let next = min(target, target - (distance + slope * dt) * decay)
        velocity = (velocity + omega * slope * dt) * decay
        if abs(target - next) <= 1.0 {
            write(target)
            timer?.invalidate(); timer = nil
            virtual = target; velocity = 0
            return
        }
        virtual = next
        write(next)
    }
}
