import Foundation

/// The slot survives the provisional -> kernel run ID transition. No transport or phone
/// resources belong to the binding.
@MainActor
struct VoicePhoneBinding {
    let callID: String
    let callGeneration: Int
    let conversationID: String
    let delegationItemID: String?
    let slotID: String
    weak var slot: ChatAsyncTaskSlot?

    func runID(call: String?, generation: Int, conversation: String?, owner: String?) -> String? {
        guard callID == call, callGeneration == generation, let conversation,
              conversationID.caseInsensitiveCompare(conversation) == .orderedSame,
              let slot, slot.slotId == slotID, slot.runId == owner else { return nil }
        return slot.runId
    }
}

enum VoicePhoneCommand: Equatable {
    case pause, takeover, cancel, resume, change(String)

    static func parse(_ text: String, final: Bool) -> Self? {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
        switch words {
        case "停", "停下", "先停下", "等会儿", "先等等", "别再点了", "停一下", "先停一下", "打住", "别动", "先停", "停止", "别点了", "先别动", "等等", "等一下", "暂停": return .pause
        default: break
        }
        guard final, !words.isEmpty else { return nil }
        let question = text.contains("?") || text.contains("？") || words.hasSuffix("吗")
        if question && ["继续", "你继续", "取消", "算了", "我来", "你接着来", "接着来"].contains(where: words.hasPrefix) { return nil }
        switch words {
        case "我来", "我来操作", "我自己弄", "我自己来": return .takeover
        case "算了", "取消", "取消任务", "取消操作", "不用弄了", "不用了", "停止任务": return .cancel
        case "继续", "接着来", "你继续", "你接着来", "继续操作": return .resume
        default:
            guard words != "你继续说", !VoiceBargeInPolicy.isLightweightBackchannel(words),
                  !VoiceActiveDelegationRouter.isProgressQuestion(words) else { return nil }
            if VoiceActiveDelegationRouter.route(utterance: text) == .cancel { return .cancel }
            return .change(words)
        }
    }
}
