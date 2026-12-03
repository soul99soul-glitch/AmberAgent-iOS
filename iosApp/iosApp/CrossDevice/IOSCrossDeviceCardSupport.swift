import Foundation
import SwiftUI
import UIKit
@preconcurrency import Shared

// MARK: - Persisted `crossDeviceCard` Metadata in iOS UIMessage

enum ChatCrossDeviceCardMetadata {
    static let metadataKey = CrossDeviceCard.metadataKey

    private static func jsonStringElement(_ value: String) -> Kotlinx_serialization_jsonJsonElement {
        let encoded = String(decoding: (try? JSONEncoder().encode(value)) ?? Data("\"\(value)\"".utf8), as: UTF8.self)
        return Kotlinx_serialization_jsonJson.companion.parseToJsonElement(string: encoded)
    }

    static func makeMetadata(for card: CrossDeviceCard) -> [String: Kotlinx_serialization_jsonJsonElement] {
        guard let json = card.encodedJSONString() else { return [:] }
        return [metadataKey: jsonStringElement(json)]
    }

    static func makeMessage(for card: CrossDeviceCard, id: KotlinUuid = KotlinUuid.companion.random()) -> UIMessage {
        let now = chatNowLocalDateTime()
        let textPart = IosToolOutputJsonBridge.shared.textPart(
            text: card.agentReadableText(),
            metadata: makeMetadata(for: card)
        )
        return UIMessage(
            id: id,
            role: MessageRole.assistant,
            parts: [textPart],
            annotations: [],
            createdAt: now,
            finishedAt: now,
            modelId: nil,
            usage: nil,
            translation: nil
        )
    }

    static func card(for message: UIMessage) -> CrossDeviceCard? {
        for part in message.parts {
            guard let textPart = part as? UIMessagePart.Text,
                  let raw = IosToolOutputJsonBridge.shared.metadataString(part: textPart, key: metadataKey),
                  let decoded = CrossDeviceCard.decode(fromJSONString: raw) else {
                continue
            }
            return decoded
        }
        return nil
    }

    static func isCrossDeviceCard(_ message: UIMessage) -> Bool {
        card(for: message) != nil
    }
}

// MARK: - Stable Action Router for Cross-Device Cards in iOS Chat

@MainActor
final class IOSCrossDeviceCardActionRouter {
    static let shared = IOSCrossDeviceCardActionRouter()

    var onRefreshScreen: ((CrossDeviceCard) async -> Void)?
    var onLoadFile: ((CrossDeviceCard) async -> URL?)?
    var onOpenFile: ((CrossDeviceCard) -> Void)?
    var onSendFileToAgent: ((CrossDeviceCard) async -> Void)?
    var onResolveApproval: ((CrossDeviceCard, String) async -> Void)?
    var onContinueHandoff: ((CrossDeviceCard) async -> Void)?
}

// MARK: - Unified Interactive `crossDeviceCard` SwiftUI View (iOS)

struct IOSCrossDeviceCardView: View {
    let card: CrossDeviceCard

    @State private var isExpanded = false
    @State private var isBusy = false
    @State private var presentingFullScreenImage = false
    @State private var loadedScreenImage: UIImage?
    @State private var resultImages: [String: UIImage] = [:]

    private var baseAgentName: String {
        AgentSoulStore.shared.displayName
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: card.attributedAuthorName(baseName: baseAgentName))
                .font(.caption.weight(.semibold))
                .foregroundStyle(AmberTheme.muted)
                .padding(.leading, 4)

