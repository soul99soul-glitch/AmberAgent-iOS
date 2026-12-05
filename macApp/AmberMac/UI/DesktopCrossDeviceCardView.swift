import AppKit
import AVFoundation
import SwiftUI

// MARK: - Stable Action Router for macOS Cross-Device Cards

@MainActor
final class DesktopCrossDeviceCardActionRouter {
    static let shared = DesktopCrossDeviceCardActionRouter()

    var onRefreshScreen: ((CrossDeviceCard) async -> Void)?
    var onLoadFile: ((CrossDeviceCard) async -> URL?)?
    var onLoadMediaRef: ((String, String) async -> URL?)?
    var onOpenFile: ((CrossDeviceCard) -> Void)?
    var onSendFileToAgent: ((CrossDeviceCard) async -> Void)?
    var onResolveApproval: ((CrossDeviceCard, String) async -> Void)?
    var onContinueHandoff: ((CrossDeviceCard) async -> Void)?
    var canReturnHandoffResult: ((CrossDeviceCard) -> Bool)?
    var onReturnHandoffResult: ((CrossDeviceCard) -> Void)?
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
    var videoPayload: DesktopScreenCardVideoPayload? = nil
    var canRefreshScreen = false

    @State private var isExpanded = false
    @State private var isBusy = false
    @State private var showingFullImage = false
    @State private var showingVideoSheet = false
    @State private var loadedScreenImage: NSImage?
    @State private var resolvedVideoURL: URL?
    @State private var inlineVideoPlayer: AVPlayer?
    @State private var resultImages: [String: NSImage] = [:]

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.card == rhs.card
            && lhs.assistantDisplayName == rhs.assistantDisplayName
            && lhs.highlighted == rhs.highlighted
            && lhs.videoPayload == rhs.videoPayload
            && lhs.canRefreshScreen == rhs.canRefreshScreen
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

    private var isCompactContinuedHandoffMarker: Bool {
        card.kind == .handoff && card.payload.direction == "in" && effectiveStatus == .done
    }

