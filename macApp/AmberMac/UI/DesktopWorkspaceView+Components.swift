import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum DesktopFileActions {
    @MainActor static func importConversation(_ workspace: DesktopWorkspace) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.message = "选择 Amber 导出的 JSON 会话文件"
        if panel.runModal() == .OK, let url = panel.url { workspace.importConversation(from: url) }
    }

    @MainActor static func exportConversation(_ workspace: DesktopWorkspace, loadedOnly: Bool = false) {
        guard let conversation = workspace.selectedConversation else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        let name = conversation.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = String(name.prefix(80)) + (loadedOnly ? " · 仅已加载部分.json" : ".json")
        if panel.runModal() == .OK, let url = panel.url { workspace.exportConversation(to: url, loadedOnly: loadedOnly) }
    }

    @MainActor static func exportMessage(_ workspace: DesktopWorkspace, messageID: UUID) {
        guard let conversation = workspace.selectedConversation else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: "md") ?? .plainText]
        let name = conversation.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(String(name.prefix(80))) · 消息.md"
        if panel.runModal() == .OK, let url = panel.url { workspace.exportMessage(messageID, to: url) }
    }

    @MainActor static func addAttachments(_ workspace: DesktopWorkspace) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image, .pdf, .text, .json, .sourceCode, .rtf, .html]
            + ["doc", "docx", "pptx"].compactMap { UTType(filenameExtension: $0) }
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.message = "添加图片、PDF、DOC/DOCX、RTF、PPTX、文本或代码文件"
        if panel.runModal() == .OK { workspace.addAttachments(panel.urls) }
    }

    @MainActor static func exportReadableConversation(_ workspace: DesktopWorkspace, format: DesktopReadableExportFormat) {
        guard let conversation = workspace.selectedConversation else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = format == .pdf ? [.pdf] : [UTType(filenameExtension: "md") ?? .plainText]
        let name = conversation.title.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(String(name.prefix(80))).\(format.fileExtension)"
        if panel.runModal() == .OK, let url = panel.url {
            workspace.exportReadableConversation(to: url, format: format)
        }
    }
}

/// Only this view reads the live conversation, so streaming chunks re-render the transcript, not the window around it.
struct DesktopSelectedTranscript: View {
    @Bindable var workspace: DesktopWorkspace
    let focusRequest: DesktopTranscriptFocus?
    let findRequest: Int

    var body: some View {
        if let conversation = workspace.selectedConversation {
            DesktopTranscript(conversation: conversation, workspace: workspace, focusRequest: focusRequest, findRequest: findRequest, showsTopFade: true)
        }
    }
}