            VStack(alignment: .leading, spacing: 10) {
                headerRow
                cardBody
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(AmberTheme.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(AmberTheme.border.opacity(0.65), lineWidth: 0.75)
            )
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat.crossDeviceCard.\(card.kind.rawValue)")
        .task(id: card.payload.imageRef) {
            loadedScreenImage = card.payload.imageRef.flatMap { UIImage(contentsOfFile: $0) }
        }
        .sheet(isPresented: $presentingFullScreenImage) {
            if let image = loadedScreenImage {
                NavigationStack {
                    ZStack {
                        Color.black.ignoresSafeArea()
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFit()
                            .padding(12)
                    }
                    .navigationTitle(card.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { presentingFullScreenImage = false }
                        }
                    }
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: 8) {
            Image(systemName: kindSymbol)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AmberTheme.accent)
            Text(verbatim: card.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(2)
            Spacer(minLength: 4)
            statusBadge
        }
    }

    private var kindSymbol: String {
        switch card.kind {
        case .screen: return "display"
        case .result: return "checkmark.circle"
        case .file: return "doc.fill"
        case .approval: return "checkmark.shield"
        case .handoff: return "arrow.triangle.branch"
        }
    }

    private var statusBadge: some View {
        Text(verbatim: card.statusDisplayText)
            .font(.caption2.weight(.medium))
            .foregroundStyle(statusColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(statusColor.opacity(0.12), in: Capsule())
    }

    private var statusColor: Color {
        switch card.status {
        case .done: return .green
        case .running, .pending: return AmberTheme.accent
        case .failed: return .red
        case .expired: return AmberTheme.muted
        }
    }



    @ViewBuilder
    private var cardBody: some View {
        switch card.kind {
        case .screen:
            screenBody
        case .result:
            resultBody
        case .file:
            fileBody
        case .approval:
            approvalBody
        case .handoff:
            handoffBody
        }
    }

    @ViewBuilder
    private var screenBody: some View {
        if let image = loadedScreenImage {
            Button {
                presentingFullScreenImage = true
            } label: {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            .buttonStyle(.plain)
        } else {
            Text(verbatim: "屏幕画面已保存")
                .font(.footnote)
                .foregroundStyle(AmberTheme.muted)
        }
        HStack(spacing: 10) {
            if loadedScreenImage != nil {
                Button("查看大图") { presentingFullScreenImage = true }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            if MacGatewayStore.shared.cloudFeatureAvailability.screenPeekSupported {
                Button("再看一次") {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await IOSCrossDeviceCardActionRouter.shared.onRefreshScreen?(card)
                        isBusy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
            }
        }
    }

    @ViewBuilder
    private var resultBody: some View {
        let summary = card.payload.summary?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let detail = card.payload.detailText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasMoreDetail = !detail.isEmpty && detail != summary
        if !summary.isEmpty && !isExpanded {
            Text(verbatim: summary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(3)
        } else if !detail.isEmpty {
            Text(verbatim: detail)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground)
                .textSelection(.enabled)
        }
        if let attachments = card.payload.attachments, !attachments.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(attachments) { item in
                    if let preview = resultImages[item.id] {
                        Image(uiImage: preview).resizable().scaledToFit().frame(maxHeight: 180)
                    }
                    Button {
                        IOSCrossDeviceCardActionRouter.shared.onOpenFile?(card.fileCard(for: item))
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: item.mimeType.hasPrefix("image/") ? "photo" : "doc")
                                .font(.caption)
                                .foregroundStyle(AmberTheme.accent)
                            Text(verbatim: item.name)
                                .font(.caption)
                                .foregroundStyle(AmberTheme.foreground)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if let size = item.sizeBytes, size > 0 {
                                Text(verbatim: CrossDeviceCard.formatByteSize(size))
                                    .font(.caption2)
                                    .foregroundStyle(AmberTheme.muted)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(AmberTheme.surfaceElevated, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .task(id: item.id) {
                        guard item.mimeType.hasPrefix("image/"), resultImages[item.id] == nil,
                              let url = await IOSCrossDeviceCardActionRouter.shared.onLoadFile?(card.fileCard(for: item)) else { return }
                        resultImages[item.id] = UIImage(contentsOfFile: url.path)
                    }
                }
            }
        }
        if hasMoreDetail {
            Button(isExpanded ? "收起全文" : "展开全文") {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isExpanded.toggle()
                }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(AmberTheme.accent)
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private var fileBody: some View {
        let name = card.payload.name ?? card.title
        let mime = card.payload.mimeType ?? ""
        let sizeText = card.payload.sizeBytes.map(CrossDeviceCard.formatByteSize) ?? ""
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: name)
                .font(.footnote.weight(.medium))
                .foregroundStyle(AmberTheme.foreground)
            if !sizeText.isEmpty || !mime.isEmpty {
                Text(verbatim: [sizeText, mime].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(AmberTheme.muted)
            }
        }
        HStack(spacing: 10) {
            Button("打开") {
                IOSCrossDeviceCardActionRouter.shared.onOpenFile?(card)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("交给 Agent 处理") {
                guard !isBusy else { return }
                isBusy = true
                Task {
                    await IOSCrossDeviceCardActionRouter.shared.onSendFileToAgent?(card)
                    isBusy = false
                }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(isBusy)
        }
    }

    @ViewBuilder
    private var approvalBody: some View {
        if let summary = card.payload.actionSummary, !summary.isEmpty {
            Text(verbatim: summary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground)
                .fixedSize(horizontal: false, vertical: true)
        }
        if card.status == .pending, (card.payload.expiresAt ?? .max) > Int64(Date().timeIntervalSince1970 * 1_000) {
            if card.payload.requiresLocalApproval == true {
                Label("请到 Mac 上处理", systemImage: "laptopcomputer")
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(.orange)
            } else {
                HStack(spacing: 10) {
                    Button("批准") {
                        guard !isBusy else { return }
                        isBusy = true
                        Task {
                            await IOSCrossDeviceCardActionRouter.shared.onResolveApproval?(card, "approve")
                            isBusy = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)

                    Button("拒绝", role: .destructive) {
                        guard !isBusy else { return }
                        isBusy = true
                        Task {
                            await IOSCrossDeviceCardActionRouter.shared.onResolveApproval?(card, "deny")
                            isBusy = false
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
        }
    }

    @ViewBuilder
    private var handoffBody: some View {
        let isIncoming = card.payload.direction == "in"
        if let summary = card.payload.summary, !summary.isEmpty {
            Text(verbatim: summary)
                .font(.footnote)
                .foregroundStyle(AmberTheme.foreground)
                .lineLimit(4)
        }
        if isIncoming && card.status == .pending
            && (card.createdAt + 900_000) > Int64(Date().timeIntervalSince1970 * 1_000) {
            HStack(spacing: 10) {
                if let count = card.payload.messageCount, count > 0 {
                    Text(verbatim: "已附带 \(count) 条近期对话")
                        .font(.caption)
                        .foregroundStyle(AmberTheme.muted)
                }
                Spacer(minLength: 4)
                Button("继续") {
                    guard !isBusy else { return }
                    isBusy = true
                    Task {
                        await IOSCrossDeviceCardActionRouter.shared.onContinueHandoff?(card)
                        isBusy = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isBusy)
            }
        } else if !isIncoming {
            Text(verbatim: "已交给 \(card.sourceDeviceName)")
                .font(.caption.weight(.medium))
                .foregroundStyle(AmberTheme.muted)
        }
    }
}
