import SwiftUI

/// Rows shared by Settings › Mac Gateway and the task board, so both pages keep one look.
struct MacGatewayRow<Trailing: View>: View {
    let icon: String
    let title: String
    let detail: String
    var action: (() -> Void)?
    @ViewBuilder let trailing: Trailing
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(icon: String, title: String, detail: String, action: (() -> Void)? = nil, @ViewBuilder trailing: () -> Trailing) {
        self.icon = icon
        self.title = title
        self.detail = detail
        self.action = action
        self.trailing = trailing()
    }

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            if let action {
                Button(action: action) { content }
                    .buttonStyle(.plain)
            } else {
                content
            }
            if dynamicTypeSize.isAccessibilitySize {
                HStack { Spacer(minLength: 0); trailing }
            } else {
                trailing.fixedSize(horizontal: true, vertical: false)
            }
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 12 : 4)
    }

    private var content: some View {
        HStack(spacing: 12) {
            MacGatewayIconPlate(icon: icon)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.body).foregroundStyle(AmberTheme.foreground)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                if !detail.isEmpty {
                    Text(verbatim: detail).font(.caption).foregroundStyle(AmberTheme.muted)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .contentShape(Rectangle())
    }
}

struct MacGatewayIconPlate: View {
    let icon: String
    var tint: Color = AmberTheme.accent

    var body: some View {
        Image(systemName: icon)
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 28, height: 28)
            .background(AmberTheme.accentTint, in: RoundedRectangle(cornerRadius: 7))
            .accessibilityHidden(true)
    }
}

struct MacGatewayRowDivider: View {
    var body: some View {
        Divider().overlay(AmberTheme.borderSoft).padding(.leading, 54)
    }
}

struct MacGatewayChevron: View {
    var body: some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(AmberTheme.muted)
    }
}

struct MacGatewayCapsuleButton: View {
    let title: String
    var accessibilityLabel: String? = nil
    var accessibilityHint: String? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(verbatim: title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(AmberTheme.accentTint, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(AmberTheme.accent)
        .accessibilityLabel(Text(verbatim: accessibilityLabel ?? title))
        .accessibilityHint(Text(verbatim: accessibilityHint ?? ""))
    }
}

struct MacGatewaySectionFooter: View {
    let text: String
    var color: Color = AmberTheme.muted

    var body: some View {
        Text(verbatim: text)
            .font(.caption2)
            .foregroundStyle(color)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}

/// The tool call an Amber run is waiting on, under its card. Foreground in-app approval requires biometric verification.
struct MacGatewayApprovalRow: View {
    let approval: MacGatewayBoardItem.Approval
    let store: MacGatewayStore
    var itemTitle: String? = nil
    var onRequestModification: ((MacGatewayApprovalCardItem) -> Void)? = nil
    @State private var presentingDiffSheet = false
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var isLocalOnly: Bool {
        store.wasRejectedAsLocalOnly(sessionKey: approval.sessionKey, toolCallId: approval.toolCallId)
            || (store.endpointRole == .mac && store.requiresLocalApprovalOnly(sessionKey: approval.sessionKey, toolCallId: approval.toolCallId))
    }

