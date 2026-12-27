import SwiftUI

struct DesktopCloudDialogueView: View {
    let workspace: DesktopWorkspace
    let store: DesktopCloudSelfStore
    @Bindable var session: DesktopCloudDialogueSession
    var agentDisplayName: String = DesktopAgentSoulStore.defaultDisplayName
    let specialistBots: [DesktopSpecialistBot]
    let onSelectBot: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showingBots = false
    @State private var selectedID = DesktopCloudDialogueProjection.primaryConversationID
    @State private var scrollBox = DesktopTranscriptScrollBox()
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
                if !specialistBots.isEmpty {
                    Button("专职 Bot") { showingBots = true }
                        .popover(isPresented: $showingBots) {
                            ScrollView {
                                LazyVStack(spacing: 4) {
                                    ForEach(specialistBots) { bot in
                                        Button {
                                            showingBots = false
                                            onSelectBot(bot.id)
                                        } label: {
                                            HStack {
                                                DesktopBotAvatar(bot: bot, size: 24)
                                                Text(bot.name).lineLimit(1)
                                                Spacer()
                                            }
                                            .padding(5).contentShape(Rectangle())
                                        }.buttonStyle(.plain)
                                    }
                                }.padding(8)
                            }
                            .frame(width: 220, height: min(320, CGFloat(specialistBots.count) * 38 + 16))
                        }
                }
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
                                let clip = event.voice == nil ? nil : session.voiceClips[event.id]
                                let body = session.displayBody(event)
                                let assistantBubbles = event.isUser ? [] : splitExplicitAssistantBubbles(text: body)
                                VStack(alignment: .leading, spacing: 6) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        HStack(spacing: 6) {
                                            Text(event.displayName(agentDisplayName))
                                                .font(.caption.bold())
                                                .foregroundStyle(.secondary)
                                            if event.kind == "proactive_message" && !event.usesPersonaName {
                                                Text("主动跟进")
                                                    .font(.system(size: 10, weight: .semibold))
                                                    .foregroundStyle(DesktopTheme.accentInk)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 1)
                                                    .background(DesktopTheme.honeySoft, in: Capsule())
                                            }
                                            Spacer(minLength: 0)
                                            if let date = event.displayDate {
                                                Text(Self.eventTimestamp(date))
                                                    .font(.system(size: 11).monospacedDigit())
                                                    .foregroundStyle(.tertiary)
                                            }
                                        }
                                        if event.localAnchorMessageId != nil && event.localDeviceId == store.connection?.deviceId {
                                            DesktopLocalStorylineQuote(workspace: workspace, event: event)
                                        } else if let ref = event.replyTo, session.projection.features.replyRef {
                                            Button {
                                                guard !ref.unavailable, !ref.preview.isEmpty else { return }
                                                if session.projection.messages.contains(where: { $0.origin == ref.originRef }) {
                                                    scrollBox.pause()
                                                    highlighted = ref.originRef
                                                    withAnimation(reduceMotion ? nil : .easeOut) { proxy.scrollTo(Optional(ref.originRef), anchor: .center) }
                                                } else { expanded = expanded == event.origin ? nil : event.origin }
                                            } label: {
                                                DesktopReplyPreview(replyTo: ref, expanded: expanded == event.origin)
                                            }.buttonStyle(.plain)
                                        }
                                        if !event.isUser, assistantBubbles.count > 1 {
                                            Text(assistantBubbles[0]).textSelection(.enabled)
                                        } else if !body.isEmpty {
                                            Text(event.isUser ? body : stripAssistantBubbleSplitMarkers(text: body))
                                                .textSelection(.enabled)
                                        }
                                        if let clip {
                                            DesktopVoiceBubble(clip: clip) {
                                                Text(clip.transcript).textSelection(.enabled)
                                            }
                                            .transition(reduceMotion ? .identity : .opacity)
                                        } else if event.voice != nil && !session.failedVoice.contains(event.id) {
                                            ProgressView().controlSize(.small).frame(height: 42)
                                                .accessibilityLabel("正在准备语音")
                                        }
                                    }
                                    .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: clip)
                                    .task(id: event.id) { await session.prepareVoice(event) }
                                    .padding(10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        highlighted == event.origin
                                            ? Color.accentColor.opacity(0.14)
                                            : DesktopTheme.card.opacity(0.65),
                                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                                            .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                                    )
                                    if !event.isUser, assistantBubbles.count > 1 {
                                        ForEach(Array(assistantBubbles.dropFirst().enumerated()), id: \.offset) { _, segment in
                                            Text(segment)
                                                .textSelection(.enabled)
                                                .padding(10)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(
                                                    highlighted == event.origin
                                                        ? Color.accentColor.opacity(0.14)
                                                        : DesktopTheme.card.opacity(0.65),
                                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                )
                                                .overlay(
                                                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                                                        .strokeBorder(DesktopTheme.hairline, lineWidth: 0.75)
                                                )
                                        }
                                    }
                                    if let origin = event.origin, session.projection.features.reaction {
                                        let folded = session.projection.reactions.reactions(for: origin)
                                        if !folded.isEmpty {
                                            DesktopReactionPillRow(
                                                reactions: folded,
                                                isUserBubble: event.isUser,
                                                overlappingBubble: true,
                                                agentDisplayName: agentDisplayName,
                                                onToggleUserReaction: { emoji in
                                                    Task { await session.react(emoji, to: event) }
                                                }
                                            )
                                            .frame(maxWidth: .infinity, alignment: event.isUser ? .trailing : .leading)
                                            .padding(.top, -14)
                                            .zIndex(2)
                                        }
                                    }
                                }
                                .modifier(DesktopBubbleEntrance(event.origin.flatMap { session.bubbleArrivals[.cloud($0)] }))
                                .contextMenu { messageActions(event) }
                                .id(event.origin)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .transaction(value: session.projection.messages.count) { $0.animation = nil }
                    }
                    .modifier(DesktopTranscriptScrollPositionModifier(
                        box: scrollBox, enabled: workspace.settings.automaticallyFollowGeneration
                    ))
                    .id(selectedID)
                }
                if let reply = session.reply {
                    HStack {
                        Text("↩ " + DesktopReplyTo.sanitizedPreview(from: reply.body(hasClip: false))).lineLimit(1).foregroundStyle(.secondary)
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
                    .animation(reduceMotion || !session.draft.isEmpty ? nil : .easeOut(duration: 0.18), value: session.draft.isEmpty)
                    .textFieldStyle(.roundedBorder)
                    .chatSendShortcut(workspace.settings.sendShortcut) { Task { await session.send() } }
                    .help("\(workspace.settings.sendShortcut.sendLabel) 发送 · \(workspace.settings.sendShortcut.newlineLabel) 换行")
                Button("发送") { Task { await session.send() } }
                    .help("发送到云端 \(workspace.settings.sendShortcut.sendLabel)")
                    .disabled(session.submitting || session.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.disabled(!session.verified || session.conversationID != selectedID)
        }
        .padding(20).frame(minWidth: 540, minHeight: 460)
        .sheet(item: $watchAnchor) { DesktopCloudMailWatchSheet(store: store, anchor: $0) }
        .task(id: selectedID) {
            scrollBox = DesktopTranscriptScrollBox()
            session.select(selectedID)
            await session.refresh()
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(3)) } catch { break }
                // §2.2: Stop 3s dialogue polling while SSE is connected (`dialogue.event` pushes live).
                if store.sseState != .connected || session.needsCatchUp {
                    await session.refresh()
                }
            }
        }
        .onDisappear { session.bubbleArrivals.clear() }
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

    private static func eventTimestamp(_ date: Date) -> String {
        if Calendar.current.isDateInToday(date) {
            return date.formatted(.dateTime.hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
        }
        return date.formatted(.dateTime.month(.defaultDigits).day().hour(.twoDigits(amPM: .omitted)).minute(.twoDigits))
    }
}
