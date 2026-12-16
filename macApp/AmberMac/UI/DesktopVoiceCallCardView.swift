import AppKit
import SwiftUI

/// The transcript stays available while the minutes are being prepared.
/// Clicking opens `DesktopVoiceCallDetailSheet` with the full chronological transcript.
struct DesktopVoiceCallSummaryCard: View, Equatable {
    let summary: DesktopVoiceCallSummary
    let transcriptEntries: [DesktopVoiceCallTranscriptEntry]
    let userDisplayName: String
    let assistantDisplayName: String
    let highlighted: Bool
    let onSelect: () -> Void
    var retry: () -> Void = {}

    @State private var hovering = false

    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.summary == rhs.summary
            && lhs.transcriptEntries == rhs.transcriptEntries
            && lhs.userDisplayName == rhs.userDisplayName
            && lhs.assistantDisplayName == rhs.assistantDisplayName
            && lhs.highlighted == rhs.highlighted
    }

    private var resolvedUserName: String {
        let trimmed = userDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "你" : trimmed
    }

    private var resolvedAssistantName: String {
        let trimmed = assistantDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? DesktopAgentSoulStore.defaultDisplayName : trimmed
    }

    private var resolvedTurnCount: Int {
        DesktopVoiceCallCardModel.resolvedTurnCount(
            entries: transcriptEntries,
            reportedTurnCount: summary.turnCount
        )
    }

    private var previewLines: [DesktopVoiceCallPreviewLine] {
        if !transcriptEntries.isEmpty {
            return DesktopVoiceCallCardModel.previewLines(from: transcriptEntries)
        }
        return Array(summary.previewLines.prefix(2))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onSelect) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 10) {
                        ZStack {
                            Circle()
                                .fill(DesktopTheme.honeySoft)
                                .frame(width: 30, height: 30)
                            Image(systemName: "phone.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(DesktopTheme.accent)
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(summary.digest.heading)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(DesktopTheme.ink)
                            Text("\(summary.formattedDuration) · \(resolvedTurnCount) 轮对话")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(DesktopTheme.inkSecondary)
                        }

                        Spacer(minLength: 8)

                        HStack(spacing: 4) {
                            Text("查看记录")
                                .font(.system(size: 11.5, weight: .medium))
                            Image(systemName: "chevron.right")
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .foregroundStyle(hovering ? DesktopTheme.accent : DesktopTheme.inkTertiary)
                    }

                    .contentShape(Rectangle())
                    if summary.digest.digestStatus == .generating {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("正在整理纪要…")
                        }
                    } else if summary.digest.digestStatus == .ready {
                        Rectangle().fill(DesktopTheme.hairline).frame(height: 0.75)
                        VStack(alignment: .leading, spacing: 5) {
                            if let error = summary.digest.digestError { Text(error).font(.caption) }
                            if let overview = summary.digest.overview {
                                Text(overview).lineLimit(4)
                            } else {
                                ForEach(Array(summary.digest.keyPoints.prefix(3).enumerated()), id: \.offset) { _, point in
                                    Text("• " + point)
                                }
                            }
                        }
                        .font(.system(size: 12.5))
                        .foregroundStyle(DesktopTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        if !summary.digest.actionItems.isEmpty {
                            Label("待办 \(summary.digest.actionItems.count)", systemImage: "checklist").font(.caption)
                        }
                    }
                    if summary.digest.digestStatus == .idle && !previewLines.isEmpty {
                        Rectangle()
                            .fill(DesktopTheme.hairline)
                            .frame(height: 0.75)

                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(Array(previewLines.enumerated()), id: \.offset) { _, line in
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(speakerLabel(for: line.role))
                                        .font(.system(size: 11.5, weight: .semibold))
                                        .foregroundStyle(line.role == .user ? DesktopTheme.accentInk : DesktopTheme.inkTertiary)
                                        .lineLimit(1)
                                    Text(line.text)
                                        .font(.system(size: 12.5))
                                        .foregroundStyle(DesktopTheme.inkSecondary)
                                        .lineLimit(2)
                                        .truncationMode(.tail)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                }
            }
            .buttonStyle(.plain)
            if !transcriptEntries.isEmpty, summary.digest.digestStatus == .failed || summary.digest.digestStatus == .idle {
                HStack {
                    if summary.digest.digestStatus == .failed { Text("纪要暂未生成").foregroundStyle(.secondary) }
                    Button("整理纪要", action: retry).buttonStyle(.borderless)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: 460, alignment: .leading)
        .background(
            highlighted ? DesktopTheme.honeySoft : DesktopTheme.card,
            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    hovering || highlighted ? DesktopTheme.honeyEdge : DesktopTheme.hairline,
                    lineWidth: 0.75
                )
        )
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .onHover { hovering = $0 }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(summary.digest.heading)，时长 \(summary.formattedDuration)，共 \(resolvedTurnCount) 轮，点击查看完整对话记录")
        .accessibilityIdentifier("voice-call-card-\(summary.callID)")
    }

    private func speakerLabel(for role: DesktopMessageRole) -> String {
        role == .user ? "\(resolvedUserName)：" : "\(resolvedAssistantName)："
    }
}

