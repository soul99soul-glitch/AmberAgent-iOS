import SwiftUI

/// Shares the same pixel art and palettes as the phone without bundling bitmap assets.
struct DesktopPixelAgentIcon: View {
    @Environment(\.desktopWindowVisible) private var windowVisible
    let name: String
    var size: CGFloat = 24
    var running = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let identity = DesktopPixelAgent.spriteName(name)
        let sprite = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: identity)
        if running && !reduceMotion && windowVisible {
            TimelineView(.animation(minimumInterval: ChatSubAgentPixelSpriteLibrary.frameInterval(for: identity))) { context in
                let step = Int(context.date.timeIntervalSinceReferenceDate / ChatSubAgentPixelSpriteLibrary.frameInterval(for: identity))
                pixels(ChatSubAgentPixelSpriteLibrary.animatedLayers(forSprite: sprite, identity: identity, step: step))
            }
        } else {
            pixels(ChatSubAgentPixelSpriteLibrary.layers(forSprite: sprite, identity: identity))
        }
    }

    private func pixels(_ layers: [ChatSubAgentPixelSpriteLibrary.Layer]) -> some View {
        Canvas { context, bounds in
            let cell = floor(min(bounds.width, bounds.height) / 16)
            let originX = floor((bounds.width - cell * 16) / 2)
            let originY = floor((bounds.height - cell * 16) / 2)
            // Shared unit paths are MSB-left. Desktop has always rendered these masks LSB-left.
            let transform = CGAffineTransform(a: -cell, b: 0, c: 0, d: cell, tx: originX + 16 * cell, ty: originY)
            for layer in layers {
                context.fill(layer.unitPath.applying(transform), with: .color(layer.color))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// Desktop implementation for the shared sprite library; the iOS target provides its own shape.
struct HomePixelSitShape: Shape {
    let bits: [UInt16]

    func path(in rect: CGRect) -> Path {
        let cell = min(rect.width, rect.height) / 16
        let originX = rect.midX - 8 * cell
        let originY = rect.midY - 8 * cell
        var path = Path()
        for (row, mask) in bits.prefix(16).enumerated() {
            for column in 0..<16 where mask & (1 << (15 - column)) != 0 {
                path.addRect(CGRect(x: originX + CGFloat(column) * cell, y: originY + CGFloat(row) * cell,
                    width: cell, height: cell))
            }
        }
        return path
    }
}

struct DesktopPixelAgentReturnCapsule: View {
    let items: [DesktopPixelAgent.ReturnItem]
    private static let previewHeight: CGFloat = 168
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var expanded = false
    @State private var selectedID: String?
    @State private var overflowingID: String?
    @State private var fullReport: DesktopPixelAgent.ReturnItem?

    private var selectedItem: DesktopPixelAgent.ReturnItem? {
        items.first { $0.id == selectedID } ?? items.first
    }

    private var title: String {
        if let first = items.first, items.count == 1 {
            return first.name + (first.failureHint == nil ? "已归队" : "的任务结束了")
        }
        let returned = items.filter { $0.status == .completed }.count
        return returned == 0 ? "小队任务结束了" : "\(returned) 位帮手已归队"
    }

    private var animation: Animation? { reduceMotion ? nil : .easeInOut(duration: 0.22) }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(animation) { expanded.toggle() }
            } label: {
                HStack(spacing: 6) {
                    HStack(spacing: -6) {
                        ForEach(items.prefix(4)) { item in
                            DesktopPixelAgentIcon(name: item.name, size: 20)
                                .background(DesktopTheme.paper, in: Circle())
                        }
                    }
                    Text(title).font(.system(size: 11.5, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .rotationEffect(.degrees(expanded ? 180 : 0))
                }
                .foregroundStyle(DesktopTheme.inkSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(title)
            .accessibilityValue(expanded ? "已展开" : "已收起")

            if expanded, let selectedItem {
                VStack(alignment: .leading, spacing: 8) {
                    if items.count > 1 {
                        tabs(selected: selectedItem.id)
                        preview(selectedItem)
                    } else {
                        report(selectedItem)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: expanded ? 10 : 14))
        .sheet(item: $fullReport) { item in
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    DesktopPixelAgentIcon(name: item.name)
                    Text(item.name).font(.headline)
                    Spacer()
                    Button("完成") { fullReport = nil }.keyboardShortcut(.cancelAction)
                }
                Divider()
                ScrollView { report(item) }
            }
            .padding(20)
            .frame(width: 520, height: 420)
        }
    }

    private func tabs(selected: String) -> some View {
        ScrollView(.horizontal) {
            HStack(spacing: 5) {
                ForEach(items) { item in
                    Button {
                        withAnimation(animation) { selectedID = item.id }
                    } label: {
                        HStack(spacing: 4) {
                            DesktopPixelAgentIcon(name: item.name, size: 18)
                            Text(item.name).font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(item.id == selected ? DesktopTheme.accent : DesktopTheme.inkSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(item.id == selected ? DesktopTheme.accent.opacity(0.12) : DesktopTheme.paper, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(item.id == selected ? .isSelected : [])
                }
            }
        }
        .scrollIndicators(.hidden)
    }

    private func preview(_ item: DesktopPixelAgent.ReturnItem) -> some View {
        let overflows = overflowingID == item.id
        return VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topLeading) {
                report(item)
                    .onGeometryChange(for: Bool.self) { $0.size.height > Self.previewHeight } action: { overflows in
                        guard selectedItem?.id == item.id else { return }
                        overflowingID = overflows ? item.id : nil
                    }
                    .frame(height: Self.previewHeight, alignment: .topLeading)
                    .mask {
                        VStack(spacing: 0) {
                            Color.black
                            if overflows {
                                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                                    .frame(height: 28)
                            }
                        }
                    }
                    .accessibilityHidden(overflows)
                    .id(item.id)
                    .transition(reduceMotion ? .identity : .opacity)
            }
            .frame(height: Self.previewHeight, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())

            Button("查看完整") { fullReport = item }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesktopTheme.accent)
                .padding(.vertical, 4)
                .opacity(overflows ? 1 : 0)
                .disabled(!overflows)
                .accessibilityHidden(!overflows)
        }
    }

    private func report(_ item: DesktopPixelAgent.ReturnItem) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let hint = item.failureHint {
                Text(hint).font(.caption).foregroundStyle(DesktopTheme.inkSecondary)
            }
            if !item.text.isEmpty {
                DesktopMarkdown(text: item.text, fontSize: 13)
            } else if item.failureHint == nil {
                Text("暂无结果").font(.caption).foregroundStyle(DesktopTheme.inkSecondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// The topic/task identity is stable across refreshes and launches, with no I/O in view rendering.
struct DesktopPixelHelperBadge: View {
    let identity: String
    @State private var assignment: (key: String, name: String)?

    var body: some View {
        Group {
            if let assignment, assignment.key == identity {
                HStack(spacing: 4) {
                    DesktopPixelAgentIcon(name: assignment.name, size: 16)
                    Text(assignment.name)
                        .font(.system(size: 11))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                }
                .accessibilityLabel("像素帮手 \(assignment.name)")
            }
        }
        .task(id: identity) {
            guard !Task.isCancelled else { return }
            assignment = (identity, ChatSubAgentPixelSpriteLibrary.spriteName(for: identity))
        }
    }
}
