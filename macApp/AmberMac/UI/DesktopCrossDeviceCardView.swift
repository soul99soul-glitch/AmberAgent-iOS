import AppKit
import SwiftUI

// MARK: - Stable Action Router for macOS Cross-Device Cards

@MainActor
final class DesktopCrossDeviceCardActionRouter {
    static let shared = DesktopCrossDeviceCardActionRouter()

    var onRefreshScreen: ((CrossDeviceCard) async -> Void)?
    var onLoadFile: ((CrossDeviceCard) async -> URL?)?
    var onOpenFile: ((CrossDeviceCard) -> Void)?
    var onSendFileToAgent: ((CrossDeviceCard) async -> Void)?
    var onResolveApproval: ((CrossDeviceCard, String) async -> Void)?
    var onContinueHandoff: ((CrossDeviceCard) async -> Void)?
}

// MARK: - Unified Interactive `crossDeviceCard` View (macOS)

struct DesktopCrossDeviceDestructivePillStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { Label(configuration: configuration) }
    private struct Label: View {
        let configuration: Configuration
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(DesktopTheme.danger)
                .padding(.horizontal, 10)
                .frame(height: 25)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering && enabled ? DesktopTheme.danger.opacity(0.14) : DesktopTheme.danger.opacity(0.07))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DesktopTheme.danger.opacity(hovering && enabled ? 0.42 : 0.25), lineWidth: 0.75)
                )
                .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.42)
                .scaleEffect(configuration.isPressed && enabled ? 0.97 : 1)
                .animation(.easeOut(duration: 0.14), value: hovering)
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                .onHover { hovering = $0 }
        }
    }
}

struct DesktopCrossDeviceCardView: View, Equatable {
    let card: CrossDeviceCard
    let assistantDisplayName: String
    let highlighted: Bool

