import AVFoundation
import AVKit
import Foundation
import SwiftUI
import UIKit
@preconcurrency import Shared

// MARK: - Persisted `crossDeviceCard` Metadata in iOS UIMessage

enum ChatCrossDeviceCardMetadata {
    static let metadataKey = CrossDeviceCard.metadataKey

    private static func jsonStringElement(_ value: String) -> Kotlinx_serialization_jsonJsonElement {
        let encoded = String(decoding: (try? JSONEncoder().encode(value)) ?? Data("\"\(value)\"".utf8), as: UTF8.self)
        return Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: encoded)
    }

    static func makeMetadata(for card: CrossDeviceCard) -> [String: Kotlinx_serialization_jsonJsonElement] {
        guard let json = card.encodedJSONString() else { return [:] }
        return [metadataKey: jsonStringElement(json)]
    }

    static func makeMessage(for card: CrossDeviceCard, id: KotlinUuid = KotlinUuid.companion.random()) -> UIMessage {
        let now = chatNowLocalDateTime()
        let textPart = IosToolOutputJsonBridge.shared.textPart(
            text: card.agentReadableText(),
            metadata: makeMetadata(for: card)
        )
        return UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [textPart],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    static func card(for message: UIMessage) -> CrossDeviceCard? {
        for part in message.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: metadataKey),
                  let decoded = CrossDeviceCard.decode(fromJSONString: raw) else {
                continue
            }
            return decoded
        }
        return nil
    }

    static func isCrossDeviceCard(_ message: UIMessage) -> Bool {
        card(for: message) != nil
    }
}

// MARK: - Attributed Ordinary Assistant Message Metadata (Cross-Device Results Without Card Chrome)

enum ChatCrossDeviceAttributionMetadata {
    static let sourceLabelKey = "amber_cross_device_source_label"
    static let dedupeKey = "amber_cross_device_message_key"

