package app.amber.cloud.runtime

import app.amber.cloud.orchestration.promptContext

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.ChannelIngress
import app.amber.cloud.channel.ConversationScope
import app.amber.cloud.channel.InboundMessage
import app.amber.cloud.channel.OutboundMessage
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.channel.SenderRole
import app.amber.cloud.channel.resolveConversationId
import app.amber.cloud.orchestration.imMessageIdentity
import app.amber.cloud.orchestration.ModelRouterBrain
import app.amber.cloud.orchestration.RouterTurnInput
import app.amber.cloud.orchestration.routerBatchContext
import app.amber.cloud.proactive.ProactiveFeedbackAction
import app.amber.cloud.proactive.ProactiveFilePersistence
import app.amber.cloud.security.CredentialRedactor
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MemoryScope
import app.amber.core.model.toMessageNode
import app.amber.core.settings.PromptRendererVersion
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.time.Clock
import kotlin.uuid.Uuid
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.JsonConversationStorage
import java.io.File
import java.util.UUID

/** Channel entry point: persist input, acknowledge once, and let the Router run in the background. */
internal class CloudRouterIngress(private val kernel: CloudAgentKernel) : ChannelIngress by kernel {
    private val conversationMutex = Mutex()
    private val privateProjections = JsonConversationStorage(ConversationFile(
        File(kernel.dataDir, "private-dialogue-projections").also(ProactiveFilePersistence::ensureOwnerOnlyDir).absolutePath
    ))

    companion object {
        private val PROACTIVE_CALLBACK_REGEX = Regex("^pa:(act|snooze|mute):([A-Za-z0-9_-]{1,48})$")
        private const val EXPIRED_CARD_REPLY = "该卡片已过期，请在 App 中处理"
    }

    override suspend fun handleInbound(message: InboundMessage): OutboundMessage {
        val rawCallback = message.callbackData?.trim()?.takeIf { it.isNotEmpty() }
        val effectiveMessage = if (rawCallback != null) {
            when (val handled = interceptProactiveCallback(message, rawCallback)) {
                is ProactiveCallbackDisposition.Handled -> return handled.reply
                is ProactiveCallbackDisposition.ReenterAsOwnerMessage -> handled.rewrittenMessage
                ProactiveCallbackDisposition.PassThrough -> message
            }
        } else {
            message
        }
        return processNormalInbound(effectiveMessage)
    }

    private sealed interface ProactiveCallbackDisposition {
        data class Handled(val reply: OutboundMessage) : ProactiveCallbackDisposition
        data class ReenterAsOwnerMessage(val rewrittenMessage: InboundMessage) : ProactiveCallbackDisposition
        data object PassThrough : ProactiveCallbackDisposition
    }

