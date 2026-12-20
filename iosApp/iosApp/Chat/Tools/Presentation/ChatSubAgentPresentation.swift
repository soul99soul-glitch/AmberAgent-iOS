import SwiftUI
import UIKit
import Shared

struct ChatSubAgentResolvedIdentity: Equatable, Sendable {
    let displayName: String
    let avatarIdentity: String
    /// Original identifier retained separately from the user-facing name.
    let debugIdentifier: String?
}

/// Unified display-name priority for all subagent presentation surfaces:
/// 1) Explicit Dragon-Quest RPG nickname (e.g. "魔王", "勇者", "史莱姆") -> 100% sprite-name match.
/// 2) Explicit meaningful Chinese role name (e.g. "来源核查", "探索者") -> kept with random sprite.
/// 3) English/slug `agentPath` (e.g. `explorer_2`, `research_3`) or empty/generic -> mapped to the
///    instance's randomly assigned DQ sprite name, stripping trailing numbers and demoting raw English
///    identifiers to `debugIdentifier`.
enum ChatSubAgentNaming {
    private static let genericNames: Set<String> = [
        "子代理", "主代理", "助手", "帮手", "小帮手", "代理", "任务",
        "subagent", "agent", "assistant", "worker", "helper"
    ]

    static func resolve(
        nickname: String? = nil,
        roleName: String? = nil,
        rawIdentifier: String? = nil,
        fallbackIdentity: String
    ) -> ChatSubAgentResolvedIdentity {
        let trimmedIdentity = fallbackIdentity.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawToken = firstNonEmpty([
            extractedPathTail(rawIdentifier),
            extractedPathTail(roleName),
            extractedPathTail(nickname)
        ])

        // ① Explicit Dragon-Quest RPG nickname (figure & name 100% aligned).
        for candidate in [nickname, roleName, rawIdentifier] {
            guard let candidate,
                  let index = ChatSubAgentPixelSpriteLibrary.spriteIndex(forName: candidate) else {
                continue
            }
            let dqName = ChatSubAgentPixelSpriteLibrary.spriteNames[index]
            let alignedIdentity: String
            if !trimmedIdentity.isEmpty,
               ChatSubAgentPixelSpriteLibrary.spriteIndex(for: trimmedIdentity) == index {
                alignedIdentity = trimmedIdentity
            } else if !trimmedIdentity.isEmpty {
                alignedIdentity = "dq:\(dqName)|\(trimmedIdentity)"
            } else {
                alignedIdentity = "dq:\(dqName)"
            }
            return ChatSubAgentResolvedIdentity(
                displayName: dqName,
                avatarIdentity: alignedIdentity,
                debugIdentifier: diagnosticIdentifier(rawToken: rawToken, excluding: dqName)
            )
        }

        // ② Explicit meaningful Chinese role name (keeps random sprite freedom).
        for candidate in [nickname, roleName] {
            guard let candidate else { continue }
            let cleaned = ChatSubAgentPixelSpriteLibrary.cleanFallbackDisplayName(candidate)
            if isMeaningfulChineseName(cleaned) {
                let effectiveIdentity = trimmedIdentity.isEmpty ? "dynamic:\(cleaned)" : trimmedIdentity
                return ChatSubAgentResolvedIdentity(
                    displayName: cleaned,
                    avatarIdentity: effectiveIdentity,
                    debugIdentifier: diagnosticIdentifier(rawToken: rawToken, excluding: cleaned)
                )
            }
        }

        // ③ English/slug `agentPath` or generic/empty -> random DQ sprite name matching its avatar.
        let effectiveIdentity: String
        if !trimmedIdentity.isEmpty {
            effectiveIdentity = trimmedIdentity
        } else if let rawToken, !rawToken.isEmpty {
            effectiveIdentity = "dynamic:\(rawToken.lowercased())"
        } else {
            effectiveIdentity = "dynamic:subagent"
        }
        let dqName = ChatSubAgentPixelSpriteLibrary.spriteName(for: effectiveIdentity)
        return ChatSubAgentResolvedIdentity(
            displayName: dqName,
            avatarIdentity: effectiveIdentity,
            debugIdentifier: diagnosticIdentifier(rawToken: rawToken, excluding: dqName)
        )
    }

    static func isMeaningfulChineseName(_ candidate: String) -> Bool {
        let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        guard !genericNames.contains(trimmed.lowercased()) else { return false }
        return trimmed.unicodeScalars.contains { scalar in
            (0x4E00...0x9FFF).contains(scalar.value)
                || (0x3400...0x4DBF).contains(scalar.value)
                || (0xF900...0xFAFF).contains(scalar.value)
        }
    }

    private static func extractedPathTail(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let tail = trimmed
            .split(whereSeparator: { $0 == "/" || $0 == "\\" })
            .last
            .map(String.init) ?? trimmed
        let cleaned = tail
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "@"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    private static func firstNonEmpty(_ values: [String?]) -> String? {
        values.compactMap { $0 }.first { !$0.isEmpty }
    }

    private static func diagnosticIdentifier(rawToken: String?, excluding displayName: String) -> String? {
        guard let rawToken, !rawToken.isEmpty else { return nil }
        let lower = rawToken.lowercased()
        if rawToken == displayName || genericNames.contains(lower) {
            return nil
        }
        return rawToken
    }
}

/// The compact identity/status projection used by a subagent capsule.
///
/// The model output is deliberately kept out of the row. A dispatch can return
/// a long report and that report must never become a continuously remeasured
/// label in the chat timeline. The capsule only gets a bounded role name,
/// status, and one short work hint; the detail sheet remains the place for the
/// full objective and report.
struct ChatSubAgentCapsulePresentation: Equatable {
    let identity: String
    let displayName: String
    let rawIdentifier: String?
    let status: String
    let workSummary: String?
    /// The child conversation that owns this orchestration request. This is
    /// intentionally kept separate from the display identity so a dynamic
    /// name can be changed without losing the durable run lookup key.
    let threadID: String?
    /// Only successful spawn/followup receipts may be reconciled with a child
    /// run. A failed request can still contain a target id, but its old child
    /// status must never repaint the failed tool capsule as completed.
    let hasAcceptedReceipt: Bool

