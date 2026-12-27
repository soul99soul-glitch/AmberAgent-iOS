import SwiftUI

/// One tool call in the transcript: a quiet one-line header saying what it does, unfolding to arguments and result.
struct DesktopToolCallCard: View {
    let tool: DesktopToolCall
    @Binding var expanded: Bool
    @State private var searchImagesExpanded: Bool?

    var body: some View {
        let activity = DesktopToolActivity(tool)
        let isSearchTool = DesktopSearchImageCurator.isSearchToolName(tool.name)
        let images = isSearchTool
            ? DesktopSearchImageCurator.curateTurnImages(
                from: tool.resolvedImages,
                queryContext: DesktopSearchImageCurator.extractQueryContext(from: [tool])
            )
            : tool.resolvedImages
        let videos = tool.resolvedVideos
        let audios = tool.resolvedAudios
        VStack(alignment: .leading, spacing: 8) {
            HeaderButton(tool: tool, activity: activity, expanded: $expanded)

            if !images.isEmpty {
                if isSearchTool {
                    DesktopSearchReferenceImagesView(
                        images: images,
                        isStreaming: tool.status == .running,
                        hasReplyText: tool.status != .running,
                        manualExpanded: $searchImagesExpanded,
                        maxWidth: 520
                    )
                } else {
                    DesktopMessageImageGallery(images: images, maxWidth: 480, alignment: .leading)
                }
            }
            forEachVideo(videos)
            forEachAudio(audios)

            if expanded {
                let detailItems = DesktopToolHumanDetailFormatter.humanDetailItems(for: tool.name, arguments: tool.input)
                let outputSummary = DesktopToolHumanDetailFormatter.humanOutputSummary(for: tool.name, output: tool.output)
                VStack(alignment: .leading, spacing: 8) {
                    if let pluginSummary = DesktopToolCallPreview.pluginSummary(for: tool) {
                        HStack(spacing: 8) {
                            Image(systemName: pluginSummary.symbol)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(DesktopTheme.accent)
                            Text(pluginSummary.text)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(DesktopTheme.ink)
                                .lineLimit(2)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(DesktopTheme.honeySoft, in: RoundedRectangle(cornerRadius: 7))
                    }
                    if !detailItems.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(detailItems.enumerated()), id: \.offset) { _, item in
                                HStack(alignment: .top, spacing: 8) {
                                    Text(item.label)
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(DesktopTheme.inkTertiary)
                                        .frame(minWidth: 52, alignment: .leading)
                                    Text(item.value)
                                        .font(.system(size: 12))
                                        .foregroundStyle(DesktopTheme.inkSecondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    if let outputSummary, !outputSummary.isEmpty {
                        section("结果", outputSummary)
                    } else if detailItems.isEmpty {
                        Text(activity.summary)
                            .font(.system(size: 12))
                            .foregroundStyle(DesktopTheme.inkSecondary)
                    }
                }
                .padding(.leading, 12)
                .padding(.vertical, 6)
                .overlay(alignment: .leading) { Rectangle().fill(DesktopTheme.hairlineStrong).frame(width: 1) }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private func forEachVideo(_ videos: [DesktopVideoMedia]) -> some View {
        ForEach(Array(videos.enumerated()), id: \.offset) { _, video in
            DesktopVideoCard(video: video, maxWidth: 380)
        }
    }

    @ViewBuilder
    private func forEachAudio(_ audios: [DesktopAudioMedia]) -> some View {
        ForEach(Array(audios.enumerated()), id: \.offset) { _, audio in
            DesktopAudioCard(audio: audio, maxWidth: 360)
        }
    }

    private struct HeaderButton: View {
        let tool: DesktopToolCall
        let activity: DesktopToolActivity
        @Binding var expanded: Bool
        @Environment(\.accessibilityReduceMotion) private var reduceMotion
        @State private var hovering = false

        var body: some View {
            Button {
                if reduceMotion { expanded.toggle() }
                else { withAnimation(.smooth(duration: 0.24)) { expanded.toggle() } }
            } label: {
                HStack(spacing: 7) {
                    statusIcon
                    Text(activity.title)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(hovering || expanded ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    if expanded, let detail = activity.detail {
                        Text(detail)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Image(systemName: "chevron.right").font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering || expanded ? DesktopTheme.hover : DesktopTheme.paperDeep.opacity(0.65))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(expanded ? activity.summary : activity.title)
            .accessibilityLabel("\(expanded ? "收起" : "展开")：\(expanded ? activity.summary : activity.title)")
        }

        @ViewBuilder private var statusIcon: some View {
            switch tool.status {
            case .running: DesktopPulse()
            case .pending: Image(systemName: "hand.raised.fill").font(.system(size: 11)).foregroundStyle(DesktopTheme.accent)
            case .denied: Image(systemName: "nosign").font(.system(size: 11)).foregroundStyle(DesktopTheme.danger)
            case .complete: Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(DesktopTheme.success)
            }
        }
    }

    private func section(_ title: String, _ body: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.system(size: 11, weight: .medium)).foregroundStyle(DesktopTheme.inkTertiary)
            ScrollView(.vertical) {
                Text(body.isEmpty ? "（空）" : body)
                    .font(.system(size: 12))
                    .foregroundStyle(DesktopTheme.inkSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            .frame(maxHeight: 240)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Indents JSON objects/arrays for reading; anything else is shown as received.
    static func prettyJSON(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.first == "{" || trimmed.first == "[",
              let object = try? JSONSerialization.jsonObject(with: Data(trimmed.utf8)),
              let data = try? JSONSerialization.data(withJSONObject: object,
                  options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return value }
        return String(decoding: data, as: UTF8.self)
    }

}

/// Reusable single-line status label paced by `DesktopInlineStatusPacer` (3.0s leading+trailing throttle,
/// immediate clear on terminal/stop).
struct DesktopPacedInlineStatusText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let active: Bool
    let rawStatus: String?
    var fallbackStatus: String? = nil
    var inactiveText: String? = nil
    var minIntervalMs: Int64 = DESKTOP_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS
    @State private var pacer: DesktopInlineStatusPacer

    init(
        active: Bool,
        rawStatus: String?,
        fallbackStatus: String? = nil,
        inactiveText: String? = nil,
        minIntervalMs: Int64 = DESKTOP_INLINE_STATUS_MIN_UPDATE_INTERVAL_MS
    ) {
        self.active = active
        self.rawStatus = rawStatus
        self.fallbackStatus = fallbackStatus
        self.inactiveText = inactiveText
        self.minIntervalMs = minIntervalMs
        _pacer = State(initialValue: DesktopInlineStatusPacer(minIntervalMs: minIntervalMs))
    }

    private var displayedText: String {
        if active {
            if let paced = pacer.displayedText {
                return paced
            }
            if let raw = rawStatus?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
                return raw
            }
            if let fallback = fallbackStatus?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty {
                return fallback
            }
            return ""
        }
        return inactiveText ?? ""
    }

    var body: some View {
        Text(displayedText)
            .contentTransition(.opacity)
            .animation(.easeInOut(duration: reduceMotion ? 0.1 : 0.18), value: displayedText)
            .onAppear {
                pacer.update(active: active, rawStatus: rawStatus, fallbackStatus: fallbackStatus)
            }
            .onChange(of: active) { _, newValue in
                pacer.update(active: newValue, rawStatus: rawStatus, fallbackStatus: fallbackStatus)
            }
            .onChange(of: rawStatus) { _, newValue in
                pacer.update(active: active, rawStatus: newValue, fallbackStatus: fallbackStatus)
            }
            .onChange(of: fallbackStatus) { _, newValue in
                pacer.update(active: active, rawStatus: rawStatus, fallbackStatus: newValue)
            }
            .onDisappear {
                pacer.reset()
            }
    }
}

/// Single-line in-place tool progress bar for an entire assistant turn.
/// Replaces per-tool cards in the transcript so multi-step ReAct progress updates in a single line.
struct DesktopTurnToolProgressBar: View, Equatable {
    let progress: DesktopTurnToolProgress
    var historyOnly = false
    let conversationID: UUID
    let messageID: UUID
    let collaborations: DesktopCollaborations?
    var queryContext: String = ""
    var maxWidth: CGFloat = 560
    @Binding var expanded: Bool
    @Binding var searchImagesExpanded: Bool?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var screenshotsExpanded = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.messageID == rhs.messageID && lhs.conversationID == rhs.conversationID
            && lhs.progress == rhs.progress && lhs.historyOnly == rhs.historyOnly && lhs.collaborations === rhs.collaborations
            && lhs.queryContext == rhs.queryContext && lhs.maxWidth == rhs.maxWidth
    }

    private var dispatchedMember: DesktopCollaborationOutput? {
        guard let tool = progress.tools.last(where: { $0.status == .running || $0.status == .pending }),
              tool.name == "subagent_dispatch" else { return nil }
        return collaborations?.runs.last {
            $0.parentConversationID == conversationID && $0.dispatchToolID == tool.id
        }?.outputs.first
    }

    var body: some View {
        let presentations = progress.tools.map(DesktopToolPresentationCache.shared.entry(for:))
        let searchRawImages = presentations
            .filter { $0.screenshot == nil && DesktopSearchImageCurator.isSearchToolName($0.tool.name) }
            .flatMap(\.images)
        let curatedSearchImages = searchRawImages.isEmpty
            ? []
            : DesktopSearchImageCurator.curateTurnImages(
                from: searchRawImages,
                queryContext: queryContext
            )
        let otherToolImages = presentations
            .filter { $0.screenshot == nil && !DesktopSearchImageCurator.isSearchToolName($0.tool.name) }
            .flatMap(\.images)
        var seen = Set<String>()
        let shots = presentations.flatMap { entry -> [DesktopMessageImage] in
            guard let shot = entry.screenshot, !shot.isDuplicate, !entry.images.isEmpty else { return [] }
            if let relay = shot.relayId, !seen.insert(relay).inserted { return [] }
            return entry.images
        }
        let allVideos = presentations.flatMap(\.videos)
        let allAudios = presentations.flatMap(\.audios)
        let member = dispatchedMember
        let headline = historyOnly ? "查看步骤" : member.map { "\(DesktopPixelAgent.displayName($0.name))出发帮你查" } ?? (expanded ? progress.headline : progress.compactHeadline)
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if reduceMotion { expanded.toggle() }
                else { withAnimation(.smooth(duration: 0.24)) { expanded.toggle() } }
            } label: {
                HStack(spacing: 7) {
                    if historyOnly {
                        Image(systemName: "list.bullet")
                    } else if let member {
                        DesktopPixelAgentIcon(name: member.name, size: 18, running: member.status == .running)
                    } else if let returned = presentations.last?.returns.first(where: { $0.status == .completed })?.name,
                       progress.status == .complete {
                        DesktopPixelAgentIcon(name: returned, size: 18)
                    } else {
                        statusIcon
                    }
                    DesktopPacedInlineStatusText(
                        active: !historyOnly && progress.isStreaming && progress.status == .running,
                        rawStatus: headline,
                        inactiveText: headline
                    )
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(hovering || expanded ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if let badge = progress.stepBadge {
                        Text(badge)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesktopTheme.paper.opacity(0.75), in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                }
                .padding(.horizontal, 11)
                .frame(height: 30)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(hovering || expanded ? DesktopTheme.hover : DesktopTheme.paperDeep.opacity(0.65))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .onHover { hovering = $0 }
            .help(headline)
            .accessibilityLabel("\(expanded ? "收起" : "展开")进度：\(headline)")

            let returns = DesktopPixelAgent.returnGroups(presentations.map(\.returns))
            ForEach(returns) { group in
                DesktopPixelAgentReturnCapsule(items: group.items)
            }

            if !curatedSearchImages.isEmpty {
                DesktopSearchReferenceImagesView(
                    images: curatedSearchImages,
                    isStreaming: progress.isStreaming,
                    hasReplyText: progress.hasReplyText,
                    manualExpanded: $searchImagesExpanded,
                    maxWidth: maxWidth
                )
            }
            if !otherToolImages.isEmpty {
                DesktopMessageImageGallery(images: otherToolImages, maxWidth: min(480, maxWidth), alignment: .leading)
            }
            if !shots.isEmpty {
                DisclosureGroup(isExpanded: $screenshotsExpanded) {
                    DesktopMessageImageGallery(images: shots, maxWidth: 320, alignment: .leading)
                } label: {
                    Label("过程截图 · \(shots.count) 张", systemImage: "photo.on.rectangle")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                }
            }
            ForEach(Array(allVideos.enumerated()), id: \.offset) { _, video in
                DesktopVideoCard(video: video, maxWidth: 380)
            }
            ForEach(Array(allAudios.enumerated()), id: \.offset) { _, audio in
                DesktopAudioCard(audio: audio, maxWidth: 360)
            }

            if expanded {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(progress.tools.enumerated()), id: \.element.id) { index, tool in
                        let activity = DesktopToolActivity(tool)
                        let detailItems = DesktopToolHumanDetailFormatter.humanDetailItems(for: tool.name, arguments: tool.input)
                        let outputSummary = DesktopToolHumanDetailFormatter.humanOutputSummary(for: tool.name, output: tool.output)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text("\(index + 1).")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                                Text(activity.summary)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(DesktopTheme.ink)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                            }
                            if !detailItems.isEmpty {
                                Text(detailItems.prefix(2).map { "\($0.label)：\($0.value)" }.joined(separator: " · "))
                                    .font(.system(size: 11))
                                    .foregroundStyle(DesktopTheme.inkTertiary)
                                    .lineLimit(detailItems.first?.label == "命令" ? nil : 2)
                                    .textSelection(.enabled)
                            }
                            if let outputSummary, !outputSummary.isEmpty {
                                Text(outputSummary)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(DesktopTheme.inkSecondary)
                                    .lineLimit(3)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
                .padding(.leading, 12)
                .padding(.vertical, 6)
                .overlay(alignment: .leading) { Rectangle().fill(DesktopTheme.hairlineStrong).frame(width: 1) }
                .padding(.top, 2)
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder private var statusIcon: some View {
        switch progress.status {
        case .running: DesktopPulse()
        case .pending: Image(systemName: "hand.raised.fill").font(.system(size: 11)).foregroundStyle(DesktopTheme.accent)
        case .denied: Image(systemName: "nosign").font(.system(size: 11)).foregroundStyle(DesktopTheme.danger)
        case .complete: Image(systemName: "checkmark.circle.fill").font(.system(size: 11)).foregroundStyle(DesktopTheme.success)
        }
    }
}
