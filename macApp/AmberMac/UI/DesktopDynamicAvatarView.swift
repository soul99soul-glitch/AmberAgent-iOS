import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct DesktopBotAvatar: View {
    let emoji: String
    let asset: DesktopAvatarAsset?
    let size: CGFloat

    init(bot: DesktopSpecialistBot, size: CGFloat) {
        self.init(emoji: bot.avatarEmoji, asset: bot.avatarAsset, size: size)
    }

    init(emoji: String, asset: DesktopAvatarAsset?, size: CGFloat) {
        self.emoji = DesktopSpecialistBotStore.normalizeEmoji(emoji)
        self.asset = asset
        self.size = size
    }

    var body: some View {
        Group {
            if let asset {
                DesktopDynamicAvatarView(asset: asset, slot: .idle, size: size, preview: true, fallbackEmoji: emoji)
                    .id(asset.id)
            } else {
                Text(String(emoji.prefix(1))).font(.system(size: size * 0.54))
            }
        }
        .frame(width: size, height: size)
        .background(DesktopTheme.paperDeep, in: Circle())
        .clipShape(Circle())
        .overlay(Circle().strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
        .accessibilityHidden(true)
    }
}

struct DesktopDynamicAvatarView: View {
    let asset: DesktopAvatarAsset
    let slot: DesktopAvatarSlot
    let size: CGFloat
    var preview = false
    var freeze = false
    var fallbackEmoji: String? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var windowVisible = false
    private let decoder = DesktopAvatarDecoder.shared
    @State private var rendered: (id: UUID, image: CGImage)?

    private struct PlaybackKey: Equatable {
        let asset: DesktopAvatarAsset
        let playback: DesktopAvatarPlayback
    }

    var body: some View {
        let canAnimate = windowVisible && !reduceMotion && !freeze
        let key = PlaybackKey(asset: asset, playback: .resolve(slot: slot, canAnimate: canAnimate, preview: preview))
        Color.clear
            .overlay {
                if let rendered {
                    Image(decorative: rendered.image, scale: 1)
                        .resizable()
                        .scaledToFill()
                        .frame(width: size, height: size)
                        .clipShape(Circle())
                        .id(rendered.id)
                        .transition(.opacity)
                } else if let fallbackEmoji {
                    Text(String(fallbackEmoji.prefix(1))).font(.system(size: size * 0.54))
                } else if freeze {
                    Image("AmberMark").resizable().scaledToFill()
                        .frame(width: size, height: size).clipShape(Circle())
                }
            }
            .frame(width: size, height: size)
            .background {
                if !freeze {
                    DesktopWindowVisibility(requiresKeyWindow: true) { visible, _ in
                        if windowVisible != visible { windowVisible = visible }
                    }
                }
            }
            .task(id: key) { await play(key) }
            .accessibilityHidden(true)
    }

    private func play(_ key: PlaybackKey) async {
        guard let first = await decoder.prepare(key.asset, animate: key.playback != .poster), !Task.isCancelled else { return }
        if rendered?.id != key.asset.id, key.playback != .poster {
            withAnimation(.easeInOut(duration: 0.15)) {
                rendered = (key.asset.id, first.image)
            }
        } else {
            rendered = (key.asset.id, first.image)
        }
        guard first.count > 1, key.playback != .poster else { return }

        do {
            while !Task.isCancelled {
                if key.playback == .idle {
                    try await Task.sleep(for: .seconds(Double.random(in: DesktopAvatarPlayback.idleInterval)))
                }
                for index in 0..<first.count {
                    guard let frame = await decoder.frame(at: index, for: key.asset), !Task.isCancelled else { return }
                    if let image = frame.image { rendered = (key.asset.id, image) }
                    try await Task.sleep(for: .seconds(frame.delay))
                }
                if key.playback == .idle, !Task.isCancelled {
                    rendered = (key.asset.id, first.image)
                }
            }
        } catch is CancellationError {
            // SwiftUI cancels the prior task when the asset, mode, or window changes.
        } catch {}
    }
}

struct DesktopWindowVisibility: NSViewRepresentable {
    var requiresKeyWindow = false
    let onChange: (Bool, Int) -> Void

    func makeNSView(context: Context) -> Probe { Probe() }

    func updateNSView(_ view: Probe, context: Context) {
        view.onChange = onChange
        view.requiresKeyWindow = requiresKeyWindow
        view.reportVisibility()
    }

    final class Probe: NSView {
        var onChange: ((Bool, Int) -> Void)?
        var requiresKeyWindow = false
        private var lastVisible: Bool?
        private var lastRefreshRate: Int?
        private var notificationQueued = false

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            let center = NotificationCenter.default
            for event in [
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didChangeOcclusionStateNotification, NSWindow.didChangeScreenNotification,
                NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification,
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            ] {
                center.addObserver(self, selector: #selector(visibilityChanged(_:)), name: event, object: nil)
            }
            NSWorkspace.shared.notificationCenter.addObserver(
                self, selector: #selector(visibilityChanged(_:)),
                name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
            )
        }

        required init?(coder: NSCoder) { nil }

        deinit {
            NotificationCenter.default.removeObserver(self)
            NSWorkspace.shared.notificationCenter.removeObserver(self)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            reportVisibility()
        }

        @objc private func visibilityChanged(_ note: Notification) {
            if let eventWindow = note.object as? NSWindow, eventWindow !== window { return }
            reportVisibility()
        }

        func reportVisibility() {
            guard !notificationQueued else { return }
            notificationQueued = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.notificationQueued = false
                let visible = self.window.map {
                    (!self.requiresKeyWindow || $0.isKeyWindow) && !$0.isMiniaturized && $0.occlusionState.contains(.visible)
                } == true && NSApp.isActive
                let refreshRate = self.window?.screen?.maximumFramesPerSecond ?? 60
                guard visible != self.lastVisible || refreshRate != self.lastRefreshRate else { return }
                self.lastVisible = visible
                self.lastRefreshRate = refreshRate
                self.onChange?(visible, refreshRate)
            }
        }
    }
}