    private fun interceptProactiveCallback(
        message: InboundMessage,
        rawCallback: String,
    ): ProactiveCallbackDisposition {
        val isOwnerDirect = message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER

        if (rawCallback.startsWith("proactive:")) {
            val replyText = if (isOwnerDirect) EXPIRED_CARD_REPLY else ""
            return ProactiveCallbackDisposition.Handled(response(message, replyText))
        }

        if (!rawCallback.startsWith("pa:")) {
            return ProactiveCallbackDisposition.PassThrough
        }

        if (!isOwnerDirect) {
            return ProactiveCallbackDisposition.Handled(response(message, ""))
        }

        val match = PROACTIVE_CALLBACK_REGEX.matchEntire(rawCallback)
            ?: return ProactiveCallbackDisposition.Handled(response(message, EXPIRED_CARD_REPLY))

        val verb = match.groupValues[1]
        val signalId = match.groupValues[2]
        val event = kernel.orchestrationStore.dialogue.findEvent("proactive:$signalId")
        if (event == null || event.privateAudienceOnly) {
            return ProactiveCallbackDisposition.Handled(response(message, EXPIRED_CARD_REPLY))
        }

        return when (verb) {
            "snooze" -> {
                val res = try {
                    kernel.applyProactiveFeedback(
                        signalId = signalId,
                        action = ProactiveFeedbackAction.SNOOZE,
                        snoozeMinutes = 60,
                    )
                } catch (e: IllegalArgumentException) {
                    return ProactiveCallbackDisposition.Handled(response(message, e.message ?: "暂时无法安排提醒"))
                }
                val replyText = when (res) {
                    CloudAgentKernel.ProactiveFeedbackResult.SignalNotFound -> EXPIRED_CARD_REPLY
                    is CloudAgentKernel.ProactiveFeedbackResult.Applied ->
                        if (res.applied) "好的，1 小时后再提醒你。" else "这张卡片的延后操作已处理。"
                }
                ProactiveCallbackDisposition.Handled(response(message, replyText))
            }
            "mute" -> {
                val res = kernel.applyProactiveFeedback(
                    signalId = signalId,
                    action = ProactiveFeedbackAction.MUTE_TOPIC,
                    muteHours = 168,
                )
                val replyText = when (res) {
                    CloudAgentKernel.ProactiveFeedbackResult.SignalNotFound -> EXPIRED_CARD_REPLY
                    is CloudAgentKernel.ProactiveFeedbackResult.Applied ->
                        if (res.applied) "好的，已静音该类话题 7 天，可在主动中心恢复。" else "该类话题已处于静音状态。"
                }
                ProactiveCallbackDisposition.Handled(response(message, replyText))
            }
            "act" -> {
                kernel.applyProactiveFeedback(
                    signalId = signalId,
                    action = ProactiveFeedbackAction.REPLIED,
                )
                val actPrompt = kernel.buildProactiveActPrompt(event)
                ProactiveCallbackDisposition.ReenterAsOwnerMessage(
                    message.copy(text = actPrompt, callbackData = null)
                )
            }
            else -> ProactiveCallbackDisposition.Handled(response(message, EXPIRED_CARD_REPLY))
        }
    }

    private suspend fun processNormalInbound(message: InboundMessage): OutboundMessage {
        val conversationId = resolveConversationId(message)
        if (message.scope == ConversationScope.GROUP && message.senderRole == SenderRole.GUEST) {
            return response(message, "当前群聊仅响应已绑定的主人或授权协作者。")
        }
        kernel.interruptWaitingRunsForConversation(conversationId)
        val nativeId = message.metadata["native_event_id"]
        val privateReference = message.channel == app.amber.cloud.channel.ChannelKind.APP &&
            nativeId != null && kernel.orchestrationStore.dialogue.findEvent(nativeId)?.privateAudienceOnly == true
        if (!privateReference) conversationMutex.withLock {
            val conversation = kernel.conversationStorage.loadConversation(conversationId)
                ?: Conversation(
                    id = conversationId, assistantId = DEFAULT_ASSISTANT_ID,
                    title = if (conversationId == PRIMARY_CONVERSATION_ID) "主时间线" else "会话-${message.chatId}",
                    messageNodes = emptyList(),
                )
            if (message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER) {
                kernel.ownerBinding.bindOwnerDirectly(message.channel.wireName, message.senderId, message.chatId)
            }
            val userMessage = UIMessage.user(CredentialRedactor.redact(message.text)).let {
                val explicitId = message.metadata["native_event_id"]?.let { id -> Uuid.parse(id) }
                if (explicitId != null) {
                    it.copy(id = explicitId)
                } else {
                    val deterministic = java.util.UUID.nameUUIDFromBytes(
                        imMessageIdentity(message.channel, message.chatId, message.messageId).toByteArray()
                    )
                    it.copy(id = Uuid.parse(deterministic.toString()))
                }
            }
            val alreadyRecorded = conversation.messageNodes.any { it.currentMessage.id == userMessage.id }
            if (!alreadyRecorded && conversation.memoryMode == ConversationMemoryMode.ENABLED &&
                message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER
            ) {
                runCatching {
                    val ruleConversation = kernel.orchestrationStore.dialogue.ruleConversationId(
                        message.channel.wireName, message.messageId, conversationId.toString())
                    kernel.proceduralRuleStore.proposeFromCorrection(
                        userText = message.text,
                        scope = "conversation:$ruleConversation",
                        sourceEventId = userMessage.id.toString(),
                    )
                }
            }
            kernel.conversationStorage.saveConversation(conversation.copy(
                messageNodes = if (alreadyRecorded) conversation.messageNodes else conversation.messageNodes + userMessage.toMessageNode(),
                updateAt = Clock.System.now(),
            ))
        }
        if (!privateReference) nativeId?.let { kernel.nativeDialogue.watchFeedback(it) }
        // The connector sends the returned acknowledgement; Router only sends subsequent replies/status.
        val ack = kernel.router.onInbound(message, postAck = false, sessionId = conversationId.toString())
        return response(message, ack.text)
    }

