import SwiftUI

struct McpToolApprovalCard: View {
    let request: McpToolApprovalRequest
    let onApprove: () -> Void
    var onApproveAndWhitelist: (() -> Void)? = nil
    let onDeny: () -> Void
    @Environment(\.colorScheme) private var colorScheme
    @State private var showsFullSkillChanges = false

    var body: some View {
        let isThemeTryOn = request.themePackPreview != nil
        let isDestructive = request.isDestructiveAppleAction || request.isDestructiveLocalMutation
        let chrome = isDestructive
            ? AmberTheme.accentRed
            : (isThemeTryOn ? AmberTheme.accent : AmberTheme.accentCyan)
        let isAlarmTool = request.isAppleCapability && IOSAppleAgentToolCatalog.alarmToolNames.contains(request.toolName)
        let denyTitle = isAlarmTool ? IOSAlarmCopy.denyButton : (request.themePackPreview == nil ? "拒绝" : "还原")
        let approveTitle = request.shortcutWhitelistName != nil
            ? "仅本次运行"
            : (request.toolName.hasSuffix("_cancel")
                ? (IOSAppleAgentToolCatalog.alarmToolNames.contains(request.toolName) ? IOSAlarmCopy.cancelButton : "取消")
                : (isAlarmTool ? IOSAlarmCopy.approveButton : (isDestructive ? "删除" : (request.themePackPreview == nil ? "批准" : "套用"))))
        return ToolApprovalCardChrome(
            icon: request.systemImage,
            tint: chrome,
            title: request.title,
            reason: request.reason,
            denyTitle: denyTitle,
            denySystemImage: request.themePackPreview == nil ? "xmark" : "arrow.uturn.backward",
            denyAccessibilityLabel: approvalAccessibilityLabel(allow: false),
            approveTitle: approveTitle,
            approveSystemImage: request.toolName.hasSuffix("_cancel")
                ? "arrow.uturn.backward"
                : (isDestructive ? "trash" : "checkmark"),
            approveBackground: isDestructive ? AmberTheme.accentRed : AmberTheme.accent,
            approveAccessibilityLabel: approvalAccessibilityLabel(allow: true),
            onDeny: onDeny,
            onApprove: onApprove
        ) {
            if let preview = request.skillImportPreview {
                skillImportPreview(preview)
            } else if let preview = request.soulImportPreview {
                soulImportPreview(preview)
            } else if let preview = request.mcpImportPreview {
                mcpImportPreview(preview)
            } else if let preview = request.themePackPreview {
                themePackPreview(preview)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(request.displayToolName)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground2)
                        .lineLimit(1)
                    let previewText = Self.humanizedPreviewText(for: request)
                    if !previewText.isEmpty {
                        Text(previewText)
                            .font(.footnote)
                            .foregroundStyle(AmberTheme.muted)
                            .lineLimit(IOSAppleAgentToolCatalog.workoutToolNames.contains(request.toolName) ? 10 : 5)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .toolApprovalPreviewBox()
            }

            if let warning = request.appleConsequenceWarning {
                Label(warning, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.accentAmber)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        AmberTheme.accentAmber.opacity(0.10),
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
            }

            if let shortcutName = request.shortcutWhitelistName,
               let onApproveAndWhitelist {
                Button(action: onApproveAndWhitelist) {
                    Label("允许并加入白名单（以后免确认）", systemImage: "checkmark.shield.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.accent)
                        .frame(maxWidth: .infinity, minHeight: 34)
                        .padding(.horizontal, 10)
                        .background(AmberTheme.accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("允许运行 \(shortcutName) 并加入自动运行白名单")
            }

            if request.soulImportPreview == nil
                && request.mcpImportPreview == nil
                && request.skillImportPreview == nil
                && request.themePackPreview == nil {
                let sourceChipTitle = request.isCrossDeviceTool
                    ? "跨设备协作"
                    : (request.serverName == "local" ? "本机能力" : request.serverName)
                let sourceChipIcon = request.isCrossDeviceTool
                    ? "laptopcomputer.and.iphone"
                    : (request.isAppleCapability ? "iphone" : "server.rack")
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        WebMountApprovalChip(systemImage: sourceChipIcon, title: sourceChipTitle)
                        WebMountApprovalChip(
                            systemImage: request.isAppleCapability || request.isCrossDeviceTool ? request.systemImage : "wrench.and.screwdriver",
                            title: request.displayToolName
                        )
                        Spacer(minLength: 0)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        WebMountApprovalChip(systemImage: sourceChipIcon, title: sourceChipTitle)
                        WebMountApprovalChip(
                            systemImage: request.isAppleCapability || request.isCrossDeviceTool ? request.systemImage : "wrench.and.screwdriver",
                            title: request.displayToolName
                        )
                    }
                }
            }
        }
    }

    static func humanizedPreviewText(for request: McpToolApprovalRequest) -> String {
        let raw = request.argumentsPreview.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return "" }
        if (raw.hasPrefix("{") && raw.hasSuffix("}")) || (raw.hasPrefix("[") && raw.hasSuffix("]")) {
            let lines = ChatToolDetailSheet.humanizedParameterLines(toolName: request.toolName, rawInput: raw)
            if !lines.isEmpty {
                return lines.map { "\($0.label)：\($0.value)" }.joined(separator: "\n")
            }
            return "确认后将按当前请求继续执行。"
        }
        return IOSCredentialRedactor.redactCredentials(raw)
    }

