import SwiftUI

/// One tool call in the transcript: a quiet one-line header saying what it does, unfolding to arguments and result.
struct DesktopToolCallCard: View {
    let tool: DesktopToolCall
    @Binding var expanded: Bool

    var body: some View {
        let activity = DesktopToolActivity(tool)
        let images = tool.resolvedImages
        let videos = tool.resolvedVideos
        let audios = tool.resolvedAudios
        VStack(alignment: .leading, spacing: 8) {
            HeaderButton(tool: tool, activity: activity, expanded: $expanded)

            if !images.isEmpty {
                DesktopMessageImageGallery(images: images, maxWidth: 480, alignment: .leading)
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
                    if let detail = activity.detail {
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
            .help(activity.summary)
            .accessibilityLabel("\(expanded ? "收起" : "展开")：\(activity.title)\(activity.detail.map { " " + $0 } ?? "")")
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
            .animation(.easeInOut(duration: 0.18), value: displayedText)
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
struct DesktopTurnToolProgressBar: View {
    let progress: DesktopTurnToolProgress
    let conversationID: UUID
    let collaborations: DesktopCollaborations?
    @Binding var expanded: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var hovering = false
    @State private var screenshotsExpanded = false

    private var allImages: [DesktopMessageImage] {
        progress.tools.filter {
            CrossDeviceToolNames.processScreenshot($0.name, output: $0.output) == nil
        }.flatMap(\.resolvedImages)
    }

    private var screenshots: [DesktopMessageImage] {
        var seen = Set<String>()
        return progress.tools.flatMap { tool -> [DesktopMessageImage] in
            guard let shot = CrossDeviceToolNames.processScreenshot(tool.name, output: tool.output), !shot.isDuplicate else {
                return []
            }
            let images = tool.resolvedImages
            guard !images.isEmpty else { return [] }
            if let relayId = shot.relayId, !seen.insert(relayId).inserted { return [] }
            return images
        }
    }

    private var allVideos: [DesktopVideoMedia] {
        progress.tools.flatMap(\.resolvedVideos)
    }

    private var allAudios: [DesktopAudioMedia] {
        progress.tools.flatMap(\.resolvedAudios)
    }

    private var dispatchedMember: DesktopCollaborationOutput? {
        guard let tool = progress.tools.last(where: { $0.status == .running || $0.status == .pending }),
              tool.name == "subagent_dispatch" else { return nil }
        return collaborations?.runs.last {
            $0.parentConversationID == conversationID && $0.dispatchToolID == tool.id
        }?.outputs.first
    }

    var body: some View {
        let member = dispatchedMember
        let headline = member.map { "\(DesktopPixelAgent.displayName($0.name))出发帮你查" } ?? progress.headline
        VStack(alignment: .leading, spacing: 8) {
            Button {
                if reduceMotion { expanded.toggle() }
                else { withAnimation(.smooth(duration: 0.24)) { expanded.toggle() } }
            } label: {
                HStack(spacing: 7) {
                    if let member {
                        DesktopPixelAgentIcon(name: member.name, size: 18, running: member.status == .running)
                    } else if let returned = progress.tools.last.flatMap({ DesktopPixelAgent.returnedNames($0).first }),
                       progress.status == .complete {
                        DesktopPixelAgentIcon(name: returned, size: 18)
                    } else {
                        statusIcon
                    }
                    DesktopPacedInlineStatusText(
                        active: progress.isStreaming && progress.status == .running,
                        rawStatus: headline,
                        inactiveText: headline
                    )
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(hovering || expanded ? DesktopTheme.ink : DesktopTheme.inkSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(1)
                    if let badge = progress.stepBadge {
                        Text(badge)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(DesktopTheme.inkTertiary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(DesktopTheme.paper.opacity(0.75), in: Capsule())
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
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
            .help(headline)
            .accessibilityLabel("\(expanded ? "收起" : "展开")进度：\(headline)")

            let returns = DesktopPixelAgent.returnGroups(progress.tools)
            ForEach(returns) { group in
                DesktopPixelAgentReturnCapsule(items: group.items)
            }

            if !allImages.isEmpty {
                DesktopMessageImageGallery(images: allImages, maxWidth: 480, alignment: .leading)
            }
            let shots = screenshots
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
                                    .lineLimit(2)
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
