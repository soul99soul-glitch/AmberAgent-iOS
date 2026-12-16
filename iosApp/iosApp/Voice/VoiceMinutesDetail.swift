import SwiftUI

struct VoiceMinutesDetail: View {
    let minutes: VoiceCallMinutes
    let hasTranscript: Bool
    let retry: () -> Void
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if minutes.digestStatus == .ready {
                if let overview = minutes.overview { Text(overview) }
                section("核心要点", minutes.keyPoints)
                section("待办与后续", minutes.actionItems)
            } else if minutes.digestStatus == .failed {
                Text("纪要暂未生成").foregroundStyle(.secondary)
            }
            if let error = minutes.digestError {
                Text(error).font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                if minutes.digestStatus == .ready {
                    Button(copied ? "已复制" : "复制纪要") {
                        #if os(macOS)
                        NSPasteboard.general.clearContents()
                        copied = NSPasteboard.general.setString(minutes.markdown, forType: .string)
                        #else
                        UIPasteboard.general.string = minutes.markdown
                        copied = true
                        #endif
                    }
                }
                if minutes.digestStatus == .generating {
                    ProgressView().controlSize(.small)
                    Text("正在整理纪要…")
                } else if hasTranscript {
                    Button(minutes.digestStatus == .ready ? "重新整理" : "整理纪要") {
                        copied = false
                        retry()
                    }
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .font(.callout)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private func section(_ label: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            Text(label).font(.subheadline.bold())
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text("• " + item) }
        }
    }
}
