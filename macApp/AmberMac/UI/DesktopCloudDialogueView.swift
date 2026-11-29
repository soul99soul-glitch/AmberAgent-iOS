import SwiftUI

struct DesktopCloudDialogueView: View {
    let store: DesktopCloudSelfStore
    @Bindable var session: DesktopCloudDialogueSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var selectedID = DesktopCloudDialogueProjection.primaryConversationID
    @State private var highlighted: DesktopMessageOriginRef?
    @State private var expanded: DesktopMessageOriginRef?
    @State private var watchAnchor: DesktopCloudMailWatchAnchor?

    private var choices: [(id: String, title: String)] {
        let primary = DesktopCloudDialogueProjection.primaryConversationID
        var result = [(id: primary, title: "主会话")]
        var ids: Set<String> = [primary]
        for entry in store.status?.sessions ?? [] {
            if let id = entry.conversationId, !id.isEmpty, ids.insert(id).inserted {
                result.append((id, entry.subject ?? id))
            }
        }
        for watch in store.proactiveSummary?.mailWatches ?? [] where ids.insert(watch.conversationId).inserted {
            result.append((watch.conversationId, watch.filterSummary.isEmpty ? watch.conversationId : watch.filterSummary))
        }
        for (id, title) in session.historicalConversations.sorted(by: { $0.key < $1.key }) where ids.insert(id).inserted {
            result.append((id, title.isEmpty ? id : title))
        }
        return result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("云端对话").font(.title2.bold())
                Picker("会话", selection: $selectedID) {
                    ForEach(choices, id: \.id) { item in Text(item.title).tag(item.id) }
                }
                .labelsHidden()
                .fixedSize()
                Button {
                    Task { await session.discoverConversations() }
                } label: { Label("历史会话", systemImage: "clock.arrow.circlepath") }
                .disabled(session.discovering)
                Spacer()
                Button("完成") { dismiss() }
            }
            Divider()
            if !session.verified || session.conversationID != selectedID {
                VStack {
                    if session.refreshing { ProgressView() }
                    Text(session.error ?? "正在读取云端会话…")
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            ForEach(session.projection.messages, id: \.origin) { event in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(event.isUser ? "你" : "Amber").font(.caption.bold()).foregroundStyle(.secondary)
                                    if let ref = event.replyTo, session.projection.features.replyRef {
                                        Button {
                                            if session.projection.messages.contains(where: { $0.origin == ref.originRef }) {
                                                highlighted = ref.originRef
                                                withAnimation(reduceMotion ? nil : .easeOut) { proxy.scrollTo(Optional(ref.originRef), anchor: .center) }
                                            } else { expanded = expanded == event.origin ? nil : event.origin }
                                        } label: {
                                            Text(ref.unavailable || ref.preview.isEmpty ? "原消息不可用" : "↩ " + ref.preview)
                                                .lineLimit(expanded == event.origin ? nil : 1)
                                                .foregroundStyle(.secondary)
                                        }.buttonStyle(.plain)
                                    }
                                    Text(event.text).textSelection(.enabled)
                                    if let origin = event.origin, session.projection.features.reaction {
                                        let folded = session.projection.reactions.reactions(for: origin)
                                        HStack(spacing: 8) {
                                            if let emoji = folded["agent"]?.emoji {
                                                Text("Amber \(emoji)").accessibilityLabel("Amber 对这条消息回应了 \(emoji)")
                                            }
                                            if let emoji = folded["user"]?.emoji {
                                                Button("你 \(emoji)") { Task { await session.react(emoji, to: event) } }
                                                    .help("撤回表情").buttonStyle(.borderless)
                                            }
                                        }.font(.caption)
                                    }
                                }
                                .padding(8)
                                .background(highlighted == event.origin ? Color.accentColor.opacity(0.14) : .clear,
                                            in: RoundedRectangle(cornerRadius: 7))
                                .contextMenu { messageActions(event) }
                                .id(event.origin)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .defaultScrollAnchor(.bottom)
                }
                if let reply = session.reply {
                    HStack {
                        Text("↩ " + DesktopReplyTo.sanitizedPreview(from: reply.text)).lineLimit(1).foregroundStyle(.secondary)
                        Spacer()
                        Button("取消引用") { session.reply = nil }.buttonStyle(.borderless)
                    }
                }
            }
            if let error = session.error, session.verified {
                Text(error).font(.caption).foregroundStyle(.red)
            }
            HStack {
                TextField("发到云端会话", text: $session.draft, axis: .vertical)
                    .lineLimit(1...5)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit { Task { await session.send() } }
                Button("发送") { Task { await session.send() } }
                    .disabled(session.submitting || session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.disabled(!session.verified || session.conversationID != selectedID)
        }
        .padding(20).frame(minWidth: 540, minHeight: 460)
        .sheet(item: $watchAnchor) { DesktopCloudMailWatchSheet(store: store, anchor: $0) }
        .task(id: selectedID) {
            session.select(selectedID)
            while !Task.isCancelled {
                await session.refresh()
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
            }
        }
        .task(id: highlighted) {
            guard highlighted != nil else { return }
            do { try await Task.sleep(for: .seconds(1.6)) } catch { return }
            highlighted = nil
        }
    }

    @ViewBuilder private func messageActions(_ event: DesktopCloudDialogueEvent) -> some View {
        if session.projection.features.replyRef {
            Button("引用回复") { session.reply = event }
        }
        if session.projection.features.reaction && !event.isUser {
            Menu("表情回应") {
                let whitelist = event.proactive == nil
                    ? DesktopMessageReactionConstants.regularWhitelist : DesktopMessageReactionConstants.proactiveWhitelist
                ForEach(whitelist, id: \.self) { emoji in
                    Button(emoji) { Task { await session.react(emoji, to: event) } }
                }
            }
        }
        if let anchor = DesktopCloudMailWatchAnchor(event: event, connection: store.connection) {
            Button("跟进 Gmail 邮件…") { watchAnchor = anchor }
        }
    }
}
