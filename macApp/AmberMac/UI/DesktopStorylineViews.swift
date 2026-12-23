import SwiftUI

struct DesktopStorylineShelf: View {
    let store: DesktopCloudSelfStore
    @State private var busyID: String?
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("替你挂着的事").font(DesktopTheme.serif(size: 17, weight: .semibold))
            ForEach(store.storylines) { line in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(line.facet ?? line.subjectKey ?? "公开进展").font(.headline)
                        Text(line.currentState).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    if busyID == line.id {
                        ProgressView().controlSize(.small)
                    } else if line.canManage == true {
                        Button("停追") { stop(line, delete: false) }
                        Button(role: .destructive) { stop(line, delete: true) } label: {
                            Label("删除", systemImage: "trash").labelStyle(.iconOnly)
                        }
                        .help("删除")
                    }
                }
                .disabled(busyID != nil)
            }
            if let failure { Text(failure).font(.caption).foregroundStyle(.secondary) }
        }
        .padding(16)
        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 14))
    }

    private func stop(_ line: DesktopCloudStoryline, delete: Bool) {
        guard busyID == nil else { return }
        busyID = line.id
        failure = nil
        Task {
            defer { busyID = nil }
            do { try await store.stopStoryline(line, delete: delete) }
            catch { failure = error.localizedDescription }
        }
    }
}

struct DesktopWatchPublicTopicSheet: View {
    let store: DesktopCloudSelfStore
    let connection: DesktopCloudConnection
    let owner: UUID
    let anchor: DesktopMessage
    @Environment(\.dismiss) private var dismiss
    @State private var subject = ""
    @State private var facet = ""
    @State private var knownFact = ""
    @State private var failure: String?
    @State private var submitting = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("跟进公开动态").font(.headline)
            TextField("公开主题或检索词", text: $subject)
            TextField("关注哪方面", text: $facet)
            TextField("已知的公开进展（可选）", text: $knownFact)
            if let failure { Text(failure).font(.caption).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("交给云端跟进") {
                    submitting = true
                    Task {
                        defer { submitting = false }
                        do {
                            let request = try DesktopCloudStorylineRequest(subject: subject, facet: facet, knownFact: knownFact,
                                deviceID: connection.deviceId, conversationID: owner, anchor: anchor)
                            try await store.createStoryline(request, source: connection)
                            dismiss()
                        } catch { failure = error.localizedDescription }
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(subject.isEmpty || facet.isEmpty)
            }
        }
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .padding(20)
        .frame(width: 380)
    }
}

struct DesktopLocalStorylineQuote: View {
    let workspace: DesktopWorkspace
    let event: DesktopCloudDialogueEvent
    @State private var quote: DesktopReplyTo?

    var body: some View {
        Group {
            if let quote { DesktopReplyPreview(replyTo: quote, expanded: false) }
            else { Color.clear.frame(height: 0) }
        }
        .task(id: event.id) {
            quote = await workspace.localStorylineQuote(for: event)
        }
    }
}
