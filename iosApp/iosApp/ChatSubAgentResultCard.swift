import SwiftUI
@preconcurrency import Shared

/// A completed subagent report shown on the assistant side of the chat.
///
/// The card receives the persisted mailbox message so its identity and body are
/// resolved by the same bridge that created the message. The report is rendered
/// as one static Markdown document; there is no typewriter or streaming state.
struct ChatSubAgentResultCard: View {
    private let sender: String
    private let resolvedIdentity: ChatSubAgentResolvedIdentity
    private let displayText: String
    private let displaySetting: DisplaySetting?
    private let summary: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @State private var isExpanded: Bool

    init(message: UIMessage, displaySetting: DisplaySetting? = nil) {
        let bridge = IosMailboxMessageBridge.shared
        let textParts = message.parts.compactMap { $0 as? UIMessagePart.Text }
        self.init(
            sender: bridge.sender(message: message)
                ?? (bridge.kind(message: message) == "FINAL_ANSWER" ? "subagent" : "agent"),
            nickname: IOSSubAgentOutputProjection.mailboxPixelNickname(in: message),
            displayText: textParts
                .map { IOSSubAgentOutputProjection.userFacingMailboxDisplayText(part: $0) }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .joined(separator: "\n\n"),
            displaySetting: displaySetting
        )
    }

    init(
        sender: String,
        nickname: String? = nil,
        displayText: String,
        displaySetting: DisplaySetting? = nil,
        initiallyExpanded: Bool = false
    ) {
        // `displayText` is already projected; render-time initialization must not decode envelopes.
        let identity = Self.resolveSenderIdentity(sender, nickname: nickname)
        self.sender = sender
        self.resolvedIdentity = identity
        self.displayText = displayText
        self.displaySetting = displaySetting
        self.summary = Self.compactSummary(displayText, excluding: identity.debugIdentifier)
        _isExpanded = State(initialValue: initiallyExpanded)
    }