    private func approvalAccessibilityLabel(allow: Bool) -> String {
        if request.themePackPreview != nil {
            return allow ? "套用主题" : "还原主题"
        }
        let verb = allow ? "批准" : "拒绝"
        if request.soulImportPreview != nil { return "\(verb)核心指令更新" }
        if request.mcpImportPreview != nil { return "\(verb) MCP 导入" }
        if request.skillImportPreview != nil { return "\(verb) Skill 导入" }
        if request.isAppleCapability || request.editablePresentation != nil { return "\(verb)\(request.displayToolName)" }
        return "\(verb) MCP 工具"
    }

    private func themePackPreview(_ document: AmberThemePackDocument) -> some View {
        let paper = AmberThemeRuntime.Paper(rawValue: document.paper) ?? .neutral
        let appearance = document.previewFollowsAppearance ? colorScheme : .light
        return VStack(alignment: .leading, spacing: 8) {
            Text(document.displayName)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground2)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
            AmberThemePackMiniPreview(
                palette: appearance == .dark ? paper.darkPalette : paper.lightPalette,
                accent: Color(hex: (try? AmberThemePackTransfer.parseHex(document.accentHex)) ?? AmberAccentOption.amberGold.accentHex),
                darkAccent: document.darkAccentHex.flatMap { try? AmberThemePackTransfer.parseHex($0) }.map { Color(hex: $0) },
                canvasStyle: AmberCanvasStyle(rawValue: document.canvasStyle) ?? .flat,
                paintBrandHint: document.brandMark == AmberBrandMarkStyle.paintAMBER.rawValue,
                serifBrandHint: document.brandMark == AmberBrandMarkStyle.serifWordmark.rawValue,
                design: document.design,
                appearance: appearance
            )
            .frame(width: 180, height: 120)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .stroke(AmberTheme.borderSoft, lineWidth: 1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func soulImportPreview(_ preview: SoulImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("核心指令变更")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground2)
            Text("\(String(preview.baseHash.prefix(10))) → \(String(preview.candidateHash.prefix(10)))")
                .font(.caption2.monospaced())
                .foregroundStyle(AmberTheme.muted)
            Text(preview.afterSummary)
                .font(.caption)
                .foregroundStyle(AmberTheme.foreground2)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            ScrollView {
                Text(preview.diffPreview)
                    .font(.caption2.monospaced())
                    .foregroundStyle(AmberTheme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxHeight: 120)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AmberTheme.surface.opacity(0.72),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private func mcpImportPreview(_ preview: McpImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Skill \(preview.skillName) · \(preview.servers.count) 个服务")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground2)
            ForEach(preview.servers) { server in
                Text("\(server.name) · \(server.transport) · \(server.origin)")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(2)
                if !server.headerNames.isEmpty {
                    Text("headers: \(server.headerNames.joined(separator: ", "))")
                        .font(.caption2.monospaced())
                        .foregroundStyle(AmberTheme.muted2)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AmberTheme.surface.opacity(0.72),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private func skillImportPreview(_ preview: McpSkillImportPreview) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(preview.skillName)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(preview.mutationKind == .new ? "新建" : "更新")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(preview.mutationKind == .new ? AmberTheme.accentGreen : AmberTheme.accentAmber)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(
                        (preview.mutationKind == .new ? AmberTheme.accentGreen : AmberTheme.accentAmber).opacity(0.12),
                        in: Capsule()
                    )
            }

            Text("导入前摘要：\(preview.beforeSummary)")
                .font(.caption)
                .foregroundStyle(AmberTheme.muted)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)
            Text("批准后摘要：\(preview.afterSummary)")
                .font(.caption)
                .foregroundStyle(AmberTheme.foreground2)
                .lineLimit(3)
                .fixedSize(horizontal: false, vertical: true)

            Text("包哈希  \(shortHash(preview.baseHash) ?? "无") → \(shortHash(preview.candidateHash) ?? preview.candidateHash)")
                .font(.caption2.monospaced().weight(.medium))
                .foregroundStyle(AmberTheme.muted)
                .textSelection(.enabled)

            if !preview.changedFiles.isEmpty {
                DisclosureGroup(isExpanded: $showsFullSkillChanges) {
                    ScrollView(.vertical) {
                        LazyVStack(alignment: .leading, spacing: 8) {
                            ForEach(preview.changedFiles) { change in
                                skillFileChange(change)
                            }
                        }
                        .padding(.bottom, 4)
                    }
                    .frame(maxHeight: 180)
                } label: {
                    Label("文件变更（\(preview.changedFiles.count) 个文件）", systemImage: "doc.text.magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.accentCyan)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                }
                .tint(AmberTheme.accentCyan)
            }

            if preview.containsMcpConfig {
                Label("包含 MCP 配置；批准不会自动连接。", systemImage: "point.3.connected.trianglepath.dotted")
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.accentAmber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            AmberTheme.surface.opacity(0.72),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
    }

    private func skillFileChange(_ change: McpSkillImportFileChange) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(fileChangeTitle(change.kind))  \(change.path)")
                .font(.caption2.monospaced().weight(.semibold))
                .foregroundStyle(AmberTheme.foreground2)
                .fixedSize(horizontal: false, vertical: true)

            if let before = change.beforeText {
                Text("导入前\n\(before.isEmpty ? "（空文件）" : before)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(AmberTheme.muted)
                    .textSelection(.enabled)
            } else if change.kind != .added {
                Text("导入前内容未展示（文件较大或非文本；已纳入包哈希）")
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
            }
            if let after = change.afterText {
                Text("批准后\n\(after.isEmpty ? "（空文件）" : after)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(AmberTheme.foreground2)
                    .textSelection(.enabled)
            } else if change.kind != .removed {
                Text("批准后内容未展示（文件较大或非文本；已纳入包哈希）")
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
            }
        }
        .padding(8)
        .background(AmberTheme.surface2.opacity(0.55), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func shortHash(_ hash: String?) -> String? {
        guard let hash, !hash.isEmpty else { return nil }
        return String(hash.prefix(10))
    }

    private func fileChangeTitle(_ kind: McpSkillImportFileChangeKind) -> String {
        switch kind {
        case .added: "新增"
        case .modified: "修改"
        case .removed: "删除"
        }
    }
}

/// App-shell strip when a theme try-on is live but the chat approval card is off screen.
