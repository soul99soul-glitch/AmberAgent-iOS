package app.amber.cloud.runtime

import app.amber.ai.core.MessageRole
import app.amber.core.settings.PromptRendererVersion
import app.amber.ai.core.Tool
import app.amber.ai.provider.Modality
import app.amber.ai.ui.ToolApprovalState
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.cloud.channel.ChannelApprovalCard
import app.amber.cloud.channel.ChannelConnector
import app.amber.cloud.channel.ChannelDecisionOutcome
import app.amber.cloud.channel.ChannelIngress
import app.amber.cloud.channel.ChannelKind
import app.amber.cloud.channel.ConversationScope
import app.amber.cloud.channel.InboundMessage
import app.amber.cloud.channel.OutboundMessage
import app.amber.cloud.channel.OutboundReceipt
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.channel.SenderRole
import app.amber.cloud.channel.resolveConversationId
import app.amber.cloud.channels.OwnerBindingManager
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.isTrustedApprovalSurface
import app.amber.cloud.gateway.PendingApprovalDto
import app.amber.cloud.gateway.SessionDto
import app.amber.cloud.gateway.redactContinuityText
import app.amber.cloud.orchestration.AutomationTurnOutput
import app.amber.cloud.orchestration.CloudOrchestrationStore
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.CloudRouter
import app.amber.cloud.orchestration.ConnectorImStatusSink
import app.amber.cloud.orchestration.DefaultCloudOrchestrationKernel
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.orchestration.DialogueEventKinds
import app.amber.cloud.orchestration.DialogueVoiceMessage
import app.amber.cloud.orchestration.ModelRouterBrain
import app.amber.cloud.orchestration.ModelWorkerTurnRunner
import app.amber.cloud.orchestration.OrchestrationConfig
import app.amber.cloud.orchestration.ProactiveEventMeta
import app.amber.cloud.orchestration.RouterBrain
import app.amber.cloud.orchestration.RouterDecision
import app.amber.cloud.agents.AgentRegistry
import app.amber.cloud.agents.AgentRouting
import app.amber.cloud.agents.AgentMemoryPolicy
import app.amber.cloud.agents.AgentRouterCoordinator
import app.amber.cloud.agents.GLOBAL_MEMORY_AGENT_ID
import app.amber.cloud.agents.MAIN_AGENT_ID
import app.amber.cloud.supertags.ConversationTagger
import app.amber.cloud.supertags.HubService
import app.amber.cloud.supertags.SupertagMaintenance
import app.amber.cloud.supertags.SupertagStore
import app.amber.cloud.proactive.CloudProactiveL2Judge
import app.amber.cloud.proactive.CommitmentExtractor
import app.amber.cloud.proactive.DailyPulseTriggerSource
import app.amber.cloud.proactive.DeviceContextPrepTriggerSource
import app.amber.cloud.proactive.HeartbeatDigOrchestrator
import app.amber.cloud.proactive.HeartbeatTickOutcome
import app.amber.cloud.proactive.InterruptionBudgetConfig
import app.amber.cloud.proactive.L1DeterministicFilter
import app.amber.cloud.proactive.L1Outcome
import app.amber.cloud.proactive.OpenLoopScorer
import app.amber.cloud.proactive.OpenLoopTurnAnchor
import app.amber.cloud.proactive.ProactiveEngine
import app.amber.cloud.proactive.ProactiveVoices
import kotlinx.coroutines.withContext
import kotlin.coroutines.coroutineContext
import app.amber.cloud.proactive.ProactiveFeedbackAction
import app.amber.cloud.proactive.ProactiveFilePersistence
import app.amber.cloud.proactive.ProactiveFollowupStore
import app.amber.cloud.proactive.ProactiveInsightCheckinSource
import app.amber.cloud.proactive.ProactiveMonitorStore
import app.amber.cloud.proactive.ProactiveRestraintGate
import app.amber.cloud.proactive.ProactiveRunHistoryStore
import app.amber.cloud.proactive.ProactiveRunResult
import app.amber.cloud.proactive.ProactiveTriggerSignal
import app.amber.cloud.proactive.ProactiveUrgency
import app.amber.cloud.proactive.ProactiveWakeupRecord
import app.amber.cloud.proactive.ProactiveWakeupStore
import app.amber.cloud.proactive.ProactiveWebhookStore
import app.amber.cloud.proactive.QuietHoursConfig
import app.amber.cloud.proactive.SelfWakeupTriggerSource
import app.amber.cloud.proactive.TodoDeadlineTriggerSource
import app.amber.cloud.proactive.TriggerCategory
import app.amber.cloud.proactive.WatchtowerMonitorTriggerSource
import org.slf4j.LoggerFactory
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.EnvelopeCredentialVault
import app.amber.cloud.security.PlaceholderCredentialException
import app.amber.core.agent.runtime.AgentRunStatus
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MemoryKind
import app.amber.core.model.MemoryScope
import app.amber.core.model.toMessageNode
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.JsonConversationStorage
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import java.io.File
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.time.Clock
import kotlin.uuid.Uuid

data class StreamActivity(
    val kind: String,
    val deltaTextChars: Int = 0,
    val toolName: String? = null,
)

/**
 * Abstraction over KMP model providers (`:ai-provider-claude`, `:ai-provider-openai`)
 * and deterministic test providers.
 */
fun interface CloudModelClient {
    suspend fun generateReply(
        messages: List<UIMessage>,
        tools: List<Tool>,
    ): UIMessage

    /** Exact non-secret provider and API endpoint of this pinned main client, when known. */
    val mailDestination: String? get() = null

    /**
     * 是否支持逐请求强制最大输出 token 上限（用于 §4.3.2 事前 token 预算预留）。
     * 无法强制输出上限的 provider 保持 false，新功能会跳过可选模型调用。
     */
    val supportsBoundedOutput: Boolean
        get() = false

    val supportedMediaModalities: Set<Modality>
        get() = setOf(Modality.IMAGE, Modality.AUDIO, Modality.VIDEO)

    suspend fun generateReplyBounded(
        messages: List<UIMessage>,
        tools: List<Tool>,
        maxOutputTokens: Int,
    ): UIMessage = throw UnsupportedOperationException("Provider does not support bounded output")

    suspend fun streamReply(
        messages: List<UIMessage>,
        tools: List<Tool>,
        onActivity: (StreamActivity) -> Unit,
    ): UIMessage {
        val reply = generateReply(messages, tools)
        onActivity(StreamActivity(kind = "complete"))
        return reply
    }
}

/**
 * Core daemon kernel (`amberd`) composing:
 * - `:core:conversation-storage` (`JsonConversationStorage`)
 * - `:ai-core`, `:ai-provider-claude`, `:ai-provider-openai`
 * - `:core:agent-runtime` (`AgentRunStatus`)
 * - [CloudMemoryStore], [CloudContextManager], [EnvelopeCredentialVault], [CloudToolRegistry], [CloudGatewayState]
 */
