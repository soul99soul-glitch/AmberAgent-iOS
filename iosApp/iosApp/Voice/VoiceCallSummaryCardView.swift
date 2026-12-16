import SwiftUI

struct VoiceCallTranscriptSheetTarget: Identifiable, Equatable, Sendable {
    let summary: VoiceCallSummaryCardModel
    let entries: [VoiceCallTranscriptEntry]
    let agentDisplayName: String

    var id: String { summary.callId }
}

/// Compact timeline card rendered at the end of a voice call, replacing per-turn spoken bubbles
/// with call duration, turn count, collapsible post-call summary bullets (or 2-line preview),
/// extracted todo/memory badges, and tap-to-open full transcript detail.
struct ExpandedVoiceSummariesKey: PreferenceKey {
    static let defaultValue: Set<String> = []

    static func reduce(value: inout Set<String>, nextValue: () -> Set<String>) {
        value.formUnion(nextValue())
    }
}

struct VoiceCallSummaryCardView: View {
    let card: VoiceCallSummaryCardModel
    let onTap: () -> Void
    var retry: () -> Void = {}
    var onExpansionChange: (() -> Void)? = nil

    #if DEBUG
    static var onExpansionToggleAvailableForTesting: ((String, @escaping () -> Void) -> Void)?
    #endif

    @Environment(\.chatAgentDisplayNameOverride) private var agentDisplayNameOverride
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isSummaryExpanded = false

    private func toggleSummaryExpansion() {
        withAnimation(reduceMotion ? nil : .snappy(duration: 0.22)) {
            isSummaryExpanded.toggle()
            onExpansionChange?()
        }
    }

    private var resolvedAgentName: String {
        let base = agentDisplayNameOverride ?? AgentSoulStore.shared.displayName
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? AgentSoulStore.defaultDisplayName : trimmed
    }

    private var metadataLine: String {
        if card.turnCount > 0 {
            return "\(card.formattedDuration) · \(card.turnCount) 轮对话"
        }
        return card.formattedDuration
    }