    @State private var isExpanded = false
    @State private var isBusy = false
    @State private var showingFullImage = false
    @State private var loadedScreenImage: NSImage?
    @State private var resultImages: [String: NSImage] = [:]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.card == rhs.card
            && lhs.assistantDisplayName == rhs.assistantDisplayName
            && lhs.highlighted == rhs.highlighted
    }

    private var effectiveStatus: CrossDeviceCard.Status {
        guard card.status == .pending else { return card.status }
        let nowMs = Int64(Date().timeIntervalSince1970 * 1_000)
        switch card.kind {
        case .approval:
            if let expiresAt = card.payload.expiresAt, expiresAt <= nowMs {
                return .expired
            }
        case .handoff:
            if card.payload.direction == "in", (card.createdAt + 900_000) <= nowMs {
                return .expired
            }
        default:
            break
        }
        return card.status
    }

    private var effectiveStatusDisplayText: String {
        switch effectiveStatus {
        case .pending: return "等待处理"
        case .running: return "进行中"
        case .done: return "已完成"
        case .failed: return "未完成"
        case .expired: return "已过期"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 7) {
                Circle()
                    .fill(
                        RadialGradient(
                            colors: [DesktopTheme.accent, DesktopTheme.honeyEdge],
                            center: .topLeading,
                            startRadius: 0,
                            endRadius: 8
                        )
                    )
                    .frame(width: 7, height: 7)
                    .accessibilityHidden(true)
                Text(card.attributedAuthorName(baseName: assistantDisplayName))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(1)
            }

            VStack(alignment: .leading, spacing: 10) {
                headerRow
                cardBody
            }
            .padding(14)
            .frame(maxWidth: 560, alignment: .leading)
            .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(highlighted ? DesktopTheme.accent : DesktopTheme.hairline, lineWidth: highlighted ? 1.5 : 1)
            )
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .task(id: card.payload.imageRef) {
            loadedScreenImage = card.payload.imageRef.flatMap { NSImage(contentsOfFile: $0) }
        }
        .sheet(isPresented: $showingFullImage) {
            if let nsImage = loadedScreenImage {
                VStack(spacing: 12) {
                    HStack {
                        Text(card.title).font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Button("关闭") { showingFullImage = false }
                            .buttonStyle(.desktopActionPill)
                    }
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 720, maxHeight: 540)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .padding(18)
                .frame(minWidth: 520, minHeight: 420)
                .background(DesktopTheme.paper)
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 9) {
            Image(systemName: kindSymbol)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.accent)
                .frame(width: 24, height: 24)
                .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .accessibilityHidden(true)
            Text(card.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Text(effectiveStatusDisplayText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 2.5)
                .background(statusColor.opacity(0.12), in: Capsule())
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private var kindSymbol: String {
        switch card.kind {
        case .screen: return "display"
        case .result: return "checkmark.circle"
        case .file: return "doc.fill"
        case .approval: return "checkmark.shield"
        case .handoff: return "arrow.triangle.branch"
        }
    }

    private var statusColor: Color {
        switch effectiveStatus {
        case .done: return DesktopTheme.success
        case .pending, .running: return DesktopTheme.accent
        case .failed: return DesktopTheme.danger
        case .expired: return DesktopTheme.inkTertiary
        }
    }

    @ViewBuilder
    private var cardBody: some View {
        switch card.kind {
        case .screen:
            if let nsImage = loadedScreenImage {
                Button { showingFullImage = true } label: {
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
                        )
                        .frame(maxWidth: .infinity, maxHeight: 260, alignment: .leading)
                }
                .buttonStyle(.plain)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "photo")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                    Text("屏幕画面已保存")
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            HStack(spacing: 8) {
                if loadedScreenImage != nil {
                    Button("查看大图") { showingFullImage = true }
                        .buttonStyle(.desktopActionPill)
                }
                Button(isBusy ? "刷新中…" : "再看一次") {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await DesktopCrossDeviceCardActionRouter.shared.onRefreshScreen?(card)
                        isBusy = false
                    }
                }
                .buttonStyle(.desktopProminent)
                .disabled(isBusy)
            }

        case .result:
            let summary = card.payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = card.payload.detailText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasMore = (!detail.isEmpty && detail != summary) || (summary.isEmpty && detail.count > 120)
            if !summary.isEmpty && !isExpanded {
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.ink)
                    .lineLimit(isExpanded ? nil : 3)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let attachments = card.payload.attachments, !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(attachments) { att in
                        if let preview = resultImages[att.id] {
                            Image(nsImage: preview)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
                                )
                                .frame(maxWidth: .infinity, maxHeight: 180, alignment: .leading)
                        }
                        Button {
                            DesktopCrossDeviceCardActionRouter.shared.onOpenFile?(card.fileCard(for: att))
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: att.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(DesktopTheme.accent)
                                Text(att.name)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(DesktopTheme.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 8)
                                if let size = att.sizeBytes, size > 0 {
                                    Text(CrossDeviceCard.formatByteSize(size))
                                        .font(.system(size: 11).monospacedDigit())
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .task(id: att.id) {
                            guard att.mimeType.hasPrefix("image/"), resultImages[att.id] == nil,
                                  let url = await DesktopCrossDeviceCardActionRouter.shared.onLoadFile?(card.fileCard(for: att)) else { return }
                            resultImages[att.id] = NSImage(contentsOfFile: url.path)
                        }
                    }
                }
            }
            if hasMore {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(isExpanded ? "收起全文" : "展开全文")
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.accent)
                }
                .buttonStyle(.plain)
            }

        case .file:
            let name = (card.payload.name ?? card.title).trimmingCharacters(in: .whitespacesAndNewlines)
            let titleTrimmed = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let sizeText = card.payload.sizeBytes.map(CrossDeviceCard.formatByteSize) ?? ""
            let typeText = CrossDeviceCapabilityDisplay.humanFileType(mimeType: card.payload.mimeType, filename: name)
            let meta = [sizeText, typeText].filter { !$0.isEmpty }.joined(separator: " · ")

            if (!name.isEmpty && name != titleTrimmed) || !meta.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if !name.isEmpty && name != titleTrimmed {
                        Text(name)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DesktopTheme.ink)
                    }
                    if !meta.isEmpty {
                        Text(meta)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
            }
            HStack(spacing: 8) {
                Button("打开") {
                    DesktopCrossDeviceCardActionRouter.shared.onOpenFile?(card)
                }
                .buttonStyle(.desktopActionPill)

                Button(isBusy ? "处理中…" : "交给 Agent 处理") {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await DesktopCrossDeviceCardActionRouter.shared.onSendFileToAgent?(card)
                        isBusy = false
                    }
                }
                .buttonStyle(.desktopProminent)
                .disabled(isBusy)
            }

        case .approval:
            if let summary = card.payload.actionSummary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if effectiveStatus == .pending {
                if card.payload.requiresLocalApproval == true {
                    HStack(spacing: 6) {
                        Image(systemName: "laptopcomputer")
                            .font(.system(size: 11.5, weight: .semibold))
                        Text("请到 Mac 上处理")
                            .font(.system(size: 12, weight: .medium))
                    }
                    .foregroundStyle(DesktopTheme.accentInk)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(DesktopTheme.honeyEdge, lineWidth: 0.75))
                } else {
                    HStack(spacing: 8) {
                        Button("批准") {
                            guard !isBusy else { return }
                            isBusy = true
                            Task {
                                await DesktopCrossDeviceCardActionRouter.shared.onResolveApproval?(card, "approve")
                                isBusy = false
                            }
                        }
                        .buttonStyle(.desktopProminent)
                        .disabled(isBusy)

                        Button("拒绝", role: .destructive) {
                            guard !isBusy else { return }
                            isBusy = true
                            Task {
                                await DesktopCrossDeviceCardActionRouter.shared.onResolveApproval?(card, "deny")
                                isBusy = false
                            }
                        }
                        .buttonStyle(DesktopCrossDeviceDestructivePillStyle())
                        .disabled(isBusy)
                    }
                }
            }

        case .handoff:
            let isIncoming = card.payload.direction == "in"
            if let summary = card.payload.summary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isIncoming && effectiveStatus == .pending {
                HStack(spacing: 8) {
                    if let count = card.payload.messageCount, count > 0 {
                        Text("已附带 \(count) 条近期对话")
                            .font(.system(size: 11.5))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                    Spacer()
                    Button("继续") {
                        guard !isBusy else { return }
                        isBusy = true
                        Task {
                            await DesktopCrossDeviceCardActionRouter.shared.onContinueHandoff?(card)
                            isBusy = false
                        }
                    }
                    .buttonStyle(.desktopProminent)
                    .disabled(isBusy)
                }
            } else if !isIncoming {
                Text("已交给 \(card.sourceDeviceName)")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
        }
    }
}