    suspend fun contextMessages(input: RouterTurnInput): List<UIMessage> = conversationMutex.withLock {
        val conversationId = Uuid.parse(input.events.first().conversationId)
        val rendererVersion = kernel.promptRendererVersion()
        val logicalConversation = input.nativeOwnerInput?.conversationId ?: conversationId.toString()
        val hubIsolated = logicalConversation.isNotEmpty() && kernel.supertagStore.conversationHub(logicalConversation) != null
        val memoryPolicy = if (hubIsolated) {
            app.amber.cloud.agents.AgentMemoryPolicy.HUB_ISOLATED
        } else {
            app.amber.cloud.agents.AgentMemoryPolicy.SHARED_WITH_GLOBAL
        }
        val ownerPrincipal = input.events.firstOrNull {
            it.kind == "user_message" && it.sourceMessageId in input.ownerAuthorizedMessageIds
        }?.let { app.amber.cloud.orchestration.CloudPrincipal.OwnerUser(it.senderId, it.channelId) }
        val routerDeclaredTools = kernel.router.routerTools.declaredTools(ExecutionScope.MAIN_AGENT, ownerPrincipal)
        val ownerOnly = input.events.all { it.kind == "user_message" && it.sourceMessageId in input.ownerAuthorizedMessageIds }
        val connectedDevicesSummary = if (!hubIsolated && ownerOnly &&
            (input.nativeOwnerInput != null || input.events.all { it.channelId != "app" && it.conversationId == PRIMARY_CONVERSATION_ID.toString() })) {
            val devices = runCatching { kernel.gatewayState.loadDevicesStrict() }.getOrDefault(emptyList())
            kernel.gatewayState.deviceToolMailbox.renderConnectedDevicesTail(devices)
        } else null
        val fullHistory = if (input.containsPrivateDeviceData) emptyList() else
            kernel.conversationStorage.loadConversation(conversationId)?.messageNodes?.map { it.currentMessage }.orEmpty()
        val routerWillAppendUser = input.activeTasks.isNotEmpty() || input.events.any { it.kind != "user_message" } ||
            (!input.containsPrivateDeviceData && fullHistory.none { it.role != MessageRole.SYSTEM })
        val routerBatchExtraTokens = if (routerWillAppendUser) {
            kernel.contextManager.estimateTextTokens(routerBatchContext(input) + "\n\n") +
                estimateCurrentTimeTokens(formatCurrentTimeTag(kernel.clockMs(), kernel.timezone))
        } else 0
        if (input.containsPrivateDeviceData) {
            val source = input.nativeOwnerInput ?: return@withLock emptyList()
            val ref = source.replyTo ?: return@withLock emptyList()
            val user = UIMessage.user(source.text + ref.promptContext())
            return@withLock kernel.contextManager.prepareRequestMessages(
                systemPrompt = kernel.soulStore.renderRouterSystemPrompt(
                    routerInstructions = ModelRouterBrain.DEFAULT_ROUTER_SYSTEM_PROMPT,
                    rendererVersion = rendererVersion,
                    memoryPolicy = memoryPolicy,
                ),
                memories = emptyList(),
                conversationId = conversationId.toString(),
                historyMessages = listOf(user.copy(parts = user.parts + kernel.dialogueAttachmentContent.forRouter(source))),
                tokenBudget = kernel.contextWindowTokens,
                includeCurrentTime = !routerWillAppendUser,
                tools = routerDeclaredTools,
                extraTailTokens = routerBatchExtraTokens,
                connectedDevicesSummary = connectedDevicesSummary,
                rendererVersion = rendererVersion,
                includeCheckpoint = false,
            )
        }
        // Concurrent native turns each see history through their own input, never a newer user's request.
        val nativeId = input.events.singleOrNull()?.sourceMessageId?.takeIf { it.startsWith("native:") }?.removePrefix("native:")
        val boundary = nativeId?.let { id -> fullHistory.indexOfFirst { it.id.toString() == id } } ?: -1
        val history = if (boundary >= 0) fullHistory.take(boundary + 1) else fullHistory
        kernel.contextManager.compactIfNeeded(conversationId.toString(), history, kernel.contextWindowTokens)
        val memories = if (hubIsolated) {
            emptyList()
        } else {
            kernel.memoryStore.recallForPrompt(
                input.batchPrompt,
                stableCoreForPrompt = rendererVersion == PromptRendererVersion.V2 && conversationId == PRIMARY_CONVERSATION_ID,
            ).let { recalled ->
                if (conversationId == PRIMARY_CONVERSATION_ID) recalled else recalled.filter { it.scope != MemoryScope.CORE }
            }
        }
        val ruleConversation = input.events.map { event ->
            kernel.orchestrationStore.dialogue.ruleConversationId(event.channelId, event.sourceMessageId, event.conversationId)
        }.distinct().singleOrNull()
        val activeRules = if (hubIsolated) {
            emptyList()
        } else {
            kernel.proceduralRuleStore.selectActiveForInjection(
                conversationId = ruleConversation,
                recordHit = true,
            )
        }
        val nativeSources = input.events.mapNotNull { event ->
            event.sourceMessageId?.takeIf { event.channelId == "app" && it.startsWith("native:") }
                ?.removePrefix("native:")
        }.toSet()
        val historyWithEnrichment = history.map { message ->
            val id = message.id.toString()
            val source = if (id in nativeSources) kernel.orchestrationStore.dialogue.findById(id) else null
            if (source == null) message else message.copy(
                parts = message.parts + listOfNotNull(source.replyTo?.let { UIMessagePart.Text(it.promptContext()) }) +
                    kernel.dialogueAttachmentContent.forRouter(source)
            )
        }
        val devicePresenceSummary = if (hubIsolated) null else kernel.gatewayState.deviceContextStore.formatLivePresencePromptSummary(
            pairedDevices = runCatching { kernel.gatewayState.loadDevicesStrict() }.getOrDefault(emptyList()),
            nowEpochMs = kernel.clockMs(),
        )
        val memo = input.nativeOwnerInput?.takeIf {
            ownerOnly && !hubIsolated && input.activeTasks.isEmpty() && history.lastOrNull()?.id?.toString() == it.id
        }?.let { kernel.storylineMemo(it) }
        val prepared = kernel.contextManager.prepareRequestMessages(
            systemPrompt = kernel.soulStore.renderRouterSystemPrompt(
                routerInstructions = ModelRouterBrain.DEFAULT_ROUTER_SYSTEM_PROMPT,
                activeRules = activeRules,
                rendererVersion = rendererVersion,
                memoryPolicy = memoryPolicy,
            ),
            memories = memories, conversationId = conversationId.toString(),
            historyMessages = historyWithEnrichment, tokenBudget = kernel.contextWindowTokens,
            includeCurrentTime = !routerWillAppendUser,
            devicePresenceSummary = devicePresenceSummary,
            connectedDevicesSummary = connectedDevicesSummary,
            tools = routerDeclaredTools,
            extraTailTokens = routerBatchExtraTokens,
            rendererVersion = rendererVersion,
            storylineMemo = memo?.text,
        )
        input.offeredEvidenceId = memo?.takeIf { offer ->
            prepared.lastOrNull()?.parts?.any { part ->
                part is UIMessagePart.Text && part.metadata == cloudDynamicEnvelopeMetadata && offer.text in part.text
            } == true
        }?.evidenceId
        prepared
    }