    private var layoutFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(isExpanded)
        hasher.combine(sender)
        hasher.combine(resolvedIdentity.displayName)
        hasher.combine(displayText.count)
        hasher.combine(displayText.hashValue)
        hasher.combine(dynamicTypeSize)
        return hasher.finalize()
    }

    var body: some View {
        let cardID = layoutInvalidationID ?? sender
        let fingerprint = layoutFingerprint
        #if DEBUG
        let _ = ChatTimelineRowLayoutInvalidation.registerSubAgentCardToggle(id: cardID) {
            toggleExpansion()
        }
        #endif
        ChatSubAgentResultCardLayout(isExpanded: isExpanded, cardID: cardID, contentFingerprint: fingerprint) {
            ChatSubAgentResultStackLayout(isExpanded: isExpanded, contentFingerprint: fingerprint) {
                header

                if isExpanded {
                    resultBody
                        .padding(.horizontal, 10)
                        .padding(.top, 2)
                        .padding(.bottom, 10)
                        .transition(.opacity)
                }
            }
            // Clip the animated content, not the glass surface or its shadow.
            // Removed text can fade only inside the shrinking card bounds.
            .clipShape(resultShape)
            .resultCardSurface(shape: resultShape, reduceTransparency: reduceTransparency)
        }
        .onChange(of: displayText) { _, _ in
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        }
        .environment(\.openURL, ChatMarkdownOpenURLPolicy.openURLAction)
    }

    private func toggleExpansion() {
        ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            isExpanded.toggle()
        }
    }

    private var resultShape: ChatSubAgentResultShape {
        ChatSubAgentResultShape(expansion: isExpanded ? 1 : 0)
    }

    private var header: some View {
        Button {
            toggleExpansion()
        } label: {
            HStack(spacing: 6) {
                ChatSubAgentPixelAvatar(
                    identity: resolvedIdentity.avatarIdentity,
                    size: 20
                )

                identityLabels

                Spacer(minLength: 0)

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .frame(width: 16, height: 20)
            }
            .padding(.horizontal, 10)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(displayTitle) \(summary)")
        .accessibilityValue(
            isExpanded
                ? IOSAppLocalization.string("已展开", defaultValue: "已展开")
                : IOSAppLocalization.string("已收起", defaultValue: "已收起")
        )
        .accessibilityHint(
            IOSAppLocalization.string("轻点展开或收起子代理结果", defaultValue: "轻点展开或收起子代理结果")
        )
    }

    private var identityLabels: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(spacing: 6))
        return layout {
            Text(displayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(1)
                .truncationMode(.middle)
            Text(summary)
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(1)
        }
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
    }

    @ViewBuilder
    private var resultBody: some View {
        let trimmed = displayText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            Text(IOSAppLocalization.string("暂无结果", defaultValue: "暂无结果"))
                .font(.subheadline)
                .foregroundStyle(AmberTheme.muted)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            let deliverable = AmberUnifiedTaskBuilder.extractDeliverableSummary(from: trimmed)
            VStack(alignment: .leading, spacing: 8) {
                if deliverable.needsDecision, let prompt = deliverable.decisionPrompt, !prompt.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(AmberTheme.accentAmber)
                            .frame(width: 2)
                            .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(IOSAppLocalization.string("等我拍板", defaultValue: "等我拍板"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(AmberTheme.accentAmber)
                            Text(prompt)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(AmberTheme.foreground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.bottom, 2)
                }

                AmberMarkdownView(markdown: displayText, displaySetting: displaySetting, style: .compact)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.foreground)
            }
        }
    }

    private var displayTitle: String {
        displayName
    }

    /// Keep an already-short result heading; never turn a long report into a
    /// clipped sentence or infer that a failed operation succeeded.
    nonisolated static func compactSummary(_ text: String, excluding identifier: String? = nil) -> String {
        let firstLine = text.prefix(100).split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
        let heading = firstLine.trimmingCharacters(in: CharacterSet(charactersIn: "#*` >-\t。.!！"))
        let repeatsIdentifier = identifier.map { heading.caseInsensitiveCompare($0) == .orderedSame } ?? false
        if !heading.isEmpty, heading.count <= 7, !repeatsIdentifier {
            return heading
        }
        return String(IOSAppLocalization.string("已返回结果", defaultValue: "已返回结果").prefix(7))
    }

    nonisolated static func resolveSenderIdentity(
        _ sender: String,
        nickname: String? = nil
    ) -> ChatSubAgentResolvedIdentity {
        let normalized = sender
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init) ?? ""
        let cleaned = normalized
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased() == "root" {
            return ChatSubAgentResolvedIdentity(
                displayName: IOSAppLocalization.string("主代理", defaultValue: "主代理"),
                avatarIdentity: "dynamic:root",
                debugIdentifier: "root"
            )
        }
        let seedToken = cleaned.isEmpty ? "subagent" : cleaned.lowercased()
        return ChatSubAgentNaming.resolve(
            nickname: nickname,
            roleName: cleaned.isEmpty ? nil : cleaned,
            rawIdentifier: cleaned.isEmpty ? nil : cleaned,
            fallbackIdentity: "dynamic:\(seedToken)"
        )
    }

    private var displayName: String {
        resolvedIdentity.displayName
    }
}

// MARK: - Stacked Pixel Avatar Return Capsule

struct ChatSubAgentResultItem: Identifiable, Equatable {
    let id: String
    let sender: String
    let displayName: String
    let avatarIdentity: String
    let displayText: String
    let reportReference: IOSSubAgentOutputProjection.ReportReference?

    init(
        id: String,
        sender: String,
        nickname: String? = nil,
        displayText: String,
        reportReference: IOSSubAgentOutputProjection.ReportReference? = nil
    ) {
        let resolved = ChatSubAgentResultCard.resolveSenderIdentity(sender, nickname: nickname)
        self.id = id
        self.sender = sender
        self.displayName = resolved.displayName
        self.avatarIdentity = resolved.avatarIdentity
        self.displayText = displayText
        self.reportReference = reportReference
    }
}

enum ChatSubAgentReturnBatchFormatter {
    static func previewNames(for items: [ChatSubAgentResultItem], limit: Int = 2) -> [String] {
        guard limit > 0 else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        for item in items {
            let name = item.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            result.append(name)
            if result.count == limit { break }
        }
        return result
    }

