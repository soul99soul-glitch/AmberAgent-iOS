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

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(card.attributedAuthorName(baseName: assistantDisplayName))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.inkTertiary)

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
                    }
                    Image(nsImage: nsImage)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 720, maxHeight: 540)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .padding(18)
                .frame(minWidth: 520, minHeight: 420)
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: kindSymbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(DesktopTheme.accent)
            Text(card.title)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(DesktopTheme.ink)
                .lineLimit(2)
            Spacer(minLength: 8)
            Text(card.statusDisplayText)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(statusColor)
                .padding(.horizontal, 8)
                .padding(.vertical, 2)
                .background(statusColor.opacity(0.12), in: Capsule())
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
        switch card.status {
        case .done: return .green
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
                        .frame(maxHeight: 260)
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
            } else {
                Text("屏幕画面已保存")
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkTertiary)
            }
            HStack(spacing: 8) {
                if loadedScreenImage != nil {
                    Button("查看大图") { showingFullImage = true }
                        .controlSize(.small)
                }
                Button("再看一次") {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await DesktopCrossDeviceCardActionRouter.shared.onRefreshScreen?(card)
                        isBusy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
            }

        case .result:
            let summary = card.payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let detail = card.payload.detailText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasMore = !detail.isEmpty && detail != summary
            if !summary.isEmpty && !isExpanded {
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .lineLimit(3)
            } else if !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.ink)
                    .textSelection(.enabled)
            }
            if let attachments = card.payload.attachments, !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(attachments) { att in
                        if let preview = resultImages[att.id] {
                            Image(nsImage: preview).resizable().scaledToFit().frame(maxHeight: 180)
                        }
                        Button {
                            DesktopCrossDeviceCardActionRouter.shared.onOpenFile?(card.fileCard(for: att))
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: att.mimeType.hasPrefix("image/") ? "photo" : "doc")
                                    .font(.system(size: 11))
                                    .foregroundStyle(DesktopTheme.accent)
                                Text(att.name)
                                    .font(.system(size: 12))
                                    .foregroundStyle(DesktopTheme.ink)
                                    .lineLimit(1)
                                Spacer()
                                if let size = att.sizeBytes, size > 0 {
                                    Text(CrossDeviceCard.formatByteSize(size))
                                        .font(.system(size: 11))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                }
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 6))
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
                Button(isExpanded ? "收起全文" : "展开全文") {
                    withAnimation(.easeInOut(duration: 0.18)) { isExpanded.toggle() }
                }
                .buttonStyle(.borderless)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(DesktopTheme.accent)
            }

        case .file:
            let name = card.payload.name ?? card.title
            let sizeText = card.payload.sizeBytes.map(CrossDeviceCard.formatByteSize) ?? ""
            let mime = card.payload.mimeType ?? ""
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(DesktopTheme.ink)
                let meta = [sizeText, mime].filter { !$0.isEmpty }.joined(separator: " · ")
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 11.5))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
            }
            HStack(spacing: 8) {
                Button("打开") {
                    DesktopCrossDeviceCardActionRouter.shared.onOpenFile?(card)
                }
                .controlSize(.small)

                Button("交给 Agent 处理") {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await DesktopCrossDeviceCardActionRouter.shared.onSendFileToAgent?(card)
                        isBusy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
            }

        case .approval:
            if let summary = card.payload.actionSummary, !summary.isEmpty {
                Text(summary)
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if card.status == .pending, (card.payload.expiresAt ?? .max) > Int64(Date().timeIntervalSince1970 * 1_000) {
                if card.payload.requiresLocalApproval == true {
                    Label("请到 Mac 上处理", systemImage: "laptopcomputer")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.orange)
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
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isBusy)

                        Button("拒绝", role: .destructive) {
                            guard !isBusy else { return }
                            isBusy = true
                            Task {
                                await DesktopCrossDeviceCardActionRouter.shared.onResolveApproval?(card, "deny")
                                isBusy = false
                            }
                        }
                        .controlSize(.small)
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
            }
            if isIncoming && card.status == .pending
                && (card.createdAt + 900_000) > Int64(Date().timeIntervalSince1970 * 1_000) {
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
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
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