    suspend fun recordReply(
        conversationId: String,
        text: String,
        messageId: Uuid? = null,
        createPrimaryIfMissing: Boolean = false,
    ) = conversationMutex.withLock {
        val id = Uuid.parse(conversationId)
        val conversation = kernel.conversationStorage.loadConversation(id)
            ?: if (createPrimaryIfMissing && id == PRIMARY_CONVERSATION_ID) {
                Conversation(id = id, assistantId = DEFAULT_ASSISTANT_ID, title = "主时间线", messageNodes = emptyList())
            } else return@withLock
        val reply = UIMessage.assistant(text).let { if (messageId == null) it else it.copy(id = messageId) }
        val nodes = conversation.messageNodes
        kernel.conversationStorage.saveConversation(conversation.copy(
            messageNodes = if (nodes.any { it.currentMessage.id == reply.id }) nodes else nodes + reply.toMessageNode(),
            updateAt = Clock.System.now(),
        ))
    }

    suspend fun recordScopedProjection(
        conversationId: String,
        text: String,
        messageId: Uuid,
        privateSource: Boolean,
    ) = conversationMutex.withLock {
        val storage = if (privateSource) privateProjections else kernel.conversationStorage
        val id = runCatching { Uuid.parse(conversationId) }.getOrElse {
            Uuid.parse(UUID.nameUUIDFromBytes("logical-conversation:$conversationId".toByteArray()).toString())
        }
        val conversation = storage.loadConversation(id) ?: Conversation(
            id = id, assistantId = DEFAULT_ASSISTANT_ID, title = if (privateSource) "私密会话" else "会话",
            messageNodes = emptyList(),
            memoryMode = if (privateSource) ConversationMemoryMode.DISABLED else ConversationMemoryMode.ENABLED,
        )
        if (conversation.messageNodes.none { it.currentMessage.id == messageId }) {
            storage.saveConversation(conversation.copy(
                messageNodes = conversation.messageNodes + UIMessage.assistant(text).copy(id = messageId).toMessageNode(),
                updateAt = Clock.System.now(),
            ))
        }
    }

