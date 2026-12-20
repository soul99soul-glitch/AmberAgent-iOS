import Charts
import SwiftUI

/// Marks ONLY the owning historical timeline row dirty BEFORE mutating state that changes card height (§3.1).
/// Never triggers global cache invalidation when no row ID is injected.
@MainActor
private func markGenUIRowDirty(_ layoutInvalidationID: String?, remeasureOnChildUpdate: Bool = false) {
    #if !os(macOS)
    guard let layoutInvalidationID, !layoutInvalidationID.isEmpty else { return }
    ChatTimelineRowLayoutInvalidation.markRowDirty(
        layoutInvalidationID,
        remeasureOnChildUpdate: remeasureOnChildUpdate
    )
    #endif
}

// MARK: - Liquid Glass Helper (26+ Switchers & Primary Submit Capsule Only)

private struct GenUIGlassCapsuleModifier: ViewModifier {
    let prominent: Bool
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        #if os(iOS) || os(macOS)
        if #available(iOS 26.0, macOS 26.0, *), !reduceTransparency {
            content
                .glassEffect(
                    prominent ? .regular.tint(AmberTheme.accent).interactive() : .regular.interactive(),
                    in: .capsule
                )
        } else {
            content
                .background(
                    prominent ? AmberTheme.accent : AmberTheme.surface2,
                    in: Capsule()
                )
                .overlay(
                    Capsule().stroke(prominent ? AmberTheme.accent : AmberTheme.borderSoft, lineWidth: 1)
                )
        }
        #else
        content
            .background(prominent ? AmberTheme.accent : AmberTheme.surface2, in: Capsule())
        #endif
    }
}

private struct GenUIGlassGroup<Content: View>: View {
    let spacing: CGFloat
    let content: Content
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    init(spacing: CGFloat = 10, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *), !reduceTransparency {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}

// MARK: - Main Native v2 Surface View (16 Primitives, Dual-Platform iOS + macOS)

@MainActor
struct GenUINativeSurfaceView: View {
    let surface: GenUINativeSurface
    var isPreview: Bool = false
    var isSourceMessageComplete: Bool = true
    var sourceMessageID: String? = nil

    @Environment(\.genUINativeHost) private var host
    @Environment(\.genUINativeConversationID) private var conversationID
    @Environment(\.genUINativeBranchNodeID) private var branchNodeID
    @Environment(\.genUINativeBusy) private var isBusy
    @Environment(\.genUINativeActionsEnabled) private var actionsEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openURL) private var openURL
    #if !os(macOS)
    @Environment(\.markdownLayoutInvalidationID) private var layoutInvalidationID
    #else
    private var layoutInvalidationID: String? { nil }
    #endif

    @State private var loadedMedia = GenUIMedia()
    @State private var mediaSource: GenUINativeSource?
    private var media: GenUIMedia { source == mediaSource ? loadedMedia : GenUIMedia() }
    @State private var localData: [String: GenUIJSONValue] = [:]
    @State private var editedKeys = Set<String>()
    @State private var localTabs: [String: String] = [:]
    @State private var evaluation: GenUINativeEvaluation = GenUINativeEvaluation()
    @State private var errorMessage: String? = nil
    @State private var statusMessage: String? = nil
    @State private var availableWidth: CGFloat = 480
    @State private var didSeedInitialState = false

    private var source: GenUINativeSource? {
        guard let conversationID, !conversationID.isEmpty else { return nil }
        let msgID = sourceMessageID ?? surface.sourceMessageId
        guard !msgID.isEmpty else { return nil }
        return GenUINativeSource(
            conversationID: conversationID,
            branchNodeID: branchNodeID ?? "main",
            messageID: msgID,
            surfaceID: surface.surfaceId,
            revision: surface.revision
        )
    }

    private var isSubmitted: Bool {
        guard let host, let source else { return false }
        return host.isSubmitted(source: source)
    }

    private var isPending: Bool {
        guard let host, let source else { return false }
        return host.isPending(source: source)
    }

    private var isInteractive: Bool {
        actionsEnabled && !isSubmitted && !isPending
    }

    private var placeholderMinHeight: CGFloat? {
        guard isPreview else { return nil }
        if let host, let hint = host.measuredHeightHint(surfaceID: surface.surfaceId, revision: surface.revision, width: availableWidth) {
            return hint
        }
        if let initial = surface.initialHeight, initial >= 80 {
            return CGFloat(initial)
        }
        if let ratio = surface.aspectRatio, ratio > 0 {
            return min(max(availableWidth / CGFloat(ratio), 120), 480)
        }
        return nil
    }

    private var needsMedia: Bool {
        surface.live?.html.contains("/media/") == true || surface.nodes.values.contains { $0["type"] == .string("MediaImage") }
    }

    var body: some View {
        card.task(id: needsMedia ? source : nil) {
            guard needsMedia, let host, let source else { return }
            let urls = host.mediaAttachments(source)
            let loaded = await Task.detached { GenUIMedia.load(urls, conversation: source.conversationID) }.value
            guard !Task.isCancelled, media != loaded else { return }
            markGenUIRowDirty(layoutInvalidationID, remeasureOnChildUpdate: true)
            loadedMedia = loaded
            mediaSource = source
        }
    }

    @ViewBuilder private var card: some View {
        if surface.isLiveMode {
            GenUILiveSurfaceView(
                surface: surface,
                isPreview: isPreview,
                isSourceMessageComplete: isSourceMessageComplete,
                sourceMessageID: sourceMessageID, media: media
            )
            .id(source)
        } else {
            nativeCardBody
        }
    }

