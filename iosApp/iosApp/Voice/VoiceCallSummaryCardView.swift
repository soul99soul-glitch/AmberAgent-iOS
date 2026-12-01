import SwiftUI

struct VoiceCallTranscriptSheetTarget: Identifiable, Equatable, Sendable {
    let summary: VoiceCallSummaryCardModel
    let entries: [VoiceCallTranscriptEntry]
    let agentDisplayName: String

    var id: String { summary.callId }
}

/// Compact timeline card rendered at the end of a voice call, replacing per-turn spoken bubbles
/// with call duration, turn count, up to 2 lines of truncated transcript preview, and tap-to-open detail.
struct VoiceCallSummaryCardView: View {
    let card: VoiceCallSummaryCardModel
    let onTap: () -> Void

    @Environment(\.chatAgentDisplayNameOverride) private var agentDisplayNameOverride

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

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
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
                        Text("语音通话")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(AmberTheme.foreground)
                            .lineLimit(1)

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

                if !card.previewLines.isEmpty {
                    Divider()
                        .overlay(AmberTheme.separator.opacity(0.65))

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
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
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
        }
        .buttonStyle(AmberPressFeedbackStyle(pressedScale: 0.985, haptic: .selection))
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.voiceCall.summaryCard")
        .accessibilityHint("点击查看完整语音通话记录")
    }
}

/// Bottom sheet showing the full chronological transcript for a single voice call.
struct VoiceCallTranscriptSheetView: View {
    let target: VoiceCallTranscriptSheetTarget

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
                    Text("通话记录")
                        .font(.headline)
                        .foregroundStyle(AmberTheme.foreground)
                    Text(subtitle)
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
            .padding(.top, 18)
            .padding(.bottom, 14)

            Divider()
                .overlay(AmberTheme.separator)

            if target.entries.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "waveform")
                        .font(.system(size: 28, weight: .regular))
                        .foregroundStyle(AmberTheme.muted2)
                    Text("暂无可展开的口语转写记录")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(AmberTheme.foreground2)
                    Text("本次通话的对话内容已直接保留在聊天时间线中。")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .multilineTextAlignment(.center)
                }
                .padding(32)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        ForEach(target.entries) { entry in
                            transcriptRow(entry)
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 16)
                }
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