    /** The committed event owns the visible reply; rebuilding display storage never sends an external notification. */
    suspend fun recoverScopedProjections() {
        val legacyMessages = mutableMapOf<Uuid, MutableSet<String>>()
        var seq = 0L
        while (true) {
            val page = kernel.orchestrationStore.dialogue.projectionEventsAfter(seq)
            if (page.isEmpty()) break
            for (event in page) {
                if (event.kind == app.amber.cloud.orchestration.DialogueEventKinds.USER_MESSAGE) {
                    legacyMessages.getOrPut(PRIMARY_CONVERSATION_ID) { mutableSetOf() }.add(event.id)
                    continue
                }
                val convId = event.conversationId ?: PRIMARY_CONVERSATION_ID.toString()
                val messageId = Uuid.parse(UUID.nameUUIDFromBytes(event.id.toByteArray()).toString())
                val meta = event.proactive
                if (event.privateAudienceOnly || convId != PRIMARY_CONVERSATION_ID.toString()) {
                    legacyMessages.getOrPut(PRIMARY_CONVERSATION_ID) { mutableSetOf() }.add(messageId.toString())
                    if (event.privateAudienceOnly && convId != PRIMARY_CONVERSATION_ID.toString()) {
                        val legacyId = Uuid.parse(UUID.nameUUIDFromBytes("private-conv:$convId".toByteArray()).toString())
                        legacyMessages.getOrPut(legacyId) { mutableSetOf() }.add(messageId.toString())
                    }
                }
                if (event.privateAudienceOnly && event.audienceOwnerId.isNullOrBlank()) continue
                val text = if (meta == null) event.historyText() else "【补充进展 · ${meta.title}】\n${event.historyText()}"
                recordScopedProjection(convId, text, messageId, event.privateAudienceOnly)
            }
            seq = page.last().seq
        }
        for ((id, misplacedIds) in legacyMessages) {
            kernel.contextManager.discardCheckpointsCovering(id.toString(), misplacedIds)
            val conversation = kernel.conversationStorage.loadConversation(id) ?: continue
            val kept = conversation.messageNodes.filterNot { it.currentMessage.id.toString() in misplacedIds }
            if (kept.size != conversation.messageNodes.size) {
                kernel.conversationStorage.saveConversation(conversation.copy(messageNodes = kept))
            }
        }
    }

    private fun response(message: InboundMessage, text: String) = OutboundMessage(
        channel = message.channel, chatId = message.chatId, threadId = message.threadId,
        replyToMessageId = message.messageId, text = text,
        conversationId = resolveConversationId(message).toString(),
    )
}