    var approvalCardItem: MacGatewayApprovalCardItem {
        var card = MacGatewayApprovalCardItem(
            approval: approval,
            title: itemTitle,
            fallbackDeviceName: store.connection?.name ?? store.endpointRole.displayName,
            endpointRole: store.endpointRole
        )
        if isLocalOnly {
            card.requiresLocalApproval = true
            card.riskTier = .l3
        }
        return card
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: approval.tool)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle((approval.highRisk || isLocalOnly) ? MacDelegationSemanticInk.danger : AmberTheme.accent)
            if let detail = approval.detail, !detail.isEmpty {
                Text(verbatim: detail)
                    .font(.caption.monospaced())
                    .foregroundStyle(AmberTheme.muted)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 3)
            }
            Group {
                if store.decidingCalls.contains(approval.toolCallId) {
                    ProgressView().frame(minHeight: 44)
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) {
                            approvalButtons
                            Spacer(minLength: 0)
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            approvalButtons
                        }
                    }
                }
            }
            if isLocalOnly {
                Text(verbatim: macGatewayL("此高危操作请在 Mac 上批准"))
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(MacDelegationSemanticInk.danger)
                    .fixedSize(horizontal: false, vertical: true)
            } else if approvalCardItem.riskTier == .l3 || approval.highRisk {
                Text(verbatim: macGatewayL("高风险操作，需在本机前台通过生物识别核对后批准（通知栏仅可拒绝）"))
                    .font(.caption2)
                    .foregroundStyle(AmberTheme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.leading, 54)
        .padding(.trailing, 14)
        .padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .sheet(isPresented: $presentingDiffSheet) {
            MacReadOnlyDiffApprovalSheet(
                item: approvalCardItem,
                store: store,
                onRequestModification: onRequestModification
            )
            .amberFloatingSheet(detents: [.medium, .large])
        }
    }

    @ViewBuilder
    private var approvalButtons: some View {
        MacGatewayCapsuleButton(
            title: macGatewayL("查看差异"),
            accessibilityLabel: macGatewayL("查看差异") + " " + approval.tool
        ) { presentingDiffSheet = true }

        MacGatewayCapsuleButton(
            title: macGatewayL("拒绝"),
            accessibilityLabel: macGatewayL("拒绝") + " " + approval.tool,
            accessibilityHint: approval.highRisk ? macGatewayL("高风险操作，需在本机前台通过生物识别核对后才可批准") : nil
        ) { decide(false) }

        if !isLocalOnly {
            MacGatewayCapsuleButton(
                title: macGatewayL(approval.highRisk ? "验证并批准" : "批准"),
                accessibilityLabel: macGatewayL(approval.highRisk ? "验证并批准" : "批准") + " " + approval.tool
            ) { decide(true) }
        }
    }

    private func decide(_ allow: Bool) {
        Task {
            await store.decide(
                sessionKey: approval.sessionKey,
                toolCallId: approval.toolCallId,
                allow: allow,
                source: .foregroundApp,
                role: store.endpointRole
            )
        }
    }
}

func macGatewayL(_ key: String) -> String {
    IOSAppLocalization.string(key, defaultValue: key)
}

func macGatewayHealthLevelLabel(_ level: String) -> String {
    switch level {
    case "normal", "nominal": macGatewayL("正常")
    case "warning", "fair": macGatewayL("偏高")
    case "serious": macGatewayL("过高")
    default: macGatewayL("严重")
    }
}

struct MacGatewayActionRow: View {
    let title: String
    var busyTitle: String? = nil
    let color: Color
    let isBusy: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                if isBusy {
                    ProgressView().controlSize(.small).tint(color)
                    if let busyTitle {
                        Text(verbatim: busyTitle)
                            .font(.body.weight(.semibold))
                            .foregroundStyle(color)
                    }
                } else {
                    Text(verbatim: title)
                        .font(.body.weight(.semibold))
                        .foregroundStyle(color)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }
}

struct MacGatewayValueRow: View {
    let icon: String
    let title: String
    let value: String
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let layout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
            : AnyLayout(HStackLayout(spacing: 12))
        layout {
            HStack(spacing: 12) {
                MacGatewayIconPlate(icon: icon)
                Text(verbatim: title).font(.body).foregroundStyle(AmberTheme.foreground)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(verbatim: value).font(.subheadline).foregroundStyle(AmberTheme.muted)
                .multilineTextAlignment(dynamicTypeSize.isAccessibilitySize ? .leading : .trailing)
                .padding(.leading, dynamicTypeSize.isAccessibilitySize ? 40 : 0)
        }
        .frame(minHeight: 52)
        .padding(.horizontal, 14)
        .padding(.vertical, dynamicTypeSize.isAccessibilitySize ? 8 : 0)
        .accessibilityElement(children: .combine)
    }
}

struct MacGatewayNoticeFooter: View {
    let notice: MacGatewayStore.Notice?
    var fallback: String? = nil