    init(
        identity: String,
        displayName: String,
        status: String,
        workSummary: String?,
        threadID: String?,
        hasAcceptedReceipt: Bool,
        rawIdentifier: String? = nil,
        nickname: String? = nil
    ) {
        let resolved = ChatSubAgentNaming.resolve(
            nickname: nickname,
            roleName: displayName,
            rawIdentifier: rawIdentifier ?? displayName,
            fallbackIdentity: identity
        )
        self.identity = resolved.avatarIdentity
        self.displayName = resolved.displayName
        self.rawIdentifier = resolved.debugIdentifier
        self.status = status
        self.workSummary = workSummary
        self.threadID = threadID
        self.hasAcceptedReceipt = hasAcceptedReceipt
    }

    var statusLine: String {
        guard let workSummary, !workSummary.isEmpty else { return status }
        return "\(status) · \(workSummary)"
    }
}

/// Runtime-only projection for orchestration capsules. The tool receipt says
/// that a request was accepted; this value says what the child run actually
/// did. It is intentionally not persisted back into the historical tool part.
enum ChatSubAgentRunVisualState: Equatable {
    case queued
    case running
    case completed
    case failed
    case cancelled
    case unknown

    init?(rawStatus: String?) {
        guard let rawStatus else { return nil }
        let normalized = rawStatus
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        guard !normalized.isEmpty, normalized != "none" else { return nil }
        switch normalized {
        case "created", "queued", "pending", "waiting", "waiting_user", "waiting_external",
             "awaiting_permission", "recovery_pending", "resumable":
            self = .queued
        case "started", "running":
            self = .running
        case "completed", "complete", "done":
            self = .completed
        case "failed", "failure", "error":
            self = .failed
        case "cancelled", "canceled", "interrupted":
            self = .cancelled
        case "outcome_unknown", "unknown":
            self = .unknown
        default:
            self = .unknown
        }
    }

    var stepState: ChatToolStepState {
        switch self {
        case .queued, .completed:
            .done
        case .unknown:
            // The child may have produced an irreversible side effect before
            // the app lost its outcome. Reuse the existing exclamation slot
            // so this cannot be mistaken for a successful green dot.
            .failed
        case .running:
            .active
        case .failed:
            .failed
        case .cancelled:
            .cancelled
        }
    }

    /// A dot is reserved for an accepted request whose work is still queued.
    /// An unknown outcome uses the exclamation slot instead of looking healthy.
    var usesPendingIndicator: Bool {
        switch self {
        case .queued:
            true
        case .running, .completed, .failed, .cancelled, .unknown:
            false
        }
    }

    var accessibilityTitle: String {
        switch self {
        case .queued:
            IOSAppLocalization.string("已排队", defaultValue: "已排队")
        case .running:
            IOSAppLocalization.string("进行中", defaultValue: "进行中")
        case .completed:
            IOSAppLocalization.string("已完成", defaultValue: "已完成")
        case .failed:
            IOSAppLocalization.string("执行失败", defaultValue: "执行失败")
        case .cancelled:
            IOSAppLocalization.string("已取消", defaultValue: "已取消")
        case .unknown:
            IOSAppLocalization.string("状态未知", defaultValue: "状态未知")
        }
    }
}

struct ChatSubAgentPixelAvatar: View {
    let identity: String
    var size: CGFloat = 20
    /// While a child run is active the sprite loops its 4-step pixel cycle
    /// (stand → crouch → hop …); queued and terminal states stay on the base
    /// frame so motion itself signals "working".
    var isRunning: Bool = false

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.amberIsUnderlyingSheetPresented) private var isUnderlyingSheetPresented

    private var shouldAnimate: Bool {
        isRunning && !reduceMotion && scenePhase == .active && !isUnderlyingSheetPresented
    }

    var body: some View {
        Group {
            if shouldAnimate {
                TimelineView(.periodic(from: .now, by: frameInterval)) { context in
                    sprite(step: step(at: context.date))
                }
            } else {
                sprite(step: 0)
            }
        }
        // Frame swaps change pixel content only; the fixed frame keeps the
        // surrounding row layout perfectly still.
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private var frameInterval: TimeInterval {
        ChatSubAgentPixelSpriteLibrary.frameInterval(for: identity)
    }

    private func step(at date: Date) -> Int {
        let tick = Int(date.timeIntervalSinceReferenceDate / frameInterval)
        let phase = ChatSubAgentPixelSpriteLibrary.animationPhase(for: identity)
        return (tick + phase) % ChatSubAgentPixelSpriteLibrary.animationStepCount
    }

    @ViewBuilder
    private func sprite(step: Int) -> some View {
        let spriteIndex = ChatSubAgentPixelSpriteLibrary.spriteIndex(for: identity)
        ZStack {
            RoundedRectangle(cornerRadius: max(4, size * 0.24), style: .continuous)
                .fill(ChatSubAgentPixelSpriteLibrary.background(for: identity))
            ForEach(ChatSubAgentPixelSpriteLibrary.animatedLayers(forSprite: spriteIndex, identity: identity, step: step)) { layer in
                layer.fill(layer.color)
            }
            .padding(size * 0.10)
        }
    }
}

