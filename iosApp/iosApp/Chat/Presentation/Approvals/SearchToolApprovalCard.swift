import SwiftUI

struct SearchToolApprovalCard: View {
    let request: SearchToolApprovalRequest
    let onApprove: () -> Void
    let onDeny: () -> Void

    var body: some View {
        ToolApprovalCardChrome(
            icon: request.toolName == "scrape_web" ? "doc.text.magnifyingglass" : "magnifyingglass.circle",
            tint: AmberTheme.accentCyan,
            title: request.title,
            reason: request.reason,
            denyTitle: "拒绝",
            denyAccessibilityLabel: "拒绝网络搜索",
            approveTitle: "批准",
            approveAccessibilityLabel: "批准网络搜索",
            onDeny: onDeny,
            onApprove: onApprove
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(request.target)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(AmberTheme.foreground2)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                Text("\(request.providerName) · \(request.providerType)")
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(1)
            }
            .toolApprovalPreviewBox()

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    WebMountApprovalChip(systemImage: "wrench.and.screwdriver", title: request.toolName)
                    WebMountApprovalChip(systemImage: "network", title: request.providerName)
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 6) {
                    WebMountApprovalChip(systemImage: "wrench.and.screwdriver", title: request.toolName)
                    WebMountApprovalChip(systemImage: "network", title: request.providerName)
                }
            }
        }
    }
}