/// Welcome suggestion card with its own clean 14pt hover state (never uses `DesktopQuietButtonStyle`, which drew a 6pt box behind 14pt corners).
struct WelcomeSuggestionButton: View {
    let title: String
    let subtitle: String
    let glyph: DesktopCraftGlyph
    let tone: DesktopCraftTone
    let disabled: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        Button(action: action) {
            HStack(alignment: .center, spacing: 14) {
                DesktopCraftIcon(glyph: glyph, tone: tone, size: 34)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(DesktopTheme.ink)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(DesktopTheme.inkTertiary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "arrow.up.left")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(hovering ? DesktopTheme.accent : DesktopTheme.inkTertiary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .background(hovering ? DesktopTheme.paperSide : DesktopTheme.card, in: shape)
            .overlay(
                shape.strokeBorder(
                    hovering ? DesktopTheme.honeyEdge : DesktopTheme.hairlineStrong,
                    lineWidth: 1
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
        .help("将建议写入草稿，编辑后再发送")
    }
}

/// Fixed-size rail labels keep selection and counts independent of the conversation layout.
struct DesktopRailIcon: View {
    let symbol: String
    var selected = false
    var badge = 0

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 16, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? DesktopTheme.accentInk : DesktopTheme.inkSecondary)
            .frame(width: 36, height: 36)
            .background(selected ? DesktopTheme.honeySoft : .clear, in: RoundedRectangle(cornerRadius: 9))
            .overlay(alignment: .leading) {
                if selected {
                    Capsule().fill(DesktopTheme.accent).frame(width: 2, height: 14)
                }
            }
            .overlay(alignment: .topTrailing) {
                if badge > 0 {
                    Text(badge > 99 ? "99+" : String(badge))
                        .font(.system(size: 9, weight: .semibold).monospacedDigit())
                        .foregroundStyle(DesktopTheme.paper)
                        .padding(.horizontal, 3)
                        .frame(minWidth: 14, minHeight: 14)
                        .background(DesktopTheme.accentInk, in: Capsule())
                        .overlay(Capsule().strokeBorder(DesktopTheme.paper, lineWidth: 1))
                        .offset(x: 3, y: -2)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
    }
}

struct DesktopToolbarIconButton: View {
    let systemName: String
    let help: String
    let accessibilityLabel: String
    var disabled = false
    var isActive = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if hovering || isActive {
                    Circle()
                        .fill(DesktopTheme.hover)
                        .frame(width: 26, height: 26)
                }
                Image(systemName: systemName)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(isActive ? DesktopTheme.accentInk : DesktopTheme.ink)
            }
            .frame(width: 32, height: 28)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.42 : 1.0)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(accessibilityLabel)
    }
}

/// Pass-through AppKit view probe that exposes the exact window-space geometry and tooltip of toolbar sub-elements
/// without intercepting pointer events (`hitTest` returns `nil`).
struct DesktopToolbarSubframeProbe: NSViewRepresentable {
    let identifier: String
    let toolTip: String?

    final class ProbeView: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.identifier = NSUserInterfaceItemIdentifier(identifier)
        view.toolTip = toolTip
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.identifier = NSUserInterfaceItemIdentifier(identifier)
        nsView.toolTip = toolTip
    }
}

/// External correspondence lives in the local dialogue journal, separate from the chat timeline.
struct DesktopExternalInboxView: View {
    @Bindable var workspace: DesktopWorkspace
    @State private var error: String?

    var body: some View {
        let letters = workspace.externalLetters
        let groups = Dictionary(grouping: letters, by: \.senderID)
        let senders = letters.map(\.senderID).reduce(into: [String]()) { names, sender in
            if !names.contains(sender) { names.append(sender) }
        }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 18) {
                if letters.isEmpty {
                    ContentUnavailableView("还没有外部来信", systemImage: "tray")
                }
                ForEach(senders, id: \.self) { sender in
                    Section {
                        ForEach(groups[sender] ?? []) { letter in
                            card(letter)
                        }
                    } header: {
                        Label(groups[sender]?.first?.sender ?? "外部 CLI", systemImage: "tray").font(.headline).foregroundStyle(DesktopTheme.ink)
                    }
                }
            }
            .frame(maxWidth: DesktopTheme.contentWidth, alignment: .leading)
            .frame(maxWidth: .infinity).padding(24)
        }
        .alert("无法放行", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("好") { error = nil }
        } message: { Text(error ?? "") }
    }

    private func card(_ letter: DesktopExternalLetter) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("外部来信 · CLI", systemImage: "arrow.down.left")
                    .foregroundStyle(DesktopTheme.accent)
                Spacer()
                if let date = letter.date { Text(date, style: .relative).foregroundStyle(.secondary) }
            }.font(.caption)
            Text(verbatim: letter.text).textSelection(.enabled)
            if letter.pending {
                HStack {
                    Text("已暂停自动回复").foregroundStyle(.secondary)
                    Spacer()
                    Button("允许回复一次") {
                        do { try workspace.macDialogue?.releaseExternalLetter(letter.id) }
                        catch { self.error = "来信未能保存，请稍后再试。" }
                    }
                }
            } else if let reply = letter.reply {
                Divider()
                Text("Amber").font(.caption.bold()).foregroundStyle(.secondary)
                Text(verbatim: reply).textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DesktopTheme.card, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(DesktopTheme.hairline))
    }
}
