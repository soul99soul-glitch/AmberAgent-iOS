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
