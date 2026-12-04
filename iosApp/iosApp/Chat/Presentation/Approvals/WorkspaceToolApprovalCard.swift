import SwiftUI

struct WorkspaceToolApprovalCard: View {
    let request: WorkspaceToolApprovalRequest
    let onApprove: () -> Void
    let onDeny: () -> Void

    var body: some View {
        let tint = request.isWrite ? AmberTheme.accentRed : AmberTheme.accentIndigo
        ToolApprovalCardChrome(
            icon: request.isWrite ? "folder.badge.gearshape" : "folder",
            tint: tint,
            title: request.title,
            reason: request.reason,
            denyTitle: "拒绝",
            denyAccessibilityLabel: "拒绝 Workspace 工具",
            approveTitle: "批准",
            approveAccessibilityLabel: "批准 Workspace 工具",
            onDeny: onDeny,
            onApprove: onApprove
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(request.action)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(1)
                Text(request.target)
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .toolApprovalPreviewBox()

            HStack(spacing: 6) {
                WebMountApprovalChip(systemImage: "wrench.and.screwdriver", title: request.toolName)
                WebMountApprovalChip(systemImage: request.isWrite ? "square.and.pencil" : "doc.text", title: request.isWrite ? "写入" : "读取")
                Spacer(minLength: 0)
            }

            if let diffPreview = request.diffPreview, !diffPreview.isEmpty {
                ApprovalDiffPreviewBox(diff: diffPreview)
            }
        }
    }
}

struct ApprovalDiffPreviewBox: View {
    let diff: String

    private var previewLines: [String] {
        diff.components(separatedBy: "\n").prefix(14).map { $0 }
    }

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(previewLines.enumerated()), id: \.offset) { _, line in
                    Text(line.isEmpty ? " " : line)
                        .font(.system(size: 11, weight: .regular, design: .monospaced))
                        .foregroundStyle(lineColor(for: line))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
        }
        .frame(maxHeight: 150)
        .background(
            AmberTheme.surface.opacity(0.75),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
    }

    private func lineColor(for line: String) -> Color {
        if line.hasPrefix("+++") || line.hasPrefix("---") || line.hasPrefix("@@") {
            return AmberTheme.muted
        }
        if line.hasPrefix("+") {
            return AmberTheme.accentGreen
        }
        if line.hasPrefix("-") {
            return AmberTheme.accentRed
        }
        return AmberTheme.foreground2
    }
}