struct DesktopAvatarSettingsCard: View {
    private let store = DesktopAvatarStore.shared
    @Environment(\.colorScheme) private var colorScheme
    @State private var selected = DesktopAvatarSlot.idle
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("动态头像").font(.system(size: 14, weight: .semibold)).foregroundStyle(DesktopTheme.ink)
            Text("在此 Mac 上为四种状态选择图片。点击状态可预览。")
                .font(.system(size: 12)).foregroundStyle(DesktopTheme.inkTertiary)
            HStack(spacing: 16) {
                Group {
                    if let asset = store.asset(for: selected) {
                        DesktopDynamicAvatarView(asset: asset, slot: selected, size: 88, preview: true)
                    } else {
                        DesktopAmberMark(size: 52, taps: .constant(0))
                    }
                }
                .frame(width: 88, height: 88)
                .background(DesktopTheme.paperDeep, in: Circle())
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(DesktopAvatarSlot.allCases) { slot in
                        HStack(spacing: 8) {
                            Button {
                                selected = slot
                            } label: {
                                Label(slot.title, systemImage: selected == slot ? "largecircle.fill.circle" : "circle")
                                    .foregroundStyle(selected == slot ? DesktopTheme.accentInk : DesktopTheme.ink)
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected == slot ? .isSelected : [])
                            Spacer()
                            Button(store.assets[slot] == nil ? "导入…" : "替换…") { chooseImage(for: slot) }
                            if store.assets[slot] != nil {
                                Button("清除", role: .destructive) {
                                    do { try store.clear(slot) }
                                    catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                        .frame(minHeight: 28)
                    }
                }
                .controlSize(.small)
                .disabled(!store.importingSlots.isEmpty)
            }
        }
        .padding(14)
        .background(DesktopTheme.raised(colorScheme), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(DesktopTheme.border(colorScheme)))
        .alert("头像操作未完成", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("知道了") { error = nil }
        } message: {
            Text(error ?? "")
        }
    }

    private func chooseImage(for slot: DesktopAvatarSlot) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            selected = slot
            Task { @MainActor in
                do { try await store.importImage(url, into: slot) }
                catch { self.error = error.localizedDescription }
            }
        }
    }
}

struct DesktopStabilizedAvatarBadge: View {
    let rawSlot: DesktopAvatarSlot
    let isExplicitHandoff: Bool
    let waitsForInput: Bool
    let blocked: Bool
    let size: CGFloat

    private struct Signal: Equatable {
        let slot: DesktopAvatarSlot
        let isExplicitHandoff: Bool
        let immediateIdle: Bool
    }

    @State private var stabilizer = DesktopAvatarStateStabilizer(
        initialSlot: .idle,
        now: ProcessInfo.processInfo.systemUptime
    )

    var body: some View {
        let store = DesktopAvatarStore.shared
        let slot = (waitsForInput || blocked) ? .idle : stabilizer.displayedSlot
        let signal = Signal(
            slot: rawSlot,
            isExplicitHandoff: isExplicitHandoff,
            immediateIdle: waitsForInput || blocked
        )

        Group {
            if let asset = store.asset(for: slot) ?? ((waitsForInput || blocked) ? store.asset(for: .working) : nil) {
                DesktopDynamicAvatarView(asset: asset, slot: slot, size: size, freeze: waitsForInput || blocked)
                    .accessibilityLabel(slot.title)
            }
        }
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
