package app.amber.cloud.proactive

import app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.DialogueEventStore
import app.amber.cloud.orchestration.DialogueReactionTarget
import app.amber.cloud.orchestration.MESSAGE_REACTION_WHITELIST

/**
 * Agent 轮末克制气泡表情生成器（§5.2 / M3）：
 * - 仅在成功结束的云端文字轮次后生成独立 `message_reaction` 事件，严禁对流式首包做标签剥离；
 * - 不额外调模型：仅用明确简短社交规则，或复用已有主模型抽取恰巧返回的可选 `reaction`；
 * - 严格门控：开关、单主人单锚点、无派单/无未完成工具/非错误停止、排除严肃/敏感/坏消息/否定/讽刺/上一句故障、
 *   晚到且用户已另起话题舍弃、最近 5 条主人消息最多 1 次、不连续复用同一表情、确定性事件 ID 防重。
 * - Agent 自己贴的表情绝不计入主动消息正/负反馈。
 */
class CloudAgentReactionService(
    private val dialogueStore: DialogueEventStore,
    private val restraintGate: ProactiveRestraintGate,
    private val clockMs: () -> Long = System::currentTimeMillis,
) {
    data class TurnReactionContext(
        val turnId: String,
        val ownerId: String,
        val conversationId: String,
        val originLedgerId: String = DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
        val anchorEventId: String,
        val userText: String,
        val assistantText: String,
        val isSingleOwnerAnchor: Boolean = true,
        val hasDispatchedWork: Boolean = false,
        val hasActiveToolsOrWorkItems: Boolean = false,
        val isErrorOrStopped: Boolean = false,
        val containsPrivateDeviceData: Boolean = false,
        val extractedReaction: String? = null,
    )

    fun evaluateCompletedTurn(ctx: TurnReactionContext): DialogueEvent? {
        val nowMs = clockMs()
        if (!restraintGate.statusSnapshot(nowMs).autoReactionsEnabled) return null
        if (!ctx.isSingleOwnerAnchor) return null
        if (ctx.hasDispatchedWork || ctx.hasActiveToolsOrWorkItems || ctx.isErrorOrStopped) return null
        if (ctx.containsPrivateDeviceData) return null

        val cleanConv = ctx.conversationId.trim()
        val cleanAnchor = ctx.anchorEventId.trim()
        val cleanUser = ctx.userText.trim()
        val cleanAssistant = ctx.assistantText.trim()
        if (cleanConv.isEmpty() || cleanAnchor.isEmpty() || cleanUser.isEmpty() || cleanAssistant.isEmpty()) return null

        val anchorEvent = dialogueStore.findEvent(cleanAnchor) ?: return null
        if (anchorEvent.seq <= 0L) return null

        // 晚到且用户已另起话题则舍弃
        val latestUser = dialogueStore.latestOwnerUserEvent(cleanConv)
        if (latestUser != null && latestUser.seq > anchorEvent.seq) return null

        // 排除代码/Markdown 协议示例、严肃/敏感/坏消息/否定/讽刺语境
        if (shouldExcludeContext(cleanUser, cleanAssistant)) return null

        // 排除上一句为故障/坏消息
        val previousEvent = dialogueStore.previousTextEventBefore(cleanConv, anchorEvent.seq)
        if (previousEvent != null && containsFaultOrBadNews(previousEvent.text)) return null

        // 最近 5 条主人消息最多贴 1 次
        if (dialogueStore.hasAgentReactionInRecentOwnerMessages(cleanConv, RECENT_OWNER_MESSAGE_WINDOW)) {
            return null
        }

        val lastEmoji = dialogueStore.latestAgentReactionEmoji(cleanConv)
        val candidate = chooseCandidateEmoji(
            userText = cleanUser,
            extractedReaction = ctx.extractedReaction,
            lastEmoji = lastEmoji,
        ) ?: return null

        val targetLedger = ctx.originLedgerId.trim().ifEmpty {
            anchorEvent.originLedgerId?.trim()?.takeIf { it.isNotEmpty() }
                ?: anchorEvent.ledgerId?.trim()?.takeIf { it.isNotEmpty() }
                ?: DEFAULT_CLOUD_ORIGIN_LEDGER_ID
        }
        return dialogueStore.appendDeterministicAgentReaction(
            turnId = ctx.turnId,
            target = DialogueReactionTarget(
                conversationId = cleanConv,
                originLedgerId = targetLedger,
                eventId = cleanAnchor,
            ),
            emoji = candidate,
            nowEpochMs = nowMs,
        )
    }

    internal fun chooseCandidateEmoji(
        userText: String,
        extractedReaction: String?,
        lastEmoji: String?,
    ): String? {
        val validExtracted = extractedReaction?.trim()?.takeIf { it in MESSAGE_REACTION_WHITELIST }
        if (validExtracted != null) {
            // 禁止连续复用同一表情：模型抽取命中上一次相同表情时直接弃权，不乱换语义
            return if (validExtracted == lastEmoji) null else validExtracted
        }
        val ranked = matchBriefSocialRule(userText)
        if (ranked.isEmpty()) return null
        return ranked.firstOrNull { it in MESSAGE_REACTION_WHITELIST && it != lastEmoji }
    }

    internal fun shouldExcludeContext(userText: String, assistantText: String): Boolean {
        if (containsControlTagOrCodeSample(userText) || containsControlTagOrCodeSample(assistantText)) return true
        if (containsNegationOrSarcasm(userText)) return true
        if (containsFaultOrBadNews(userText) || containsFaultOrBadNews(assistantText)) return true
        if (containsSeriousOrSensitiveContext(userText) || containsSeriousOrSensitiveContext(assistantText)) return true
        return false
    }

    internal fun matchBriefSocialRule(userText: String): List<String> {
        val trimmed = userText.trim()
        if (trimmed.isEmpty() || trimmed.length > MAX_BRIEF_SOCIAL_LENGTH) return emptyList()
        if (trimmed.contains('\n')) return emptyList()
        if (trimmed.contains('?') || trimmed.contains('？')) return emptyList()

        val lowered = trimmed.lowercase()
        val compact = lowered.replace(PUNCTUATION_REGEX, "")
        if (compact.isEmpty()) return emptyList()

        // 1. 明确庆祝/里程碑
        if (CELEBRATION_PATTERNS.any { it.containsMatchIn(lowered) }) {
            return listOf("🎉", "👍")
        }
        // 2. 明确暖心/夸赞
        if (WARM_PATTERNS.any { it.containsMatchIn(lowered) }) {
            return listOf("❤️", "🫶")
        }
        // 3. 明确感谢/搞定致谢
        if (GRATITUDE_PATTERNS.any { it.containsMatchIn(lowered) }) {
            return listOf("🫶", "👍")
        }
        // 4. 明确简短正面确认
        if (COMPLETION_ACK_EXACT.any { compact == it } || COMPLETION_ACK_PATTERNS.any { it.containsMatchIn(lowered) }) {
            return listOf("👍", "🫶")
        }
        return emptyList()
    }

    private fun containsControlTagOrCodeSample(text: String): Boolean {
        val lowered = text.lowercase()
        return lowered.contains("<<react:") || text.contains("```") || text.contains('`')
    }

    private fun containsNegationOrSarcasm(text: String): Boolean {
        val lowered = text.lowercase()
        return NEGATION_OR_SARCASM_TERMS.any { lowered.contains(it) }
    }

    internal fun containsFaultOrBadNews(text: String): Boolean {
        val lowered = text.lowercase()
        return FAULT_OR_BAD_NEWS_TERMS.any { lowered.contains(it) }
    }

    private fun containsSeriousOrSensitiveContext(text: String): Boolean {
        val lowered = text.lowercase()
        return SERIOUS_OR_SENSITIVE_TERMS.any { lowered.contains(it) }
    }

    companion object {
        const val RECENT_OWNER_MESSAGE_WINDOW: Int = 5
        private const val MAX_BRIEF_SOCIAL_LENGTH: Int = 42

        private val PUNCTUATION_REGEX = Regex("[！!。.~～,，、；;：:\"'（）()\\s]+")

        private val GRATITUDE_PATTERNS = listOf(
            Regex("(搞定|解决|好了|通了|可以|收到|明白|清楚)了?[，,\\s]*(谢谢|多谢|感谢|辛苦了)"),
            Regex("^(非常|太)?(谢谢|多谢|感谢|辛苦了)(你|啦|咯|哈)?[！!。.~～\\s]*$"),
            Regex("\\b(thanks|thank you|thx|tysm|appreciate it|got it,? thanks|works now,? thanks)\\b"),
        )

        private val CELEBRATION_PATTERNS = listOf(
            Regex("(上线|发布|部署|合并|过审|通过|录取|签约|拿到了?\\s*offer|中奖|赢了)(成功|啦|了)[！!。.~～\\s]*$"),
            Regex("^(太棒了|太好了|搞定啦|终于搞定了|成功啦|we did it|shipped|nailed it)[！!。.~～\\s]*$"),
        )

        private val WARM_PATTERNS = listOf(
            Regex("(你真靠谱|真贴心|太暖心了|爱你|超棒的你|you('?re| are) awesome|love this)"),
        )

        private val COMPLETION_ACK_EXACT = setOf(
            "搞定了", "解决了", "完美", "太赞了", "收到没问题", "好的没问题", "可以了", "done", "awesome", "perfect",
        )

        private val COMPLETION_ACK_PATTERNS = listOf(
            Regex("^(搞定了|解决了|完美|太赞了|好的[，,\\s]*没问题|收到[，,\\s]*没问题|done[，,\\s]*(looks great|thanks)?)[！!。.~～\\s]*$"),
        )

        private val NEGATION_OR_SARCASM_TERMS = listOf(
            "才怪", "呵呵", "呵，", "呵,", "算了吧", "不用了算了", "没搞定", "还没搞定", "没解决", "还没解决",
            "还是不行", "不管用", "没用", "根本不行", "真棒啊但是", "谢谢你啊但是", "谢了不过", "讽刺", "阴阳",
            "搞砸", "越帮越忙", "/s", "yeah right", "thanks for nothing", "sure thing", "not working",
            "still broken", "didn't work", "did not work", "doesn't work", "does not work", "great job breaking",
        )

        private val FAULT_OR_BAD_NEWS_TERMS = listOf(
            "故障", "报错", "崩溃", "失败", "挂了", "宕机", "异常", "坏消息", "事故", "超时", "中断", "丢失",
            "亏了", "糟糕", "无语", "烂透", "抱歉", "遗憾", "无法", "出错", "回滚", "告警", "oom",
            "error", "failed", "failure", "crash", "crashed", "outage", "broken", "incident", "timeout",
            "sorry", "bad news", "disaster", "terrible", "awful", "500", "502", "503",
        )

        private val SERIOUS_OR_SENSITIVE_TERMS = listOf(
            "生病", "住院", "去世", "葬礼", "急救", "医院", "难过", "伤心", "焦虑", "崩溃", "抑郁", "自杀",
            "裁员", "破产", "报警", "起诉", "律师", "离婚", "分手", "密码", "验证码", "泄露", "银行卡", "身份证",
            "died", "death", "funeral", "hospital", "depressed", "suicide", "laid off", "bankrupt", "lawsuit",
            "password", "secret", "otp",
        )
    }
}