    static func stackedAvatarIdentities(for items: [ChatSubAgentResultItem], limit: Int = 4) -> [String] {
        guard limit > 0 else { return [] }
        return Array(items.prefix(limit).map(\.avatarIdentity))
    }

    static func expandedTitle(for items: [ChatSubAgentResultItem]) -> String {
        guard !items.isEmpty else { return "" }
        let names = previewNames(for: items, limit: 2)
        if items.count == 1 {
            let name = names.first ?? IOSAppLocalization.string("帮手", defaultValue: "帮手")
            return IOSAppLocalization.formatted(
                "%@已归队",
                defaultValue: "%@已归队",
                arguments: [name]
            )
        }
        let joined = names.joined(separator: "、")
        if items.count > names.count {
            return IOSAppLocalization.formatted(
                "%@等 %lld 位帮手已归队",
                defaultValue: "%@等 %lld 位帮手已归队",
                arguments: [joined, Int64(items.count)]
            )
        }
        return IOSAppLocalization.formatted(
            "%@ %lld 位帮手已归队",
            defaultValue: "%@ %lld 位帮手已归队",
            arguments: [joined, Int64(items.count)]
        )
    }

    static func headline(for items: [ChatSubAgentResultItem]) -> String {
        let base = expandedTitle(for: items)
        guard !base.isEmpty else { return "" }
        let action = IOSAppLocalization.string("查看过程", defaultValue: "查看过程")
        return "\(base) · \(action)"
    }
}

/// Collapses a batch of consecutively returned subagent reports into one
/// lightweight stacked pixel-avatar capsule. Tapping expands in place to inspect
/// each helper's full report without dumping heavy cards into the main chat flow.
struct ChatSubAgentReturnStackCapsule: View {
    let items: [ChatSubAgentResultItem]
    var displaySetting: DisplaySetting? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    @Environment(IOSConversationStore.self) private var conversationStore: IOSConversationStore?
    @State private var isExpanded: Bool
    @State private var selectedItemID: String?
    @State private var fullReport: ChatSubAgentResultItem?
    @State private var fullReportText: String?
    @State private var fullReportUnavailable = false

    init(
        items: [ChatSubAgentResultItem],
        displaySetting: DisplaySetting? = nil,
        initiallyExpanded: Bool = false
    ) {
        self.items = items
        self.displaySetting = displaySetting
        _isExpanded = State(initialValue: initiallyExpanded)
        _selectedItemID = State(initialValue: items.first?.id)
    }

    private var selectedItem: ChatSubAgentResultItem? {
        if let selectedItemID, let match = items.first(where: { $0.id == selectedItemID }) {
            return match
        }
        return items.first
    }

    private var resultShape: ChatSubAgentResultShape {
        ChatSubAgentResultShape(expansion: isExpanded ? 1 : 0)
    }