    private var nativeCardBody: some View {
        VStack(alignment: .leading, spacing: 12) {
            if surface.nodes[surface.root] != nil {
                renderNode(id: surface.root, depth: 0)
            } else {
                Text(surface.fallback)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.foreground)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let statusMessage, !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage, !errorMessage.isEmpty {
                Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(AmberTheme.accentRed)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("genui-v2-error")
            }
        }
        .frame(maxWidth: maxReadingWidth, minHeight: placeholderMinHeight, alignment: .topLeading)
        .onGeometryChange(for: CGSize.self, of: \.size) { newSize in
            if newSize.width > 80 {
                availableWidth = newSize.width
                if !isPreview, let host {
                    host.recordMeasuredHeight(
                        surfaceID: surface.surfaceId,
                        revision: surface.revision,
                        width: newSize.width,
                        height: newSize.height
                    )
                }
            }
        }
        .onAppear {
            seedStateIfNeeded()
        }
        .onChange(of: surface) { _, _ in
            reconcileWithUpdatedSurface()
        }
        .onChange(of: source) { _, _ in
            markGenUIRowDirty(layoutInvalidationID)
            editedKeys = []
            localTabs = [:]
            statusMessage = nil
            errorMessage = nil
            reconcileWithUpdatedSurface()
        }
        .onChange(of: isSubmitted) { _, submitted in
            if submitted {
                markGenUIRowDirty(layoutInvalidationID)
                statusMessage = "已提交选择，后续回复基于此次确认继续。"
                errorMessage = nil
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("genui-v2-surface-\(surface.surfaceId)")
    }

    private var maxReadingWidth: CGFloat {
        #if os(macOS)
        return 680
        #else
        return .infinity
        #endif
    }

    // MARK: - Local State & Incremental Formula Sync

    private func seedStateIfNeeded() {
        guard !didSeedInitialState else { return }
        didSeedInitialState = true
        reconcileWithUpdatedSurface()
    }

    private func reconcileWithUpdatedSurface() {
        if surface.nodes.values.contains(where: { $0["visibleWhen"] != nil }) {
            markGenUIRowDirty(layoutInvalidationID, remeasureOnChildUpdate: true)
        }
        if let host, let source {
            // Host merges surface.data with draft.editedValues so late model defaults never clobber user edits (§2.2).
            localData = host.effectiveData(for: source, surface: surface)
            let draft = host.stateStore.genUiDraft(for: source)
            localTabs = draft.tabSelections
        } else {
            var merged = surface.data
            for (k, v) in localData where editedKeys.contains(k) {
                merged[k] = v
            }
            localData = merged
        }
        evaluation = GenUINativeBridgeClient.evaluateFormulas(
            data: localData,
            computed: surface.computed
        )
    }

    private func mutateLocalField(key: String, value: GenUIJSONValue) {
        guard localData[key] != value else { return }
        if surface.nodes.values.contains(where: { $0["visibleWhen"] != nil }) {
            markGenUIRowDirty(layoutInvalidationID, remeasureOnChildUpdate: true)
        }
        editedKeys.insert(key)
        localData[key] = value
        if let host, let source {
            host.updateField(source: source, key: key, value: value)
        }
        // Incremental dependency-only recomputation; zero provider requests (§2.2).
        if !surface.computed.isEmpty {
            let nextEval = GenUINativeBridgeClient.evaluateFormulas(
                data: localData,
                computed: surface.computed,
                previous: evaluation,
                changedDataKeys: [key]
            )
            if nextEval.hasError != evaluation.hasError {
                markGenUIRowDirty(layoutInvalidationID)
            }
            evaluation = nextEval
        }
        if errorMessage != nil {
            markGenUIRowDirty(layoutInvalidationID)
            errorMessage = nil
        }
    }

    private func mutateLocalTab(nodeID: String, tabID: String) {
        guard localTabs[nodeID] != tabID else { return }
        // Iron Law (§3.1): mark historical row dirty BEFORE changing height-affecting tab state.
        markGenUIRowDirty(layoutInvalidationID, remeasureOnChildUpdate: true)
        localTabs[nodeID] = tabID
        if let host, let source {
            host.updateTab(source: source, nodeID: nodeID, tabID: tabID)
        }
    }

    private func resolveBoundValue(_ bindPath: String?) -> (value: GenUIJSONValue?, error: String?) {
        guard let bindPath else { return (nil, nil) }
        if bindPath.hasPrefix("/data/") {
            let key = String(bindPath.dropFirst("/data/".count))
            return (localData[key] ?? surface.data[key], nil)
        }
        if bindPath.hasPrefix("/computed/") {
            let key = String(bindPath.dropFirst("/computed/".count))
            if let err = evaluation.errors[key] {
                return (nil, err)
            }
            return (evaluation.values[key], nil)
        }
        return (nil, nil)
    }

    // MARK: - 23-Primitive Node Dispatcher (Concrete Recursive View — zero AnyView)

    fileprivate struct NodeView: View {
        let surfaceView: GenUINativeSurfaceView
        let id: String
        let depth: Int

        var body: some View {
            surfaceView.renderNodeBody(id: id, depth: depth)
        }
    }

    fileprivate func renderNode(id: String, depth: Int) -> NodeView {
        NodeView(surfaceView: self, id: id, depth: depth)
    }

    @ViewBuilder
    private func renderNodeBody(id: String, depth: Int) -> some View {
        if depth <= 8,
           let node = surface.nodes[id],
           let type = node["type"]?.stringValue {
            let data = didSeedInitialState ? localData : surface.data
            if GenUIFormula.condition(node["visibleWhen"], data: data, computed: evaluation.values) != false {
                let disabled = GenUIFormula.condition(node["disabledWhen"], data: data, computed: evaluation.values) == true
                component(id: id, depth: depth, node: node, type: type)
                    .modifier(GenUINodeStyle(node: node))
                    .disabled(disabled)
                    .opacity(disabled ? 0.58 : 1)
            }
        }
    }

    @ViewBuilder
    private func component(id: String, depth: Int, node: GenUIFields, type: String) -> some View {
        switch type {
        case "Card":
            cardView(id: id, node: node, depth: depth)
        case "Stack":
            stackView(node: node, depth: depth)
        case "Grid":
            gridView(node: node, depth: depth)
        case "Text":
            textView(node: node)
        case "Metric":
            metricView(node: node)
        case "ChartBasic":
            chartBasicView(node: node)
        case "CompareTable":
            compareTableView(node: node)
        case "Timeline":
            timelineView(node: node)
        case "Picker":
            pickerView(id: id, node: node)
        case "Checklist":
            checklistView(id: id, node: node)
        case "Toggle":
            toggleView(id: id, node: node)
        case "Slider":
            sliderView(id: id, node: node)
        case "Input":
            inputView(id: id, node: node)
        case "Date":
            dateView(id: id, node: node)
        case "Tabs":
            tabsView(id: id, node: node, depth: depth)
        case "ActionBar":
            actionBarView(id: id, node: node)
        default:
            extendedNode(id, node, depth, type)
        }
    }

    // 1. Card
    @ViewBuilder
    private func cardView(id: String, node: [String: GenUIJSONValue], depth: Int) -> some View {
        let title = node["title"]?.stringValue
        let subtitle = node["subtitle"]?.stringValue
        let children = node["children"]?.stringArrayValue ?? []
        VStack(alignment: .leading, spacing: 12) {
            if let title, !title.isEmpty {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(title)
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if isPreview {
                        HStack(spacing: 4) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("生成中")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(AmberTheme.muted)
                        }
                    } else if isSubmitted {
                        Label("已确认", systemImage: "checkmark.seal.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(AmberTheme.accentGreen)
                    }
                }
            }
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(children, id: \.self) { childID in
                renderNode(id: childID, depth: depth + 1)
            }
        }
        .padding(node["variant"] == .string("inline") ? 0 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(node["variant"] == nil || node["variant"] == .string("surface") ? AmberTheme.surface : .clear, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(isSubmitted ? AmberTheme.accent.opacity(0.45) : AmberTheme.borderSoft, lineWidth: node["variant"] == nil || node["variant"] == .string("surface") ? 1 : 0)
        )
    }

    // 2. Stack
    @ViewBuilder
    private func stackView(node: [String: GenUIJSONValue], depth: Int) -> some View {
        let axis = node["axis"]?.stringValue ?? "vertical"
        let spacing = CGFloat(node["spacing"]?.doubleValue ?? 12).genUiClamped(to: 4...24)
        let children = node["children"]?.stringArrayValue ?? []
        if axis == "horizontal" && availableWidth >= 320 {
            HStack(alignment: .top, spacing: spacing) {
                ForEach(children, id: \.self) { childID in
                    renderNode(id: childID, depth: depth + 1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: spacing) {
                ForEach(children, id: \.self) { childID in
                    renderNode(id: childID, depth: depth + 1)
                }
            }
        }
    }

    // 3. Grid (1-3 columns, collapses to 1 on narrow widths)
    @ViewBuilder
    private func gridView(node: [String: GenUIJSONValue], depth: Int) -> some View {
        let requestedCols = min(max(node["columns"]?.intValue ?? 2, 1), 3)
        let effectiveCols = availableWidth < 340 ? 1 : requestedCols
        let children = node["children"]?.stringArrayValue ?? []
        let columns = Array(repeating: GridItem(.flexible(minimum: 80), spacing: 12, alignment: .top), count: effectiveCols)
        LazyVGrid(columns: columns, alignment: .leading, spacing: 12) {
            ForEach(children, id: \.self) { childID in
                renderNode(id: childID, depth: depth + 1)
            }
        }
    }

    // 4. Text
    @ViewBuilder
    private func textView(node: [String: GenUIJSONValue]) -> some View {
        let content: String = {
            if let text = node["text"]?.stringValue, !text.isEmpty { return text }
            if let bind = node["bind"]?.stringValue {
                let resolved = resolveBoundValue(bind)
                if let err = resolved.error { return err }
                return resolved.value?.displayText ?? ""
            }
            return node["label"]?.stringValue ?? ""
        }()
        let style = node["style"]?.stringValue ?? "body"
        if !content.isEmpty {
            Text(content)
                .font(node.hierarchy ?? textFont(for: style))
                .foregroundStyle(style == "muted" || style == "caption" ? AmberTheme.muted : node.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func textFont(for style: String) -> Font {
        switch style {
        case "title": return .headline.weight(.semibold)
        case "subtitle": return .subheadline.weight(.medium)
        case "caption", "muted": return .footnote
        case "badge": return .caption.weight(.semibold)
        default: return .subheadline
        }
    }

    // 5. Metric (monospaced digits, shows "暂无法计算" on formula error)
    @ViewBuilder
    private func metricView(node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? ""
        let bind = node["bind"]?.stringValue
        let format = node["format"]?.stringValue
        let unit = node["unit"]?.stringValue
        let resolved = resolveBoundValue(bind)

        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if !label.isEmpty {
                Text(label)
                    .font(.subheadline)
                    .foregroundStyle(AmberTheme.muted)
            }
            Spacer(minLength: 8)
            if let err = resolved.error {
                Text(err)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(AmberTheme.accentRed)
                    .accessibilityIdentifier("genui-metric-error")
            } else if let value = resolved.value {
                Text(GenUINativeSurface.formatMetric(value: value, format: format, unit: unit))
                    .font((node.hierarchy ?? .title3.weight(.semibold)).monospacedDigit())
                    .foregroundStyle(node.ink)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            } else {
                Text("—")
                    .font(.title3.weight(.semibold).monospacedDigit())
                    .foregroundStyle(AmberTheme.muted)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(label)
        .accessibilityValue(resolved.error ?? resolved.value.map { GenUINativeSurface.formatMetric(value: $0, format: format, unit: unit) } ?? "无数据")
    }

    // 6. ChartBasic
    @ViewBuilder
    private func chartBasicView(node: [String: GenUIJSONValue]) -> some View {
        let resolved = resolveBoundValue(node["bind"]?.stringValue)
        let points: [(label: String, value: Double)] = (resolved.value?.arrayValue ?? []).enumerated().compactMap { idx, item in
            guard let obj = item.objectValue,
                  let y = (obj["y"]?.doubleValue ?? obj["value"]?.doubleValue),
                  y.isFinite else { return nil }
            let x = obj["x"]?.stringValue ?? obj["label"]?.stringValue ?? "\(idx + 1)"
            return (x, y)
        }
        GenUIChart(node: node, points: points)
    }

    // 7. CompareTable (switches to vertical stacked rows on narrow widths)
    @ViewBuilder
    private func compareTableView(node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? ""
        let resolved = resolveBoundValue(node["bind"]?.stringValue)
        let tableObj = resolved.value?.objectValue
        let columns = tableObj?["columns"]?.stringArrayValue ?? []
        let rows = tableObj?["rows"]?.arrayValue?.compactMap(\.objectValue) ?? []

        VStack(alignment: .leading, spacing: 8) {
            if !label.isEmpty {
                Text(label)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground2)
            }
            if columns.isEmpty || rows.isEmpty {
                Text("暂无对比数据")
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
            } else if availableWidth < 380 || columns.count > 4 {
                // Narrow screen: vertical stacked cards (§3.1)
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(columns, id: \.self) { col in
                                HStack(alignment: .firstTextBaseline, spacing: 8) {
                                    Text(col)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(AmberTheme.muted)
                                    Spacer(minLength: 4)
                                    Text(row[col]?.displayText ?? "—")
                                        .font(.footnote.monospacedDigit())
                                        .foregroundStyle(AmberTheme.foreground)
                                        .multilineTextAlignment(.trailing)
                                }
                            }
                        }
                        .padding(10)
                        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    HStack(spacing: 8) {
                        ForEach(columns, id: \.self) { col in
                            Text(col)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(AmberTheme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(AmberTheme.surface2)
                    ForEach(Array(rows.enumerated()), id: \.offset) { idx, row in
                        Divider()
                        HStack(alignment: .top, spacing: 8) {
                            ForEach(columns, id: \.self) { col in
                                Text(row[col]?.displayText ?? "—")
                                    .font(.footnote.monospacedDigit())
                                    .foregroundStyle(AmberTheme.foreground)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(idx.isMultiple(of: 2) ? Color.clear : AmberTheme.surface2.opacity(0.45))
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(AmberTheme.borderSoft, lineWidth: 1))
            }
        }
    }

    // 8. Timeline
    @ViewBuilder
    private func timelineView(node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? ""
        let resolved = resolveBoundValue(node["bind"]?.stringValue)
        let items = resolved.value?.arrayValue?.compactMap(\.objectValue) ?? []

        VStack(alignment: .leading, spacing: 8) {
            if !label.isEmpty {
                Text(label)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground2)
            }
            if items.isEmpty {
                Text("暂无时间轴日程")
                    .font(.footnote)
                    .foregroundStyle(AmberTheme.muted)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        let title = item["title"]?.stringValue ?? "未命名事项"
                        let start = item["start_at"]?.stringValue ?? ""
                        let end = item["end_at"]?.stringValue ?? ""
                        let allDay = item["all_day"]?.boolValue ?? false
                        let sourceLabel = item["source"]?.stringValue
                        HStack(alignment: .top, spacing: 10) {
                            Circle()
                                .fill(AmberTheme.accent)
                                .frame(width: 7, height: 7)
                                .padding(.top, 6)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(AmberTheme.foreground)
                                    .fixedSize(horizontal: false, vertical: true)
                                HStack(spacing: 6) {
                                    Text(allDay ? "全天 · \(start.prefix(10))" : formatTimelineRange(start: start, end: end))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(AmberTheme.muted)
                                    if let sourceLabel, !sourceLabel.isEmpty {
                                        Text("· \(sourceLabel)")
                                            .font(.caption)
                                            .foregroundStyle(AmberTheme.muted2)
                                    }
                                }
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(10)
                        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    }
                }
            }
        }
    }

    private func formatTimelineRange(start: String, end: String) -> String {
        if end.isEmpty || end == start { return start }
        if start.prefix(10) == end.prefix(10), start.count >= 16, end.count >= 16 {
            let datePart = String(start.prefix(10))
            let startTime = String(start.dropFirst(11).prefix(5))
            let endTime = String(end.dropFirst(11).prefix(5))
            let tzSuffix = start.count > 19 ? String(start.dropFirst(19)) : ""
            return "\(datePart) \(startTime)–\(endTime)\(tzSuffix)"
        }
        return "\(start) → \(end)"
    }

    // 9. Picker (uses Liquid Glass switcher on 26+ for compact <= 4 options)
    @ViewBuilder
    private func pickerView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? ""
        let bindKey = node["bind"]?.stringValue?.replacingOccurrences(of: "/data/", with: "") ?? ""
        let options = node["options"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let selected = localData[bindKey]?.stringValue ?? surface.data[bindKey]?.stringValue

        VStack(alignment: .leading, spacing: 8) {
            if !label.isEmpty {
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
            }
            if options.count <= 4 && options.allSatisfy({ ($0["detail"]?.stringValue ?? "").isEmpty }) {
                GenUIGlassGroup(spacing: 6) {
                    HStack(spacing: 6) {
                        ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                            let optID = opt["id"]?.stringValue ?? ""
                            let optLabel = opt["label"]?.stringValue ?? optID
                            let isSelected = selected == optID
                            Button {
                                guard isInteractive else { return }
                                mutateLocalField(key: bindKey, value: .string(optID))
                            } label: {
                                HStack(spacing: 4) {
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .font(.caption2.weight(.bold))
                                    }
                                    Text(optLabel)
                                        .font(.footnote.weight(isSelected ? .semibold : .medium))
                                        .lineLimit(1)
                                }
                                .foregroundStyle(isSelected ? Color.white : AmberTheme.foreground)
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, minHeight: minTouchTarget)
                                .modifier(GenUIGlassCapsuleModifier(prominent: isSelected))
                            }
                            .buttonStyle(.plain)
                            .disabled(!isInteractive)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                }
            } else {
                VStack(spacing: 6) {
                    ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                        let optID = opt["id"]?.stringValue ?? ""
                        let optLabel = opt["label"]?.stringValue ?? optID
                        let optDetail = opt["detail"]?.stringValue
                        let isSelected = selected == optID
                        Button {
                            guard isInteractive else { return }
                            mutateLocalField(key: bindKey, value: .string(optID))
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? AmberTheme.accent : AmberTheme.muted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(optLabel)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(AmberTheme.foreground)
                                    if let optDetail, !optDetail.isEmpty {
                                        Text(optDetail)
                                            .font(.caption)
                                            .foregroundStyle(AmberTheme.muted)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(maxWidth: .infinity, minHeight: minTouchTarget, alignment: .leading)
                            .background(
                                isSelected ? AmberTheme.accentTint : AmberTheme.surface2,
                                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .stroke(isSelected ? AmberTheme.accent : AmberTheme.borderSoft, lineWidth: isSelected ? 1.5 : 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(!isInteractive)
                        .accessibilityValue(isSelected ? "已选择" : "未选择")
                    }
                }
            }
        }
    }

    // 10. Checklist
    @ViewBuilder
    private func checklistView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? ""
        let bindKey = node["bind"]?.stringValue?.replacingOccurrences(of: "/data/", with: "") ?? ""
        let options = node["options"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let currentSet = Set(localData[bindKey]?.stringArrayValue ?? surface.data[bindKey]?.stringArrayValue ?? [])

        VStack(alignment: .leading, spacing: 8) {
            if !label.isEmpty {
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
            }
            VStack(spacing: 6) {
                ForEach(Array(options.enumerated()), id: \.offset) { _, opt in
                    let optID = opt["id"]?.stringValue ?? ""
                    let optLabel = opt["label"]?.stringValue ?? optID
                    let optDetail = opt["detail"]?.stringValue
                    let optURL = opt["url"]?.stringValue.flatMap(URL.init(string:))
                    let checked = currentSet.contains(optID)
                    HStack(spacing: 10) {
                        Button {
                            guard isInteractive else { return }
                            var next = currentSet
                            if checked { next.remove(optID) } else { next.insert(optID) }
                            let ordered = options.compactMap { $0["id"]?.stringValue }.filter { next.contains($0) }
                            mutateLocalField(key: bindKey, value: .array(ordered.map { .string($0) }))
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: checked ? "checkmark.square.fill" : "square")
                                    .foregroundStyle(checked ? AmberTheme.accent : AmberTheme.muted)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(optLabel)
                                        .font(.subheadline)
                                        .foregroundStyle(AmberTheme.foreground)
                                        .fixedSize(horizontal: false, vertical: true)
                                    if let optDetail, !optDetail.isEmpty {
                                        Text(optDetail)
                                            .font(.caption)
                                            .foregroundStyle(AmberTheme.muted)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .frame(minHeight: minTouchTarget, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!isInteractive)
                        .accessibilityLabel(optLabel)
                        .accessibilityValue(checked ? "已勾选" : "未勾选")

                        if let optURL, ["http", "https"].contains(optURL.scheme?.lowercased() ?? "") {
                            Button {
                                openURL(optURL)
                            } label: {
                                Image(systemName: "arrow.up.right.square")
                                    .font(.footnote)
                                    .foregroundStyle(AmberTheme.accent)
                                    .frame(width: 32, height: 32)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("打开来源 \(optLabel)")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(
                        checked ? AmberTheme.accentTint.opacity(0.7) : AmberTheme.surface2,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                    )
                }
            }
        }
    }

    // 11. Toggle
    @ViewBuilder
    private func toggleView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? id
        let bindKey = node["bind"]?.stringValue?.replacingOccurrences(of: "/data/", with: "") ?? ""
        let binding = Binding<Bool>(
            get: { localData[bindKey]?.boolValue ?? surface.data[bindKey]?.boolValue ?? false },
            set: { newValue in
                guard isInteractive else { return }
                mutateLocalField(key: bindKey, value: .bool(newValue))
            }
        )
        Toggle(isOn: binding) {
            Text(label)
                .font(.subheadline)
                .foregroundStyle(AmberTheme.foreground)
        }
        .tint(AmberTheme.accent)
        .disabled(!isInteractive)
        .frame(minHeight: minTouchTarget)
        .padding(.horizontal, 12)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    // 12. Slider (local-only, monospaced value readout, zero provider requests)
    @ViewBuilder
    private func sliderView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? id
        let bindKey = node["bind"]?.stringValue?.replacingOccurrences(of: "/data/", with: "") ?? ""
        let minVal = node["min"]?.doubleValue ?? 0
        let maxVal = max(node["max"]?.doubleValue ?? 100, minVal + 1)
        let stepVal = node["step"]?.doubleValue
        let format = node["format"]?.stringValue
        let unit = node["unit"]?.stringValue
        let current = localData[bindKey]?.doubleValue ?? surface.data[bindKey]?.doubleValue ?? minVal

        let binding = Binding<Double>(
            get: { min(max(current, minVal), maxVal) },
            set: { newValue in
                guard isInteractive else { return }
                let snapped: Double = {
                    if let stepVal, stepVal > 0 {
                        return (minVal + ((newValue - minVal) / stepVal).rounded() * stepVal).genUiClamped(to: minVal...maxVal)
                    }
                    return newValue
                }()
                guard snapped.isFinite else { return }
                let jsonVal = Int(exactly: snapped).map(GenUIJSONValue.int) ?? .double(snapped)
                mutateLocalField(key: bindKey, value: jsonVal)
            }
        )

        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(AmberTheme.foreground)
                Spacer()
                Text(GenUINativeSurface.formatMetric(
                    value: .double(current),
                    format: format,
                    unit: unit
                ))
                .font(.subheadline.weight(.semibold).monospacedDigit())
                .foregroundStyle(AmberTheme.accent)
            }
            if let stepVal, stepVal > 0 {
                Slider(value: binding, in: minVal...maxVal, step: stepVal)
                    .tint(AmberTheme.accent)
                    .disabled(!isInteractive)
                    .accessibilityLabel(label)
            } else {
                Slider(value: binding, in: minVal...maxVal)
                    .tint(AmberTheme.accent)
                    .disabled(!isInteractive)
                    .accessibilityLabel(label)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityIdentifier("genui-slider-\(id)")
    }

    // 13. Input (preserves focus & IME composition state via isolated subview)
    @ViewBuilder
    private func inputView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? id
        let placeholder = node["placeholder"]?.stringValue ?? "请输入…"
        let maxLength = min(max(node["maxLength"]?.intValue ?? 500, 1), 2_000)
        let bindKey = node["bind"]?.stringValue?.replacingOccurrences(of: "/data/", with: "") ?? ""
        let initial = localData[bindKey]?.stringValue ?? surface.data[bindKey]?.stringValue ?? ""

        GenUINativeInputControl(
            label: label,
            placeholder: placeholder,
            maxLength: maxLength,
            externalText: initial,
            isEnabled: isInteractive,
            minHeight: minTouchTarget,
            onCommitText: { updated in
                mutateLocalField(key: bindKey, value: .string(updated))
            }
        )
        .id("genui-input-\(surface.surfaceId)-\(id)")
    }

    // 14. Date (ISO YYYY-MM-DD)
    @ViewBuilder
    private func dateView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? id
        let bindKey = node["bind"]?.stringValue?.replacingOccurrences(of: "/data/", with: "") ?? ""
        let rawISO = localData[bindKey]?.stringValue ?? surface.data[bindKey]?.stringValue ?? ""

        let binding = Binding<Date>(
            get: { Self.isoDateFormatter.date(from: String(rawISO.prefix(10))) ?? Date() },
            set: { newDate in
                guard isInteractive else { return }
                mutateLocalField(key: bindKey, value: .string(Self.isoDateFormatter.string(from: newDate)))
            }
        )

        HStack {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AmberTheme.foreground)
            Spacer()
            DatePicker("", selection: binding, displayedComponents: .date)
                .labelsHidden()
                .disabled(!isInteractive)
        }
        .frame(minHeight: minTouchTarget)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityLabel(label)
    }

    // 15. Tabs (Liquid Glass switcher on 26+, marks row dirty BEFORE changing tab!)
    @ViewBuilder
    private func tabsView(id: String, node: [String: GenUIJSONValue], depth: Int) -> some View {
        let tabs = node["tabs"]?.arrayValue?.compactMap(\.objectValue) ?? []
        let defaultTabID = tabs.first?["id"]?.stringValue
        let activeTabID = tabs.first { $0["id"]?.stringValue == localTabs[id] }?["id"]?.stringValue ?? defaultTabID

        VStack(alignment: .leading, spacing: 10) {
            GenUIGlassGroup(spacing: 6) {
                HStack(spacing: 6) {
                    ForEach(Array(tabs.enumerated()), id: \.offset) { _, tab in
                        let tabID = tab["id"]?.stringValue ?? ""
                        let tabLabel = tab["label"]?.stringValue ?? tabID
                        let selected = tabID == activeTabID
                        Button {
                            mutateLocalTab(nodeID: id, tabID: tabID)
                        } label: {
                            Text(tabLabel)
                                .font(.footnote.weight(selected ? .semibold : .medium))
                                .foregroundStyle(selected ? Color.white : AmberTheme.foreground)
                                .padding(.horizontal, 12)
                                .frame(maxWidth: .infinity, minHeight: 36)
                                .modifier(GenUIGlassCapsuleModifier(prominent: selected))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .accessibilityIdentifier("genui-tab-\(id)-\(tabID)")
                    }
                }
            }
            if let activeTab = tabs.first(where: { $0["id"]?.stringValue == activeTabID }),
               let childID = activeTab["child"]?.stringValue {
                renderNode(id: childID, depth: depth + 1)
            }
        }
    }

    // 16. ActionBar (submit / ask / reset with explicit fields whitelist; Liquid Glass primary capsule on 26+)
    @ViewBuilder
    private func actionBarView(id: String, node: [String: GenUIJSONValue]) -> some View {
        let label = node["label"]?.stringValue ?? "确认"
        let action = node["action"]?.stringValue ?? "submit"
        let fields = node["fields"]?.stringArrayValue ?? []
        let disabledByFormula = evaluation.hasError && (action == "submit" || action == "ask")
        let canExecute = isInteractive && !isPreview && isSourceMessageComplete && !isBusy && !disabledByFormula && (host != nil)

        GenUIGlassGroup(spacing: 10) {
            HStack(spacing: 10) {
                Button {
                    triggerAction(action: action, label: label, fields: fields)
                } label: {
                    HStack(spacing: 6) {
                        if isPending {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: actionSymbol(action))
                                .font(.footnote.weight(.semibold))
                        }
                        Text(isSubmitted && action == "submit" ? "已确认" : label)
                            .font(.subheadline.weight(.semibold))
                    }
                    .foregroundStyle(canExecute ? Color.white : AmberTheme.muted)
                    .padding(.horizontal, 16)
                    .frame(minHeight: minTouchTarget)
                    .modifier(GenUIGlassCapsuleModifier(prominent: canExecute))
                }
                .buttonStyle(.plain)
                .disabled(!canExecute)
                .accessibilityIdentifier("genui-action-\(id)")

                if isInteractive, action != "reset", hasLocalChanges {
                    Button {
                        markGenUIRowDirty(layoutInvalidationID)
                        if let host, let source {
                            host.resetDraft(source: source)
                        }
                        localData = surface.data
                        evaluation = GenUINativeBridgeClient.evaluateFormulas(data: localData, computed: surface.computed)
                        errorMessage = nil
                    } label: {
                        Text("重置")
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(AmberTheme.muted)
                            .padding(.horizontal, 10)
                            .frame(minHeight: minTouchTarget)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("genui-reset-\(id)")
                }

                Spacer(minLength: 0)
            }
        }
        .padding(.top, 2)
        .overlay(alignment: .bottomLeading) {
            if disabledByFormula {
                EmptyView()
            }
        }
    }

    private var hasLocalChanges: Bool {
        localData != surface.data
    }

    private var minTouchTarget: CGFloat {
        #if os(macOS)
        return 32
        #else
        return 44
        #endif
    }

    private func actionSymbol(_ action: String) -> String {
        switch action {
        case "ask": return "bubble.left.and.text.bubble.right"
        case "reset": return "arrow.counterclockwise"
        default: return "checkmark"
        }
    }

    private func triggerAction(action: String, label: String, fields: [String]) {
        guard let host, let source else {
            markGenUIRowDirty(layoutInvalidationID)
            errorMessage = "当前卡片未绑定会话，暂不可提交。"
            return
        }
        if isBusy {
            markGenUIRowDirty(layoutInvalidationID)
            errorMessage = "当前回复正在生成，完成后可提交（已保留你的草稿）。"
            return
        }
        Task { @MainActor in
            markGenUIRowDirty(layoutInvalidationID)
            errorMessage = nil
            let result = await host.submit(
                source: source,
                surface: surface,
                action: action,
                actionLabel: label,
                fields: fields
            )
            markGenUIRowDirty(layoutInvalidationID)
            switch result {
            case .started:
                statusMessage = "已提交选择，正在继续处理…"
            case .saved:
                if action == "reset" {
                    reconcileWithUpdatedSurface()
                }
                statusMessage = action == "reset" ? nil : "选择已保存。"
            case .failure(let reason):
                errorMessage = reason
            }
        }
    }

    private static let isoDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone.current
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()
}

// MARK: - Focus & IME-Safe Text Input Subview

private struct GenUINativeInputControl: View {
    let label: String
    let placeholder: String
    let maxLength: Int
    let externalText: String
    let isEnabled: Bool
    let minHeight: CGFloat
    let onCommitText: (String) -> Void

    @State private var text: String
    @FocusState private var isFocused: Bool

    init(
        label: String,
        placeholder: String,
        maxLength: Int,
        externalText: String,
        isEnabled: Bool,
        minHeight: CGFloat,
        onCommitText: @escaping (String) -> Void
    ) {
        self.label = label
        self.placeholder = placeholder
        self.maxLength = maxLength
        self.externalText = externalText
        self.isEnabled = isEnabled
        self.minHeight = minHeight
        self.onCommitText = onCommitText
        _text = State(initialValue: externalText)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(AmberTheme.foreground)
            TextField(placeholder, text: $text)
                .textFieldStyle(.plain)
                .focused($isFocused)
                .disabled(!isEnabled)
                .padding(.horizontal, 12)
                .frame(minHeight: minHeight)
                .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .stroke(isFocused ? AmberTheme.accent : AmberTheme.borderSoft, lineWidth: isFocused ? 1.5 : 1)
                )
                .onChange(of: text) { _, newValue in
                    let clamped = newValue.count > maxLength ? String(newValue.prefix(maxLength)) : newValue
                    if clamped != newValue {
                        text = clamped
                    }
                    onCommitText(clamped)
                }
                .onChange(of: externalText) { _, newExternal in
                    // Never clobber active IME composition while user is focused
                    if !isFocused && text != newExternal {
                        text = newExternal
                    }
                }
        }
    }
}

private extension Comparable {
    func genUiClamped(to range: ClosedRange<Self>) -> Self {
        min(max(self, range.lowerBound), range.upperBound)
    }
}

private extension GenUINativeSurfaceView {
    @ViewBuilder
    func extendedNode(_ id: String, _ node: GenUIFields, _ depth: Int, _ type: String) -> some View {
        let path = node["bind"]?.stringValue
        let key = String((path ?? "").dropFirst(6))
        let resolved = resolveBoundValue(path)
        let title = node["title"]?.stringValue ?? node["label"]?.stringValue
        let children = node["children"]?.stringArrayValue ?? []
        switch type {
        case "Callout":
            VStack(alignment: .leading, spacing: 6) {
                if let title { Text(title).font(node.hierarchy ?? .headline) }
                if let text = node["text"]?.stringValue ?? resolved.value?.displayText {
                    Text(text).font(node.hierarchy ?? .subheadline).fixedSize(horizontal: false, vertical: true)
                }
                ForEach(children, id: \.self) { renderNode(id: $0, depth: depth + 1) }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(node["variant"] == nil ? node.ink.opacity(0.065) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
            .overlay(alignment: .leading) { Capsule().fill(node.ink).frame(width: 3).padding(.vertical, 6) }
        case "Accordion":
            let expanded = localTabs[id].map { $0 == "open" } ?? node["defaultExpanded"]?.boolValue ?? false
            VStack(alignment: .leading, spacing: 10) {
                Button {
                    mutateLocalTab(nodeID: id, tabID: expanded ? "closed" : "open")
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(title ?? "").font(node.hierarchy ?? .headline)
                            if let sub = node["subtitle"]?.stringValue { Text(sub).font(.caption).foregroundStyle(AmberTheme.muted) }
                        }
                        Spacer()
                        Image(systemName: expanded ? "chevron.up" : "chevron.down").font(.caption)
                    }.frame(minHeight: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityValue(expanded ? "已展开" : "已收起")
                if expanded {
                    ForEach(children, id: \.self) { renderNode(id: $0, depth: depth + 1) }
                }
            }
        case "BadgeRow":
            GenUIBadges(items: resolved.value?.arrayValue ?? node["items"]?.arrayValue ?? [])
        case "Progress":
            if let value = resolved.value { GenUIProgress(node: node, value: value) }
            else if let error = resolved.error { Text(error) }
        case "Stepper":
            if let lo = node["min"]?.doubleValue, let hi = node["max"]?.doubleValue, lo < hi {
                let step = node["step"]?.doubleValue ?? 1
                let current = (resolved.value?.doubleValue ?? lo).genUiClamped(to: lo...hi)
                HStack(spacing: 8) {
                    if let title { Text(title).font(node.hierarchy ?? .subheadline) }
                    Spacer()
                    Button { mutateLocalField(key: key, value: .double(max(lo,current-step))) } label: {
                        Image(systemName: "minus").frame(width: 36,height: 44)
                    }.disabled(current <= lo).accessibilityLabel("减少")
                    Text(GenUINativeSurface.formatMetric(value: .double(current), format: nil, unit: node["unit"]?.stringValue))
                        .monospacedDigit()
                    Button { mutateLocalField(key: key, value: .double(min(hi,current+step))) } label: {
                        Image(systemName: "plus").frame(width: 36,height: 44)
                    }.disabled(current >= hi).accessibilityLabel("增加")
                }.buttonStyle(.borderless).disabled(!isInteractive)
            }
        case "FilterChips":
            let multi = node["multiSelect"]?.boolValue == true
            let ids = resolved.value?.stringArrayValue ?? []
            GenUIBadgeFlow {
                ForEach(Array((node["options"]?.arrayValue ?? []).enumerated()), id: \.offset) { _, item in
                    if let option = item.objectValue, let optionID = option["id"]?.stringValue {
                        let selected = multi ? ids.contains(optionID) : resolved.value?.stringValue == optionID
                        Button {
                            let next = selected ? ids.filter { $0 != optionID } : ids + [optionID]
                            mutateLocalField(key: key, value: multi ? .array(next.map(GenUIJSONValue.string)) : .string(optionID))
                        } label: {
                            HStack(spacing: 5) {
                                if let symbol = option.symbol { Image(systemName: symbol) }
                                Image(systemName: "checkmark").opacity(selected ? 1 : 0).accessibilityHidden(true)
                                VStack(alignment: .leading) {
                                    Text(option["label"]?.stringValue ?? optionID).font(.subheadline)
                                    if let detail = option["detail"]?.stringValue { Text(detail).font(.caption2) }
                                }
                            }
                            .padding(.horizontal, 12).frame(minHeight: 40)
                            .background(selected ? node.ink.opacity(0.14) : AmberTheme.surface2, in: Capsule())
                        }.buttonStyle(.plain).accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }.disabled(!isInteractive)
        case "MediaImage":
            let ref = node["mediaRef"]?.stringValue ?? resolved.value?.stringValue ?? ""
            VStack(alignment: .leading, spacing: 4) {
                if let data = media.image(ref)?.bytes, let image = UIImage(data: data) {
                    Image(uiImage: image).resizable().scaledToFit()
                        .aspectRatio(node["aspectRatio"]?.doubleValue.map { CGFloat($0) }, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 10))
                }
                if let caption = node["caption"]?.stringValue { Text(caption).font(.caption).foregroundStyle(AmberTheme.muted) }
            }
        default: EmptyView()
        }
    }
}