    private var compactHandoffHeadline: String {
        let source = card.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let deviceName = source.isEmpty ? "另一台设备" : source
        let rawTitle = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let redundantPrefixes = ["来自 \(deviceName)", "从 \(deviceName) 接力", "接续 \(deviceName)"]
        if rawTitle.isEmpty || redundantPrefixes.contains(rawTitle) {
            return "来自 \(deviceName)"
        }
        var topic = rawTitle
        for prefix in ["从 \(deviceName) 接力 · ", "接续 \(deviceName) · ", "来自 \(deviceName) · "] where topic.hasPrefix(prefix) {
            topic = String(topic.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return topic.isEmpty ? "来自 \(deviceName)" : "来自 \(deviceName) · \(topic)"
    }

    var body: some View {
        Group {
            if isCompactContinuedHandoffMarker {
                compactHandoffSourceMarker
            } else {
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
            }
        }
        .task(id: "\(card.payload.imageRef ?? "")|\(videoPayload?.posterRef ?? "")|\(videoPayload?.videoRef ?? "")") {
            let previewRef = card.payload.imageRef ?? videoPayload?.posterRef
            if let previewRef, !previewRef.isEmpty {
                if FileManager.default.fileExists(atPath: previewRef) {
                    loadedScreenImage = NSImage(contentsOfFile: previewRef)
                } else if let resolved = await DesktopCrossDeviceCardActionRouter.shared.onLoadMediaRef?(previewRef, "image/jpeg") {
                    loadedScreenImage = NSImage(contentsOfFile: resolved.path)
                }
            }
            if let vRef = videoPayload?.videoRef, !vRef.isEmpty {
                if FileManager.default.fileExists(atPath: vRef) {
                    resolvedVideoURL = URL(fileURLWithPath: vRef)
                } else {
                    resolvedVideoURL = await DesktopCrossDeviceCardActionRouter.shared.onLoadMediaRef?(vRef, "video/mp4")
                }
            }
        }
        .onDisappear {
            inlineVideoPlayer?.pause()
            inlineVideoPlayer = nil
        }
        .sheet(isPresented: $showingVideoSheet) {
            if let url = resolvedVideoURL {
                DesktopVideoPlayerSheet(video: DesktopVideoMedia(
                    url: url.path,
                    title: card.title,
                    posterURL: videoPayload?.posterRef
                ))
            }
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
            if card.kind != .file {
                Text(effectiveStatusDisplayText)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(statusColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2.5)
                    .background(statusColor.opacity(0.12), in: Capsule())
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
    }

    /// §4: One-line collapsible source marker for accepted handoffs/checkpoints inside the timeline.
    private var compactHandoffSourceMarker: some View {
        let summary = card.payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pending = card.payload.pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let attachments = card.payload.attachments ?? []
        let canReturn = DesktopCrossDeviceCardActionRouter.shared.canReturnHandoffResult?(card) == true
        let hasDetails = !summary.isEmpty || !pending.isEmpty || !attachments.isEmpty || canReturn

        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasDetails else { return }
                withAnimation(.easeInOut(duration: 0.19)) { isExpanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                    Text(compactHandoffHeadline)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 8)
                    if hasDetails {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded && hasDetails {
                VStack(alignment: .leading, spacing: 8) {
                    Divider().overlay(DesktopTheme.hairline)
                    if !summary.isEmpty {
                        Text(summary)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                            .lineLimit(5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !attachments.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(attachments) { att in
                                if let preview = resultImages[att.id] {
                                    Image(nsImage: preview)
                                        .resizable()
                                        .scaledToFit()
                                        .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                                        .frame(maxWidth: 260, maxHeight: 160, alignment: .leading)
                                }
                                Button {
                                    DesktopCrossDeviceCardActionRouter.shared.onOpenFile?(card.fileCard(for: att))
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: att.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                                            .font(.system(size: 11))
                                            .foregroundStyle(DesktopTheme.accent)
                                        Text(att.name)
                                            .font(.system(size: 11.5, weight: .medium))
                                            .foregroundStyle(DesktopTheme.ink)
                                            .lineLimit(1)
                                        Spacer(minLength: 8)
                                        if let size = att.sizeBytes, size > 0 {
                                            Text(CrossDeviceCard.formatByteSize(size))
                                                .font(.system(size: 10.5).monospacedDigit())
                                                .foregroundStyle(DesktopTheme.inkTertiary)
                                        }
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 5)
                                    .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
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
                    if !pending.isEmpty {
                        HStack(alignment: .top, spacing: 6) {
                            Text("未闭环事项")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(DesktopTheme.inkTertiary)
                            Text(pending)
                                .font(.system(size: 12))
                                .foregroundStyle(DesktopTheme.inkSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if canReturn {
                        let sourceName = card.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
                        Button("把结果带回 \(sourceName.isEmpty ? "原设备" : sourceName)") {
                            DesktopCrossDeviceCardActionRouter.shared.onReturnHandoffResult?(card)
                        }
                        .buttonStyle(.desktopActionPill)
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.bottom, 10)
            }
        }
        .frame(maxWidth: 560, alignment: .leading)
        .background(DesktopTheme.paperDeep.opacity(0.65), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .strokeBorder(highlighted ? DesktopTheme.accent : DesktopTheme.hairline, lineWidth: highlighted ? 1.25 : 0.75)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var kindSymbol: String {
        switch card.kind {
        case .screen: return "display"
        case .result: return "checkmark.circle"
        case .file: return "doc.fill"
        case .approval: return "checkmark.shield"
        case .handoff: return "arrow.triangle.branch"
        case .orchestration: return "point.3.connected.trianglepath.dotted"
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
            if videoPayload?.hasVideo == true {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.black.opacity(0.88))
                    if let player = inlineVideoPlayer {
                        DesktopAVPlayerView(player: player)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        if let nsImage = loadedScreenImage {
                            Image(nsImage: nsImage)
                                .resizable()
                                .scaledToFill()
                                .frame(maxWidth: .infinity, maxHeight: 240)
                                .clipped()
                        } else {
                            Image(systemName: "video.fill")
                                .font(.system(size: 28))
                                .foregroundStyle(.white.opacity(0.35))
                        }
                        LinearGradient(colors: [.black.opacity(0.2), .black.opacity(0.45)], startPoint: .top, endPoint: .bottom)
                        Button {
                            Task { await startInlineScreenVideo() }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(.black.opacity(0.6))
                                    .frame(width: 48, height: 48)
                                    .overlay(Circle().strokeBorder(.white.opacity(0.3), lineWidth: 1))
                                Image(systemName: "play.fill")
                                    .font(.system(size: 18, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .offset(x: 1.5)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("播放录屏视频")
                        VStack {
                            HStack {
                                Spacer()
                                if let ms = videoPayload?.durationMs, ms > 0 {
                                    Text(DesktopMediaURLResolver.formatDuration(Double(ms) / 1_000.0))
                                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                                        .foregroundStyle(.white.opacity(0.95))
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3)
                                        .background(.black.opacity(0.55), in: Capsule())
                                }
                            }
                            Spacer()
                        }
                        .padding(8)
                    }
                }
                .frame(maxWidth: .infinity)
                .frame(height: 220)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(DesktopTheme.hairline, lineWidth: 1)
                )
                HStack(spacing: 8) {
                    if inlineVideoPlayer != nil {
                        Button("停止播放") {
                            inlineVideoPlayer?.pause()
                            inlineVideoPlayer = nil
                        }
                        .buttonStyle(.desktopActionPill)
                    } else {
                        Button(isBusy ? "加载中…" : "播放视频") {
                            Task { await startInlineScreenVideo() }
                        }
                        .buttonStyle(.desktopProminent)
                        .disabled(isBusy)
                    }
                    Button("大窗播放") {
                        Task {
                            await ensureVideoURLResolved()
                            if resolvedVideoURL != nil {
                                inlineVideoPlayer?.pause()
                                inlineVideoPlayer = nil
                                showingVideoSheet = true
                            }
                        }
                    }
                    .buttonStyle(.desktopActionPill)
                    .disabled(isBusy)
                }
            } else if let nsImage = loadedScreenImage {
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
            if videoPayload?.hasVideo != true {
                HStack(spacing: 8) {
                    if loadedScreenImage != nil {
                        Button("查看大图") { showingFullImage = true }
                            .buttonStyle(.desktopActionPill)
                    }
                    if canRefreshScreen {
                        Button(isBusy ? "刷新中…" : CrossDeviceCard.refreshScreenTitle) {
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
                }
            }

        case .result, .orchestration:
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
                Text(DesktopToolHumanDetailFormatter.sanitizeApprovalText(summary, fallbackTitle: "有一项跨设备操作等待你的确认"))
                    .font(.system(size: 12.5))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if effectiveStatus == .pending {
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

    private func ensureVideoURLResolved() async {
        if resolvedVideoURL != nil { return }
        guard let vRef = videoPayload?.videoRef, !vRef.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        if FileManager.default.fileExists(atPath: vRef) {
            resolvedVideoURL = URL(fileURLWithPath: vRef)
        } else {
            resolvedVideoURL = await DesktopCrossDeviceCardActionRouter.shared.onLoadMediaRef?(vRef, "video/mp4")
        }
    }

    private func startInlineScreenVideo() async {
        await ensureVideoURLResolved()
        guard let url = resolvedVideoURL else { return }
        inlineVideoPlayer?.pause()
        let player = AVPlayer(url: url)
        inlineVideoPlayer = player
        player.play()
    }
}

// MARK: - §4 Unified Cross-Device Orchestration Card View (`kind = "orchestration"`)

struct DesktopOrchestrationCardView: View, Equatable {
    let card: DesktopOrchestrationCard
    let assistantDisplayName: String
    let highlighted: Bool

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.card == rhs.card
            && lhs.assistantDisplayName == rhs.assistantDisplayName
            && lhs.highlighted == rhs.highlighted
    }

    private var statusColor: Color {
        switch card.status {
        case .done: DesktopTheme.success
        case .pending, .running: DesktopTheme.accent
        case .failed: DesktopTheme.danger
        case .expired: DesktopTheme.inkTertiary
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
                HStack(alignment: .center, spacing: 9) {
                    Image(systemName: "point.3.connected.trianglepath.dotted")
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
                    Text(card.statusDisplayText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(statusColor)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2.5)
                        .background(statusColor.opacity(0.12), in: Capsule())
                        .fixedSize(horizontal: true, vertical: false)
                }

                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(card.payload.steps.enumerated()), id: \.element.id) { idx, step in
                        HStack(alignment: .top, spacing: 8) {
                            stepStatusGlyph(step.status)
                                .frame(width: 16, height: 16)
                                .padding(.top, 1)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text("\(idx + 1). \(step.title)")
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(DesktopTheme.ink)
                                    Text("· \(step.targetDeviceName)")
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                    Spacer(minLength: 4)
                                    Text(step.status.displayText)
                                        .font(.system(size: 11))
                                        .foregroundStyle(stepStatusColor(step.status))
                                }
                                if let summary = step.outputSummary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                                    Text(summary)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(DesktopTheme.inkSecondary)
                                        .lineLimit(2)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                if let finalResult = card.payload.finalResult {
                    let trimmed = finalResult.summary.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        Divider()
                        Text(trimmed)
                            .font(.system(size: 12.5))
                            .foregroundStyle(DesktopTheme.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    if let attachments = finalResult.attachments, !attachments.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(attachments, id: \.relayId) { att in
                                Button {
                                    let fileCard = CrossDeviceCard(
                                        kind: .file,
                                        cardId: "orch:att:\(att.relayId)",
                                        sourceDeviceId: card.sourceDeviceId,
                                        sourceDeviceName: card.sourceDeviceName,
                                        title: att.name,
                                        status: .done,
                                        createdAt: card.createdAt,
                                        payload: CrossDeviceCardPayload(
                                            name: att.name,
                                            mimeType: att.mimeType,
                                            relayId: att.relayId
                                        )
                                    )
                                    DesktopCrossDeviceCardActionRouter.shared.onOpenFile?(fileCard)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: att.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                                            .font(.system(size: 11.5))
                                            .foregroundStyle(DesktopTheme.accent)
                                        Text(att.name)
                                            .font(.system(size: 12, weight: .medium))
                                            .foregroundStyle(DesktopTheme.ink)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(DesktopTheme.paperDeep, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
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
    }

    @ViewBuilder
    private func stepStatusGlyph(_ status: DesktopOrchestrationStepStatus) -> some View {
        switch status {
        case .pending:
            Image(systemName: "circle")
                .font(.system(size: 11.5))
                .foregroundStyle(DesktopTheme.inkTertiary)
        case .running:
            ProgressView()
                .controlSize(.mini)
        case .waitingApproval:
            Image(systemName: "hand.raised.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(DesktopTheme.accent)
        case .done:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(DesktopTheme.success)
        case .failed:
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 12.5))
                .foregroundStyle(DesktopTheme.danger)
        case .skipped:
            Image(systemName: "minus.circle")
                .font(.system(size: 12))
                .foregroundStyle(DesktopTheme.inkTertiary)
        }
    }

    private func stepStatusColor(_ status: DesktopOrchestrationStepStatus) -> Color {
        switch status {
        case .done: DesktopTheme.success
        case .running, .waitingApproval: DesktopTheme.accent
        case .failed: DesktopTheme.danger
        case .pending, .skipped: DesktopTheme.inkTertiary
        }
    }
}