    var body: some View {
        if let notice {
            MacGatewaySectionFooter(
                text: notice.text,
                color: notice.isError ? MacDelegationSemanticInk.warning : AmberTheme.muted
            )
        } else if let fallback {
            MacGatewaySectionFooter(text: fallback)
        }
    }
}

struct MacGatewayFingerprintCopyButton: View {
    let fingerprint: String
    @Environment(\.colorScheme) private var colorScheme
    @State private var copied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button {
            UIPasteboard.general.string = fingerprint
            copied = true
            resetTask?.cancel()
            resetTask = Task { @MainActor in
                try? await Task.sleep(for: .seconds(1.8))
                guard !Task.isCancelled else { return }
                copied = false
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.caption.weight(.semibold))
                Text(verbatim: copied ? macGatewayL("已复制") : macGatewayL("复制"))
                    .font(.subheadline.weight(.semibold))
            }
            .foregroundStyle(copied ? MacDelegationSemanticInk.success : AmberTheme.accent)
            .padding(.horizontal, 12)
            .frame(minHeight: 34)
            .background(
                copied
                    ? MacDelegationSemanticInk.success.opacity(colorScheme == .dark ? 0.18 : 0.11)
                    : AmberTheme.accentTint,
                in: Capsule()
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(Text(verbatim: copied ? macGatewayL("已复制证书指纹") : macGatewayL("复制证书指纹")))
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
        }
    }
}

struct MacGatewayPairingConfirmSection<BootstrapContent: View>: View {
    let sectionTitle: LocalizedStringKey
    let payload: MacGatewayPairingPayload
    let addressDetail: String
    let confirmTitle: String
    let confirmBusyTitle: String
    let buttonGroupTopPadding: CGFloat
    let isBusy: Bool
    let notice: MacGatewayStore.Notice?
    let onConfirm: () -> Void
    let onCancel: () -> Void
    @ViewBuilder let bootstrapContent: () -> BootstrapContent

    var body: some View {
        VStack(spacing: 0) {
            AmberSectionLabel(text: sectionTitle)
            AmberFormGroup {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 12) {
                        MacGatewayIconPlate(icon: "desktopcomputer")
                        VStack(alignment: .leading, spacing: 3) {
                            Text(verbatim: payload.name)
                                .font(.body.weight(.semibold))
                                .foregroundStyle(AmberTheme.foreground)
                                .fixedSize(horizontal: false, vertical: true)
                            Text(verbatim: addressDetail)
                                .font(.caption.monospaced())
                                .foregroundStyle(AmberTheme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                MacGatewayRowDivider()

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 12) {
                        MacGatewayIconPlate(icon: "checkmark.shield")
                        Text(verbatim: macGatewayL("TLS 证书指纹"))
                            .font(.body)
                            .foregroundStyle(AmberTheme.foreground)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        MacGatewayFingerprintCopyButton(fingerprint: payload.fp)
                    }
                    Text(verbatim: payload.fp)
                        .font(.footnote.monospaced())
                        .foregroundStyle(AmberTheme.foreground)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(AmberTheme.borderSoft, lineWidth: 0.5)
                        )
                        .accessibilityLabel(Text(verbatim: macGatewayL("完整证书指纹：") + payload.fp))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

                bootstrapContent()
            }
            MacGatewaySectionFooter(text: macGatewayL("请完整核对与 Mac 终端显示的 TLS 证书指纹一致后再确认配对。"))
            AmberFormGroup {
                MacGatewayActionRow(title: confirmTitle, busyTitle: confirmBusyTitle, color: AmberTheme.accent, isBusy: isBusy, action: onConfirm)
                Divider().overlay(AmberTheme.borderSoft)
                MacGatewayActionRow(title: macGatewayL("取消"), color: AmberTheme.muted, isBusy: false, action: onCancel)
                    .opacity(isBusy ? 0.45 : 1)
                    .disabled(isBusy)
            }
            .padding(.top, buttonGroupTopPadding)
            MacGatewayNoticeFooter(notice: notice)
        }
    }
}