class CloudAgentKernel(
    val dataDir: File,
    val modelClient: CloudModelClient,
    masterSecretOverride: String? = null,
    val contextWindowTokens: Int = 32_000,
    val autoApproveOrdinaryTools: Boolean = false,
    val modelClients: Map<String, CloudModelClient> = emptyMap(),
    val configurationManager: app.amber.cloud.config.CloudConfigurationManager? = null,
    vaultOverride: EnvelopeCredentialVault? = null,
    ownerToolScope: Set<String>? = null,
    searchSources: List<String> = listOf("bing","duckduckgo"),
    searchMode: String = "fallback",
    val ownerBinding: OwnerBindingManager = OwnerBindingManager(
        persistenceFile = File(dataDir, "owner-bindings.json"),
    ),
    val proactiveEngine: ProactiveEngine = ProactiveEngine(
        l1Filter = L1DeterministicFilter(
            persistenceFile = File(File(dataDir, "proactive"), "l1-filter.json"),
        ),
        l2Judge = CloudProactiveL2Judge(modelClient),
        restraintGate = ProactiveRestraintGate(
            quietHours = QuietHoursConfig(),
            budgetConfig = InterruptionBudgetConfig(),
            persistenceFile = File(File(dataDir, "proactive"), "restraint-gate.json"),
        ),
        decisionPreFilterProvider = { configurationManager?.snapshot()?.geminiDecisionPreFilter },
    ),
    val workerApprovals: Boolean = false,
    val workerApprovalTtlMs: Long = 30 * 60_000L,
    proactiveHttpClient: io.ktor.client.HttpClient? = null,
    proactiveDnsResolver: (String) -> List<java.net.InetAddress> = { java.net.InetAddress.getAllByName(it).toList() },
    val timezone: java.time.ZoneId = proactiveEngine.restraintGate.budgetConfig.zoneId,
    val clockMs: () -> Long = System::currentTimeMillis,
    publicL2ModelClient: CloudModelClient? = null,
    publicDigUseMainModel: Boolean = true,
    decisionPreFilter: app.amber.cloud.proactive.ProactiveDecisionPreFilter? = null,
) : ChannelIngress {

    private val explicitPublicL2ModelClient: CloudModelClient? = publicL2ModelClient
    val publicL2ModelClient: CloudModelClient?
        get() = explicitPublicL2ModelClient ?: configurationManager?.snapshot()?.proactiveL2Model

    private val explicitDecisionPreFilter: app.amber.cloud.proactive.ProactiveDecisionPreFilter? = decisionPreFilter
    val decisionPreFilter: app.amber.cloud.proactive.ProactiveDecisionPreFilter?
        get() = explicitDecisionPreFilter ?: configurationManager?.snapshot()?.geminiDecisionPreFilter

    private val logger = LoggerFactory.getLogger(CloudAgentKernel::class.java)
    private val json = Json { ignoreUnknownKeys = true; encodeDefaults = true }

    val conversationsDir = File(dataDir, "conversations").also { it.mkdirs() }
    val memoryDir = File(dataDir, "memory").also { it.mkdirs() }
    val checkpointsDir = File(dataDir, "checkpoints").also { it.mkdirs() }
    val workspaceDir = File(dataDir, "workspace").also { it.mkdirs() }
    val proactiveDir = File(dataDir, "proactive").also { ProactiveFilePersistence.ensureOwnerOnlyDir(it) }

    val conversationStorage = JsonConversationStorage(ConversationFile(conversationsDir.absolutePath))
    val vault = vaultOverride ?: EnvelopeCredentialVault(
        vaultFile = File(dataDir, "secrets.enc.json"),
        masterSecretOverride = masterSecretOverride,
    )
    val proactiveMonitorStore = ProactiveMonitorStore(proactiveDir)
    val proactiveWebhookStore = ProactiveWebhookStore(proactiveDir, vault)
    val proactiveRunHistoryStore = ProactiveRunHistoryStore(proactiveDir)
    val proactiveWakeupStore = ProactiveWakeupStore(
        proactiveDir = proactiveDir,
        zoneIdProvider = { proactiveEngine.restraintGate.budgetConfig.zoneId },
    )
    val proactiveFollowupStore = ProactiveFollowupStore(proactiveDir = proactiveDir)
    val memoryStore = CloudMemoryStore(memoryDir, clockMs = clockMs)
    val proceduralRuleStore = app.amber.cloud.rules.ProceduralRuleStore(dataDir)
    val soulStore = app.amber.cloud.soul.CloudSoulStore(dataDir = dataDir, memoryDir = memoryDir, workspaceDir = workspaceDir).also { s ->
        memoryStore.onSoulPromptSaved = { md ->
            s.put(app.amber.cloud.soul.SoulPutRequestDto(soulMarkdown = md, isDefault = md.isBlank(), source = "memory_store"))
        }
    }
    val contextManager = CloudContextManager(
        checkpointsDir = checkpointsDir,
        zoneIdProvider = { timezone },
        clockMs = clockMs,
    )
    val toolRegistry = CloudToolRegistry()
    val taskProcesses = app.amber.cloud.tasks.TaskProcessRunner(File(dataDir, "toolchain").also { it.mkdirs() })
    val taskWorkspace = app.amber.cloud.tasks.TaskWorkspace(File(dataDir, "task-workspaces"), taskProcesses)
    val publicHttp = app.amber.cloud.tasks.PublicHttp()
    val taskToolchain = app.amber.cloud.tasks.TaskToolchain(publicHttp,taskProcesses,taskWorkspace)
    val search = app.amber.cloud.tasks.CloudSearch(publicHttp, vault, searchSources, searchMode, workspace = taskWorkspace)
    val gatewayState = CloudGatewayState(
        dataDir,
        soulRevisionProvider = { soulStore.currentRevision() },
        memoryRevProvider = { memoryStore.currentMemoryRev() },
        timezone = timezone,
    )
    internal val dialogueAttachmentContent = DialogueAttachmentContent(
        relay = gatewayState.relayStore,
        workspace = taskWorkspace,
        supportedModalities = { modelClient.supportedMediaModalities },
    )
    val deviceToolExecutor = DeviceToolInvokeExecutor(gatewayState = gatewayState, memoryStore = memoryStore, clockMs = clockMs)
    private val approvalHelper = ToolApprovalHelper(vault, gatewayState, conversationStorage)
    val orchestrationStore = CloudOrchestrationStore(dataDir).also { store ->
        gatewayState.dialogueEventById = store.dialogue::findEvent
        store.dialogue.onEventAppended = { event ->
            if (!event.privateAudienceOnly && event.kind == DialogueEventKinds.USER_MESSAGE &&
                OpenLoopStore.isUserResolutionOrStopText(event.text)
            ) {
                store.dialogue.findById(event.id)?.let { input ->
                    store.openLoops.stopPublicTarget(
                        input.deviceId, input.conversationId ?: PRIMARY_CONVERSATION_ID.toString(),
                        input.ledgerId ?: app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID,
                        input.replyTo?.eventId, input.text, event.seq, clockMs(),
                    )
                }
            }
            val targetId = if (event.privateAudienceOnly) event.audienceOwnerId else null
            if (!event.privateAudienceOnly || targetId != null) {
                gatewayState.eventBus.publish(
                    type = app.amber.cloud.gateway.CrossDeviceEventBus.EVENT_DIALOGUE_EVENT,
                    payload = buildJsonObject { put("dialogueEventId", event.id) },
                    targetDeviceId = targetId,
                    conversationId = event.conversationId,
                    eventId = "dialogue_event:${event.id}:${event.seq}",
                )
            }
        }
    }
    val agentRegistry = AgentRegistry(dataDir, orchestrationStore,
        ownerGrantedTools = {
            val enabled = toolRegistry.availableDefinitions(ExecutionScope.MAIN_AGENT).map { it.name }.toSet() +
                toolRegistry.workerDelegatedToolNames()
            ownerToolScope?.intersect(enabled) ?: enabled
        },
        modelPreferences = { modelClients.keys },
    )
    val supertagStore = SupertagStore(dataDir)
    val hubs = HubService(agentRegistry, supertagStore, memoryStore)
    val agentRouting = AgentRouting(agentRegistry, modelClient, supertagStore::focusedHub)
    val conversationTagger = ConversationTagger(supertagStore, modelClient,
        reportFailure = { conversationId, kind ->
            orchestrationStore.appendDiagnosticEvent(sessionId = conversationId, workItemId = null, kind = kind, detail = "后台标签提取未完成", nowMs = System.currentTimeMillis())
        },
        memoryEnabled = { id -> conversationStorage.loadConversation(Uuid.parse(id))?.memoryMode == ConversationMemoryMode.ENABLED },
    )
    val supertagMaintenance = SupertagMaintenance(supertagStore, modelClient) { kind ->
        orchestrationStore.appendDiagnosticEvent(sessionId = "supertags", workItemId = null, kind = kind, detail = "模板同义整理未完成", nowMs = System.currentTimeMillis())
    }
    val orchestrationKernel = DefaultCloudOrchestrationKernel(
        config = OrchestrationConfig(
            workerApprovals = workerApprovals,
            workerApprovalTtlMs = workerApprovalTtlMs,
        ),
        store = orchestrationStore,
        conversationStorage = conversationStorage,
        toolRegistry = toolRegistry,
        proactiveEngine = proactiveEngine,
        autoExecuteWorkersInBackground = true,
        agentRegistry = agentRegistry,
        conversationHub = supertagStore::conversationHub,
        vault = vault,
        gatewayState = gatewayState,
    )
    val workerTurnRunner = ModelWorkerTurnRunner(
        kernel = orchestrationKernel,
        modelClient = modelClient,
        toolRegistry = toolRegistry,
        memoryStore = memoryStore,
        modelClients = modelClients,
        soulStore = soulStore,
        proceduralRuleStore = proceduralRuleStore,
        contextManager = contextManager,
        contextWindowTokens = contextWindowTokens,
        zoneIdProvider = { timezone },
        clockMs = clockMs,
        attachmentParts = dialogueAttachmentContent::forWorker,
        rendererVersionProvider = ::promptRendererVersion,
    )
    val router: CloudRouter
    private val routerIngress by lazy { CloudRouterIngress(this) }
    val nativeDialogue by lazy {
        NativeDialogueService(
            kernel = this,
            ingress = { routerIngress.handleInbound(it) },
            persistScopedReply = { convId, id, text, privateSource ->
                val msgUuid = Uuid.parse(UUID.nameUUIDFromBytes(id.toByteArray()).toString())
                if (privateSource) {
                    routerIngress.recordScopedProjection(convId ?: PRIMARY_CONVERSATION_ID.toString(), text, msgUuid, privateSource = true)
                } else {
                    routerIngress.recordReply(PRIMARY_CONVERSATION_ID.toString(), text, msgUuid)
                }
            },
            persistReply = { id, text ->
                routerIngress.recordReply(PRIMARY_CONVERSATION_ID.toString(), text, Uuid.parse(UUID.nameUUIDFromBytes(id.toByteArray()).toString()))
            },
        )
    }
    val scheduleRunner by lazy { app.amber.cloud.gateway.CloudScheduleRunner(this) }
    val watchtowerTriggerSource = WatchtowerMonitorTriggerSource(
        monitorStore = proactiveMonitorStore,
        l1Filter = proactiveEngine.l1Filter,
        httpClient = proactiveHttpClient,
        dnsResolver = proactiveDnsResolver,
    )
    val deviceContextPrepTriggerSource: DeviceContextPrepTriggerSource = DeviceContextPrepTriggerSource(
        deviceContextStore = gatewayState.deviceContextStore,
        memoryStore = memoryStore,
        l1Filter = proactiveEngine.l1Filter,
        pairedDevicesProvider = gatewayState::loadDevicesStrict,
        zoneIdProvider = { proactiveEngine.restraintGate.budgetConfig.zoneId },
    )
    val selfWakeupTriggerSource: SelfWakeupTriggerSource = SelfWakeupTriggerSource(
        wakeupStore = proactiveWakeupStore,
        onExpired = { record, nowMs ->
            val summary = CredentialRedactor.redact("已过期提醒：${record.title}")
            proactiveEngine.restraintGate.bufferExpiredWakeup(record.id, summary)
            proactiveRunHistoryStore.record(
                signalId = ProactiveWakeupStore.signalIdFor(record),
                category = if (record.kind == ProactiveWakeupRecord.KIND_COMMITMENT) {
                    TriggerCategory.MEMORY_COMMITMENT
                } else {
                    TriggerCategory.CLOCK_CRON
                },
                topicKey = "wakeup:${record.id}",
                title = record.title,
                outcome = "wakeup_expired",
                summary = "唤醒已逾期超过 12 小时，已转入 Pulse 缓冲",
                timestampEpochMs = nowMs,
            )
        },
    )
    val dailyPulseTriggerSource: DailyPulseTriggerSource = DailyPulseTriggerSource(
        restraintGate = proactiveEngine.restraintGate,
        l1Filter = proactiveEngine.l1Filter,
        deviceContextStore = gatewayState.deviceContextStore,
        pairedDevicesProvider = gatewayState::loadDevicesStrict,
    )
    val calendarConflictTriggerSource: app.amber.cloud.proactive.CalendarConflictTriggerSource =
        app.amber.cloud.proactive.CalendarConflictTriggerSource(
            restraintGate = proactiveEngine.restraintGate,
            l1Filter = proactiveEngine.l1Filter,
            deviceContextStore = gatewayState.deviceContextStore,
            pairedDevicesProvider = gatewayState::loadDevicesStrict,
        )
    val todoDeadlineTriggerSource: TodoDeadlineTriggerSource = TodoDeadlineTriggerSource(
        todoSyncStore = gatewayState.todoSyncStore,
        restraintGate = proactiveEngine.restraintGate,
        zoneIdProvider = { proactiveEngine.restraintGate.budgetConfig.zoneId },
    )
    val proactiveInsightCheckinSource: ProactiveInsightCheckinSource = ProactiveInsightCheckinSource(
        proactiveDir = proactiveDir,
        followupStore = proactiveFollowupStore,
        wakeupStore = proactiveWakeupStore,
        wakeupContext = { cue ->
            val dialogue = orchestrationStore.dialogue
            val input = dialogue.findById(cue.sourceEventId)
            if (input == null || input.privateAudienceOnly || gatewayState.findDeviceById(input.deviceId) == null ||
                logicalConversationMemoryMode(PRIMARY_CONVERSATION_ID.toString()) != ConversationMemoryMode.ENABLED
            ) null else dialogue.selfWakeupContext(cue)
        },
        recentChat = { nowMs ->
            // Owner IM turns also update the primary conversation, without necessarily writing a native event.
            val primary = conversationStorage.listSummaries().firstOrNull { it.id == PRIMARY_CONVERSATION_ID }
            val recent = primary != null && primary.messageCount > 0 &&
                nowMs - primary.updateAt.toEpochMilliseconds() < ProactiveInsightCheckinSource.CHAT_SILENCE_MS
            if (recent || primary != null && primary.memoryMode != ConversationMemoryMode.ENABLED) null
            else orchestrationStore.dialogue.recentPrimaryChat()
        },
        memoryStore = memoryStore,
        todoSyncStore = gatewayState.todoSyncStore,
        deviceContextStore = gatewayState.deviceContextStore,
        pairedDevicesProvider = { runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList()) },
        soulStore = soulStore,
        restraintGate = proactiveEngine.restraintGate,
        modelClientProvider = { configurationManager?.snapshot()?.model ?: modelClient },
        zoneIdProvider = { proactiveEngine.restraintGate.budgetConfig.zoneId },
        onDiagnosticError = ::recordProactiveDiagnosticError,
    )
    val agentReactionService: app.amber.cloud.proactive.CloudAgentReactionService =
        app.amber.cloud.proactive.CloudAgentReactionService(
            dialogueStore = orchestrationStore.dialogue,
            restraintGate = proactiveEngine.restraintGate,
            clockMs = clockMs,
        )
    private val openLoopScorer = OpenLoopScorer(
        store = orchestrationStore.openLoops,
        restraintGate = proactiveEngine.restraintGate,
        wakeupStore = proactiveWakeupStore,
        memoryModeProvider = ::logicalConversationMemoryMode,
        clockMs = clockMs,
        decisionPreFilterProvider = { decisionPreFilter },
    )
    val commitmentExtractor: CommitmentExtractor = CommitmentExtractor(
        wakeupStore = proactiveWakeupStore,
        restraintGate = proactiveEngine.restraintGate,
        modelClientProvider = { configurationManager?.snapshot()?.model ?: modelClient },
        memoryModeProvider = { id ->
            runCatching { Uuid.parse(id) }.getOrNull()?.let { conversationStorage.loadConversation(it)?.memoryMode }
        },
        persistenceFile = File(proactiveDir, "commitment-extractor.json"),
        openLoopScorer = openLoopScorer,
        clockMs = clockMs,
        onDiagnosticError = ::recordProactiveDiagnosticError,
        decisionPreFilterProvider = { decisionPreFilter },
        onOptionalReaction = { convId, anchorId, userText, assistantText, emoji ->
            val dialogueInput = orchestrationStore.dialogue.findById(anchorId)
            if (dialogueInput != null) {
                val logicalConvId = dialogueInput.conversationId?.takeIf { it.isNotBlank() } ?: convId
                val originLedgerId = dialogueInput.ledgerId?.takeIf { it.isNotBlank() }
                    ?: app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
                agentReactionService.evaluateCompletedTurn(
                    app.amber.cloud.proactive.CloudAgentReactionService.TurnReactionContext(
                        turnId = "turn:$anchorId",
                        ownerId = dialogueInput.deviceId,
                        conversationId = logicalConvId,
                        originLedgerId = originLedgerId,
                        anchorEventId = anchorId,
                        userText = userText,
                        assistantText = assistantText,
                        extractedReaction = emoji,
                    )
                )
            }
        },
    )
    val heartbeatDigOrchestrator: HeartbeatDigOrchestrator by lazy {
        HeartbeatDigOrchestrator(
            openLoopStore = orchestrationStore.openLoops,
            restraintGate = proactiveEngine.restraintGate,
            runHistoryStore = proactiveRunHistoryStore,
            deviceToolMailbox = gatewayState.deviceToolMailbox,
            pairedDevicesProvider = { runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList()) },
            judgeModelsProvider = {
                val snapshot = configurationManager?.snapshot()
                (explicitPublicL2ModelClient ?: snapshot?.proactiveL2Model) to (snapshot?.model ?: modelClient)
            },
            useMainModelForPublicDig = publicDigUseMainModel,
            searchProvider = { configurationManager?.snapshot()?.search ?: search },
            publicHttp = publicHttp,
            persona = { soulStore.renderRolePersonaBlock(rendererVersion = promptRendererVersion()) },
            memoryModeProvider = ::logicalConversationMemoryMode,
            onPublishedProjection = { convId, eventId, title, text, isPrivate ->
                val msgUuid = Uuid.parse(UUID.nameUUIDFromBytes(eventId.toByteArray()).toString())
                routerIngress.recordScopedProjection(convId, "【补充进展 · $title】\n$text", msgUuid, isPrivate)
            },
            onPublicHighTierNotify = { _, signalId, title, text, tier, silent ->
                if (tier >= 3 && !silent) {
                    val hidePreview = proactiveEngine.restraintGate.statusSnapshot(clockMs()).pushHidePreview
                    gatewayState.sendToPairedAppleDevices("proactive-push-failed", urgent = false) { device ->
                        gatewayState.buildProactivePushPayload(
                            device = device,
                            signalId = signalId,
                            silentDelivery = false,
                            urgency = ProactiveUrgency.NORMAL,
                            cardTitle = title,
                            cardBody = text,
                            hidePreview = hidePreview,
                        )
                    }
                }
            },
            clockMs = clockMs,
            onDiagnosticError = ::recordProactiveDiagnosticError,
            decisionPreFilterProvider = { decisionPreFilter },
        )
    }

    private val allowedControls = ownerToolScope ?: ToolRiskPolicy.controlTools
    private val connectors = ConcurrentHashMap<ChannelKind, ChannelConnector>()
    private val controlApprovals = ConcurrentHashMap<String, Pair<String, CompletableDeferred<Boolean>>>()
    private val pendingRunsBySessionKey = ConcurrentHashMap<String, PendingRunRecord>()
    private val proactiveScope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private var proactiveJob: Job? = null
    @Volatile private var activeHeartbeatDigJob: Job? = null
    private var activeInsightJob: Job? = null

    suspend fun awaitOpenLoopScoringIdle() {
        commitmentExtractor.awaitIdle()
    }

    data class PendingRunRecord(
        val runId: String,
        val sessionKey: String,
        val conversationId: Uuid,
        val toolCallId: String,
        val toolName: String,
        val highRisk: Boolean,
        val principal: CloudPrincipal,
        val scope: ExecutionScope,
        val status: AgentRunStatus = AgentRunStatus.AWAITING_PERMISSION,
    )

    init {
        if (explicitDecisionPreFilter != null) {
            proactiveEngine.decisionPreFilterProvider = { decisionPreFilter }
        }
        registerBuiltinTools()
        toolRegistry.blocks = CloudBlocks(File(dataDir, "blocks")).also { it.register(toolRegistry) }
        proactiveEngine.registerTriggerSource(watchtowerTriggerSource)
        proactiveEngine.registerTriggerSource(deviceContextPrepTriggerSource)
        proactiveEngine.registerTriggerSource(selfWakeupTriggerSource)
        proactiveEngine.registerTriggerSource(dailyPulseTriggerSource)
        proactiveEngine.registerTriggerSource(calendarConflictTriggerSource)
        proactiveEngine.registerTriggerSource(todoDeadlineTriggerSource)
        app.amber.cloud.tasks.TaskExecutionTools(taskWorkspace, taskProcesses).register(toolRegistry)
        app.amber.cloud.tasks.TaskNetworkTools(publicHttp, taskWorkspace).register(toolRegistry)
        search.register(toolRegistry) {
            kotlinx.coroutines.currentCoroutineContext()[app.amber.cloud.config.RuntimeConfigurationSnapshot]?.search
                ?: configurationManager?.snapshot()?.search ?: search
        }
        taskToolchain.register(toolRegistry)
        orchestrationKernel.stopTaskProcesses = {taskProcesses.cancelTask(it)}
        orchestrationKernel.stopTaskProcessesNonClosing = {taskProcesses.stopTask(it)}
        orchestrationKernel.hasBackgroundProcesses = taskProcesses::active
        orchestrationKernel.settlementListener = { item, report ->
            nativeDialogue.settlement(item, report)
            scheduleRunner.onWorkItemSettled(item, report)
            val finishedCard = gatewayState.orchestrationTracker.finishWorkItem(
                workItemId = item.workItemId,
                outcome = report.outcome,
                summary = report.summary,
            )
            if (finishedCard != null) {
                val (convId, card) = finishedCard
                val targetDeviceId = card.sourceDeviceId.takeIf { gatewayState.findDeviceById(it) != null }
                gatewayState.publishOrchestrationStepUpdated(
                    card = card,
                    conversationId = convId ?: item.conversationId,
                    targetDeviceId = targetDeviceId,
                )
            }
        }
        orchestrationKernel.workerCommentary = { item, text -> nativeDialogue.commentary(item, text) }
        taskProcesses.inputPending = {orchestrationKernel.workerEvents.pending(it).isNotEmpty()}
        taskProcesses.onBackgroundStarted = {owner,id,pid,started->
            orchestrationStore.dialogue.processStarted(id,owner,pid,started)
            orchestrationKernel.touchWorkItemActivity(owner)
        }
        taskProcesses.onBackgroundFinished = {owner,result->
            val item=orchestrationStore.getWorkItem(owner)
            orchestrationStore.dialogue.processFinished(result.id,owner,item?.let(nativeDialogue::topic)?:owner,kotlinx.serialization.json.Json.encodeToString(result))
            if(item?.state?.isTerminal==true)orchestrationStore.dialogue.abandonPending(owner)
            else orchestrationKernel.touchWorkItemActivity(owner)
            orchestrationKernel.signalWorker(owner)
        }
        orchestrationKernel.workerTurnRunner = { item, principal ->
            val report = try {
                val snapshot = configurationManager?.snapshot()
                if (snapshot == null) workerTurnRunner.run(item, principal)
                else kotlinx.coroutines.withContext(snapshot) { workerTurnRunner.run(item, principal) }
            }
                finally { kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) { taskProcesses.stopTask(item.workItemId) } }
            val disabledSource = item.sourceProvenance.map { it.sessionId }.distinct().any { id ->
                val uuid = runCatching { Uuid.parse(id) }.getOrNull()
                val mode = uuid?.let { conversationStorage.loadConversation(it)?.memoryMode }
                mode != null && mode != ConversationMemoryMode.ENABLED
            }
            if (report.outcome == "completed" && !disabledSource) item.workerSessionId?.let { id ->
                if (item.agentId != MAIN_AGENT_ID) supertagStore.bindConversation(id, item.agentId)
                conversationStorage.loadConversation(Uuid.parse(id))?.let { conversationTagger.enqueue(it, if (item.agentId == MAIN_AGENT_ID) GLOBAL_MEMORY_AGENT_ID else item.agentId) }
            }
            report
        }
        orchestrationKernel.onOwnerNotificationCard = { card, key ->
            for ((kind, connector) in connectors) {
                val ownerChatId = ownerBinding.getOwnerDirectChatId(kind.wireName) ?: continue
                connector.sendWithReceipt(
                    OutboundMessage(
                        channel = kind,
                        chatId = ownerChatId,
                        text = card.markdownBody,
                        conversationId = PRIMARY_CONVERSATION_ID.toString(),
                        card = card,
                        idempotencyKey = "orch:$key:${kind.wireName}:${System.nanoTime()}",
                    )
                )
            }
        }
        orchestrationKernel.onWorkerApprovalRequested = { item, card ->
            for ((kind, connector) in connectors) {
                val ownerChatId = ownerBinding.getOwnerDirectChatId(kind.wireName) ?: continue
                connector.sendWithReceipt(
                    OutboundMessage(
                        channel = kind,
                        chatId = ownerChatId,
                        text = "任务「${item.title}」正在等待你在原生 App 前台核对批准高危工具 `${card.toolName}`（当前通道仅可拒绝）。",
                        conversationId = PRIMARY_CONVERSATION_ID.toString(),
                        approvalCard = card,
                        idempotencyKey = "wi-approval:${card.sessionKey}:${kind.wireName}",
                    )
                )
            }
        }
        router = CloudRouter(
            kernel = orchestrationKernel,
            sink = ConnectorImStatusSink(
                connectorLookup = { kind -> connectors[kind] },
                onPostFailed = { address, detail ->
                    if (address.channel != ChannelKind.APP) {
                        orchestrationStore.appendDiagnosticEvent(
                            sessionId = PRIMARY_CONVERSATION_ID.toString(),
                            workItemId = null,
                            kind = "im_post_failed",
                            detail = "channel=${address.channel.wireName}, chatId=${address.chatId}, threadId=${address.threadId}, error=$detail",
                            nowMs = System.currentTimeMillis(),
                        )
                    }
                },
            ),
            brain = RouterBrain { RouterDecision() },
            executionToolNames = toolRegistry.availableDefinitions(ExecutionScope.MAIN_AGENT).map { it.name }.toSet(),
            onReply = { conversationId, text -> routerIngress.recordReply(conversationId, text) },
            onEventsHandled = { events, replies -> nativeDialogue.handled(events, replies) },
            onEventsHandledWithPrivacy = { events, replies, decision ->
                nativeDialogue.handled(
                    events,
                    replies,
                    containsPrivateDeviceData = decision.containsPrivateDeviceData,
                    mailConsentReceipt = decision.mailConsentReceipt,
                    historyDeviceId = decision.historyDeviceId,
                    replyTo = decision.replyTo,
                    voiceMessage = decision.voiceMessage,
                )
                adoptHeldStory(events, decision)
            },
            agentCoordinator = AgentRouterCoordinator(orchestrationKernel, agentRegistry, agentRouting) { text, conversationId, agentId ->
                if (conversationStorage.loadConversation(Uuid.parse(conversationId))?.memoryMode == ConversationMemoryMode.ENABLED) {
                    extractExplicitMemoryIfPresent(text, conversationId, if (agentId == MAIN_AGENT_ID) GLOBAL_MEMORY_AGENT_ID else agentId)
                }
            },
            onTurnCompleted = { input, replies, reaction ->
                val conversation = conversationStorage.loadConversation(Uuid.parse(input.events.first().conversationId))
                val userEvents = input.events.filter { it.kind == "user_message" }
                val reply = conversation?.messageNodes?.lastOrNull { it.role == MessageRole.ASSISTANT }
                if (conversation != null && reply != null) {
                    val prompt = userEvents.joinToString("\n") { it.summaryText }
                    conversationTagger.enqueue(conversation.copy(messageNodes = listOf(UIMessage.user(prompt).toMessageNode(), reply)))
                }
                if (conversation?.memoryMode == ConversationMemoryMode.ENABLED && input.ownerAuthorizedMessageIds.isNotEmpty()) {
                    val ownerEvents = userEvents.filter { it.sourceMessageId in input.ownerAuthorizedMessageIds }
                    val singleNative = ownerEvents.singleOrNull()?.takeIf {
                        ownerEvents.size == input.events.size &&
                            it.sourceMessageId?.startsWith("native:") == true &&
                            input.activeTasks.isEmpty()
                    }
                    val nativeEventIdForTurn = singleNative?.sourceMessageId?.removePrefix("native:")
                    var openLoopAnchor: OpenLoopTurnAnchor? = null
                    // Latent OpenLoop scoring & conservative Agent bubble reaction:
                    // strictly single native private owner turn without active work items.
                    if (singleNative != null && nativeEventIdForTurn != null) {
                        val nativeEventId = nativeEventIdForTurn
                        val dialogueInput = orchestrationStore.dialogue.findById(nativeEventId)
                        val logicalConvId = dialogueInput?.conversationId?.takeIf { it.isNotBlank() } ?: conversation.id.toString()
                        val originLedgerId = dialogueInput?.ledgerId?.takeIf { it.isNotBlank() }
                            ?: app.amber.cloud.orchestration.DEFAULT_CLOUD_ORIGIN_LEDGER_ID
                        val sourceHeadSeq = orchestrationStore.dialogue.findEvent(nativeEventId)?.seq
                            ?: orchestrationStore.dialogue.latestOwnerUserEvent(logicalConvId)?.seq
                            ?: 0L
                        val replyText = replies.joinToString("\n")
                        runCatching {
                            agentReactionService.evaluateCompletedTurn(
                                app.amber.cloud.proactive.CloudAgentReactionService.TurnReactionContext(
                                    turnId = "turn:$nativeEventId",
                                    ownerId = dialogueInput?.deviceId ?: singleNative.senderId,
                                    conversationId = logicalConvId,
                                    originLedgerId = originLedgerId,
                                    anchorEventId = nativeEventId,
                                    userText = singleNative.summaryText,
                                    assistantText = replyText,
                                    extractedReaction = reaction,
                                    isSingleOwnerAnchor = true,
                                    hasDispatchedWork = false,
                                    hasActiveToolsOrWorkItems = false,
                                    isErrorOrStopped = false,
                                    containsPrivateDeviceData = false,
                                )
                            )
                        }
                        if (dialogueInput != null && sourceHeadSeq > 0L) {
                            openLoopAnchor = OpenLoopTurnAnchor(
                                dialogueInput.deviceId, logicalConvId, originLedgerId, nativeEventId,
                                sourceHeadSeq, dialogueInput.replyTo?.eventId,
                            )
                        }
                    }
                    commitmentExtractor.enqueue(
                        conversationId = conversation.id.toString(),
                        userText = ownerEvents.joinToString("\n") { it.summaryText },
                        // A reply to a mixed batch can describe another sender's commitments.
                        assistantText = if (ownerEvents.size == input.events.size) replies.joinToString("\n") else "",
                        anchorEventId = nativeEventIdForTurn,
                        openLoopAnchor = openLoopAnchor,
                    )
                }
            },
            soulStore = soulStore,
        ).also { r ->
            r.routerTools.confirmControl = ::confirmControl
            r.brain = ModelRouterBrain(
                controlToolsAllowed = allowedControls,
                trustedDevice = { id -> gatewayState.findDeviceById(id)?.isTrustedApprovalSurface(null) == true },
                memoryEnabled = { id -> logicalConversationMemoryMode(id) == ConversationMemoryMode.ENABLED },
                autoApproveControls = autoApproveOrdinaryTools,
                modelClient = modelClient,
                modelSnapshot = { configurationManager?.snapshot()?.model ?: modelClient },
                routerTools = { r.routerTools },
                contextManager = contextManager,
                contextWindowTokens = contextWindowTokens,
                contextMessages = { input -> routerIngress.contextMessages(input) },
                replyTargets = orchestrationStore.dialogue::recentReplyTargets,
                zoneIdProvider = { timezone },
                clockMs = clockMs,
                isHubIsolated = { convId -> supertagStore.conversationHub(convId) != null },
                mailQuoteSource = { receipt, destination ->
                    if (destination != (configurationManager?.snapshot()?.model ?: modelClient).mailDestination) null
                    else gatewayState.deviceToolMailbox.authorizedMailQuoteSource(receipt, destination)
                },
                rendererVersionProvider = ::promptRendererVersion,
            )
        }
        // Wire gateway decision callbacks into the kernel (V2 Worker approvals must precede V1)
        gatewayState.registerDecisionListener { sessionKey, toolCallId, allow ->
            if (sessionKey.startsWith("amber:wi:")) {
                orchestrationKernel.handleV2GatewayDecision(sessionKey, toolCallId, allow)
            } else {
                false
            }
        }
        gatewayState.registerDecisionListener { sessionKey, toolCallId, allow ->
            onGatewayDecision(sessionKey, toolCallId, allow)
        }
        // Defect #2: Cold-start recovery wipes any leftover ephemeral secrets
        vault.wipeAllPendingToolArgs()
    }

    @Volatile
    var promptRendererVersionOverride: app.amber.core.settings.PromptRendererVersion? = null

    fun promptRendererVersion(): app.amber.core.settings.PromptRendererVersion =
        promptRendererVersionOverride
            ?: configurationManager?.promptRendererVersion()
            ?: app.amber.core.settings.SoulPromptV2Catalog.DEFAULT_PROMPT_RENDERER_VERSION

    internal suspend fun logicalConversationMemoryMode(id: String): ConversationMemoryMode? {
        val stored = runCatching { Uuid.parse(id) }.getOrNull()?.let { conversationStorage.loadConversation(it) }
        if (stored != null) return stored.memoryMode
        // Native clients can use opaque logical conversation IDs; their normal ingress writes into the primary store.
        if (orchestrationStore.dialogue.latestOwnerUserEvent(id) == null) return null
        return conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode
    }

    suspend fun recoverColdStartConversations() {
        vault.wipeAllPendingToolArgs()
        conversationStorage.reconcileIndex()
        routerIngress.recoverScopedProjections()
        val summaries = conversationStorage.listSummaries()
        for (summary in summaries) {
            val conv = conversationStorage.loadConversation(summary.id) ?: continue
            var modified = false
            val repairedNodes = conv.messageNodes.map { node ->
                val msg = node.currentMessage
                val updatedParts = msg.parts.map { part ->
                    if (part is UIMessagePart.Tool && (part.isPending || part.output.isEmpty())) {
                        modified = true
                        vault.wipePendingToolArgs(part.toolCallId)
                        part.copy(
                            input = CredentialRedactor.redact(part.input),
                            approvalState = ToolApprovalState.Denied("cold_start_not_resumed"),
                            output = listOf(
                                UIMessagePart.Text(
                                    buildJsonObject {
                                        put("ok", false)
                                        put("status", "not_resumed")
                                        put("tool_call_id", part.toolCallId)
                                        put("reason", "前次调用结果未确认，禁止自动重放，请先核对")
                                    }.toString()
                                )
                            ),
                        )
                    } else {
                        part
                    }
                }
                if (updatedParts != msg.parts) {
                    node.copy(
                        messages = node.messages.toMutableList().also {
                            it[node.selectIndex] = msg.copy(parts = updatedParts)
                        }
                    )
                } else {
                    node
                }
            }
            if (modified) {
                conversationStorage.saveConversation(conv.copy(messageNodes = repairedNodes))
            }
        }
        nativeDialogue.recover()
        orchestrationKernel.recoverAfterRestart()
        scheduleRunner.recoverAfterRestart()
        conversationTagger.resumePending()
    }

    fun registerConnector(connector: ChannelConnector) {
        connector.attachIngress(routerIngress)
        connectors[connector.kind] = connector
    }

    private fun recordProactiveDiagnosticError(kind: String, detail: String) {
        val safeDetail = CredentialRedactor.redact(detail).take(300)
        logger.warn("Proactive diagnostic [{}]: {}", kind, safeDetail)
        runCatching {
            orchestrationStore.appendDiagnosticEvent(
                sessionId = PRIMARY_CONVERSATION_ID.toString(),
                workItemId = null,
                kind = kind,
                detail = safeDetail,
                nowMs = clockMs(),
            )
        }
    }

    /**
     * Starts the resident proactive intelligence engine background loop inside `amberd`.
     */
    fun startProactiveLoop(pollIntervalMs: Long = 60_000L) {
        orchestrationKernel.startHealthLoop(pollIntervalMs)
        if (proactiveJob?.isActive == true) return
        proactiveJob = proactiveScope.launch {
            while (isActive) {
                try {
                    gatewayState.eventBus.pruneNow()
                    gatewayState.deviceToolMailbox.expireStaleCalls()
                    val nowMs = clockMs()
                    runRegularProactiveCycle(nowMs)
                    if (activeInsightJob?.isActive != true) {
                        activeInsightJob = launch {
                            try {
                                pollProactiveInsight(nowMs, clockMs)
                            } catch (ce: CancellationException) {
                                throw ce
                            } catch (e: Exception) {
                                recordProactiveDiagnosticError("proactive_insight_check_error", "${e::class.simpleName ?: "Exception"}")
                            }
                        }
                    }
                } catch (ce: CancellationException) {
                    throw ce
                } catch (t: Throwable) {
                    // Keep resident loop alive on transient sensor errors while recording diagnostics
                    recordProactiveDiagnosticError(
                        "proactive_loop_error",
                        "${t::class.simpleName ?: "Exception"}",
                    )
                }
                delay(pollIntervalMs)
            }
        }
    }

    fun stopProactiveLoop() {
        orchestrationKernel.shutdownForRestart()
        router.shutdown()
        commitmentExtractor.close()
        activeHeartbeatDigJob?.cancel()
        activeHeartbeatDigJob = null
        proactiveJob?.cancel()
        proactiveJob = null
    }

    /**
     * 在独立协程中启动至多 1 个有界可取消的心跳补挖作业（不阻塞 pollAllSources 与普通对话，§4.3.1）。
     */
    fun launchBoundedHeartbeatDigIfIdle(nowOverrideMs: Long? = null): Boolean {
        if (activeHeartbeatDigJob?.isActive == true || heartbeatDigOrchestrator.isDigRunning) return false
        activeHeartbeatDigJob = proactiveScope.launch {
            try {
                heartbeatDigOrchestrator.runTick(nowOverrideMs)
            } catch (ce: CancellationException) {
                throw ce
            } catch (t: Throwable) {
                // Keep daemon loop alive on transient fetch/judge errors while recording diagnostics
                recordProactiveDiagnosticError(
                    "heartbeat_dig_error",
                    "${t::class.simpleName ?: "Exception"}",
                )
            }
        }
        return true
    }

    /**
     * 同步执行一次心跳补挖 tick（便于可控时钟单元测试验证完整链路）。
     */
    suspend fun runHeartbeatDigTick(nowOverrideMs: Long? = null): HeartbeatTickOutcome =
        heartbeatDigOrchestrator.runTick(nowOverrideMs)

    val isProactiveLoopRunning: Boolean
        get() = proactiveJob?.isActive == true

    /**
     * Polls all registered proactive trigger sources and routes produced L3 cards through
     * the kernel's restraint gate (quiet hours + interruption budget) to the owner's private chats.
     */
    suspend fun runProactiveCycle(nowOverrideMs: Long? = null): List<ProactiveRunResult> {
        val nowMs = nowOverrideMs ?: clockMs()
        val evaluationClock = if (nowOverrideMs != null) ({ nowOverrideMs }) else clockMs
        val results = runRegularProactiveCycle(nowMs, evaluationClock)
        return results + pollProactiveInsight(nowMs, evaluationClock)
    }

    private fun proactiveVoices(nowMs: Long) = ProactiveVoices {
        orchestrationStore.dialogue.proactiveVoiceHistory(nowMs).guidance(nowMs)
    }

    private suspend fun runRegularProactiveCycle(nowMs: Long, evaluationClock: () -> Long = clockMs): List<ProactiveRunResult> {
        supertagMaintenance.runDue(nowMs)
        scheduleRunner.runDue(nowMs)
        launchBoundedHeartbeatDigIfIdle(nowMs)
        if (orchestrationStore.listAutomations().isNotEmpty()) {
            orchestrationKernel.runDueAutomations(nowMs) { envelope, _, sessionId ->
                val convUuid = runCatching { Uuid.parse(sessionId) }.getOrNull()
                val msgs = convUuid?.let { conversationStorage.loadConversation(it) }?.messageNodes?.map { it.currentMessage }.orEmpty()
                val reply = modelClient.generateReply(msgs, toolRegistry.declaredTools(ExecutionScope.SUBAGENT))
                AutomationTurnOutput(
                    summary = CredentialRedactor.redact(reply.toText().ifBlank { "已完成巡检 #${envelope.iteration}" }),
                    decision = "silent",
                )
            }
        }
        return withContext(proactiveVoices(nowMs)) {
            proactiveEngine.pollAllSources(targetChatId = "", channel = null, nowOverrideMs = nowMs) { signal, result ->
                completeProactiveResult(signal, result, evaluationClock())
            }
        }
    }

    private val insightPoll = kotlinx.coroutines.sync.Mutex()

    private suspend fun pollProactiveInsight(nowMs: Long, evaluationClock: () -> Long): List<ProactiveRunResult> =
        withContext(proactiveVoices(nowMs)) {
            // Manual and resident polls must not claim separate cues before onResult records delivery.
            if (!insightPoll.tryLock()) return@withContext emptyList()
            val results = try {
                proactiveEngine.pollSource(proactiveInsightCheckinSource, "", null, nowMs, evaluationClock) { signal, result ->
                    completeProactiveResult(signal, result, evaluationClock())
                }
            } finally {
                insightPoll.unlock()
            }
            try {
                tidyMemoriesIfDue(evaluationClock())
            } catch (ce: CancellationException) {
                throw ce
            } catch (e: Exception) {
                recordProactiveDiagnosticError("memory_tidy_error", e::class.simpleName ?: "Exception")
            }
            results
        }

    private suspend fun completeProactiveResult(signal: ProactiveTriggerSignal, result: ProactiveRunResult, nowMs: Long): ProactiveRunResult {
        val personalKind = (signal as? ProactiveTriggerSignal.ProactiveInsightSignal)?.insightCategory?.takeIf {
            it == ProactiveInsightCheckinSource.CATEGORY_SPONTANEOUS || it == ProactiveInsightCheckinSource.CATEGORY_SELF_WAKEUP
        }
        val delivered = if (result is ProactiveRunResult.PushedAtL3) {
            deliverProactiveCardToOwner(result, nowMs, personalKind)
        } else result
        if (personalKind != null && delivered is ProactiveRunResult.PushedAtL3 && delivered.durablyRecorded == null) {
            // The gate or a new chat turn won the race. Do not report a greeting that was never written.
            return ProactiveRunResult.SuppressedAtGate(delivered.l1Delta, delivered.l2Score, delivered.restraintVerdict)
        }
        proactiveRunHistoryStore.recordFromResult(delivered, fallbackSignal = signal, timestampEpochMs = nowMs)
        return delivered
    }

    /**
     * Evaluates a single [ProactiveTriggerSignal] in the kernel (enforcing L1, L2, quiet hours,
     * and interruption budget) and delivers any produced L3 card to the owner's private chats
     * across registered outbound [ChannelConnector]s and paired APNs devices while recording it on [PRIMARY_CONVERSATION_ID].
     */
    suspend fun triggerProactiveSignal(
        signal: ProactiveTriggerSignal,
        nowOverrideMs: Long? = null,
    ): ProactiveRunResult = withContext(proactiveVoices(nowOverrideMs ?: clockMs())) {
        val evalNowMs = nowOverrideMs ?: signal.timestampEpochMs
        val res = proactiveEngine.processSignal(
            signal = signal,
            targetChatId = "",
            channel = null,
            nowOverrideMs = nowOverrideMs,
        )
        val delivered = if (res is ProactiveRunResult.PushedAtL3) deliverProactiveCardToOwner(res, nowOverrideMs ?: clockMs()) else res
        if (signal is ProactiveTriggerSignal.WebhookInboundSignal &&
            delivered is ProactiveRunResult.PushedAtL3 && delivered.durablyRecorded == false
        ) {
            proactiveEngine.restraintGate.refundFailedWebhook(signal, delivered.restraintVerdict.silentDelivery)
            proactiveEngine.l1Filter.releaseFailedWebhook(signal)
        }
        proactiveRunHistoryStore.recordFromResult(delivered, fallbackSignal = signal, timestampEpochMs = evalNowMs)
        delivered
    }

    sealed interface ProactiveFeedbackResult {
        data class Applied(
            val action: ProactiveFeedbackAction,
            val applied: Boolean,
            val wakeupId: String? = null,
            val mutedUntilEpochMs: Long? = null,
        ) : ProactiveFeedbackResult

        data object SignalNotFound : ProactiveFeedbackResult
    }

    /**
     * 主人鉴权气泡表情反应入口（§5.2）：
     * - 校验目标归属、幂等重放、同值不写新事件、409 冲突返回权威状态；
     * - 仅当目标为主动卡片且用户显式设置 👍/👎 时幂等映射既有正/负反馈（撤回只改显示，不自动解除静音）。
     */
    fun putUserMessageReaction(
        device: app.amber.cloud.gateway.PairedDevice,
        eventId: String,
        request: app.amber.cloud.orchestration.DialogueReactionRequest,
    ): app.amber.cloud.orchestration.DialogueReactionResult {
        val nowMs = clockMs()
        val (result, proactiveMeta) = orchestrationStore.dialogue.putUserReaction(
            deviceId = device.id,
            eventId = eventId,
            request = request,
            nowEpochMs = nowMs,
        )
        val signalId = proactiveMeta?.signalId?.trim()?.takeIf { it.isNotEmpty() }
        if (signalId != null && !result.unchanged && result.emoji != null) {
            when (result.emoji) {
                "👍" -> applyProactiveFeedback(
                    signalId = signalId,
                    action = ProactiveFeedbackAction.OPENED,
                    nowEpochMs = nowMs,
                )
                "👎" -> applyProactiveFeedback(
                    signalId = signalId,
                    action = ProactiveFeedbackAction.DISMISS,
                    nowEpochMs = nowMs,
                )
            }
        }
        return result
    }

    /**
     * 统一应用用户对主动卡片的反馈（供 REST `/v2/proactive/signals/{id}/feedback` 与 IM `pa:` 回调共用）。
     */
    fun applyProactiveFeedback(
        signalId: String,
        action: ProactiveFeedbackAction,
        snoozeMinutes: Int = 60,
        muteHours: Int = 168,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): ProactiveFeedbackResult {
        val event = orchestrationStore.dialogue.findEvent("proactive:$signalId")
            ?: return ProactiveFeedbackResult.SignalNotFound
        require(!event.privateAudienceOnly || action != ProactiveFeedbackAction.SNOOZE) { "private_signal_snooze_unavailable" }
        val meta = event.proactive
        val topicKey = meta?.topicKey?.takeIf { it.isNotBlank() } ?: "proactive:$signalId"
        val title = meta?.title?.takeIf { it.isNotBlank() } ?: "Amber 主动提醒"
        val category = meta?.category
            ?.let { runCatching { TriggerCategory.valueOf(it) }.getOrNull() }
            ?: TriggerCategory.CLOCK_CRON

        val clampedSnooze = snoozeMinutes.coerceIn(15, 1440)
        val clampedMute = muteHours.coerceIn(1, 720)
        val outcome = proactiveEngine.restraintGate.applyFeedback(
            signalId = signalId,
            topicKey = topicKey,
            action = action,
            nowEpochMs = nowEpochMs,
            muteHours = clampedMute,
        ) {
            if (action == ProactiveFeedbackAction.MUTE_TOPIC) {
                val loops = orchestrationStore.openLoops
                val matching = loops.listLoops(OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES).filter {
                    if (event.privateAudienceOnly) it.authRef != null && "mail:watch:${it.authRef}" == topicKey
                    else it.authRef == null && it.details.topicKey == topicKey
                }
                val target = matching.singleOrNull() ?: matching.singleOrNull { it.anchorEventId == event.replyTo?.eventId }
                if (target != null) loops.closeLoop(target.id, app.amber.cloud.orchestration.OpenLoopRecord.STATUS_MUTED, nowEpochMs)
            }
            if (action == ProactiveFeedbackAction.SNOOZE) {
                proactiveWakeupStore.upsertSnooze(
                    originSignalId = signalId,
                    title = title,
                    detail = event.text.take(1_000),
                    checkPrompt = meta?.checkPrompt,
                    triggerAtEpochMs = nowEpochMs + clampedSnooze * 60_000L,
                    nowEpochMs = nowEpochMs,
                )
            }
        }

        if (action == ProactiveFeedbackAction.DISMISS || action == ProactiveFeedbackAction.MUTE_TOPIC) {
            orchestrationStore.dialogue.recordProactiveDismissal(
                signalId = signalId,
                action = action.wire,
                nowEpochMs = nowEpochMs,
            )
        }

        if (outcome.applied) {
            val summary = when (action) {
                ProactiveFeedbackAction.OPENED -> "用户已打开卡片"
                ProactiveFeedbackAction.REPLIED -> "用户已交由 Amber 处理"
                ProactiveFeedbackAction.DISMISS -> "用户忽略了该卡片"
                ProactiveFeedbackAction.SNOOZE -> "已延后 $clampedSnooze 分钟再提醒"
                ProactiveFeedbackAction.MUTE_TOPIC -> "已静音该话题 $clampedMute 小时"
            }
            proactiveRunHistoryStore.record(
                signalId = signalId,
                category = category,
                topicKey = topicKey,
                title = if (event.privateAudienceOnly) "私人跟进" else title,
                outcome = "feedback_${action.wire}",
                summary = summary,
                timestampEpochMs = nowEpochMs,
            )
        }

        return ProactiveFeedbackResult.Applied(
            action = action,
            applied = outcome.applied,
            wakeupId = if (action == ProactiveFeedbackAction.SNOOZE) {
                proactiveWakeupStore.get(ProactiveWakeupStore.deterministicSnoozeId(signalId))?.id
            } else null,
            mutedUntilEpochMs = outcome.mutedUntilEpochMs,
        )
    }

    internal fun buildProactiveActPrompt(event: DialogueEvent): String {
        val checkPrompt = event.proactive?.checkPrompt?.trim()?.takeIf { it.isNotEmpty() }
        if (checkPrompt != null) return CredentialRedactor.redact(checkPrompt).take(2_000)
        val title = event.proactive?.title?.trim()?.takeIf { it.isNotEmpty() } ?: "主动提醒"
        return CredentialRedactor.redact("关于这条主动提醒「$title」，请帮我处理：\n\n" + event.text.take(600))
    }

    private fun resolveProactiveSourceLabel(delta: L1Outcome.PassedWithDelta): String = when {
        delta.bypassL2ForScheduledBriefing -> "晨报"
        delta.wakeupId != null -> "提醒"
        delta.topicKey.startsWith("watchtower:") -> "网页监控"
        delta.topicKey.startsWith("webhook:") -> "Webhook"
        delta.topicKey.startsWith("calendar:") || delta.topicKey.startsWith("prep:event:") -> "日程"
        delta.topicKey.startsWith("prep:overdue_reminders:") || delta.topicKey.startsWith("todo:due:") -> "待办"
        delta.topicKey == ProactiveInsightCheckinSource.CHECKIN_TOPIC -> "留言"
        delta.topicKey.startsWith("insight:") -> "洞察留言"
        delta.category == TriggerCategory.MEMORY_COMMITMENT -> "承诺提醒"
        delta.category == TriggerCategory.TASK_LIFECYCLE -> "任务更新"
        delta.category == TriggerCategory.EDGE_NODE_EVENT -> "设备事件"
        else -> "主动提醒"
    }.take(24)

    internal suspend fun deliverProactiveCardToOwner(
        pushed: ProactiveRunResult.PushedAtL3,
        nowMs: Long = clockMs(),
        personalKind: String? = null,
    ): ProactiveRunResult.PushedAtL3 {
        val checkin = personalKind != null
        val card = pushed.card.copy(
            title = CredentialRedactor.redact(pushed.card.title).trim().ifBlank { "Amber 主动提醒" }.take(100),
            markdownBody = CredentialRedactor.redact(pushed.card.markdownBody),
        )
        val delta = pushed.l1Delta
        val signalId = delta.signalId
        var firstReceipt: OutboundReceipt? = pushed.receipt

        // 1. Persist the card before notifying; the event ID also protects delivery on replay.
        val safeTopicKey = CredentialRedactor.redact(delta.topicKey).take(160)
        val safeCheckPrompt = delta.checkPrompt?.trim()?.takeIf { it.isNotEmpty() }
            ?.let { CredentialRedactor.redact(it).take(2_000) }
        val urgencyWire = when (pushed.restraintVerdict.urgency) {
            ProactiveUrgency.URGENT -> "urgent"
            ProactiveUrgency.DIGEST -> "digest"
            ProactiveUrgency.NORMAL -> "normal"
        }
        if (delta.requiresPrivateConversation) return pushed
        if (checkin && (pushed.restraintVerdict.silentNoteOnly || proactiveEngine.restraintGate.quietHours.isInQuietHours(nowMs))) {
            return pushed
        }
        val eventId = "proactive:$signalId"
        val candidate = DialogueEvent(
            id = eventId,
            kind = DialogueEventKinds.PROACTIVE_MESSAGE,
            role = "assistant",
            text = card.markdownBody.take(4_000),
            omitOriginSuffix = checkin,
            sourceKind = personalKind,
            voiceMessage = when {
                delta.approvalToolCallId != null || pushed.restraintVerdict.silentNoteOnly ||
                    proactiveEngine.restraintGate.quietHours.isInQuietHours(nowMs) -> null
                delta.wakeupId?.let(proactiveWakeupStore::get)?.asVoice == true ->
                    DialogueVoiceMessage.from(delta.deltaSummary, pureVoice = card.markdownBody == delta.deltaSummary)
                else -> coroutineContext[ProactiveVoices]?.bySignal?.remove(signalId)
            },
            topicId = eventId,
            workItemId = null,
            conversationId = null,
            proactive = ProactiveEventMeta(
                signalId = signalId,
                topicKey = safeTopicKey,
                category = delta.category.name,
                title = card.title,
                urgency = urgencyWire,
                silent = pushed.restraintVerdict.silentDelivery,
                sourceLabel = if (checkin) "留言" else resolveProactiveSourceLabel(delta),
                actions = when {
                    delta.approvalToolCallId != null -> emptyList()
                    checkin -> listOf("mute")
                    else -> listOf("act", "snooze", "mute")
                },
                checkPrompt = safeCheckPrompt,
                wakeupId = delta.wakeupId,
                originSignalId = delta.originSignalId,
                expiresAtMs = delta.expiresAtEpochMs,
            ),
        )
        val proactiveEvent = try {
            orchestrationStore.dialogue.appendProactive(
                candidate, nowMs,
                voiceLimit = proactiveEngine.restraintGate.budgetConfig.dailyMaxPushes,
                quietSinceMs = if (personalKind == ProactiveInsightCheckinSource.CATEGORY_SPONTANEOUS) {
                    nowMs - ProactiveInsightCheckinSource.CHAT_SILENCE_MS
                } else null,
                expectedChatHeadId = if (personalKind == ProactiveInsightCheckinSource.CATEGORY_SELF_WAKEUP) {
                    coroutineContext[ProactiveVoices]?.wakeupChatHeadId ?: return pushed
                } else null,
            ) ?: return pushed
        } catch (ce: CancellationException) {
            throw ce
        } catch (e: Exception) {
            runCatching {
                orchestrationStore.appendDiagnosticEvent(
                    sessionId = PRIMARY_CONVERSATION_ID.toString(),
                    workItemId = null,
                    kind = "proactive_event_write_failed",
                    detail = CredentialRedactor.redact("signalId=$signalId, error=${e.message ?: e::class.simpleName}"),
                    nowMs = System.currentTimeMillis(),
                )
            }
            // Fail closed: never deliver externally when durable event persistence fails.
            return pushed.copy(durablyRecorded = false)
        }

        // 1b. Publish real-time proactive.whisper event for paired devices on `/v2/devices/self/events`
        if (!(delta.topicKey.startsWith("insight:") && pushed.restraintVerdict.silentNoteOnly)) runCatching {
            val summaryLine = card.markdownBody
                .lineSequence()
                .map { it.trim().removePrefix("**摘要**：").removePrefix("**摘要**:").trim() }
                .firstOrNull { it.isNotEmpty() }
                ?: card.title
            gatewayState.deviceEventBus.publish(
                type = app.amber.cloud.gateway.DeviceEventTypes.PROACTIVE_WHISPER,
                sourceDeviceId = "cloud-daemon",
                sourceDeviceName = "Amber 云端",
                sourcePlatform = "cloud",
                entityId = signalId,
                payload = buildJsonObject {
                    put("signalId", signalId)
                    put("title", redactContinuityText(card.title).take(160))
                    put("summary", redactContinuityText(summaryLine).take(220))
                    put("markdownBody", redactContinuityText(card.markdownBody).take(1_200))
                    put("category", delta.category.name)
                    put("urgency", urgencyWire)
                    put("sourceLabel", candidate.proactive?.sourceLabel)
                    put("topicKey", safeTopicKey)
                    delta.wakeupId?.let { put("wakeupId", it) }
                },
            )
        }

        // 2. Record the proactive card in the primary timeline so context is continuous across restarts
        val deterministicMsgId = Uuid.parse(UUID.nameUUIDFromBytes(eventId.toByteArray()).toString())
        routerIngress.recordReply(
            PRIMARY_CONVERSATION_ID.toString(),
            if (checkin) proactiveEvent.historyText()
            else "【主动提醒 · ${card.title}】\n${proactiveEvent.voiceMessage?.historyText(card.markdownBody) ?: card.markdownBody}",
            messageId = deterministicMsgId,
            createPrimaryIfMissing = true,
        )

        // 3. Dispatch outbound card to IM connectors and push gateways ONLY when not silentNoteOnly (Q6 解耦)
        if (!pushed.restraintVerdict.silentNoteOnly) {
            if (!checkin && !delta.includesNotificationContext) for ((kind, connector) in connectors) {
                val ownerChatId = ownerBinding.getOwnerDirectChatId(kind.wireName) ?: continue
                val outbound = OutboundMessage(
                    channel = kind,
                    chatId = ownerChatId,
                    text = card.markdownBody,
                    conversationId = PRIMARY_CONVERSATION_ID.toString(),
                    silent = pushed.restraintVerdict.silentDelivery,
                    card = card,
                    idempotencyKey = "proactive:$signalId:${kind.wireName}",
                )
                val receipt = try {
                    connector.sendWithReceipt(outbound)
                } catch (e: CancellationException) {
                    throw e
                } catch (_: Exception) {
                    OutboundReceipt(false, kind.wireName, outbound.idempotencyKey.orEmpty(), note = "proactive_delivery_failed")
                }
                if (firstReceipt == null) {
                    firstReceipt = receipt
                }
            }

            val hidePreview = checkin || delta.includesNotificationContext || proactiveEngine.restraintGate.statusSnapshot(clockMs()).pushHidePreview
            gatewayState.sendToPairedAppleDevices(
                "proactive-push-failed",
                urgent = pushed.restraintVerdict.urgency == ProactiveUrgency.URGENT,
            ) { device ->
                if (delta.topicKey.startsWith("insight:") && pushed.restraintVerdict.silentDelivery &&
                    device.resolvedPushProvider() == "hms") return@sendToPairedAppleDevices null
                gatewayState.buildProactivePushPayload(
                    device = device,
                    signalId = signalId,
                    silentDelivery = pushed.restraintVerdict.silentDelivery,
                    urgency = pushed.restraintVerdict.urgency,
                    cardTitle = card.title,
                    cardBody = card.markdownBody,
                    hidePreview = hidePreview,
                )
            }
        }

        return pushed.copy(card = card, receipt = firstReceipt, durablyRecorded = true)
    }

    // Retained synchronous entry for existing direct callers and the P1 approval lifecycle.
    // Registered IM connectors use CloudRouterIngress and never run this model/tool loop.
    override suspend fun handleInbound(message: InboundMessage): OutboundMessage {
        val convId = resolveConversationId(message)

        // Group chat RBAC: default only responds to OWNER unless explicitly mentioned by collaborator
        if (message.scope == ConversationScope.GROUP && message.senderRole == SenderRole.GUEST) {
            return OutboundMessage(
                channel = message.channel,
                chatId = message.chatId,
                threadId = message.threadId,
                replyToMessageId = message.messageId,
                text = "当前群聊仅响应已绑定的主人或授权协作者。",
                conversationId = convId.toString(),
            )
        }

        // Defect #2: If this conversation had an unfinished waiting tool call, interrupting with a
        // new user message transitions it to INTERRUPTED and wipes its ephemeral secret!
        interruptWaitingRunsForConversation(convId)

        val existing = conversationStorage.loadConversation(convId)
            ?: Conversation(
                id = convId,
                assistantId = DEFAULT_ASSISTANT_ID,
                title = if (convId == PRIMARY_CONVERSATION_ID) "主时间线" else "会话-${message.chatId}",
                messageNodes = emptyList(),
            )

        val profile = if (message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER) {
            agentRegistry.get(agentRouting.select(message.text, convId.toString()).agentId)
        } else null
        val memoryAgentId = profile?.id?.takeUnless { it == MAIN_AGENT_ID } ?: GLOBAL_MEMORY_AGENT_ID

        val ruleConversationId = orchestrationStore.dialogue.ruleConversationId(message.channel.wireName, message.messageId, convId.toString())
        // Auto-extract explicit memory directive & proposed procedural rules in direct owner chat
        if (message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER) {
            ownerBinding.bindOwnerDirectly(message.channel.wireName, message.senderId, message.chatId)
            if (existing.memoryMode == ConversationMemoryMode.ENABLED) {
                extractExplicitMemoryIfPresent(message.text, convId.toString(), memoryAgentId)
                // Always creates a `proposed` rule card only; never auto-activates on a single correction.
                runCatching {
                    proceduralRuleStore.proposeFromCorrection(
                        userText = message.text,
                        scope = "conversation:$ruleConversationId",
                        sourceEventId = message.messageId,
                    )
                }
            }
        }

        val redactedUserText = CredentialRedactor.redact(message.text)
        val userMsg = UIMessage.user(redactedUserText)
        val withUserNodes = existing.messageNodes + userMsg.toMessageNode()
        val afterUserSave = conversationStorage.saveConversation(
            existing.copy(
                messageNodes = withUserNodes,
                updateAt = Clock.System.now(),
            )
        )

        val currentMessages = afterUserSave.messageNodes.map { it.currentMessage }

        // Defect #6: Run compaction check (enforces minDeltaMessages and routine vs forced split)
        contextManager.compactIfNeeded(
            conversationId = convId.toString(),
            messages = currentMessages,
            contextWindowTokens = contextWindowTokens,
        )

        val isSpecialist = profile != null && profile.id != MAIN_AGENT_ID
        val promptMemoryPolicy = if (isSpecialist) AgentMemoryPolicy.HUB_ISOLATED
            else profile?.memoryPolicy ?: AgentMemoryPolicy.SHARED_WITH_GLOBAL
        val rendererVersion = promptRendererVersion()
        val recalledMemories = if (existing.memoryMode != ConversationMemoryMode.ENABLED) emptyList() else if (isSpecialist || (message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER)) {
            memoryStore.recallForPrompt(
                message.text, agentId = memoryAgentId, memoryPolicy = promptMemoryPolicy,
                stableCoreForPrompt = rendererVersion == PromptRendererVersion.V2,
            )
        } else {
            // In group chats, shield CORE personal memories from non-owner prompts
            memoryStore.recallForPrompt(message.text).filter { it.scope != MemoryScope.CORE }
        }

        val activeRules = if (promptMemoryPolicy == AgentMemoryPolicy.HUB_ISOLATED) {
            emptyList()
        } else {
            proceduralRuleStore.selectActiveForInjection(
                conversationId = ruleConversationId,
                recordHit = true,
            )
        }

        val devicePresenceSummary = if (message.scope == ConversationScope.DIRECT && message.senderRole == SenderRole.OWNER) {
            gatewayState.deviceContextStore.formatLivePresencePromptSummary(
                pairedDevices = runCatching { gatewayState.loadDevicesStrict() }.getOrDefault(emptyList()),
                nowEpochMs = clockMs(),
            )
        } else null

        val executionScope = if (message.senderRole == SenderRole.OWNER && (profile == null || profile.id == MAIN_AGENT_ID)) {
            ExecutionScope.MAIN_AGENT
        } else {
            ExecutionScope.SUBAGENT
        }
        val turnPrincipal: CloudPrincipal = if (message.senderRole == SenderRole.OWNER) {
            CloudPrincipal.OwnerUser(message.senderId, message.channel.wireName)
        } else {
            CloudPrincipal.ExternalCaller(message.channel.wireName, message.senderId)
        }
        val staticTools = toolRegistry.declaredTools(executionScope, turnPrincipal).filter { tool ->
            if (tool.name in ToolRiskPolicy.controlTools) {
                // data_manage needs the native paired sender, not an IM display name.
                !isSpecialist && message.scope == ConversationScope.DIRECT && tool.name != "data_manage" &&
                    tool.name in allowedControls &&
                    (tool.name != "memory_tool" || existing.memoryMode == ConversationMemoryMode.ENABLED)
            } else profile == null || tool.name in agentRegistry.effectiveTools(profile)
        }

        val availableTools = if (executionScope == ExecutionScope.MAIN_AGENT)
            staticTools + toolRegistry.namedTools(MAIN_AGENT_ID, staticTools.map { it.name }.toSet() - "process_run")
        else staticTools
        // Defect #7 & full window budget: authoritative current-turn SYSTEM prefix + tool schemas + Layer 5 dynamic envelope.
        val preparedMessages = contextManager.prepareRequestMessages(
            systemPrompt = soulStore.renderDirectSystemPrompt(
                memoryPolicy = promptMemoryPolicy,
                extraInstructions = profile?.instructions.orEmpty(),
                activeRules = activeRules,
                rendererVersion = rendererVersion,
            ),
            memories = recalledMemories,
            conversationId = convId.toString(),
            historyMessages = currentMessages,
            tokenBudget = contextWindowTokens,
            devicePresenceSummary = devicePresenceSummary,
            tools = availableTools,
            rendererVersion = rendererVersion,
        )
        val assistantReply = modelClient.generateReply(preparedMessages, availableTools)

        val toolCalls = assistantReply.getTools()
        if (toolCalls.isEmpty()) {
            val safeAssistant = sanitizeAssistantMessage(assistantReply)
            val completed = conversationStorage.saveConversation(
                afterUserSave.copy(
                    messageNodes = afterUserSave.messageNodes + safeAssistant.toMessageNode(),
                    updateAt = Clock.System.now(),
                )
            )
            conversationTagger.enqueue(completed, memoryAgentId)
            return OutboundMessage(
                channel = message.channel,
                chatId = message.chatId,
                threadId = message.threadId,
                replyToMessageId = message.messageId,
                text = safeAssistant.toText(),
                conversationId = convId.toString(),
            )
        }

        // Handle tool calls in the assistant response
        val toolCall = toolCalls.first()
        require(availableTools.any { it.name == toolCall.toolName }) { "Agent 未获授该工具" }
        val parsedArgs = runCatching {
            json.parseToJsonElement(toolCall.input.ifBlank { "{}" }).jsonObject
        }.getOrDefault(JsonObject(emptyMap()))

        val risk = toolRegistry.riskLevel(toolCall.toolName, parsedArgs)
        val highRisk = risk == ToolRiskLevel.L3
        val write = if (toolCall.toolName in ToolRiskPolicy.controlTools) risk != ToolRiskLevel.L1 else isWriteTool(toolCall.toolName)
        val requiresApproval = highRisk || (!autoApproveOrdinaryTools && write)
        if (requiresApproval) {
            // Defect #2 & #4: Stash raw args in encrypted ephemeral memory, persist only redacted args!
            val redactedArgsJson = approvalHelper.stashPendingToolArgs(toolCall.toolCallId, parsedArgs)
            val pendingToolPart = toolCall.copy(
                input = redactedArgsJson,
                approvalState = ToolApprovalState.Pending,
                output = emptyList(),
            )
            val pendingAssistantMsg = assistantReply.copy(
                parts = assistantReply.parts.map {
                    if (it is UIMessagePart.Tool && it.toolCallId == toolCall.toolCallId) pendingToolPart else it
                }
            )
            conversationStorage.saveConversation(
                afterUserSave.copy(
                    messageNodes = afterUserSave.messageNodes + pendingAssistantMsg.toMessageNode(),
                    updateAt = Clock.System.now(),
                )
            )

            val runId = UUID.randomUUID().toString().lowercase()
            val sessionKey = "amber:$runId"
            val nowSec = CloudGatewayState.nowEpochSeconds()
            pendingRunsBySessionKey[sessionKey] = PendingRunRecord(
                runId = runId,
                sessionKey = sessionKey,
                conversationId = convId,
                toolCallId = toolCall.toolCallId,
                toolName = toolCall.toolName,
                highRisk = highRisk,
                principal = turnPrincipal,
                scope = executionScope,
                status = AgentRunStatus.AWAITING_PERMISSION,
            )
            val approvalPreview = toolRegistry.approvalPreview(toolCall.toolName, parsedArgs, targetDevice = "cloud-daemon", cloudExecution = true)
            approvalHelper.upsertPendingApprovalSession(
                sessionKey = sessionKey,
                agent = "amber",
                subject = afterUserSave.title.ifBlank { "主时间线" },
                summary = redactedUserText.take(80),
                origin = "interactive",
                conversationId = convId.toString(),
                toolCallId = toolCall.toolCallId,
                toolName = toolCall.toolName,
                redactedArgsJson = redactedArgsJson,
                highRisk = highRisk,
                nowSec = nowSec,
                riskLevel = approvalPreview.riskLevel,
                targetDevice = approvalPreview.targetDevice,
                targetSummary = approvalPreview.targetSummary,
                diffPreview = approvalPreview.diffPreview,
                requiresLocalApproval = approvalPreview.requiresLocalApproval,
            )
            val card = ChannelApprovalCard(
                sessionKey = sessionKey,
                toolCallId = toolCall.toolCallId,
                toolName = toolCall.toolName,
                redactedDetail = redactedArgsJson,
                highRisk = highRisk,
                allowApproveInChannel = false,
                riskLevel = approvalPreview.riskLevel,
                targetDevice = approvalPreview.targetDevice,
                targetSummary = approvalPreview.targetSummary,
                diffPreview = approvalPreview.diffPreview,
                requiresLocalApproval = approvalPreview.requiresLocalApproval,
            )
            val notice = if (highRisk) {
                "正在等待你在已配对且已解锁的原生 App 前台核对批准高风险工具 `${toolCall.toolName}`（当前通道仅可点拒绝）。"
            } else {
                "工具 `${toolCall.toolName}` 等待确认。"
            }
            return OutboundMessage(
                channel = message.channel,
                chatId = message.chatId,
                threadId = message.threadId,
                replyToMessageId = message.messageId,
                text = notice,
                conversationId = convId.toString(),
                approvalCard = card,
            )
        }

        // Auto-executable read-only tool
        val outputElement = try {
            toolRegistry.executeGate(toolCall.toolName, parsedArgs, executionScope, principal = turnPrincipal,
                visible = availableTools.map { it.name }.toSet(), conversationId = convId.toString(),
                autoApproveWrites = autoApproveOrdinaryTools)
        } finally {
            vault.wipePendingToolArgs(toolCall.toolCallId)
        }
        val redactedOutput = CredentialRedactor.redact(outputElement.toString())
        val executedToolPart = toolCall.copy(
            input = CredentialRedactor.redact(toolCall.input),
            approvalState = ToolApprovalState.Auto,
            output = listOf(UIMessagePart.Text(redactedOutput)),
        )
        val executedAssistantMsg = assistantReply.copy(
            parts = assistantReply.parts.map {
                if (it is UIMessagePart.Tool && it.toolCallId == toolCall.toolCallId) executedToolPart else it
            }
        )
        conversationStorage.saveConversation(
            afterUserSave.copy(
                messageNodes = afterUserSave.messageNodes + executedAssistantMsg.toMessageNode(),
                updateAt = Clock.System.now(),
            )
        )
        return OutboundMessage(
            channel = message.channel,
            chatId = message.chatId,
            threadId = message.threadId,
            replyToMessageId = message.messageId,
            text = executedAssistantMsg.toText().ifBlank { redactedOutput },
            conversationId = convId.toString(),
        )
    }

    override suspend fun handleChannelDecision(
        channel: ChannelKind,
        senderId: String,
        sessionKey: String,
        toolCallId: String,
        allow: Boolean,
    ): ChannelDecisionOutcome {
        val resolvedSessionKey = sessionKey.trim().ifEmpty {
            pendingRunsBySessionKey.values.firstOrNull { it.toolCallId == toolCallId }?.sessionKey
                ?: orchestrationStore.findPendingApprovalByToolCall(toolCallId)?.let {
                    orchestrationKernel.v2ApprovalSessionKey(it.workItemId, it.id)
                }.orEmpty()
        }
        val result = gatewayState.processDecision(
            sessionKey = resolvedSessionKey,
            toolCallId = toolCallId,
            allow = allow,
            actorDevice = "${channel.wireName}:$senderId",
            // IM channels are NEVER a trusted native foreground approval surface!
            trustedForegroundSource = false,
        )
        return ChannelDecisionOutcome(
            httpStatus = result.status,
            outcome = result.outcome,
            error = result.error,
        )
    }

    /**
     * Explicit lifecycle termination helpers ensuring all 6 terminal paths wipe stashed credentials.
     */
    suspend fun cancelPendingRun(sessionKey: String): Boolean =
        terminatePendingRun(sessionKey, AgentRunStatus.CANCELLED, "cancelled")

    suspend fun markRunOutcomeUnknown(sessionKey: String): Boolean =
        terminatePendingRun(sessionKey, AgentRunStatus.OUTCOME_UNKNOWN, "outcome_unknown")

    private suspend fun terminatePendingRun(
        sessionKey: String,
        targetStatus: AgentRunStatus,
        reason: String,
    ): Boolean {
        val pending = pendingRunsBySessionKey.remove(sessionKey) ?: return false
        // Always wipe ephemeral secret on terminal/interruption transition (Defect #2)
        approvalHelper.wipePendingToolArgs(pending.toolCallId)
        approvalHelper.updateStoredToolOutcome(
            conversationId = pending.conversationId,
            toolCallId = pending.toolCallId,
            approvalState = ToolApprovalState.Denied(reason),
            outputJson = buildJsonObject {
                put("ok", false)
                put("status", targetStatus.wireName)
                put("reason", reason)
            }.toString(),
        )
        approvalHelper.clearApprovalSession(
            sessionKey = sessionKey,
            nextState = "stopped",
            abnormal = targetStatus != AgentRunStatus.COMPLETED,
        )
        return true
    }

    internal suspend fun interruptWaitingRunsForConversation(conversationId: Uuid) {
        val matching = pendingRunsBySessionKey.values.filter { it.conversationId == conversationId }
        for (pending in matching) {
            terminatePendingRun(pending.sessionKey, AgentRunStatus.INTERRUPTED, "interrupted_by_new_message")
        }
    }

    // Keep the raw arguments in the suspended call. Only a redacted preview leaves this process.
    private suspend fun confirmControl(name: String, args: JsonObject, conversationId: String): Boolean {
        val key = "amber:" + UUID.randomUUID()
        val callId = UUID.randomUUID().toString()
        val approved = CompletableDeferred<Boolean>()
        val preview = toolRegistry.approvalPreview(name, args, cloudExecution = true)
        controlApprovals[key] = callId to approved
        try {
            approvalHelper.upsertPendingApprovalSession(
                sessionKey = key, subject = "云端管理", summary = "请确认这次变更", origin = "interactive",
                conversationId = conversationId, toolCallId = callId, toolName = name,
                redactedArgsJson = CredentialRedactor.redact(args.toString()),
                highRisk = preview.riskLevel == ToolRiskLevel.L3.wireName,
                riskLevel = preview.riskLevel, targetDevice = preview.targetDevice,
                targetSummary = preview.targetSummary, diffPreview = preview.diffPreview,
                requiresLocalApproval = preview.requiresLocalApproval,
            )
            return withTimeoutOrNull(120_000L) { approved.await() } == true
        } finally {
            controlApprovals.remove(key)
            approvalHelper.clearApprovalSession(key, if (approved.isCompleted) "completed" else "stopped")
        }
    }

    private suspend fun onGatewayDecision(
        sessionKey: String,
        toolCallId: String,
        allow: Boolean,
    ): Boolean {
        controlApprovals[sessionKey]?.let { (expectedId, decision) ->
            return toolCallId == expectedId && decision.complete(allow)
        }
        val pending = pendingRunsBySessionKey.remove(sessionKey) ?: return false
        if (pending.toolCallId != toolCallId) {
            approvalHelper.wipePendingToolArgs(pending.toolCallId)
            return false
        }
        return try {
            if (allow) {
                val rawArgs = approvalHelper.consumePendingToolArgs(toolCallId) ?: JsonObject(emptyMap())
                val outputElement = toolRegistry.executeGate(
                    toolName = pending.toolName,
                    args = rawArgs,
                    scope = pending.scope,
                    principal = pending.principal,
                    conversationId = pending.conversationId.toString(),
                    approvalGrant = if (pending.toolName in ToolRiskPolicy.controlTools) {
                        val once = java.util.concurrent.atomic.AtomicBoolean()
                        CloudToolRegistry.ApprovalGrant(pending.conversationId.toString(), toolCallId,
                            pending.toolName, approvalHelper.argsDigest(rawArgs)) { once.compareAndSet(false, true) }
                    } else null,
                )
                val redactedOutput = CredentialRedactor.redact(outputElement.toString())
                approvalHelper.updateStoredToolOutcome(
                    conversationId = pending.conversationId,
                    toolCallId = toolCallId,
                    approvalState = ToolApprovalState.Approved,
                    outputJson = redactedOutput,
                )
                approvalHelper.clearApprovalSession(sessionKey = sessionKey, nextState = "completed")
            } else {
                approvalHelper.wipePendingToolArgs(toolCallId)
                approvalHelper.updateStoredToolOutcome(
                    conversationId = pending.conversationId,
                    toolCallId = toolCallId,
                    approvalState = ToolApprovalState.Denied("denied_by_user"),
                    outputJson = buildJsonObject {
                        put("ok", false)
                        put("status", "denied")
                    }.toString(),
                )
                approvalHelper.clearApprovalSession(sessionKey = sessionKey, nextState = "completed")
            }
            true
        } finally {
            // Guarantee credential wipe on both approve and deny paths (Defect #2)
            approvalHelper.wipePendingToolArgs(toolCallId)
        }
    }

    /**
     * Exports a conversation JSON snapshot while scrubbing any credentials (Defect #3 & C4).
     */
    suspend fun exportConversationRedacted(conversationId: Uuid = PRIMARY_CONVERSATION_ID): String? {
        val conv = conversationStorage.loadConversation(conversationId) ?: return null
        val raw = app.amber.core.agent.utils.JsonInstant.encodeToString(Conversation.serializer(), conv)
        return CredentialRedactor.redact(raw)
    }

    private fun isWriteTool(toolName: String): Boolean {
        val def = toolRegistry.get(toolRegistry.permission(toolName)) ?: return true
        return def.highRisk || def.effect == ToolEffect.SIDE_EFFECT
    }

    private fun sanitizeAssistantMessage(message: UIMessage): UIMessage {
        return message.copy(
            parts = message.parts.map { part ->
                when (part) {
                    is UIMessagePart.Text -> part.copy(text = CredentialRedactor.redact(part.text))
                    is UIMessagePart.Reasoning -> part.copy(reasoning = CredentialRedactor.redact(part.reasoning))
                    else -> part
                }
            }
        )
    }

    internal fun extractExplicitMemoryIfPresent(text: String, conversationId: String, agentId: String = GLOBAL_MEMORY_AGENT_ID) {
        val trimmed = text.trim().replace(Regex("^@[^\\s，,:：]+[\\s，,:：]+"), "")
        val prefixes = listOf("记住：", "记住:", "请记住：", "请记住:", "remember:", "remember ")
        val matchedPrefix = prefixes.firstOrNull { trimmed.startsWith(it, ignoreCase = true) } ?: return
        val fact = trimmed.substring(matchedPrefix.length).trim()
        if (fact.isNotEmpty() && !CredentialRedactor.isPlaceholderCredential(fact)) {
            runCatching {
                memoryStore.upsertMemory(
                    content = fact,
                    scope = MemoryScope.LONG_TERM,
                    kind = MemoryKind.NOTE,
                    sourceConversationId = conversationId,
                    agentId = agentId,
                )
            }
        }
    }

    private fun registerBuiltinTools() {
        toolRegistry.register(CloudAppConfigTool.definition(this))
        toolRegistry.register(CloudDataManageTool.definition(this))
        CloudBuiltinTools.registerAll(
            toolRegistry = toolRegistry,
            conversationStorage = conversationStorage,
            contextManager = contextManager,
            memoryStore = memoryStore,
            vault = vault,
            workspaceDir = workspaceDir,
            deviceContextStore = gatewayState.deviceContextStore,
            healthSyncStore = gatewayState.healthSyncStore,
            deviceToolMailbox = gatewayState.deviceToolMailbox,
            pairedIosDevicesProvider = { gatewayState.loadDevicesStrict() },
            deviceToolExecutor = deviceToolExecutor,
            proactiveMonitorStore = proactiveMonitorStore,
            proactiveWebhookStore = proactiveWebhookStore,
            proactiveWakeupStore = proactiveWakeupStore,
            proactiveZoneIdProvider = { proactiveEngine.restraintGate.budgetConfig.zoneId },
            proactiveClockMs = clockMs,
            dialogue = orchestrationStore.dialogue,
        )
    }
}