    private static func jsonStringElement(_ value: String) -> Kotlinx_serialization_jsonJsonElement {
        let encoded = String(decoding: (try? JSONEncoder().encode(value)) ?? Data("\"\(value)\"".utf8), as: UTF8.self)
        return Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: encoded)
    }

    static func sourceLabel(for message: UIMessage) -> String? {
        for part in message.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: sourceLabelKey)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                continue
            }
            return raw
        }
        return nil
    }

    static func dedupeKey(for message: UIMessage) -> String? {
        for part in message.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: dedupeKey)?
                    .trimmingCharacters(in: .whitespacesAndNewlines),
                  !raw.isEmpty else {
                continue
            }
            return raw
        }
        return nil
    }

    static func makeMessage(
        dedupeKey key: String,
        text: String,
        sourceLabel: String,
        images: [UIMessagePart.Image] = [],
        documents: [UIMessagePart.Document] = [],
        id: KotlinUuid = KotlinUuid.companion.random()
    ) -> UIMessage {
        let now = chatNowLocalDateTime()
        let cleanSource = sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        var metadata: [String: Kotlinx_serialization_jsonJsonElement] = [
            dedupeKey: jsonStringElement(key)
        ]
        if !cleanSource.isEmpty {
            metadata[sourceLabelKey] = jsonStringElement(cleanSource)
        }
        let textPart = IosToolOutputJsonBridge.shared.textPart(text: text, metadata: metadata)
        return UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [textPart] + images + documents,
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    static func makeIncomingUserMessage(
        dedupeKey key: String,
        text: String,
        sourceLabel: String,
        images: [UIMessagePart.Image] = [],
        documents: [UIMessagePart.Document] = [],
        id: KotlinUuid = KotlinUuid.companion.random()
    ) -> UIMessage {
        let now = chatNowLocalDateTime()
        let cleanSource = sourceLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        var metadata: [String: Kotlinx_serialization_jsonJsonElement] = [
            dedupeKey: jsonStringElement(key)
        ]
        if !cleanSource.isEmpty {
            metadata[sourceLabelKey] = jsonStringElement(cleanSource)
        }
        let textPart = IosToolOutputJsonBridge.shared.textPart(text: text, metadata: metadata)
        return UIMessage(
            id: id,
            role: MessageRole.user,
            parts: [textPart] + images + documents,
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }
}

// MARK: - Stable Action Router for Cross-Device Cards in iOS Chat

@MainActor
final class IOSCrossDeviceCardActionRouter {
    static let shared = IOSCrossDeviceCardActionRouter()

    var onRefreshScreen: ((CrossDeviceCard) async -> Void)?
    var onLoadFile: ((CrossDeviceCard) async -> URL?)?
    var onLoadVideo: ((CrossDeviceCard) async -> URL?)?
    var onLoadPoster: ((CrossDeviceCard) async -> UIImage?)?
    var onOpenCollaboration: ((String) -> Void)?
    var onOpenFile: ((CrossDeviceCard) -> Void)?
    var onSendFileToAgent: ((CrossDeviceCard) async -> Void)?
    var onResolveApproval: ((CrossDeviceCard, String) async -> String?)?
    var onContinueHandoff: ((CrossDeviceCard) async -> Void)?
    var onReturnHandoffResult: ((CrossDeviceCard) async -> Void)?
}

// MARK: - Unified Interactive `crossDeviceCard` SwiftUI View (iOS)

private struct CrossDeviceTaskCardPreview: View {
    let definition: IOSIntelligentUICardDefinition
    @State private var values: [String: String] = [:]

    var body: some View {
        // Browsing a returned results card stays local to the preview.
        IOSIntelligentUICard(definition: definition, selectedOptionID: .constant(nil), values: $values,
                             isEditable: definition.kind == "explore", showsSubmitButton: false)
    }
}

struct IOSCrossDeviceCardView: View {
    let card: CrossDeviceCard
    #if DEBUG
    static var onResultToggleAvailableForTesting: ((String, @escaping () -> Void) -> Void)?
    #endif

    private struct TaskResult {
        let source: String
        let segments: [IOSIntelligentUISegment]

        var hasTaskCard: Bool {
            segments.contains {
                if case .text = $0 { return false }
                return true
            }
        }

        var preview: String {
            for segment in segments {
                if case .card(let definition) = segment { return definition.goal }
            }
            return "任务卡暂时无法显示"
        }
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.chatAgentDisplayNameOverride) private var displayNameOverride
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @Environment(\.intelligentUIConversationID) private var conversationID
    @State private var isExpanded = false
    @State private var isBusy = false
    @State private var optimisticApprovalStatus: CrossDeviceCard.Status?
    @State private var approvalErrorMessage: String?
    @State private var presentingFullScreenImage = false
    @State private var loadedScreenImage: UIImage?
    @State private var loadedPosterImage: UIImage?
    @State private var resolvedVideoURL: URL?
    @State private var videoFocus: NSKeyValueObservation?
    @State private var activeVideoPlayer: AVPlayer?
    @State private var presentingVideoPlayer = false
    @State private var isLoadingVideo = false
    @State private var resultImages: [String: UIImage] = [:]
    @State private var parsedTaskResult: TaskResult?
    @State private var loadedFilePreview: (key: String, url: URL, image: UIImage)?
    @State private var openedFileImage: ChatMediaItem?

    private var baseAgentName: String {
        displayNameOverride ?? AgentSoulStore.shared.displayName
    }

    private var effectiveStatus: CrossDeviceCard.Status {
        if card.kind == .approval, let optimisticApprovalStatus, card.status == .pending {
            return optimisticApprovalStatus
        }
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
        if card.kind == .approval {
            switch effectiveStatus {
            case .pending: return "等待处理"
            case .running: return "处理中"
            case .done: return "已批准"
            case .failed: return "已拒绝"
            case .expired: return "已过期"
            }
        }
        switch effectiveStatus {
        case .pending: return "等待处理"
        case .running: return "进行中"
        case .done: return "已完成"
        case .failed: return card.statusDisplayText
        case .expired: return "已过期"
        }
    }

    private var isInlineHandoffSourceBar: Bool {
        card.kind == .handoff && card.payload.direction == "in" && effectiveStatus == .done
    }

    private var inlineHandoffSourceTitle: String {
        let cleanDevice = card.sourceDeviceName.trimmingCharacters(in: .whitespacesAndNewlines)
        let device = cleanDevice.isEmpty ? "另一台设备" : cleanDevice
        var rawTopic = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        for prefix in ["已从 \(device) 接续 · ", "从 \(device) 接力 · ", "来自 \(device) · "] {
            if rawTopic.hasPrefix(prefix) {
                rawTopic = String(rawTopic.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        let genericTopics: Set<String> = ["", "跨端对话", "对话接力", "从 \(device) 接力", "来自 \(device)"]
        if genericTopics.contains(rawTopic) {
            return "来自 \(device)"
        }
        return "来自 \(device) · \(rawTopic)"
    }

    var body: some View {
        Group {
            if isInlineHandoffSourceBar {
                inlineHandoffSourceBarView
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: card.attributedAuthorName(baseName: baseAgentName))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .padding(.leading, 4)

                    VStack(alignment: .leading, spacing: 10) {
                        if card.kind == .result, let task = IOSCollabItem.taskKey(card.cardId) {
                            Button { IOSCrossDeviceCardActionRouter.shared.onOpenCollaboration?(task) } label: {
                                headerRow.contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityHint("查看跨端任务详情")
                        } else {
                            headerRow
                        }
                        cardBody
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.75)
                    )
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.crossDeviceCard.\(card.kind.rawValue)")
        .task(id: screenAssetTaskKey) {
            await loadScreenMediaAssets()
        }
        .fullScreenCover(item: $openedFileImage) { item in
            ChatMediaGalleryPreview(items: [item], initialID: item.id)
        }
        .sheet(isPresented: $presentingFullScreenImage) {
            if let image = loadedScreenImage ?? loadedPosterImage {
                NavigationStack {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding(12)
                    }
                    .navigationTitle(card.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { presentingFullScreenImage = false }
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $presentingVideoPlayer, onDismiss: {
            activeVideoPlayer?.pause()
            activeVideoPlayer = nil
        }) {
            if let player = activeVideoPlayer {
                NavigationStack {
                    VideoPlayer(player: player)
                        .ignoresSafeArea(edges: .bottom)
                        .onAppear {
                            videoFocus = AppAudioFocus.shared.watchVideo(player)
                            if AppAudioFocus.shared.claim(player, pause: { [weak player] in player?.pause() }) { player.play() }
                        }
                        .onDisappear {
                            videoFocus = nil
                            player.pause()
                            _ = AppAudioFocus.shared.release(player)
                        }
                        .navigationTitle(card.title)
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar {
                            ToolbarItem(placement: .topBarTrailing) {
                                Button("完成") { presentingVideoPlayer = false }
                            }
                        }
                }
            }
        }
    }

    private var screenAssetTaskKey: String {
        "\(card.cardId)|\(card.payload.imageRef ?? "")|\(card.payload.videoRef ?? "")|\(card.payload.posterRef ?? "")"
    }

    private var fileImageTaskKey: String {
        "\(card.cardId)|\(card.payload.localPath ?? "")|\(card.payload.relayId ?? "")"
    }

    private var isImageFile: Bool {
        card.payload.mimeType?.lowercased().hasPrefix("image/") == true
    }

    private var filePreview: (key: String, url: URL, image: UIImage)? {
        guard isImageFile, let loadedFilePreview, loadedFilePreview.key == fileImageTaskKey else { return nil }
        return loadedFilePreview
    }

    private func loadFileImagePreview(key: String) async {
        guard filePreview == nil,
              let url = await IOSCrossDeviceCardActionRouter.shared.onLoadFile?(card),
              let image = try? await ChatMediaImageLoader.shared.image(urlString: url.absoluteString, pixelLimit: 1_200),
              !Task.isCancelled else { return }
        if let layoutInvalidationID {
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        }
        loadedFilePreview = (key, url, image)
    }

    private func loadScreenMediaAssets() async {
        guard card.kind == .screen else { return }
        if let imageRef = card.payload.imageRef, !imageRef.isEmpty {
            let fileURL = URL(fileURLWithPath: imageRef)
            let decoded = try? await ChatMediaImageLoader.shared.image(
                urlString: fileURL.absoluteString,
                pixelLimit: 1_600
            )
            guard !Task.isCancelled else { return }
            loadedScreenImage = decoded
        } else {
            loadedScreenImage = nil
        }

        if let posterRef = card.payload.posterRef, !posterRef.isEmpty {
            let posterURL = URL(fileURLWithPath: posterRef)
            if let decoded = try? await ChatMediaImageLoader.shared.image(
                urlString: posterURL.absoluteString,
                pixelLimit: 1_200
            ) {
                guard !Task.isCancelled else { return }
                loadedPosterImage = decoded
            } else {
                guard !Task.isCancelled else { return }
                loadedPosterImage = await IOSCrossDeviceCardActionRouter.shared.onLoadPoster?(card)
            }
        } else {
            loadedPosterImage = nil
        }

        if let videoRef = card.payload.videoRef, !videoRef.isEmpty {
            if FileManager.default.fileExists(atPath: videoRef) {
                let url = URL(fileURLWithPath: videoRef)
                resolvedVideoURL = url
                if loadedPosterImage == nil {
                    loadedPosterImage = await Self.extractVideoFirstFrame(from: url)
                }
            } else {
                resolvedVideoURL = nil
            }
        } else {
            resolvedVideoURL = nil
        }
    }

    private static func extractVideoFirstFrame(from url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 960, height: 960)
        return try? await withCheckedThrowingContinuation { continuation in
            generator.generateCGImageAsynchronously(for: .zero) { cgImage, _, error in
                if let cgImage {
                    continuation.resume(returning: UIImage(cgImage: cgImage))
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: kindSymbol)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(headerIconColor)
                .frame(width: 26, height: 26)
                .background(headerIconBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            Text(verbatim: card.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 6)
            if card.kind != .file {
                statusBadge
            }
        }
    }

    private var headerIconColor: Color {
        if card.kind == .result || effectiveStatus == .failed {
            return statusColor
        }
        return AmberTheme.accent
    }

    private var headerIconBackground: Color {
        if card.kind == .result || effectiveStatus == .failed {
            return statusColor.opacity(colorScheme == .dark ? 0.18 : 0.12)
        }
        return AmberTheme.accentTint
    }

    private var kindSymbol: String {
        switch card.kind {
        case .screen: return card.payload.videoRef?.isEmpty == false ? "video" : "display"
        case .result: return effectiveStatus == .failed ? "exclamationmark.circle" : "checkmark.circle"
        case .file: return "doc.fill"
        case .approval: return "checkmark.shield"
        case .handoff: return "arrow.triangle.branch"
        case .orchestration: return "point.3.connected.trianglepath.dotted"
        }
    }

    private var statusBadge: some View {
        Text(verbatim: effectiveStatusDisplayText)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(statusColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(statusColor.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
            .fixedSize(horizontal: true, vertical: false)
    }

    private var statusColor: Color {
        switch effectiveStatus {
        case .done: return MacDelegationSemanticInk.success
        case .running, .pending: return AmberTheme.accent
        case .failed: return MacDelegationSemanticInk.danger
        case .expired: return AmberTheme.muted
        }
    }

    private func primaryCapsuleButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AmberTheme.accentInk)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(AmberTheme.accent, in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .opacity(disabled ? 0.5 : 1)
        .disabled(disabled)
    }

    private func secondaryCapsuleButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(AmberTheme.surface2, in: Capsule())
                .overlay(Capsule().strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .opacity(disabled ? 0.5 : 1)
        .disabled(disabled)
    }

    private func destructiveCapsuleButton(_ title: String, disabled: Bool = false, action: @escaping () -> Void) -> some View {
        Button(role: .destructive, action: action) {
            Text(verbatim: title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.danger)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(
                    MacDelegationSemanticInk.danger.opacity(colorScheme == .dark ? 0.18 : 0.10),
                    in: Capsule()
                )
                .overlay(
                    Capsule().strokeBorder(
                        MacDelegationSemanticInk.danger.opacity(colorScheme == .dark ? 0.34 : 0.22),
                        lineWidth: 0.5
                    )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .opacity(disabled ? 0.5 : 1)
        .disabled(disabled)
    }

    @ViewBuilder
    private var cardBody: some View {
        switch card.kind {
        case .screen:
            screenBody
        case .result:
            resultBody
                .task(id: resultTaskSource) {
                    guard let source = resultTaskSource else { return }
                    parsedTaskResult = TaskResult(source: source, segments: IOSIntelligentUIProtocol.parse(source, isStreaming: false))
                }
        case .file:
            fileBody
        case .approval:
            approvalBody
        case .handoff:
            handoffBody
        case .orchestration:
            orchestrationBody
        }
    }

    private var hasVideoRef: Bool {
        card.payload.videoRef?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private var canRefreshScreen: Bool {
        let store = MacGatewayStore.shared
        return store.cloudFeatureAvailability.screenPeekSupported && card.canRefreshScreen(activeCardID: store.activeRemoteScreenCardID)
    }

    private var formattedVideoDuration: String? {
        guard let ms = card.payload.durationMs, ms > 0 else { return nil }
        let totalSeconds = max(1, Int((Double(ms) / 1000.0).rounded()))
        let mins = totalSeconds / 60
        let secs = totalSeconds % 60
        return String(format: "%d:%02d", mins, secs)
    }

    private func openVideoPlayer() {
        guard !isLoadingVideo else { return }
        if let url = resolvedVideoURL, FileManager.default.fileExists(atPath: url.path) {
            activeVideoPlayer = AVPlayer(url: url)
            presentingVideoPlayer = true
            return
        }
        isLoadingVideo = true
        Task {
            defer { isLoadingVideo = false }
            guard let url = await IOSCrossDeviceCardActionRouter.shared.onLoadVideo?(card) else { return }
            resolvedVideoURL = url
            if loadedPosterImage == nil {
                loadedPosterImage = await Self.extractVideoFirstFrame(from: url)
            }
            activeVideoPlayer = AVPlayer(url: url)
            presentingVideoPlayer = true
        }
    }

    private func imagePreviewButton(_ image: UIImage, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
                )
                .frame(maxWidth: .infinity, maxHeight: 240, alignment: .leading)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("查看大图")
    }

    @ViewBuilder
    private var screenBody: some View {
        if hasVideoRef {
            Button {
                openVideoPlayer()
            } label: {
                ZStack {
                    if let poster = loadedPosterImage ?? loadedScreenImage {
                        Image(uiImage: poster)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: .infinity, maxHeight: 240, alignment: .center)
                    } else {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(AmberTheme.surface2)
                            .frame(maxWidth: .infinity)
                            .frame(height: 168)
                    }

                    Color.black.opacity(0.22)

                    if isLoadingVideo {
                        ProgressView()
                            .tint(.white)
                            .padding(14)
                            .background(.ultraThinMaterial, in: Circle())
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 46, height: 46)
                            .background(.black.opacity(0.55), in: Circle())
                            .overlay(Circle().strokeBorder(.white.opacity(0.35), lineWidth: 0.75))
                    }

                    if let durationText = formattedVideoDuration {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                Text(verbatim: durationText)
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 3)
                                    .background(.black.opacity(0.65), in: Capsule())
                                    .padding(8)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
                )
            }
            .buttonStyle(.plain)

            HStack(spacing: 8) {
                primaryCapsuleButton(isLoadingVideo ? "加载中…" : "播放视频", disabled: isLoadingVideo) {
                    openVideoPlayer()
                }
                if loadedPosterImage != nil || loadedScreenImage != nil {
                    secondaryCapsuleButton("查看首帧") { presentingFullScreenImage = true }
                }
            }
        } else if let image = loadedScreenImage ?? loadedPosterImage {
            imagePreviewButton(image) {
                presentingFullScreenImage = true
            }

            HStack(spacing: 8) {
                secondaryCapsuleButton("查看大图") { presentingFullScreenImage = true }
                if canRefreshScreen {
                    primaryCapsuleButton(isBusy ? "刷新中…" : CrossDeviceCard.refreshScreenTitle, disabled: isBusy) {
                        guard !isBusy else { return }
                        isBusy = true
                        Task {
                            await IOSCrossDeviceCardActionRouter.shared.onRefreshScreen?(card)
                            isBusy = false
                        }
                    }
                }
            }
        } else {
            HStack(spacing: 8) {
                Image(systemName: "photo")
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
                Text(verbatim: "屏幕画面已保存")
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 12)
            .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            if canRefreshScreen {
                HStack(spacing: 8) {
                    primaryCapsuleButton(isBusy ? "刷新中…" : CrossDeviceCard.refreshScreenTitle, disabled: isBusy) {
                        guard !isBusy else { return }
                        isBusy = true
                        Task {
                            await IOSCrossDeviceCardActionRouter.shared.onRefreshScreen?(card)
                            isBusy = false
                        }
                    }
                }
            }
        }
    }

    private var resultSummary: String {
        card.payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var resultDetail: String {
        card.payload.detailText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var resultTaskSource: String? {
        let source = resultDetail.isEmpty ? resultSummary : resultDetail
        return source.contains("task-ui") ? source : nil
    }

    @ViewBuilder
    private var resultBody: some View {
        let taskSource = resultTaskSource
        let taskResult = parsedTaskResult.flatMap { $0.source == taskSource ? $0 : nil }
        let hasTaskCard = taskResult?.hasTaskCard ?? false
        let hasMoreDetail = hasTaskCard || (!resultDetail.isEmpty && resultDetail != resultSummary)
            || (resultSummary.isEmpty && resultDetail.count > 120)
        if taskSource != nil && taskResult == nil {
            Text("正在整理设备返回的结果…")
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
        } else if let taskResult, hasTaskCard, isExpanded {
            ForEach(Array(taskResult.segments.enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .text(let text):
                    if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        AmberMarkdownView(markdown: text, style: .compact)
                    }
                case .card(let definition):
                    CrossDeviceTaskCardPreview(definition: definition)
                case .invalid(let raw, let reason):
                    VStack(alignment: .leading, spacing: 6) {
                        Label("任务卡无法显示", systemImage: "exclamationmark.circle")
                            .font(.subheadline.weight(.medium))
                        Text(verbatim: reason)
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                        Button("复制原始内容") { UIPasteboard.general.string = raw }
                            .font(.caption.weight(.semibold))
                            .buttonStyle(.plain)
                            .foregroundStyle(AmberTheme.accent)
                    }
                    .accessibilityIdentifier("chat.crossDeviceResult.invalidTaskCard")
                case .loading:
                    EmptyView()
                }
            }
        } else if !isExpanded && (hasTaskCard || !resultSummary.isEmpty) {
            Text(verbatim: hasTaskCard ? taskResult?.preview ?? "" : resultSummary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground2)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
        } else if !resultDetail.isEmpty {
            Text(verbatim: resultDetail)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(isExpanded ? nil : 3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        if let attachments = card.payload.attachments, !attachments.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(attachments) { item in
                    if let preview = resultImages[item.id] {
                        Image(uiImage: preview)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
                            )
                            .frame(maxWidth: .infinity, maxHeight: 180, alignment: .leading)
                    }
                    Button {
                        IOSCrossDeviceCardActionRouter.shared.onOpenFile?(card.fileCard(for: item))
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: item.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AmberTheme.accent)
                            Text(verbatim: item.name)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                            Spacer(minLength: 6)
                            if let size = item.sizeBytes, size > 0 {
                                Text(verbatim: CrossDeviceCard.formatByteSize(size))
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(AmberTheme.muted)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .task(id: item.id) {
                        guard item.mimeType.hasPrefix("image/"), resultImages[item.id] == nil,
                              let url = await IOSCrossDeviceCardActionRouter.shared.onLoadFile?(card.fileCard(for: item)),
                              let decoded = try? await ChatMediaImageLoader.shared.image(
                                  urlString: url.absoluteString,
                                  pixelLimit: 1_200
                              ),
                              !Task.isCancelled else { return }
                        resultImages[item.id] = decoded
                    }
                }
            }
        }
        if hasMoreDetail, taskSource == nil || taskResult != nil {
            Button(action: toggleResultExpansion) {
                HStack(spacing: 4) {
                    Text(verbatim: isExpanded ? "收起全文" : "展开全文")
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .font(.caption2.weight(.semibold))
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.accent)
                .padding(.vertical, 2)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("chat.crossDeviceResult.toggle")
            #if DEBUG
            .onAppear { Self.onResultToggleAvailableForTesting?(card.cardId, toggleResultExpansion) }
            #endif
        }
    }

    private func toggleResultExpansion() {
        withAnimation(.easeInOut(duration: 0.2)) {
            isExpanded.toggle()
        }
    }

    @ViewBuilder
    private var fileBody: some View {
        let name = (card.payload.name ?? card.title).trimmingCharacters(in: .whitespacesAndNewlines)
        let titleTrimmed = card.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let sizeText = card.payload.sizeBytes.map(CrossDeviceCard.formatByteSize) ?? ""
        let typeText = CrossDeviceCapabilityDisplay.humanFileType(mimeType: card.payload.mimeType, filename: name)
        let meta = [sizeText, typeText].filter { !$0.isEmpty }.joined(separator: " · ")

        if (!name.isEmpty && name != titleTrimmed) || !meta.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                if !name.isEmpty && name != titleTrimmed {
                    Text(verbatim: name)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground)
                        .lineLimit(2)
                }
                if !meta.isEmpty {
                    Text(verbatim: meta)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted)
                }
            }
        }
        if let preview = filePreview {
            imagePreviewButton(preview.image) {
                openedFileImage = ChatMediaItem(id: card.cardId, url: preview.url.absoluteString, title: name)
            }
        }
        HStack(spacing: 8) {
            secondaryCapsuleButton("打开") {
                IOSCrossDeviceCardActionRouter.shared.onOpenFile?(fileActionCard)
            }
            primaryCapsuleButton(isBusy ? "处理中…" : "交给 Agent 处理", disabled: isBusy) {
                guard !isBusy else { return }
                isBusy = true
                Task {
                    await IOSCrossDeviceCardActionRouter.shared.onSendFileToAgent?(fileActionCard)
                    isBusy = false
                }
            }
        }
        .task(id: isImageFile ? fileImageTaskKey : nil) {
            guard isImageFile else { return }
            await loadFileImagePreview(key: fileImageTaskKey)
        }
    }

    private var fileActionCard: CrossDeviceCard {
        guard let preview = filePreview else { return card }
        var localCard = card
        localCard.payload.localPath = preview.url.path
        return localCard
    }

    @ViewBuilder
    private var approvalBody: some View {
        if let summary = card.payload.actionSummary, !summary.isEmpty {
            Text(verbatim: summary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground2)
                .fixedSize(horizontal: false, vertical: true)
        }
        if effectiveStatus == .pending || (effectiveStatus == .running && isBusy) {
            // Phase 2 D6: Remote biometric approval is allowed in foreground for L3 / requiresLocalApproval items.
            let needsBiometric = (card.payload.requiresLocalApproval == true)
                || (card.payload.riskLevel?.uppercased() == "L3")
            HStack(spacing: 8) {
                primaryCapsuleButton(isBusy ? "处理中…" : (needsBiometric ? "验证并批准" : "批准"), disabled: isBusy) {
                    submitApprovalDecision("approve")
                }
                destructiveCapsuleButton("拒绝", disabled: isBusy) {
                    submitApprovalDecision("deny")
                }
            }
        }
        if let approvalErrorMessage, !approvalErrorMessage.isEmpty {
            Text(verbatim: approvalErrorMessage)
                .font(.caption)
                .foregroundStyle(MacDelegationSemanticInk.danger)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func submitApprovalDecision(_ decision: String) {
        guard !isBusy else { return }
        approvalErrorMessage = nil
        isBusy = true
        optimisticApprovalStatus = .running
        Task {
            let errorMessage: String?
            if let handler = IOSCrossDeviceCardActionRouter.shared.onResolveApproval {
                errorMessage = await handler(card, decision)
            } else {
                errorMessage = "审批通道尚未就绪，请稍后重试"
            }
            if let errorMessage, !errorMessage.isEmpty {
                optimisticApprovalStatus = nil
                approvalErrorMessage = errorMessage
            } else {
                optimisticApprovalStatus = (decision == "approve") ? .done : .failed
                approvalErrorMessage = nil
            }
            isBusy = false
        }
    }

    @ViewBuilder
    private var inlineHandoffSourceBarView: some View {
        let summaryText = (card.payload.summary ?? card.payload.detailText)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let pendingTask = card.payload.pendingTask?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let attachments = card.payload.attachments ?? []
        let hasOriginPointer: Bool = {
            if let conversationID, let origin = IOSHandoffOriginStore.origin(for: conversationID) {
                return !origin.sourceDeviceId.isEmpty && !origin.sourceConversationId.isEmpty
            }
            return !card.sourceDeviceId.isEmpty && (card.payload.handoffId?.isEmpty == false)
        }()
        let canReturnResult = hasOriginPointer && MacGatewayStore.shared.cloudFeatureAvailability.handoffSupported
        let hasExpandableContent = !summaryText.isEmpty || !pendingTask.isEmpty || !attachments.isEmpty || canReturnResult

        VStack(alignment: .leading, spacing: 0) {
            Button {
                guard hasExpandableContent else { return }
                withAnimation(.easeInOut(duration: 0.19)) {
                    isExpanded.toggle()
                }
                if let layoutInvalidationID {
                    ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .accessibilityHidden(true)
                    Text(verbatim: inlineHandoffSourceTitle)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    if hasExpandableContent {
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 34)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(inlineHandoffSourceTitle)

            if isExpanded, hasExpandableContent {
                Divider()
                    .overlay(AmberTheme.borderSoft)
                    .padding(.horizontal, 12)
                VStack(alignment: .leading, spacing: 8) {
                    if !summaryText.isEmpty {
                        Text(verbatim: summaryText)
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.foreground2)
                            .lineLimit(5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !attachments.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            ForEach(attachments, id: \.self) { att in
                                Button {
                                    openHandoffAttachment(att)
                                } label: {
                                    HStack(spacing: 6) {
                                        Image(systemName: att.mimeType.lowercased().hasPrefix("image/") ? "photo" : "doc")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(AmberTheme.accent)
                                        Text(verbatim: att.name)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(AmberTheme.foreground)
                                            .lineLimit(1)
                                        Spacer(minLength: 4)
                                        Image(systemName: "arrow.up.forward")
                                            .font(.caption2)
                                            .foregroundStyle(AmberTheme.muted)
                                    }
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 6)
                                    .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if !pendingTask.isEmpty {
                        Text(verbatim: "待继续：\(pendingTask)")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if canReturnResult {
                        secondaryCapsuleButton(
                            isBusy ? "带回中…" : "把结果带回 \(card.sourceDeviceName)",
                            disabled: isBusy
                        ) {
                            guard !isBusy else { return }
                            isBusy = true
                            Task {
                                await IOSCrossDeviceCardActionRouter.shared.onReturnHandoffResult?(card)
                                isBusy = false
                            }
                        }
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
        )
    }

    private func openHandoffAttachment(_ attachment: CrossDeviceCardAttachment) {
        if let localPath = attachment.localPath, !localPath.isEmpty,
           FileManager.default.fileExists(atPath: localPath) {
            let url = URL(fileURLWithPath: localPath)
            if attachment.mimeType.lowercased().hasPrefix("image/") {
                openedFileImage = ChatMediaItem(id: url.absoluteString, url: url.absoluteString, title: attachment.name)
                return
            }
            if let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
               let rootVC = scene.windows.first(where: \.isKeyWindow)?.rootViewController {
                let activity = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                rootVC.present(activity, animated: true)
                return
            }
        }
        let tempCard = CrossDeviceCard(
            kind: .file,
            cardId: "\(card.cardId):att:\(attachment.relayId ?? attachment.name)",
            sourceDeviceId: card.sourceDeviceId,
            sourceDeviceName: card.sourceDeviceName,
            title: attachment.name,
            status: .done,
            createdAt: card.createdAt,
            payload: CrossDeviceCardPayload(
                name: attachment.name,
                mimeType: attachment.mimeType,
                sizeBytes: attachment.sizeBytes,
                relayId: attachment.relayId,
                localPath: attachment.localPath
            )
        )
        IOSCrossDeviceCardActionRouter.shared.onOpenFile?(tempCard)
    }

    @ViewBuilder
    private var handoffBody: some View {
        let isIncoming = card.payload.direction == "in"
        let isAcceptedHandoff = isIncoming && effectiveStatus == .done && card.cardId.hasPrefix("handoff:accepted:")
        if let summary = card.payload.summary, !summary.isEmpty {
            Text(verbatim: summary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground2)
                .lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
        }
        if isIncoming && effectiveStatus == .pending {
            HStack(spacing: 10) {
                if let count = card.payload.messageCount, count > 0 {
                    Text(verbatim: "已附带 \(count) 条近期对话")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                }
                Spacer(minLength: 4)
                primaryCapsuleButton("继续", disabled: isBusy) {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await IOSCrossDeviceCardActionRouter.shared.onContinueHandoff?(card)
                        isBusy = false
                    }
                }
            }
        } else if isAcceptedHandoff && MacGatewayStore.shared.cloudFeatureAvailability.handoffSupported {
            HStack(spacing: 8) {
                Text(verbatim: "来自 \(card.sourceDeviceName)")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                Spacer(minLength: 4)
                secondaryCapsuleButton(isBusy ? "带回中…" : "把结果带回 \(card.sourceDeviceName)", disabled: isBusy) {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await IOSCrossDeviceCardActionRouter.shared.onReturnHandoffResult?(card)
                        isBusy = false
                    }
                }
            }
        } else if !isIncoming {
            Text(verbatim: "已交给 \(card.sourceDeviceName)")
                .font(.caption.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
        }
    }

    @ViewBuilder
    private var orchestrationBody: some View {
        let steps = card.payload.steps ?? []
        if !steps.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                    if index > 0 {
                        Divider().overlay(AmberTheme.borderSoft)
                    }
                    HStack(alignment: .top, spacing: 10) {
                        Self.orchestrationStepIcon(for: step.status)
                            .frame(width: 18, height: 18)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text(verbatim: step.title)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(AmberTheme.foreground)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let deviceName = step.targetDeviceName, !deviceName.isEmpty {
                                    Text(verbatim: deviceName)
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(AmberTheme.muted)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(AmberTheme.surface, in: Capsule())
                                }
                                Spacer(minLength: 4)
                                Text(verbatim: step.statusDisplayText)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(orchestrationStepColor(for: step.status))
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if let summary = step.outputSummary?.trimmingCharacters(in: .whitespacesAndNewlines),
                               !summary.isEmpty {
                                Text(verbatim: summary)
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.foreground2)
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }
            .padding(10)
            .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }

        if let finalResult = card.payload.finalResult {
            if let summary = finalResult.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty {
                Text(verbatim: summary)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
            if let attachments = finalResult.attachments, !attachments.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(attachments) { item in
                        if let preview = resultImages[item.id] {
                            Image(uiImage: preview)
                                .resizable()
                                .scaledToFit()
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
                                )
                                .frame(maxWidth: .infinity, maxHeight: 180, alignment: .leading)
                        }
                        Button {
                            IOSCrossDeviceCardActionRouter.shared.onOpenFile?(card.fileCard(for: item))
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: item.mimeType.hasPrefix("image/") ? "photo" : "doc.text")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(AmberTheme.accent)
                                Text(verbatim: item.name)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(AmberTheme.foreground)
                                    .lineLimit(1)
                                Spacer(minLength: 6)
                                if let size = item.sizeBytes, size > 0 {
                                    Text(verbatim: CrossDeviceCard.formatByteSize(size))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(AmberTheme.muted)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .task(id: item.id) {
                            guard item.mimeType.hasPrefix("image/"), resultImages[item.id] == nil,
                                  let url = await IOSCrossDeviceCardActionRouter.shared.onLoadFile?(card.fileCard(for: item)),
                                  let decoded = try? await ChatMediaImageLoader.shared.image(
                                      urlString: url.absoluteString,
                                      pixelLimit: 1_200
                                  ),
                                  !Task.isCancelled else { return }
                            resultImages[item.id] = decoded
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    static func orchestrationStepIcon(for status: String) -> some View {
        switch status {
        case "running":
            ProgressView()
                .controlSize(.mini)
                .tint(AmberTheme.accent)
        case "done":
            Image(systemName: "checkmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.success)
        case "failed":
            Image(systemName: "xmark.circle.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.danger)
        case "waiting_approval":
            Image(systemName: "exclamationmark.shield.fill")
                .font(.caption.weight(.semibold))
                .foregroundStyle(MacDelegationSemanticInk.warning)
        case "skipped":
            Image(systemName: "minus.circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)
        default:
            Image(systemName: "circle")
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)
        }
    }

    private func orchestrationStepColor(for status: String) -> Color {
        switch status {
        case "done": return MacDelegationSemanticInk.success
        case "running": return AmberTheme.accent
        case "waiting_approval": return MacDelegationSemanticInk.warning
        case "failed": return MacDelegationSemanticInk.danger
        default: return AmberTheme.muted
        }
    }
}