    private var hasExpandableDigest: Bool {
        card.summaryPoints.count > (card.minutes.overview == nil ? 2 : 0) || !card.displayMinutes.actionItems.isEmpty || !card.extractedMemories.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onTap) {
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(AmberTheme.accentTint)
                            .frame(width: 32, height: 32)
                        Image(systemName: "phone.fill")
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(AmberTheme.accent)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(card.minutes.heading)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                            .fixedSize(horizontal: false, vertical: true)

                        Text(metadataLine)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    HStack(spacing: 3) {
                        Text("详情")
                            .font(.caption)
                            .foregroundStyle(AmberTheme.muted)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(AmberTheme.muted2)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("点击查看完整语音通话记录")

            if card.minutes.digestStatus == .generating {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("正在整理纪要…").font(.caption)
                }
            } else if card.minutes.digestStatus == .ready {
                Divider().overlay(AmberTheme.separator.opacity(0.65))
                if let error = card.minutes.digestError { Text(error).font(.caption).foregroundStyle(AmberTheme.muted) }
                if let overview = card.minutes.overview {
                    Text(overview).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                let visiblePoints = isSummaryExpanded ? card.summaryPoints
                    : card.minutes.overview == nil ? Array(card.summaryPoints.prefix(2)) : []
                if !visiblePoints.isEmpty || isSummaryExpanded {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(visiblePoints.enumerated()), id: \.offset) { _, point in
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Circle()
                                    .fill(AmberTheme.accent.opacity(0.75))
                                    .frame(width: 4.5, height: 4.5)
                                    .offset(y: -1.5)
                                Text(point)
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.foreground2)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }

                        if isSummaryExpanded {
                            if !card.displayMinutes.actionItems.isEmpty {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(card.displayMinutes.actionItems, id: \.self) { todo in
                                        Label(todo, systemImage: "checklist")
                                            .font(.caption2)
                                            .foregroundStyle(AmberTheme.accent)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(.top, 2)
                            }
                            if !card.extractedMemories.isEmpty {
                                VStack(alignment: .leading, spacing: 3) {
                                    ForEach(card.extractedMemories, id: \.self) { memory in
                                        Label(memory, systemImage: "sparkles")
                                            .font(.caption2)
                                            .foregroundStyle(AmberTheme.muted)
                                            .fixedSize(horizontal: false, vertical: true)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                }
                                .padding(.top, 1)
                            }
                        }
                    }
                }

                if hasExpandableDigest {
                    HStack(spacing: 8) {
                        if !isSummaryExpanded {
                            if !card.displayMinutes.actionItems.isEmpty {
                                Label("待办 +\(card.displayMinutes.actionItems.count)", systemImage: "checklist")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AmberTheme.accent)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(AmberTheme.accentTint, in: Capsule())
                            }
                            if !card.extractedMemories.isEmpty {
                                Label("记忆 +\(card.extractedMemories.count)", systemImage: "sparkles")
                                    .font(.caption2.weight(.medium))
                                    .foregroundStyle(AmberTheme.foreground2)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2.5)
                                    .background(AmberTheme.surface2, in: Capsule())
                            }
                        }

                        Spacer(minLength: 4)

                        Button {
                            toggleSummaryExpansion()
                        } label: {
                            HStack(spacing: 3) {
                                Text(isSummaryExpanded ? "收起要点" : "展开纪要")
                                    .font(.caption2.weight(.medium))
                                Image(systemName: isSummaryExpanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .foregroundStyle(AmberTheme.muted)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("chat.voiceCall.summaryCard.toggleExpand")
                        #if DEBUG
                        .onAppear {
                            Self.onExpansionToggleAvailableForTesting?(card.callId, toggleSummaryExpansion)
                        }
                        #endif
                    }
                }
            } else if card.canGenerateMinutes {
                HStack {
                    if card.minutes.digestStatus == .failed { Text("纪要暂未生成").foregroundStyle(AmberTheme.muted) }
                    Button("整理纪要", action: retry).buttonStyle(.borderless)
                }.font(.caption)
            }
            if card.minutes.digestStatus == .idle && !card.previewLines.isEmpty {
                Divider()
                    .overlay(AmberTheme.separator.opacity(0.65))

                Button(action: onTap) {
                    VStack(alignment: .leading, spacing: 5) {
                        ForEach(Array(card.previewLines.prefix(2).enumerated()), id: \.offset) { _, line in
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(line.speaker == .user ? "我：" : "\(resolvedAgentName)：")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(line.speaker == .user ? AmberTheme.muted : AmberTheme.accent)
                                    .fixedSize(horizontal: true, vertical: false)

                                Text(line.text)
                                    .font(.caption)
                                    .foregroundStyle(AmberTheme.foreground2)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(AmberTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .stroke(AmberTheme.borderSoft, lineWidth: 0.75)
        )
        .contentShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .preference(key: ExpandedVoiceSummariesKey.self, value: isSummaryExpanded ? [card.callId] : [])
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.voiceCall.summaryCard")
    }
}

/// Bottom sheet showing the full chronological transcript for a single voice call.
struct VoiceCallTranscriptSheetView: View {
    let target: VoiceCallTranscriptSheetTarget
    let viewModel: ChatViewModel
    @State private var fullTranscript: [VoiceCallTranscriptEntry]?
    @State private var latestMinutes: VoiceCallMinutes?
    private var minutes: VoiceCallMinutes { latestMinutes ?? target.summary.displayMinutes }

    @Environment(\.dismiss) private var dismiss

    private var subtitle: String {
        if target.summary.turnCount > 0 {
            return "\(target.summary.formattedDuration) · \(target.summary.turnCount) 轮对话"
        }
        return target.summary.formattedDuration
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: 12) {
                ZStack {
                    Circle()
                        .fill(AmberTheme.accentTint)
                        .frame(width: 34, height: 34)
                    Image(systemName: "phone.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(AmberTheme.accent)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(minutes.heading)
                        .font(.headline)
                        .foregroundStyle(AmberTheme.foreground)
                    Text([(fullTranscript ?? target.entries).first?.timestampLabel, subtitle].compactMap { $0 }.joined(separator: " · "))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted)
                }

                Spacer(minLength: 8)

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(AmberTheme.muted)
                        .frame(width: 30, height: 30)
                        .background(AmberTheme.surface2, in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("关闭")
            }
            .padding(.horizontal, 18)
            .onChange(of: viewModel.messageRevision, initial: true) {
                latestMinutes = viewModel.messages.reversed().lazy.compactMap { ChatVoiceCallMetadata.summaryCard(for: $0) }
                    .first { $0.callId == target.id }?.displayMinutes
            }
            .task(id: target.id) {
                guard let id = viewModel.currentRun.state.conversationId,
                      let stored = try? await viewModel.conversationStore?.messagesForExport(for: id) else { return }
                let merged = VoiceCallPostCallDigestCoordinator.mergeTranscriptMessages(persisted: stored, live: viewModel.messages)
                fullTranscript = ChatVoiceCallMetadata.transcriptEntries(forCallId: target.id, in: merged)
            }
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()
                .overlay(AmberTheme.separator)

            let entries = fullTranscript ?? target.entries
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if !entries.isEmpty || minutes.digestStatus == .ready {
                        VoiceMinutesDetail(minutes: minutes, hasTranscript: !entries.isEmpty) {
                            viewModel.retryVoiceMinutes(target.id)
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14))
                        Divider()
                    }
                    Text("通话原文").font(.subheadline.bold())
                    if entries.isEmpty {
                        Label("暂无可展开的口语转写记录", systemImage: "waveform")
                            .font(.subheadline).foregroundStyle(AmberTheme.muted)
                    }
                    ForEach(entries) { entry in transcriptRow(entry) }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 16)
            }
        }
        .background(AmberTheme.background)
        .accessibilityIdentifier("chat.voiceCall.transcriptSheet")
    }

    private func transcriptRow(_ entry: VoiceCallTranscriptEntry) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(entry.isUser ? "我" : target.agentDisplayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(entry.isUser ? AmberTheme.foreground2 : AmberTheme.accent)

                if let time = entry.timestampLabel, !time.isEmpty {
                    Text(time)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(AmberTheme.muted2)
                }
            }

            Text(entry.text)
                .font(.body)
                .foregroundStyle(AmberTheme.foreground)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(entry.isUser ? AmberTheme.surface2.opacity(0.85) : AmberTheme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(AmberTheme.borderSoft.opacity(0.8), lineWidth: 0.5)
        )
    }
}
