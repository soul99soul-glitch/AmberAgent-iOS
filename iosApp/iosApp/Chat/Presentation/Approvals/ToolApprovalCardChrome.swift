import SwiftUI

/// Shared visual chrome for chat tool approval cards: icon + title/reason header,
/// tinted surface preview box, deny/approve capsule action bar, and amberGlass container.
struct ToolApprovalCardChrome<Content: View>: View {
    let icon: String
    let tint: Color
    var iconBackgroundOpacity: Double = 0.12
    var iconAccessibilityHidden: Bool = false
    let title: String
    let reason: String
    var reasonLineLimit: Int? = 2
    var borderTint: Color? = nil
    let denyTitle: String
    var denySystemImage: String = "xmark"
    let denyAccessibilityLabel: String
    let approveTitle: String
    var approveSystemImage: String = "checkmark"
    var approveBackground: Color = AmberTheme.accent
    var approveEnabled: Bool = true
    let approveAccessibilityLabel: String
    let onDeny: () -> Void
    let onApprove: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(tint)
                    .frame(width: 30, height: 30)
                    .background(tint.opacity(iconBackgroundOpacity), in: Circle())
                    .accessibilityHidden(iconAccessibilityHidden)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground)

                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                        .lineLimit(reasonLineLimit)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            content()

            HStack(spacing: 8) {
                Spacer()

                Button(action: onDeny) {
                    Label(denyTitle, systemImage: denySystemImage)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(AmberTheme.foreground2)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 32)
                        .background(AmberTheme.surface2.opacity(0.86), in: Capsule())
                }
                .buttonStyle(.plain)
                .chatApprovalHitTarget()
                .accessibilityLabel(denyAccessibilityLabel)

                if approveEnabled {
                    Button(action: onApprove) {
                        Label(approveTitle, systemImage: approveSystemImage)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 13)
                            .frame(height: 32)
                            .background(approveBackground, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .chatApprovalHitTarget()
                    .accessibilityLabel(approveAccessibilityLabel)
                }
            }
        }
        .padding(12)
        .amberGlass(cornerRadius: 18)
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke((borderTint ?? tint).opacity(0.34), lineWidth: 0.7)
        }
    }
}

extension View {
    func toolApprovalPreviewBox() -> some View {
        self
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                AmberTheme.surface.opacity(0.72),
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
    }
}