/// Chronological transcript detail sheet presented when clicking a voice call summary card.
struct DesktopVoiceCallDetailSheet: View {
    let summary: DesktopVoiceCallSummary
    let entries: [DesktopVoiceCallTranscriptEntry]
    var retry: () -> Void = {}
    let userDisplayName: String
    let assistantDisplayName: String

    @Environment(\.dismiss) private var dismiss
    @State private var copied = false

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    private var resolvedUserName: String {
        let trimmed = userDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "你" : trimmed
    }

    private var resolvedAssistantName: String {
        let trimmed = assistantDisplayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? DesktopAgentSoulStore.defaultDisplayName : trimmed
    }

    private var resolvedTurnCount: Int {
        DesktopVoiceCallCardModel.resolvedTurnCount(
            entries: entries,
            reportedTurnCount: summary.turnCount
        )
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Rectangle()
                .fill(DesktopTheme.hairline)
                .frame(height: 1)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if !entries.isEmpty || summary.digest.digestStatus == .ready {
                        VoiceMinutesDetail(minutes: summary.digest, hasTranscript: !entries.isEmpty, retry: retry)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DesktopTheme.hairline, lineWidth: 0.75))
                        Divider()
                    }
                    Text("通话原文").font(.subheadline.bold())
                    if entries.isEmpty {
                        Label("暂无可展示的口语转写记录", systemImage: "waveform")
                            .font(.system(size: 13.5)).foregroundStyle(DesktopTheme.inkSecondary)
                    }
                    ForEach(entries) { entry in entryRow(entry) }
                }
                .padding(18)
            }
        }
        .frame(minWidth: 480, idealWidth: 540, minHeight: 400, idealHeight: 540)
        .background(DesktopTheme.paper)
        .accessibilityIdentifier("voice-call-detail-sheet")
    }

    private var header: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(DesktopTheme.honeySoft)
                    .frame(width: 34, height: 34)
                Image(systemName: "phone.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(DesktopTheme.accent)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(summary.digest.heading)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(DesktopTheme.ink)
                let start = entries.first?.timestamp.map { Self.timeFormatter.string(from: $0) + " · " } ?? ""
                Text("\(start)\(summary.formattedDuration) · 共 \(resolvedTurnCount) 轮 · \(entries.count) 条对话")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(DesktopTheme.inkSecondary)
            }

            Spacer(minLength: 12)

            if !entries.isEmpty {
                Button {
                    let formatted = entries.map { entry in
                        let name = entry.role == .user ? resolvedUserName : resolvedAssistantName
                        return "\(name)：\(entry.text)"
                    }.joined(separator: "\n")
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(formatted, forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "已复制" : "复制全文", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button("完成") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .tint(DesktopTheme.accent)
            .controlSize(.small)
            .keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(DesktopTheme.paperSide)
    }

    private func entryRow(_ entry: DesktopVoiceCallTranscriptEntry) -> some View {
        let isUser = entry.role == .user
        let speaker = isUser ? resolvedUserName : resolvedAssistantName
        return VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Text(speaker)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(isUser ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
                if let timestamp = entry.timestamp {
                    Text(Self.timeFormatter.string(from: timestamp))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(DesktopTheme.inkTertiary)
                }
                Spacer(minLength: 0)
            }

            Text(entry.text)
                .font(.system(size: 13.5))
                .foregroundStyle(DesktopTheme.ink)
                .lineSpacing(4)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(
            isUser ? DesktopTheme.paperDeep : DesktopTheme.card,
            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
        )
    }
}