    private var layoutFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(isExpanded)
        hasher.combine(selectedItemID)
        hasher.combine(items.count)
        for item in items {
            hasher.combine(item.id)
        }
        hasher.combine(dynamicTypeSize)
        return hasher.finalize()
    }

    var body: some View {
        let cardID = layoutInvalidationID ?? (items.first?.id ?? "subagent-return-batch")
        let fingerprint = layoutFingerprint
        #if DEBUG
        let _ = ChatTimelineRowLayoutInvalidation.registerSubAgentCardToggle(id: cardID) {
            toggleExpansion()
        }
        #endif
        ChatSubAgentResultCardLayout(isExpanded: isExpanded, cardID: cardID, contentFingerprint: fingerprint) {
            ChatSubAgentResultStackLayout(isExpanded: isExpanded, contentFingerprint: fingerprint) {
                header

                if isExpanded {
                    expandedBody
                        .padding(.horizontal, 10)
                        .padding(.top, 2)
                        .padding(.bottom, 12)
                        .transition(.opacity)
                }
            }
            .clipShape(resultShape)
            .resultCardSurface(shape: resultShape, reduceTransparency: reduceTransparency)
        }
        .onAppear {
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        }
        .onChange(of: items.count) { _, _ in
            ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        }
        .environment(\.openURL, ChatMarkdownOpenURLPolicy.openURLAction)
        .accessibilityIdentifier("chat.subagentReturnStackCapsule")
        .sheet(item: $fullReport) { item in
            NavigationStack {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if fullReportUnavailable {
                            Text("完整报告暂时无法读取，以下为已保存的预览。")
                                .font(.caption)
                                .foregroundStyle(AmberTheme.muted)
                        } else if item.reportReference != nil, fullReportText == nil {
                            ProgressView()
                        }
                        resultBody(fullReportText ?? item.displayText)
                    }
                        .padding(.horizontal, 20)
                        .padding(.vertical, 16)
                }
                .background(AmberTheme.background.ignoresSafeArea())
                .navigationTitle(item.displayName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(IOSAppLocalization.string("完成", defaultValue: "完成")) {
                            fullReport = nil
                        }
                    }
                }
            }
            .amberFloatingSheet()
            .environment(\.openURL, ChatMarkdownOpenURLPolicy.openURLAction)
            .environment(\.markdownLayoutInvalidationID, ChatTimelineRowLayoutInvalidation.graphHostContainedID)
            .task(id: item.id) {
                await loadFullReport(for: item)
            }
        }
    }

    private func loadFullReport(for item: ChatSubAgentResultItem) async {
        guard let reference = item.reportReference else { return }
        guard let conversationStore, let parentID = conversationStore.currentConversation?.id else {
            fullReportUnavailable = true
            return
        }
        let message = try? await conversationStore.loadSubAgentReportMessage(
            reference: reference, parentID: parentID, authorPath: item.sender
        )
        guard !Task.isCancelled, fullReport?.id == item.id else { return }
        let rawText = message?.parts.compactMap { ($0 as? UIMessagePart.Text)?.text }.joined(separator: "\n")
        fullReportText = rawText.flatMap(IOSSubAgentOutputProjection.extractUserFacingResult(from:))
        fullReportUnavailable = fullReportText == nil
    }

    private func toggleExpansion() {
        ChatTimelineRowLayoutInvalidation.markRowDirty(layoutInvalidationID)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
            isExpanded.toggle()
        }
    }

    private var header: some View {
        let titleText = isExpanded
            ? ChatSubAgentReturnBatchFormatter.expandedTitle(for: items)
            : ChatSubAgentReturnBatchFormatter.headline(for: items)
        return Button {
            toggleExpansion()
        } label: {
            HStack(spacing: 8) {
                stackedAvatars

                Text(titleText)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 0)

                Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(AmberTheme.muted)
                    .frame(width: 16, height: 20)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 6 : 0)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(titleText)
        .accessibilityValue(
            isExpanded
                ? IOSAppLocalization.string("已展开", defaultValue: "已展开")
                : IOSAppLocalization.string("已收起", defaultValue: "已收起")
        )
        .accessibilityHint(
            IOSAppLocalization.string("轻点展开或收起归队帮手的过程与结果", defaultValue: "轻点展开或收起归队帮手的过程与结果")
        )
    }

    private var stackedAvatars: some View {
        let identities = ChatSubAgentReturnBatchFormatter.stackedAvatarIdentities(for: items, limit: 4)
        let overflowCount = max(0, items.count - identities.count)
        return HStack(spacing: -7) {
            ForEach(Array(identities.enumerated()), id: \.offset) { index, identity in
                ChatSubAgentPixelAvatar(identity: identity, size: 22)
                    .overlay {
                        RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                            .stroke(AmberTheme.background, lineWidth: 1.5)
                    }
                    .zIndex(Double(identities.count - index))
            }
            if overflowCount > 0 {
                Text("+\(overflowCount)")
                    .font(.system(size: 10, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(AmberTheme.muted)
                    .padding(.horizontal, 5)
                    .frame(height: 20)
                    .background(AmberTheme.surface2, in: Capsule())
                    .overlay {
                        Capsule().stroke(AmberTheme.background, lineWidth: 1.2)
                    }
                    .padding(.leading, 9)
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var expandedBody: some View {
        let selected = selectedItem
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(items) { item in
                        let isSelected = item.id == selected?.id
                        Button {
                            guard !isSelected else { return }
                            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                                selectedItemID = item.id
                            }
                        } label: {
                            HStack(spacing: 5) {
                                ChatSubAgentPixelAvatar(identity: item.avatarIdentity, size: 18)
                                Text(item.displayName)
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(isSelected ? AmberTheme.accent : AmberTheme.foreground2)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                isSelected ? AmberTheme.accent.opacity(0.12) : AmberTheme.foreground.opacity(0.045),
                                in: Capsule(style: .continuous)
                            )
                            .overlay {
                                Capsule(style: .continuous)
                                    .stroke(
                                        isSelected ? AmberTheme.accent.opacity(0.32) : AmberTheme.borderSoft.opacity(0.7),
                                        lineWidth: 0.7
                                    )
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            ZStack(alignment: .topLeading) {
                if let item = selected {
                    resultBody(ChatSubAgentReportPreview.truncatedPreviewMarkdown(item.displayText))
                        .environment(\.markdownLayoutInvalidationID, ChatTimelineRowLayoutInvalidation.graphHostContainedID)
                        .modifier(ChatSubAgentReportPreview())
                        .id(item.id)
                        .transition(reduceMotion ? .identity : .opacity)
                }
            }

            if let item = selected {
                Button(IOSAppLocalization.string("查看完整", defaultValue: "查看完整")) {
                    fullReportText = nil
                    fullReportUnavailable = false
                    fullReport = item
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.accent)
                .frame(minHeight: 44)
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityIdentifier("chat.subagentReturnStack.fullReport")
            }
        }
    }

    private func resultBody(_ markdown: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            let trimmed = markdown.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                Text(IOSAppLocalization.string("暂无结果", defaultValue: "暂无结果"))
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                let deliverable = AmberUnifiedTaskBuilder.extractDeliverableSummary(from: trimmed)
                if deliverable.needsDecision, let prompt = deliverable.decisionPrompt, !prompt.isEmpty {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(AmberTheme.accentAmber)
                            .frame(width: 2)
                            .padding(.vertical, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(IOSAppLocalization.string("等我拍板", defaultValue: "等我拍板"))
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(AmberTheme.accentAmber)
                            Text(prompt)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(AmberTheme.foreground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .padding(.bottom, 2)
                }

                AmberMarkdownView(markdown: markdown, displaySetting: displaySetting, style: .compact)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.foreground)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct ChatSubAgentReportPreview: ViewModifier {
    @State private var overflows = false

    /// Bounds very long Markdown payloads in the 168pt collapsed preview card without affecting
    /// the full report sheet. Closes an open code fence if truncation lands inside one.
    static func truncatedPreviewMarkdown(_ raw: String, maxCharacters: Int = 1_400) -> String {
        guard raw.count > maxCharacters else { return raw }
        let cutoff = raw.index(raw.startIndex, offsetBy: maxCharacters)
        let prefixSlice = raw[..<cutoff]
        let cutIndex = prefixSlice.lastIndex(of: "\n") ?? cutoff
        var truncated = String(raw[..<cutIndex])
        let fenceCount = truncated.components(separatedBy: "```").count - 1
        if fenceCount % 2 == 1 {
            truncated.append("\n```")
        }
        return truncated
    }

    @ViewBuilder
    func body(content: Content) -> some View {
        let height: CGFloat = 168
        let clipped = content
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: Bool.self) { $0.size.height > height + 0.5 } action: { overflows = $0 }
            .frame(height: height, alignment: .topLeading)
            .clipped()
            .contentShape(Rectangle())
        if overflows {
            clipped.mask {
                LinearGradient(
                    stops: [.init(color: .black, location: 0.8), .init(color: .clear, location: 1)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            }
        } else {
            clipped
        }
    }
}

/// Keep the collapsed capsule compact while letting an expanded report use the
/// same proposed chat-column width as ordinary assistant content. Unlike a
/// fixed frame, short collapsed results can still hug their content.
/// Measures only the header when collapsed so an outgoing `.transition(.opacity)`
/// body fades inside the shrinking card clip without holding the row height open.
private struct ChatSubAgentResultStackLayout: Layout {
    let isExpanded: Bool
    let contentFingerprint: Int

    struct Cache {
        var measuredWidth: CGFloat?
        var isExpanded: Bool = false
        var fingerprint: Int = 0
        var subviewCount: Int = 0
        var headerSize: CGSize = .zero
        var bodySizes: [CGSize] = []
        var totalSize: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = Cache()
    }

    private func ensureMeasured(
        width: CGFloat?,
        subviews: Subviews,
        cache: inout Cache
    ) {
        if cache.measuredWidth == width,
           cache.isExpanded == isExpanded,
           cache.fingerprint == contentFingerprint,
           cache.subviewCount == subviews.count,
           cache.headerSize != .zero {
            return
        }
        guard let header = subviews.first else {
            cache = Cache(measuredWidth: width, isExpanded: isExpanded, fingerprint: contentFingerprint, subviewCount: 0)
            return
        }
        let widthProposal = ProposedViewSize(width: width, height: nil)
        let headerSize = header.sizeThatFits(widthProposal)
        var bodySizes: [CGSize] = []
        var totalHeight = headerSize.height
        var maxWidth = headerSize.width
        if isExpanded, subviews.count > 1 {
            bodySizes.reserveCapacity(subviews.count - 1)
            for bodySubview in subviews.dropFirst() {
                let bodySize = bodySubview.sizeThatFits(widthProposal)
                bodySizes.append(bodySize)
                totalHeight += bodySize.height
                maxWidth = max(maxWidth, bodySize.width)
            }
        }
        cache.measuredWidth = width
        cache.isExpanded = isExpanded
        cache.fingerprint = contentFingerprint
        cache.subviewCount = subviews.count
        cache.headerSize = headerSize
        cache.bodySizes = bodySizes
        cache.totalSize = isExpanded && subviews.count > 1
            ? CGSize(width: maxWidth, height: totalHeight)
            : headerSize
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        ensureMeasured(width: proposal.width, subviews: subviews, cache: &cache)
        return cache.totalSize
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        guard let header = subviews.first else { return }
        ensureMeasured(width: bounds.width, subviews: subviews, cache: &cache)
        let rowProposal = ProposedViewSize(width: bounds.width, height: nil)
        header.place(at: bounds.origin, anchor: .topLeading, proposal: rowProposal)
        var y = bounds.minY + cache.headerSize.height
        for (offset, bodySubview) in subviews.dropFirst().enumerated() {
            let bodySize = offset < cache.bodySizes.count
                ? cache.bodySizes[offset]
                : bodySubview.sizeThatFits(rowProposal)
            bodySubview.place(
                at: CGPoint(x: bounds.minX, y: y),
                anchor: .topLeading,
                proposal: rowProposal
            )
            y += bodySize.height
        }
    }
}

private struct ChatSubAgentResultCardLayout: Layout {
    let isExpanded: Bool
    var cardID: String = ""
    let contentFingerprint: Int

    struct Cache {
        var availableWidth: CGFloat?
        var isExpanded: Bool = false
        var fingerprint: Int = 0
        var subviewCount: Int = 0
        var fittingSize: CGSize = .zero
    }

    func makeCache(subviews: Subviews) -> Cache {
        Cache()
    }

    func updateCache(_ cache: inout Cache, subviews: Subviews) {
        cache = Cache()
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let available = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? 340
        if cache.availableWidth == available,
           cache.isExpanded == isExpanded,
           cache.fingerprint == contentFingerprint,
           cache.subviewCount == subviews.count {
            return cache.fittingSize
        }
        let measured: CGSize
        if isExpanded {
            measured = content.sizeThatFits(
                ProposedViewSize(width: max(0, available), height: nil)
            )
        } else {
            let limit = min(300, max(0, available * 0.88))
            let width = min(limit, content.sizeThatFits(.unspecified).width)
            measured = content.sizeThatFits(ProposedViewSize(width: width, height: nil))
        }
        cache.availableWidth = available
        cache.isExpanded = isExpanded
        cache.fingerprint = contentFingerprint
        cache.subviewCount = subviews.count
        cache.fittingSize = measured
        return measured
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout Cache) {
        let contentProposal = ProposedViewSize(width: bounds.width, height: nil)
        #if DEBUG
        if !cardID.isEmpty, let content = subviews.first {
            ChatTimelineRowLayoutInvalidation.placedSubAgentCardSizes[cardID] = content.sizeThatFits(contentProposal)
        }
        #endif
        subviews.first?.place(
            at: bounds.origin, anchor: .topLeading,
            proposal: contentProposal
        )
    }
}

/// Use the actual height for capsule ends, including accessibility sizes.
/// Interpolating the radius keeps the clip and glass aligned during expansion.
struct ChatSubAgentResultShape: Shape {
    var expansion: CGFloat

    var animatableData: CGFloat {
        get { expansion }
        set { expansion = newValue }
    }

    func path(in rect: CGRect) -> Path {
        let capsuleRadius = min(rect.width, rect.height) / 2
        let radius = capsuleRadius + (min(18, capsuleRadius) - capsuleRadius) * expansion
        return RoundedRectangle(cornerRadius: radius, style: .continuous).path(in: rect)
    }
}

private extension View {
    @ViewBuilder
    func resultCardSurface(shape: ChatSubAgentResultShape, reduceTransparency: Bool) -> some View {
        if reduceTransparency {
            self
                .background(AmberTheme.surface2, in: shape)
                .overlay { shape.stroke(AmberTheme.border, lineWidth: 0.8) }
        } else if #available(iOS 26.0, *) {
            self
                .background(AmberTheme.glass.opacity(0.35), in: shape)
                .glassEffect(.regular, in: shape)
        } else {
            self
                .background(.ultraThinMaterial, in: shape)
                .overlay { shape.stroke(.white.opacity(0.65), lineWidth: 0.5) }
                .shadow(color: .black.opacity(0.10), radius: 12, y: 2)
        }
    }
}

// MARK: - Task Deliverable Preview Sheet & Inline View

/// Single-layer deliverable conclusion preview for completed or checkpointed tasks in the Tasks panel.
struct AmberTaskDeliverablePreviewSheet: View {
    let item: AmberUnifiedTaskItem
    var onOpenDestination: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onQuickDecision: ((AmberUnifiedTaskItem, AmberTaskQuickDecision) -> Void)? = nil

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                AmberTaskDeliverablePreviewContent(
                    item: item,
                    onOpenDestination: { task in
                        dismiss()
                        onOpenDestination?(task)
                    },
                    onQuickDecision: { task, decision in
                        dismiss()
                        onQuickDecision?(task, decision)
                    }
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 16)
            }
            .background(AmberTheme.background.ignoresSafeArea())
            .navigationTitle(IOSAppLocalization.string("交付结论", defaultValue: "交付结论"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(IOSAppLocalization.string("完成", defaultValue: "完成")) {
                        dismiss()
                    }
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.accent)
                }
            }
        }
        .environment(\.openURL, ChatMarkdownOpenURLPolicy.openURLAction)
        .accessibilityIdentifier("chat.duet.tasks.deliverablePreviewSheet")
    }
}

struct AmberTaskDeliverablePreviewContent: View {
    let item: AmberUnifiedTaskItem
    var onBack: (() -> Void)? = nil
    var onOpenDestination: ((AmberUnifiedTaskItem) -> Void)? = nil
    var onQuickDecision: ((AmberUnifiedTaskItem, AmberTaskQuickDecision) -> Void)? = nil

    private var distinctBullets: [String] {
        item.deliverableBullets.filter { $0 != item.resultText }
    }

    var cleanedMarkdownBody: String? {
        guard let markdown = AmberUnifiedTaskBuilder.userFacingResultMarkdown(from: item.rawResultMarkdown),
              markdown != item.resultText else { return nil }
        return markdown
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if let onBack {
                Button(action: onBack) {
                    HStack(spacing: 4) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text(IOSAppLocalization.string("返回任务列表", defaultValue: "返回任务列表"))
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(AmberTheme.accent)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.duet.tasks.deliverablePreviewBack")
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(AmberUnifiedTaskBuilder.statusColor(for: item))
                        .frame(width: 6, height: 6)

                    Text(item.ownership.title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AmberTheme.muted)

                    Text("·")
                        .font(.system(size: 12))
                        .foregroundStyle(AmberTheme.muted2)

                    Text(item.statusText)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AmberUnifiedTaskBuilder.statusColor(for: item))

                    Spacer()
                }

                Text(item.title)
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let decisionPrompt = item.decisionPrompt, !decisionPrompt.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .top, spacing: 8) {
                        RoundedRectangle(cornerRadius: 1, style: .continuous)
                            .fill(AmberTheme.accentAmber)
                            .frame(width: 2)
                            .padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 4) {
                            Text(IOSAppLocalization.string("等我拍板", defaultValue: "等我拍板"))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(AmberTheme.accentAmber)

                            Text(decisionPrompt)
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(AmberTheme.foreground)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    if !item.quickActions.isEmpty, let onQuickDecision {
                        HStack(spacing: 8) {
                            ForEach(item.quickActions) { decision in
                                Button {
                                    onQuickDecision(item, decision)
                                } label: {
                                    Text(decision.title)
                                        .font(.system(size: 12.5, weight: .medium))
                                        .foregroundStyle(decision.isPrimary ? AmberTheme.accent : AmberTheme.foreground2)
                                        .padding(.horizontal, 12)
                                        .padding(.vertical, 6)
                                        .background(
                                            decision.isPrimary
                                                ? AmberTheme.accent.opacity(0.12)
                                                : AmberTheme.surface2,
                                            in: Capsule(style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
                .padding(14)
                .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .stroke(AmberTheme.border, lineWidth: 0.6)
                }
            }

            VStack(alignment: .leading, spacing: 10) {
                Text(IOSAppLocalization.string("核心结论", defaultValue: "核心结论"))
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(AmberTheme.muted)

                if let headline = item.resultText, !headline.isEmpty {
                    Text(headline)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(AmberTheme.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(item.subtitle)
                        .font(.system(size: 13.5))
                        .foregroundStyle(AmberTheme.foreground2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if !distinctBullets.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(distinctBullets.enumerated()), id: \.offset) { _, bullet in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text("·")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(AmberTheme.muted)
                                Text(bullet)
                                    .font(.system(size: 13))
                                    .foregroundStyle(AmberTheme.foreground2)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(AmberTheme.border, lineWidth: 0.6)
            }

            if let markdown = cleanedMarkdownBody {
                VStack(alignment: .leading, spacing: 8) {
                    Text(IOSAppLocalization.string("完整交付记录", defaultValue: "完整交付记录"))
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(AmberTheme.muted)
                        .padding(.leading, 4)

                    AmberMarkdownView(markdown: markdown, displaySetting: nil, style: .compact)
                        .font(.subheadline)
                        .foregroundStyle(AmberTheme.foreground)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                        .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .overlay {
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(AmberTheme.border, lineWidth: 0.6)
                        }
                }
            }

            if item.destination != .none, let onOpenDestination {
                Button {
                    onOpenDestination(item)
                } label: {
                    HStack(spacing: 6) {
                        Text(destinationActionLabel(for: item.destination))
                            .font(.system(size: 13, weight: .medium))
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .foregroundStyle(AmberTheme.accent)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(AmberTheme.accent.opacity(0.10), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.duet.tasks.openDestinationFromPreview")
            }
        }
        .environment(\.openURL, ChatMarkdownOpenURLPolicy.openURLAction)
    }

    private func destinationActionLabel(for destination: AmberTaskDestination) -> String {
        switch destination {
        case .subAgentConversation:
            return IOSAppLocalization.string("打开对应子会话", defaultValue: "打开对应子会话")
        case .wakeConversation:
            return IOSAppLocalization.string("打开所属会话", defaultValue: "打开所属会话")
        case .cloudDialogueWorkItem:
            return IOSAppLocalization.string("打开云端对话", defaultValue: "打开云端对话")
        case .executionRecord:
            return IOSAppLocalization.string("查看执行记录", defaultValue: "查看执行记录")
        case .cloudTaskDetail:
            return IOSAppLocalization.string("查看云端任务详情", defaultValue: "查看云端任务详情")
        case .gatewayBoard:
            return IOSAppLocalization.string("打开完整任务看板", defaultValue: "打开完整任务看板")
        case .none:
            return IOSAppLocalization.string("查看详情", defaultValue: "查看详情")
        }
    }
}
