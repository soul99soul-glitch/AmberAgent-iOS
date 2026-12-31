package app.amber.cloud.gateway

import app.amber.cloud.config.CloudDaemonConfig
import app.amber.cloud.config.ConfigurationApiException
import app.amber.cloud.config.PairingBootstrapSnapshot
import app.amber.cloud.orchestration.CloudWorkItemRecord
import app.amber.cloud.orchestration.ScheduledUi
import app.amber.cloud.orchestration.WorkItemState
import app.amber.cloud.orchestration.DialogueEvent
import app.amber.cloud.orchestration.isVisibleTo
import app.amber.cloud.proactive.ProactiveUrgency
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.EnvelopeCredentialVault
import app.amber.core.native.AmberNativeBridge
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.io.Closeable
import java.io.File
import java.nio.channels.FileChannel
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.StandardOpenOption
import java.security.SecureRandom
import java.time.Instant
import java.time.ZoneId
import java.util.Base64
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import kotlin.coroutines.AbstractCoroutineContextElement
import kotlin.coroutines.CoroutineContext
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull

internal class DecisionActorContext(val actorDevice: String) : AbstractCoroutineContextElement(Key) {
    companion object Key : CoroutineContext.Key<DecisionActorContext>
}

@Serializable
data class GatewayIdentity(
    val id: String,
    val name: String,
)

@Serializable
data class PairingTicket(
    val secretHash: String,
    val expiresAt: Double,
)

@Serializable
data class PairedDevice(
    val id: String,
    val name: String,
    val platform: String,
    val tokenHash: String,
    val pushToken: String? = null,
    val pushEnvironment: String? = null,
    val pushProvider: String? = null,
    val pushAppId: String? = null,
    val pairedAt: Double,
    val lastSeenAt: Double,
    val protocolVersion: Int = 1,
    val nodeRole: String = "hybrid",
    val trustedApprovalSurface: Boolean = true,
    val nameCustomized: Boolean = false,
    val peerDirect: PeerDirectIdentityInfo? = null,
    val features: List<String> = emptyList(),
) {
    fun resolvedPushProvider(): String? {
        val explicit = pushProvider?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (explicit in CompositePushSender.VALID_PROVIDERS) return explicit
        return CompositePushSender.providerForPlatform(platform)
    }
}

@Serializable
data class PendingApprovalDto(
    val toolCallId: String,
    val tool: String,
    val detail: String? = null,
    val highRisk: Boolean,
    val riskLevel: String? = null,
    val targetDevice: String? = null,
    val targetSummary: String? = null,
    val diffPreview: String? = null,
    val requiresLocalApproval: Boolean? = null,
) {
    // Stage 2-B reads these display keys in the status and board cards.
    val summary = targetSummary
    val targetDeviceName = targetDevice
}

private val PendingApprovalDto.needsLocalDecision: Boolean
    get() = requiresLocalApproval == true ||
        (targetDevice != null && targetDevice != "cloud-daemon" && (riskLevel == "L3" || (riskLevel == null && highRisk)))

@Serializable
data class SessionDto(
    val key: String,
    val agent: String = "amber",
    val subject: String,
    val summary: String? = null,
    val origin: String = "headless",
    val host: String? = null,
    val state: String,
    val waitReason: String? = null,
    val abnormal: Boolean = false,
    val monitored: Boolean = true,
    val updatedAt: Double,
    val pendingApproval: PendingApprovalDto? = null,
    val conversationId: String? = null,
) {
    val isOpen: Boolean
        get() = state == "running" || state == "waiting" || state == "stalled"
}

@Serializable
data class HealthSnapshotDto(
    val sampledAt: Double,
    val diskFreeBytes: Long,
    val batteryPercent: Int? = null,
    val onBattery: Boolean = false,
    val memoryPressure: String = "normal",
    val thermal: String = "nominal",
)

@Serializable
data class StatusResponseDto(
    val gateway: GatewayIdentity,
    val device: DeviceSummaryDto,
    val serverTime: Double,
    val health: HealthSnapshotDto? = null,
    val synaraURL: String? = null,
    val sessions: List<SessionDto>,
    val soulRevision: Long = 0L,
    val memoryRev: Long = 0L,
)

@Serializable
data class DeviceSummaryDto(
    val id: String,
    val name: String,
    val pushRegistered: Boolean,
    val features: List<String> = emptyList(),
)

@Serializable
data class BoardApprovalDto(
    val sessionKey: String,
    val toolCallId: String,
    val tool: String,
    val detail: String? = null,
    val highRisk: Boolean,
    val riskLevel: String? = null,
    val targetDevice: String? = null,
    val targetSummary: String? = null,
    val diffPreview: String? = null,
    val requiresLocalApproval: Boolean? = null,
) {
    // Stage 2-B reads these display keys in the status and board cards.
    val summary = targetSummary
    val targetDeviceName = targetDevice
}

@Serializable
data class BoardItemDto(
    val id: String,
    val kind: String,
    val column: String,
    val title: String,
    val detail: String,
    val updatedAt: Double,
    val scheduleId: String? = null,
    val conversationId: String? = null,
    val nextRunAt: Double? = null,
    val waitingForReply: Boolean = false,
    val failed: Boolean = false,
    val approval: BoardApprovalDto? = null,
    val executionHost: String? = null,
)

@Serializable
data class BoardResponseDto(
    val board: List<BoardItemDto>,
)

@Serializable
data class ScheduleSummaryDto(
    val id: String,
    val name: String,
    val prompt: String = "",
    val rule: String,
    val enabled: Boolean = true,
    val running: Boolean = false,
    val paused: Boolean = false,
    val nextRunAt: Double? = null,
    val lastStatus: String? = null,
    val lastRunAt: Double? = null,
    val autoApprovesHighRisk: Boolean = false,
    val ownerDeviceId: String? = null,
    val intervalMinutes: Int? = null,
    val lastRunDeviceId: String? = null,
    val lastWorkItemId: String? = null,
    val lastSlotEpochSec: Long? = null,
    val lastError: String? = null,
    val executionHost: String? = null,
    val hour: Int? = null,
    val minute: Int? = null,
    val weekdays: List<Int>? = null,
    val uiTemplate: JsonObject? = null,
    val uiTemplateRevision: Int = 0,
    val uiTemplateDisabled: Boolean = false,
    val hasUiTemplate: Boolean = uiTemplate != null,
) {
    fun summary() = if (uiTemplate == null) this else copy(uiTemplate = null, hasUiTemplate = true)
}

@Serializable
data class ScheduleListResponseDto(
    val schedules: List<ScheduleSummaryDto>,
)

@Serializable
data class PushMessagePayload(
    val deviceId: String,
    val platform: String,
    val pushToken: String,
    val title: String,
    val body: String,
    val sessionKey: String? = null,
    val toolCallId: String? = null,
    val category: String? = null,
    val highRisk: Boolean = false,
    val deepLink: String? = null,
    val workItemId: String? = null,
    val silent: Boolean = false,
    val signalId: String? = null,
    val interruptionLevel: String? = null,
    val type: String = "generic",
    val gatewayId: String? = null,
    val pushProvider: String? = null,
    val tag: String? = null,
    val approvalId: String? = null,
    val handoffId: String? = null,
    val handoffKind: String? = null,
    val relayId: String? = null,
    val conversationId: String? = null,
    val isTest: Boolean = false,
    val roundtripId: String? = null,
    val toolName: String? = null,
)

fun interface PushSender {
    suspend fun send(payload: PushMessagePayload): Result<Unit>
}

/**
 * Persistent state and C3 v1/v2 coordinator for `amberd`.
 *
 * Manages:
 * - `identity.json` (Gateway UUID and display name)
 * - `devices.json` (`tokenHash = sha256_hex(token)` only, never plaintext bearer token)
 * - `pairing.json` (single-use 5-minute pairing ticket)
 * - `audit.jsonl` (0600 append-only structured audit log)
 * - `sessions.json` and `schedules.json`
 */
class CloudGatewayState(
    val dataDir: File,
    gatewayNameOverride: String? = null,
    pushSender: PushSender? = null,
    var soulRevisionProvider: () -> Long = { 0L },
    var memoryRevProvider: () -> Long = { 0L },
    internal val clockEpochSeconds: () -> Double = { nowEpochSeconds() },
    sseHeartbeatIntervalMs: Long = CrossDeviceEventBus.DEFAULT_HEARTBEAT_INTERVAL_MS,
    sseRetentionMs: Long = CrossDeviceEventBus.DEFAULT_RETENTION_MS,
    sseMaxRows: Int = CrossDeviceEventBus.DEFAULT_MAX_ROWS,
    private val timezone: ZoneId = CloudDaemonConfig.DEFAULT_ZONE_ID,
) : Closeable {
    @Volatile
    var pushConfigured: Boolean = pushSender != null

    @Volatile
    private var _pushSender: PushSender = pushSender ?: PushSender { Result.failure(IllegalStateException("push_not_configured")) }

    private val pushSlots = Semaphore(4)
    private val deviceCallWakeupCooldownByDevice = ConcurrentHashMap<String, Long>()

    var pushSender: PushSender
        get() = _pushSender
        set(value) {
            _pushSender = value
            pushConfigured = true
        }
    private val json = Json { ignoreUnknownKeys = true; prettyPrint = true; encodeDefaults = true }
    private val compactJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }
    private val eventJson = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }
    private val secureRandom = SecureRandom()

    val identityFile = File(dataDir, "identity.json")
    val devicesFile = File(dataDir, "devices.json")
    val pairingFile = File(dataDir, "pairing.json")
    val auditFile = File(dataDir, "audit.jsonl")
    val sessionsFile = File(dataDir, "sessions.json")
    val schedulesFile = File(dataDir, "schedules.json")
    val tlsIdentityFile = File(dataDir, "tls-identity.p12")
    val deviceContextStore = DeviceContextSnapshotStore(File(dataDir, "device-context"))
    val relayStore = RelayStore(clockMs = { (clockEpochSeconds() * 1_000.0).toLong() })
    val deviceToolMailbox = DeviceToolMailbox(
        relayStore = relayStore,
        clockMs = { (clockEpochSeconds() * 1_000.0).toLong() },
    )
    val todoSyncStore = TodoSyncStore(
        storageFile = File(dataDir, "todos-sync.json"),
        clockMs = { (clockEpochSeconds() * 1_000.0).toLong() },
    )
    val healthSyncStore = HealthSyncStore(
        storageDir = File(dataDir, "health-sync"),
        clockMs = { (clockEpochSeconds() * 1_000.0).toLong() },
    )
    val handoffStore = HandoffStore(relayStore = relayStore, clockMs = { (clockEpochSeconds() * 1_000.0).toLong() })
    val deviceEventBus = DeviceEventBus(clockMs = { (clockEpochSeconds() * 1_000.0).toLong() })
    val sessionCheckpointStore = DeviceSessionCheckpointStore(clockMs = { (clockEpochSeconds() * 1_000.0).toLong() })
    val eventBus = CrossDeviceEventBus(
        dataDir = dataDir,
        clockMs = { (clockEpochSeconds() * 1_000.0).toLong() },
        retentionMs = sseRetentionMs,
        maxRows = sseMaxRows,
        heartbeatIntervalMs = sseHeartbeatIntervalMs,
    )
    internal val chatSyncStore = ChatSyncStore(dataDir)
    @Volatile internal var collabDeliveryEnabled = System.getenv("AMBER_COLLAB_DELIVERY_V1") != "0"
    val macMergeStore = MacGatewayMergeStore(dataDir = dataDir)
    internal var dialogueEventById: ((String) -> DialogueEvent?)? = null
    val orchestrationTracker = WorkItemOrchestrationTracker(clockMs = { (clockEpochSeconds() * 1_000.0).toLong() })

    internal val crossDeviceTasks = CrossDeviceTasks(this)
    val identity: GatewayIdentity

    private val sessions = LinkedHashMap<String, SessionDto>()
    private val schedules = LinkedHashMap<String, ScheduleSummaryDto>()
    private val decisionListeners = mutableListOf<suspend (sessionKey: String, toolCallId: String, allow: Boolean) -> Boolean>()

    data class PendingAskUserRecord(
        val id: String,
        val sessionId: String? = null,
        val workItemId: String? = null,
        val conversationId: String? = null,
        val topicId: String? = null,
        val toolCallId: String,
        val toolName: String = "ask_user",
        val detail: String,
        val question: String,
        val options: List<String>? = null,
        val sourceDeviceId: String? = null,
        val sourcePlatform: String? = null,
        val createdAtMs: Long,
        val expiresAtMs: Long? = null,
        val onAnswer: ((decision: String, answer: String?, reason: String?, actorDeviceId: String) -> Boolean)? = null,
    )

    private val pendingAskUsers = LinkedHashMap<String, PendingAskUserRecord>()
    private val resolvedApprovalStatuses = LinkedHashMap<String, String>()

    init {
        dataDir.mkdirs()
        identity = loadOrCreateIdentity(gatewayNameOverride)
        loadSessionsFromDisk()
        loadSchedulesFromDisk()
        deviceContextStore.purgeExpired()
        healthSyncStore.purgeExpired()
        macMergeStore.reports.markMissingAttachments()
        relayStore.isReferenced = macMergeStore.reports::protectsRelay
        relayStore.onRemoved = { macMergeStore.reports.markMissingAttachments(it) }
        deviceToolMailbox.tasks = crossDeviceTasks
        deviceToolMailbox.onCallQueued = { deviceId, item, conversationId ->
            eventBus.publish(
                type = CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED,
                payload = buildJsonObject { put("callId", item.callId) },
                targetDeviceId = deviceId,
                conversationId = conversationId,
                eventId = "device_call_queued:${item.callId}",
            )
        }
        deviceToolMailbox.onVideoCallCancelled = { deviceId, callId ->
            eventBus.publish(
                type = CrossDeviceEventBus.EVENT_DEVICE_CALL_CANCELLED,
                payload = buildJsonObject { put("callId", callId) },
                targetDeviceId = deviceId,
                eventId = "device_call_cancelled:$callId",
            )
        }
        deviceToolMailbox.onCallSettled = { requesterDeviceId, response, conversationId ->
            eventBus.publish(
                type = CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED,
                payload = buildJsonObject { put("callId", response.callId) },
                targetDeviceId = requesterDeviceId,
                conversationId = conversationId,
                eventId = "device_call_completed:${response.callId}",
            )
        }
        deviceToolMailbox.onScreenRecordingApproval = { approval ->
            publishApprovalCreated(approval)
            sendToPairedDevices("approval-push-failed", urgent = true) { device ->
                buildUnifiedApprovalPushPayload(device, approval)
            }
        }
        deviceToolMailbox.pushReachableCheck = ::isDevicePushReachable
        deviceToolMailbox.onWakeStandbyDevice = { deviceId, tool ->
            sendDeviceCallWakeupPush(deviceId = deviceId, tool = tool)
        }
        crossDeviceTasks.restore()
    }

    fun hasActiveForegroundSse(deviceId: String): Boolean = eventBus.hasActiveForegroundSse(deviceId)

    override fun close() {
        eventBus.close()
        chatSyncStore.close()
        macMergeStore.close()
    }

    internal fun resolveSseEvent(
        event: CrossDeviceEventEnvelope,
        device: PairedDevice,
        wantsStatusSync: Boolean = false,
        wantsReports: Boolean = false,
    ): CrossDeviceEventEnvelope? {
        val fields = event.payload as? JsonObject
        fun text(key: String) = (fields?.get(key) as? JsonPrimitive)?.contentOrNull
        val payload = when (event.type) {
            CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED, CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED ->
                return approvalFrameForDevice(event, device, wantsStatusSync)
            CrossDeviceEventBus.EVENT_HANDOFF_CREATED -> {
                val item = handoffStore.getForTarget(text("id") ?: return null, device) ?: return null
                compactJson.encodeToJsonElement(HandoffItem.serializer(), item)
            }
            CrossDeviceEventBus.EVENT_RELAY_CREATED -> {
                val item = relayStore.getMetadata(text("id") ?: return null, device) ?: return null
                compactJson.encodeToJsonElement(RelayItemMetadata.serializer(), item)
            }
            CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED -> {
                val item = deviceToolMailbox.deliverSseCall(device.id, text("callId") ?: return null) ?: return null
                eventJson.encodeToJsonElement(DeviceCallPollItem.serializer(), item)
            }
            CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED -> {
                val item = deviceToolMailbox.getClientCall(device, text("callId") ?: return null) ?: return null
                crossDeviceTasks.payload(device, item.callId, call = true)
                    ?: compactJson.encodeToJsonElement(ClientDeviceCallResponse.serializer(), item)
            }
            CrossDeviceEventBus.EVENT_DIALOGUE_EVENT -> {
                val id = text("dialogueEventId") ?: text("id") ?: return null
                val item = dialogueEventById?.invoke(id)?.takeIf { it.isVisibleTo(device.id) } ?: return null
                compactJson.encodeToJsonElement(DialogueEvent.serializer(), item.copy(mailConsentReceipt = null, historyDeviceId = null))
            }
            CrossDeviceEventBus.EVENT_LAN_TICKET_ISSUED -> event.payload.takeIf {
                val expiresAt = (fields?.get("expiresAtMs") as? JsonPrimitive)?.longOrNull ?: return null
                expiresAt > (clockEpochSeconds() * 1_000.0).toLong()
            } ?: return null
            CrossDeviceEventBus.EVENT_APPROVAL_CREATED -> {
                if (text("sourceDeviceId") == device.id) return null
                if (text("sessionId")?.startsWith("device:") == true &&
                    macMergeStore.getDeviceApproval(text("id") ?: return null)?.status != "pending") return null
                if (text("id")?.startsWith(DeviceToolMailbox.SCREEN_RECORD_APPROVAL_PREFIX) == true &&
                    deviceToolMailbox.pendingScreenRecordingApprovals().none { it.id == text("id") }
                ) return null
                event.payload
            }
            CrossDeviceEventBus.EVENT_HANDOFF_DELETED, CrossDeviceEventBus.EVENT_RELAY_DELETED ->
                buildJsonObject { put("id", text("id") ?: return null) }
            else -> event.payload
        }
        if (!wantsReports || payload !is JsonObject) return event.copy(payload = payload)
        val reports = macMergeStore.reports
        fun field(key: String) = (payload[key] as? JsonPrimitive)?.contentOrNull
        val decorated = when (event.type) {
            CrossDeviceEventBus.EVENT_HANDOFF_CREATED -> reports.decorate(payload, field("roundtripId"), device.id,
                if (field("kind") == HandoffStore.KIND_RETURN_RESULT) "raw_result" else "execute")
            CrossDeviceEventBus.EVENT_DEVICE_CALL_QUEUED -> reports.decorate(payload, field("callId"), device.id, "execute")
            CrossDeviceEventBus.EVENT_DEVICE_CALL_COMPLETED -> {
                val id = field("callId")
                val kind = if (id != null && reports.read(id)?.detailOnly == true) "progress" else "raw_result"
                reports.decorate(payload, id, device.id, kind)
            }
            CrossDeviceEventBus.EVENT_DEVICE_CALL_PROGRESS -> reports.decorate(payload, field("taskId"), device.id, "progress")
            CrossDeviceEventBus.EVENT_DIALOGUE_EVENT -> reports.decorateDialogue(payload, device.id)
            else -> payload
        }
        return event.copy(payload = decorated)
    }

    private fun approvalFrameForDevice(
        event: CrossDeviceEventEnvelope,
        device: PairedDevice,
        wantsStatusSync: Boolean,
    ): CrossDeviceEventEnvelope? {
        val fields = event.payload as? JsonObject ?: return null
        fun text(key: String) = (fields[key] as? JsonPrimitive)?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
        val actor = text("actorDeviceId")
        val id = text("id") ?: return null
        val origin = text("origin")?.lowercase()
        val status = text("status")
        val stored = if (origin == null || status == "answered") macMergeStore.getDeviceApproval(id) else null
        val owner = text("ownerDeviceId") ?: stored?.ownerDeviceId
        val isOwner = device.id.equals(owner, ignoreCase = true)
        // Pre-hotfix remote L3 grants had no verifiable proof. Only a recorded ordinary grant can resume on replay.
        val unverifiedLegacyGrant = origin == null && status == "approved" && (stored == null ||
            stored.status != status || !stored.actorDeviceId.equals(actor, ignoreCase = true) ||
            stored.highRisk || stored.requiresLocalApproval)
        val localReceipt = event.type == CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED ||
            text("statusOnly") == "true" || text("localSync") == "true" || origin in setOf("owner_local_sync", "status_only")
        val independentActor = actor != null && !actor.equals(device.id, ignoreCase = true) && !actor.equals(owner, ignoreCase = true)
        if (localReceipt || unverifiedLegacyGrant || !independentActor || (owner != null && !isOwner)) {
            // Mobile inboxes consume resolved as a UI update. Older Macs also execute it.
            val mobileInbox = !isOwner && !wantsStatusSync && device.platform in setOf("ios", "android", "harmony")
            val type = if (mobileInbox) CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED else CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED
            return event.copy(type = type, payload = JsonObject(fields + ("statusOnly" to JsonPrimitive(true))))
        }
        // Only the owning Mac needs the text to resume ask_user.
        val answer = stored?.takeIf {
            isOwner && status == "answered" && it.status == status && it.actorDeviceId.equals(actor, ignoreCase = true)
        }?.answer
        return if (answer == null) event else event.copy(payload = JsonObject(fields + ("answer" to JsonPrimitive(answer))))
    }

    fun publishSyncHint(domain: String, revision: Long) {
        eventBus.publish(
            type = CrossDeviceEventBus.EVENT_SYNC_HINT,
            payload = buildJsonObject {
                put("domain", domain)
                put("revision", revision)
            },
        )
    }

    internal fun publishOrchestrationCard(normalized: CrossDeviceOrchestrationCard, conversationId: String?, recipient: String) {
        eventBus.publish(
            type = CrossDeviceEventBus.EVENT_ORCHESTRATION_STEP_UPDATED,
            payload = compactJson.encodeToJsonElement(CrossDeviceOrchestrationCard.serializer(), normalized),
            targetDeviceId = recipient,
            conversationId = conversationId,
        )
    }

    suspend fun publishOrchestrationStepUpdated(
        card: CrossDeviceOrchestrationCard,
        conversationId: String? = null,
        targetDeviceId: String? = null,
    ) {
        val recipient = targetDeviceId ?: return
        val cleanCardStatus = card.status.takeIf { it in CrossDeviceOrchestrationCard.VALID_CARD_STATUSES } ?: "running"
        val normalized = card.copy(
            kind = CrossDeviceOrchestrationCard.KIND_ORCHESTRATION,
            status = cleanCardStatus,
        )
        publishOrchestrationCard(normalized, conversationId, recipient)
        val hasWaitingApproval = normalized.payload.steps.any { it.status == "waiting_approval" }
        val isTerminal = normalized.status in setOf("done", "failed", "expired")
        if (isTerminal && !hasWaitingApproval && macMergeStore.reports.read(normalized.payload.taskId)?.detailOnly == true) return
        if (hasWaitingApproval || isTerminal) {
            sendToPairedDevices(
                failureAudit = "orchestration-push-failed",
                urgent = hasWaitingApproval,
                filterDevice = { dev -> dev.id == recipient },
            ) { dev ->
                val (provider, pushToken) = dev.pushRegistration() ?: return@sendToPairedDevices null
                if (hasWaitingApproval) {
                    PushMessagePayload(
                        deviceId = dev.id,
                        platform = dev.platform,
                        pushToken = pushToken,
                        title = "Amber 需要确认",
                        body = "有新的操作等待处理",
                        highRisk = false,
                        deepLink = "amber://cloud-dialogue",
                        workItemId = normalized.payload.taskId,
                        interruptionLevel = "time-sensitive",
                        type = "approval",
                        gatewayId = identity.id,
                        pushProvider = provider,
                        tag = "orchestration:${normalized.cardId}",
                        conversationId = conversationId,
                    )
                } else {
                    buildCloudReplyPushPayload(
                        device = dev,
                        workItemId = normalized.payload.taskId,
                        conversationId = conversationId,
                    )
                }
            }
        }
    }

    @Synchronized
    fun registerDecisionListener(
        listener: suspend (sessionKey: String, toolCallId: String, allow: Boolean) -> Boolean,
    ) {
        decisionListeners.add(listener)
    }

    private fun loadOrCreateIdentity(nameOverride: String?): GatewayIdentity {
        if (identityFile.exists()) {
            runCatching {
                return json.decodeFromString<GatewayIdentity>(identityFile.readText())
            }
        }
        val created = GatewayIdentity(
            id = UUID.randomUUID().toString().lowercase(),
            name = nameOverride ?: System.getenv("AMBER_GATEWAY_NAME") ?: "Amber Cloud Self",
        )
        atomicWrite(identityFile, json.encodeToString(created))
        return created
    }

    // The CLI and the HTTP gateway can issue a ticket in different processes.
    private inline fun <T> withTicketLock(action: () -> T): T {
        val path = File(dataDir, "pairing.lock").toPath()
        return FileChannel.open(path, StandardOpenOption.CREATE, StandardOpenOption.WRITE).use { channel ->
            channel.lock().use { action() }
        }
    }

    @Synchronized
    fun issuePairingTicket(nowSeconds: Double = clockEpochSeconds(), ttlSeconds: Double = 300.0): String = withTicketLock {
        val secretBytes = ByteArray(16).also { secureRandom.nextBytes(it) }
        val secret = Base64.getUrlEncoder().withoutPadding().encodeToString(secretBytes)
        val ticket = PairingTicket(
            secretHash = sha256Hex(secret),
            expiresAt = nowSeconds + ttlSeconds,
        )
        atomicWrite(pairingFile, json.encodeToString(ticket))
        recordAudit("pair-code")
        secret
    }

    /**
     * Validates a one-time pairing secret and registers the device in `devices.json`.
     * Consumes the ticket once registration parameters and any bootstrap response are ready.
     */
    @Synchronized
    fun pairDevice(
        secret: String,
        platform: String,
        deviceName: String?,
        protocolVersion: Int = 1,
        nodeRole: String = "hybrid",
        trustedApprovalSurface: Boolean? = null,
        nowSeconds: Double = clockEpochSeconds(),
        features: List<String> = emptyList(),
        prepareBootstrap: ((PairedDevice) -> PairingBootstrapSnapshot?)? = null,
    ): PairResult = withTicketLock {
        val normalizedPlatform = platform.trim().lowercase()
        if (secret.isBlank() || normalizedPlatform !in VALID_PLATFORMS) {
            return@withTicketLock PairResult.BadRequest("需要 secret 与 platform（ios / android / harmony / macos / linux）")
        }
        if (protocolVersion !in 1..2 || nodeRole !in setOf("viewer", "executor", "hybrid")) {
            return@withTicketLock PairResult.BadRequest("invalid_pair_request")
        }
        if (!pairingFile.exists()) {
            return@withTicketLock PairResult.Forbidden("配对码无效或已过期，请重新运行 amber-cli pair")
        }
        val ticket = runCatching {
            json.decodeFromString<PairingTicket>(pairingFile.readText())
        }.getOrNull() ?: return@withTicketLock PairResult.Forbidden("配对码无效或已过期，请重新运行 amber-cli pair")

        if (ticket.expiresAt <= nowSeconds || ticket.secretHash != sha256Hex(secret)) {
            return@withTicketLock PairResult.Forbidden("配对码无效或已过期，请重新运行 amber-cli pair")
        }

        val displayName = sanitizeDeviceName(deviceName) ?: normalizedPlatform
        val tokenBytes = ByteArray(32).also { secureRandom.nextBytes(it) }
        val token = Base64.getUrlEncoder().withoutPadding().encodeToString(tokenBytes)
        val device = PairedDevice(
            id = UUID.randomUUID().toString().lowercase(),
            name = displayName,
            platform = normalizedPlatform,
            tokenHash = sha256Hex(token),
            features = normalizedFeatures(features),
            pairedAt = nowSeconds,
            lastSeenAt = nowSeconds,
            protocolVersion = protocolVersion,
            nodeRole = nodeRole,
            trustedApprovalSurface = normalizedPlatform in NATIVE_PLATFORMS && trustedApprovalSurface != false,
        )
        try {
            val current = loadDevicesStrict().toMutableList()
            val bootstrap = prepareBootstrap?.invoke(device)
            // Validation and encryption are complete. Consume before publishing a device token.
            Files.delete(pairingFile.toPath())
            current.add(device)
            saveDevicesStrict(current)
            recordAudit(
                "pair",
                mapOf(
                    "device" to device.id,
                    "platform" to device.platform,
                ),
            )
            PairResult.Success(
                deviceId = device.id,
                token = token,
                gatewayId = identity.id,
                gatewayName = identity.name,
                bootstrap = bootstrap,
            )
        } catch (e: ConfigurationApiException) {
            if (e.status == 400) PairResult.BadRequest(e.code) else PairResult.ServerError(e.code)
        } catch (_: Exception) {
            PairResult.ServerError("pairing_unavailable")
        }
    }

    sealed interface PairResult {
        data class Success(
            val deviceId: String,
            val token: String,
            val gatewayId: String,
            val gatewayName: String,
            val bootstrap: PairingBootstrapSnapshot? = null,
        ) : PairResult

        data class BadRequest(val error: String) : PairResult
        data class Forbidden(val error: String) : PairResult
        data class ServerError(val error: String) : PairResult
    }

    @Synchronized
    fun authenticateBearer(bearerToken: String?, features: List<String>? = null): AuthResult {
        if (bearerToken.isNullOrBlank()) return AuthResult.Unauthorized
        val devices = try {
            loadDevicesStrict()
        } catch (e: Exception) {
            // C3 §2.3: Return 500 on corrupted devices.json so clients never wipe local pairing
            return AuthResult.CorruptedStore("devices.json 无法解析: ${e.message}")
        }
        val hash = sha256Hex(bearerToken)
        val matched = devices.firstOrNull { it.tokenHash == hash } ?: return AuthResult.Unauthorized
        val now = nowEpochSeconds()
        val advertised = features?.let(::normalizedFeatures) ?: matched.features
        if (now - matched.lastSeenAt <= 60.0 && advertised == matched.features) return AuthResult.Authenticated(matched)
        val updated = matched.copy(lastSeenAt = now, features = advertised)
        try {
            saveDevicesStrict(devices.map { if (it.id == matched.id) updated else it })
        } catch (_: Exception) {
            if (advertised != matched.features) return AuthResult.CorruptedStore("device_store_unavailable")
            return AuthResult.Authenticated(matched)
        }
        return AuthResult.Authenticated(updated)
    }

    sealed interface AuthResult {
        data class Authenticated(val device: PairedDevice) : AuthResult
        data object Unauthorized : AuthResult
        data class CorruptedStore(val error: String) : AuthResult
    }

    @Synchronized
    internal fun revokeApprovalSurface(deviceId: String): PairedDevice? {
        val devices = loadDevicesStrict()
        val target = devices.firstOrNull { it.id == deviceId } ?: return null
        if (!target.trustedApprovalSurface) return target
        val revoked = target.copy(trustedApprovalSurface = false)
        saveDevicesStrict(devices.map { if (it.id == deviceId) revoked else it })
        recordAudit("device-approval-revoked", mapOf("device" to deviceId))
        return revoked
    }

    internal enum class RemoveDeviceOutcome { Removed, InvalidId, CannotRemoveSelf, Unauthorized, NotFound, StoreUnavailable }

    @Synchronized
    internal fun removeDevice(actor: PairedDevice, targetId: String): RemoveDeviceOutcome {
        val id = targetId.trim()
        if (id.isEmpty()) return RemoveDeviceOutcome.InvalidId
        if (id == actor.id) return RemoveDeviceOutcome.CannotRemoveSelf
        return try {
            val current = loadDevicesStrict()
            if (current.none { it.id == actor.id && it.tokenHash == actor.tokenHash }) {
                RemoveDeviceOutcome.Unauthorized
            } else if (unpairDevice(id, current, actor.id)) {
                RemoveDeviceOutcome.Removed
            } else {
                RemoveDeviceOutcome.NotFound
            }
        } catch (_: Exception) {
            RemoveDeviceOutcome.StoreUnavailable
        }
    }

    @Synchronized
    fun unpairDevice(deviceId: String): Boolean = unpairDevice(deviceId, loadDevicesStrict(), null)

    private fun unpairDevice(deviceId: String, current: List<PairedDevice>, actorId: String?): Boolean {
        val target = current.firstOrNull { it.id == deviceId } ?: return false
        saveDevicesStrict(current.filterNot { it.id == deviceId })
        eventBus.signalChange()
        deviceToolMailbox.removeDevice(deviceId)
        deviceCallWakeupCooldownByDevice.remove(deviceId)
        deviceContextStore.delete(deviceId)
        healthSyncStore.deleteDevice(deviceId)
        macMergeStore.removeDevice(deviceId)
        deviceEventBus.removeDevice(deviceId)
        sessionCheckpointStore.removeDevice(deviceId)
        var scheduleChanged = false
        for ((schedId, schedule) in schedules.toMap()) {
            if (schedule.ownerDeviceId == deviceId) {
                schedules[schedId] = schedule.copy(
                    running = false,
                    paused = true,
                    lastError = "owner_unpaired",
                )
                scheduleChanged = true
            }
        }
        if (scheduleChanged) persistSchedules()
        recordAudit("unpair", buildMap {
            put("device", target.id)
            put("name", target.name)
            if (actorId != null) put("actor", actorId)
        })
        // A presence snapshot would reinsert the retired peer on older clients.
        eventBus.publish(CrossDeviceEventBus.EVENT_DEVICE_REMOVED, buildJsonObject { put("deviceId", target.id) })
        return true
    }

    sealed interface CapabilitiesApplyOutcome {
        data class Accepted(val device: PairedDevice, val snapshot: DeviceCapabilitiesSnapshot) : CapabilitiesApplyOutcome
        data class Invalid(val error: String) : CapabilitiesApplyOutcome
        data class Conflict(val error: String) : CapabilitiesApplyOutcome
        data object Unauthorized : CapabilitiesApplyOutcome
        data object StoreUnavailable : CapabilitiesApplyOutcome
    }

    /**
     * Validates a device capabilities payload, atomically persists an updated display name
     * and/or peerDirect SPKI identity into `devices.json` in a single write, and commits
     * the capabilities snapshot to [mailbox] only after persistence succeeds.
     */
    @Synchronized
    internal fun applyDeviceCapabilities(
        device: PairedDevice,
        request: DeviceCapabilitiesRequest,
        mailbox: DeviceToolMailbox = deviceToolMailbox,
    ): CapabilitiesApplyOutcome {
        val devices = try {
            loadDevicesStrict()
        } catch (_: Exception) {
            return CapabilitiesApplyOutcome.StoreUnavailable
        }
        val existing = devices.firstOrNull { it.id == device.id && it.tokenHash == device.tokenHash }
            ?: return CapabilitiesApplyOutcome.Unauthorized
        val sanitizedName = sanitizeDeviceName(request.deviceName)
        val nameChanged = !existing.nameCustomized && sanitizedName != null && sanitizedName != existing.name
        val candidateDevice = existing.copy(
            name = if (nameChanged) requireNotNull(sanitizedName) else existing.name,
            features = normalizedFeatures(request.features.orEmpty()),
        )
        val prepared = mailbox.prepareCapabilities(candidateDevice, request).getOrElse { err ->
            return CapabilitiesApplyOutcome.Invalid(err.message ?: "invalid_capabilities_payload")
        }
        val incomingPeerDirect = prepared.peerDirect
        if (incomingPeerDirect != null) {
            if (existing.peerDirect != null && existing.peerDirect != incomingPeerDirect) {
                return CapabilitiesApplyOutcome.Conflict("peer_direct_identity_conflict")
            }
            if (devices.any { it.id != existing.id && it.peerDirect?.spkiSha256 == incomingPeerDirect.spkiSha256 }) {
                return CapabilitiesApplyOutcome.Conflict("peer_direct_identity_conflict")
            }
        }
        val peerDirectChanged = incomingPeerDirect != null && existing.peerDirect == null
        val effectiveDevice = if (peerDirectChanged) {
            candidateDevice.copy(peerDirect = incomingPeerDirect)
        } else {
            candidateDevice
        }
        if (effectiveDevice != existing) {
            try {
                saveDevicesStrict(devices.map { if (it.id == existing.id) effectiveDevice else it })
            } catch (_: Exception) {
                return CapabilitiesApplyOutcome.StoreUnavailable
            }
            if (nameChanged) {
                recordAudit(
                    "device-name-updated",
                    mapOf(
                        "device" to existing.id,
                        "platform" to existing.platform,
                        "previousName" to existing.name,
                        "name" to effectiveDevice.name,
                    ),
                )
            }
            if (peerDirectChanged) {
                recordAudit(
                    "device-peer-direct-registered",
                    mapOf(
                        "device" to existing.id,
                        "platform" to existing.platform,
                        "v" to incomingPeerDirect.v.toString(),
                    ),
                )
            }
        }
        val snapshot = mailbox.commitCapabilities(prepared).copy(
            features = effectiveDevice.features,
            pushReachable = isDevicePushReachable(effectiveDevice),
        )
        return CapabilitiesApplyOutcome.Accepted(device = effectiveDevice, snapshot = snapshot)
    }

    sealed interface RenameDeviceOutcome {
        data class Renamed(
            val device: PairedDevice,
            val snapshot: DeviceCapabilitiesSnapshot?,
        ) : RenameDeviceOutcome

        data object InvalidName : RenameDeviceOutcome
        data object Unauthorized : RenameDeviceOutcome
        data object NotFound : RenameDeviceOutcome
        data object StoreUnavailable : RenameDeviceOutcome
    }

    /**
     * Manually renames a paired device (`PATCH /v2/devices/{deviceId}`) and marks
     * `nameCustomized = true` so subsequent automatic `deviceName` reports cannot overwrite it.
     */
    @Synchronized
    internal fun renameDevice(
        actorDevice: PairedDevice,
        targetDeviceId: String,
        rawName: String?,
        mailbox: DeviceToolMailbox = deviceToolMailbox,
    ): RenameDeviceOutcome {
        val sanitizedName = sanitizeDeviceName(rawName) ?: return RenameDeviceOutcome.InvalidName
        val cleanTargetId = targetDeviceId.trim()
        val devices = try {
            loadDevicesStrict()
        } catch (_: Exception) {
            return RenameDeviceOutcome.StoreUnavailable
        }
        if (devices.none { it.id == actorDevice.id && it.tokenHash == actorDevice.tokenHash }) {
            return RenameDeviceOutcome.Unauthorized
        }
        val existing = devices.firstOrNull { it.id == cleanTargetId }
            ?: return RenameDeviceOutcome.NotFound
        val renamed = existing.copy(name = sanitizedName, nameCustomized = true)
        if (existing.name != renamed.name || !existing.nameCustomized) {
            try {
                saveDevicesStrict(devices.map { if (it.id == existing.id) renamed else it })
            } catch (_: Exception) {
                return RenameDeviceOutcome.StoreUnavailable
            }
            recordAudit(
                "device-name-renamed",
                mapOf(
                    "actor" to actorDevice.id,
                    "device" to existing.id,
                    "platform" to existing.platform,
                    "previousName" to existing.name,
                    "name" to renamed.name,
                ),
            )
        }
        val updatedSnapshot = mailbox.updateDeviceName(existing.id, renamed.name)?.copy(
            pushReachable = isDevicePushReachable(renamed),
        )
        return RenameDeviceOutcome.Renamed(device = renamed, snapshot = updatedSnapshot)
    }

    @Synchronized
    fun findDeviceById(deviceId: String): PairedDevice? =
        runCatching { loadDevicesStrict().firstOrNull { it.id == deviceId } }.getOrNull()

    @Synchronized
    internal fun <T> withPairedDevice(device: PairedDevice, action: () -> T): T? {
        val paired = try {
            loadDevicesStrict()
        } catch (_: Exception) {
            error("paired_devices_unavailable")
        }
        if (paired.none { it.id == device.id && it.tokenHash == device.tokenHash }) return null
        return action()
    }

    internal fun resolveDeviceEvent(event: DeviceEvent, device: PairedDevice): DeviceEvent? {
        val payload = when (event.type) {
            DeviceEventTypes.HANDOFF_CREATED ->
                eventJson.encodeToJsonElement(
                    HandoffItem.serializer(),
                    handoffStore.getForTarget(event.entityId ?: return null, device) ?: return null,
                )
            DeviceEventTypes.RELAY_CREATED -> {
                val item = relayStore.getMetadata(event.entityId ?: return null, device) ?: return null
                eventJson.encodeToJsonElement(
                    RelayItemMetadata.serializer(),
                    item.copy(filename = item.filename?.let(::redactContinuityText)),
                )
            }
            DeviceEventTypes.HANDOFF_CHECKPOINT -> {
                val checkpoint = sessionCheckpointStore.getForDevice(event.sourceDeviceId, device) ?: return null
                if (checkpoint.updatedAtMs != event.createdAtMs) return null
                eventJson.encodeToJsonElement(DeviceSessionCheckpoint.serializer(), checkpoint)
            }
            else -> return event
        }
        return event.copy(payload = payload.jsonObject)
    }

    @Synchronized
    internal fun storeSessionCheckpoint(
        device: PairedDevice,
        request: DeviceSessionCheckpointPutRequest,
    ): CheckpointPutOutcome {
        val current = try {
            loadDevicesStrict().firstOrNull { it.id == device.id && it.tokenHash == device.tokenHash }
        } catch (_: Exception) {
            return CheckpointPutOutcome.Invalid(500, "paired_devices_unavailable")
        } ?: return CheckpointPutOutcome.Invalid(401, "unauthorized")
        val outcome = sessionCheckpointStore.put(current, request)
        if (outcome is CheckpointPutOutcome.Stored) {
            deviceEventBus.publish(
                type = DeviceEventTypes.HANDOFF_CHECKPOINT,
                sourceDevice = current,
                entityId = current.id,
                createdAtMs = outcome.checkpoint.updatedAtMs,
            )
        }
        return outcome
    }

    private fun PairedDevice.apnsToken(): String? {
        if (platform.lowercase() !in setOf("ios", "watchos", "watch")) return null
        if (pushEnvironment !in setOf("sandbox", "production")) return null
        return pushToken?.takeIf(::validPushToken)
    }

    internal fun hasForegroundHandoffStream(deviceId: String): Boolean =
        hasActiveForegroundSse(deviceId) || deviceEventBus.hasForegroundStream(deviceId)

    internal suspend fun sendHandoffWakeupPush(item: HandoffItem) {
        if (!pushConfigured) return
        val devices = runCatching { loadDevicesStrict() }.getOrNull() ?: return
        val targets = devices.filter { candidate ->
            candidate.id != item.sourceDeviceId &&
                candidate.apnsToken() != null &&
                !hasForegroundHandoffStream(candidate.id) &&
                when {
                    item.targetDeviceId != null -> candidate.id == item.targetDeviceId
                    item.targetPlatform != null -> candidate.platform.trim().lowercase() == item.targetPlatform
                    else -> true
                }
        }
        if (targets.isEmpty()) return
        val (title, body) = handoffPushTitleAndBody(item)
        val attemptedTokens = ConcurrentHashMap.newKeySet<String>()
        withTimeoutOrNull(10_000L) {
            coroutineScope {
                for (paired in targets) launch {
                    pushSlots.withPermit {
                        val fresh = findDeviceById(paired.id) ?: return@withPermit
                        if (hasForegroundHandoffStream(fresh.id)) return@withPermit
                        val token = fresh.apnsToken() ?: return@withPermit
                        if (!attemptedTokens.add(token)) return@withPermit
                        val payload = PushMessagePayload(
                            deviceId = fresh.id,
                            platform = fresh.platform,
                            pushToken = token,
                            title = title,
                            body = body,
                            category = ApnsPushSender.HANDOFF_WAKEUP_CATEGORY,
                            highRisk = false,
                            deepLink = "amber://handoff/${item.id}",
                            silent = true,
                            signalId = "handoff-wakeup:${item.id}",
                            interruptionLevel = "passive",
                            type = "handoff",
                            gatewayId = identity.id,
                            pushProvider = CompositePushSender.PROVIDER_APNS,
                            tag = "handoff-wakeup:${item.id}",
                            handoffId = item.id,
                            handoffKind = item.kind,
                            conversationId = item.targetConversationId ?: item.sourceConversationId,
                            roundtripId = item.roundtripId,
                        )
                        if (sendPush(payload).isFailure) {
                            recordAudit("handoff-wakeup-push-failed", mapOf("device" to fresh.id, "handoffId" to item.id))
                        }
                    }
                }
            }
        }
    }

    private fun PairedDevice.pushRegistration(): Pair<String, String>? {
        val provider = resolvedPushProvider() ?: return null
        val token = pushToken?.takeIf(::validPushToken) ?: return null
        if (provider == CompositePushSender.PROVIDER_APNS && pushEnvironment !in setOf("sandbox", "production")) {
            return null
        }
        return provider to token
    }

    internal fun isDevicePushReachable(device: PairedDevice): Boolean {
        if (!pushConfigured) return false
        val (provider, _) = device.pushRegistration() ?: return false
        val currentSender = pushSender
        if (currentSender is CompositePushSender && !currentSender.isProviderConfigured(provider)) {
            return false
        }
        return true
    }

    internal fun publishDevicePresence(snapshot: DeviceCapabilitiesSnapshot) {
        val sanitized = snapshot.copy(
            accountBinding = null,
            mailModelDestination = null,
            lastReadAtMs = null,
            lastErrorCategory = null,
        )
        eventBus.publish(
            type = CrossDeviceEventBus.EVENT_DEVICE_PRESENCE,
            payload = eventJson.encodeToJsonElement(DeviceCapabilitiesSnapshot.serializer(), sanitized),
            targetDeviceId = null,
        )
    }

    private fun publishDevicePresenceForDevice(device: PairedDevice) {
        val snapshot = deviceToolMailbox.capabilitiesOf(device.id) ?: return
        publishDevicePresence(snapshot.copy(pushReachable = isDevicePushReachable(device)))
    }

    internal fun isDeviceApnsWakeable(device: PairedDevice): Boolean {
        if (!pushConfigured) return false
        if (device.apnsToken() == null) return false
        val currentSender = pushSender
        if (currentSender is CompositePushSender && !currentSender.isProviderConfigured(CompositePushSender.PROVIDER_APNS)) {
            return false
        }
        return true
    }

    internal fun isDeviceStandbyWakeable(device: PairedDevice): Boolean {
        if (!pushConfigured) return false
        val (provider, _) = device.pushRegistration() ?: return false
        if (provider != CompositePushSender.PROVIDER_APNS && provider != CompositePushSender.PROVIDER_FCM) {
            return false
        }
        val currentSender = pushSender
        if (currentSender is CompositePushSender && !currentSender.isProviderConfigured(provider)) {
            return false
        }
        return true
    }

    /**
     * Sends a silent background wakeup push (APNs for iOS, high-priority FCM data push for Android)
     * for a standby device before a background-safe remote tool call. Returns `true` only when a
     * wakeup push was actually sent; throttled to at most once per [DEVICE_CALL_WAKEUP_COOLDOWN_MS] per device.
     */
    suspend fun sendDeviceCallWakeupPush(
        deviceId: String,
        tool: String,
        callId: String? = null,
    ): Boolean {
        if (!pushConfigured) return false
        if (DeviceToolMailbox.isWakeupForbiddenTool(tool)) return false
        if (deviceToolMailbox.isLive(deviceId)) return false
        val device = findDeviceById(deviceId) ?: return false
        if (!isDeviceStandbyWakeable(device)) return false
        val (provider, token) = device.pushRegistration() ?: return false
        val nowMs = (clockEpochSeconds() * 1_000.0).toLong()
        var throttled = false
        deviceCallWakeupCooldownByDevice.compute(deviceId) { _, lastSentMs ->
            if (lastSentMs != null && nowMs >= lastSentMs && (nowMs - lastSentMs) < DEVICE_CALL_WAKEUP_COOLDOWN_MS) {
                throttled = true
                lastSentMs
            } else {
                nowMs
            }
        }
        if (throttled) return false
        val payload = PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = token,
            title = "",
            body = "",
            toolCallId = callId,
            category = ApnsPushSender.DEVICE_CALL_WAKEUP_CATEGORY,
            highRisk = false,
            silent = true,
            interruptionLevel = "passive",
            type = "device_call_wakeup",
            gatewayId = identity.id,
            pushProvider = provider,
            tag = "device-call-wakeup:${device.id}",
            toolName = tool,
        )
        val result = withTimeoutOrNull(ApnsPushSender.REQUEST_TIMEOUT_MS) {
            pushSlots.withPermit {
                if (deviceToolMailbox.isLive(device.id)) return@withPermit Result.failure(IllegalStateException("already_live"))
                sendPush(payload)
            }
        } ?: Result.failure(IllegalStateException("device_call_wakeup_timeout"))
        if (result.isFailure) {
            recordAudit("device-call-wakeup-push-failed", mapOf("device" to device.id, "tool" to tool))
            return false
        }
        recordAudit("device-call-wakeup-push-sent", mapOf("device" to device.id, "tool" to tool))
        return true
    }

    internal fun selectPushTargetDevices(
        devices: List<PairedDevice>,
        nowMs: Long = (clockEpochSeconds() * 1_000.0).toLong(),
        urgent: Boolean = false,
    ): List<PairedDevice> {
        val candidates = devices.filter { isDevicePushReachable(it) && !hasActiveForegroundSse(it.id) }
        if (urgent || candidates.size <= 1) return candidates
        val activeIds = deviceContextStore.activeDeviceIdsWithin(
            windowMs = DeviceContextSnapshotStore.ACTIVE_PUSH_WINDOW_MS,
            nowEpochMs = nowMs,
            allowedDeviceIds = candidates.mapTo(HashSet()) { it.id },
        )
        if (activeIds.isEmpty()) return candidates
        val activeTargets = candidates.filter { it.id in activeIds }
        return if (activeTargets.isNotEmpty()) activeTargets else candidates
    }

    suspend fun sendToPairedAppleDevices(
        failureAudit: String,
        payloadFor: (PairedDevice) -> PushMessagePayload?,
    ) = sendToPairedDevices(failureAudit = failureAudit, urgent = false, payloadFor = payloadFor)

    suspend fun sendToPairedAppleDevices(
        failureAudit: String,
        urgent: Boolean,
        payloadFor: (PairedDevice) -> PushMessagePayload?,
    ) = sendToPairedDevices(failureAudit = failureAudit, urgent = urgent, payloadFor = payloadFor)

    suspend fun sendToPairedDevices(
        failureAudit: String,
        urgent: Boolean = false,
        filterDevice: (PairedDevice) -> Boolean = { true },
        payloadFor: (PairedDevice) -> PushMessagePayload?,
    ) {
        if (!pushConfigured) return
        val devices = try {
            loadDevicesStrict()
        } catch (_: Exception) {
            recordAudit(failureAudit, mapOf("reason" to "device_store_unavailable"))
            return
        }
        val eligible = devices.filter(filterDevice)
        val targetDevices = selectPushTargetDevices(eligible, urgent = urgent)
        val attemptedTokens = ConcurrentHashMap.newKeySet<String>()
        // A single push request takes up to 8s and may retry once on an expired provider token.
        val completed = withTimeoutOrNull(20_000L) {
            coroutineScope {
                for (paired in targetDevices) launch {
                    pushSlots.withPermit {
                        val device = findDeviceById(paired.id) ?: return@withPermit
                        if (hasActiveForegroundSse(device.id)) return@withPermit
                        val (_, token) = device.pushRegistration() ?: return@withPermit
                        val payload = payloadFor(device) ?: return@withPermit
                        if (attemptedTokens.add(token) && sendPush(payload).isFailure) {
                            recordAudit(failureAudit, mapOf("device" to device.id))
                        }
                    }
                }
            }
        }
        if (completed == null) recordAudit(failureAudit, mapOf("reason" to "batch_timeout"))
    }

    internal suspend fun sendPush(payload: PushMessagePayload): Result<Unit> {
        if (!pushConfigured) return Result.failure(IllegalStateException("push_not_configured"))
        if (!payload.isTest && hasActiveForegroundSse(payload.deviceId)) return Result.success(Unit)
        return try {
            pushSender.send(payload).getOrThrow()
            Result.success(Unit)
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Result.failure(e)
        }
    }

    fun buildProactivePushPayload(
        device: PairedDevice,
        signalId: String,
        silentDelivery: Boolean,
        urgency: ProactiveUrgency = ProactiveUrgency.NORMAL,
        cardTitle: String? = null,
        cardBody: String? = null,
        hidePreview: Boolean = false,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        val interruptionLevel = when {
            urgency == ProactiveUrgency.URGENT -> "time-sensitive"
            silentDelivery -> "passive"
            else -> "active"
        }
        val resolvedTitle = if (hidePreview) {
            "Amber 主动提醒"
        } else {
            cardTitle
                ?.let { CredentialRedactor.redact(it) }
                ?.replace('\r', ' ')
                ?.replace('\n', ' ')
                ?.trim()
                ?.take(48)
                ?.takeIf { it.isNotEmpty() }
                ?: "Amber 主动提醒"
        }
        val resolvedBody = if (hidePreview) {
            "点击查看提醒详情"
        } else {
            extractPushPreviewLine(cardBody)
                ?.take(90)
                ?: "点击查看提醒详情"
        }
        return PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = pushToken,
            title = resolvedTitle,
            body = resolvedBody,
            sessionKey = null,
            toolCallId = null,
            category = "amber.proactive.card",
            highRisk = false,
            deepLink = "amber://proactive/$signalId",
            workItemId = null,
            silent = silentDelivery,
            signalId = signalId,
            interruptionLevel = interruptionLevel,
            type = "proactive",
            gatewayId = identity.id,
            pushProvider = provider,
            tag = "proactive:$signalId",
        )
    }

    private fun extractPushPreviewLine(raw: String?): String? {
        if (raw.isNullOrBlank()) return null
        return CredentialRedactor.redact(raw)
            .lineSequence()
            .map { line ->
                line.trim()
                    .removePrefix("**摘要**：")
                    .removePrefix("**摘要**:")
                    .trimStart('#', '>', '•', '-', '*', ' ')
                    .replace(Regex("""\s+"""), " ")
                    .trim()
            }
            .firstOrNull { it.isNotEmpty() }
    }

    /**
     * Privacy-preserving push payload for scheduled Cloud tasks (X2).
     * Never exposes schedule prompt, execution output, error details, or tool names.
     */
    fun buildSchedulePushPayload(
        device: PairedDevice,
        schedule: ScheduleSummaryDto,
        workItemId: String,
        outcome: String,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        val body = when (outcome.trim().lowercase()) {
            "completed" -> "定时任务已完成，点击查看详情"
            "blocked", "paused", "needsyou" -> "定时任务需要你的确认，请在 App 内查看"
            else -> "定时任务执行失败，点击查看详情"
        }
        return PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = pushToken,
            title = "定时任务更新",
            body = body,
            sessionKey = null,
            toolCallId = null,
            category = "amber.cloud.task",
            highRisk = false,
            deepLink = "amber://cloud-task/$workItemId",
            workItemId = workItemId,
            type = "cloud_reply",
            gatewayId = identity.id,
            pushProvider = provider,
            tag = "schedule:$workItemId",
        )
    }

    private fun handoffPushTitleAndBody(handoff: HandoffItem): Pair<String, String> = when {
        handoff.kind == HandoffStore.KIND_RETURN_RESULT ->
            CredentialRedactor.redact("来自 ${handoff.sourceDeviceName} 的回复").take(80) to "已带回原对话，点击查看"
        handoff.autoReturn ->
            CredentialRedactor.redact("来自 ${handoff.sourceDeviceName} 的消息").take(80) to "点击查看并自动回复"
        else ->
            CredentialRedactor.redact("来自 ${handoff.sourceDeviceName} 的对话接力").take(80) to "点击继续对话"
    }

    /**
     * Zero-body push payload for cross-device handoff (§2.3 / §3.3).
     * Strictly excludes summary, message text, pendingTask, and attachments.
     */
    fun buildHandoffPushPayload(
        device: PairedDevice,
        handoff: HandoffItem,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        val (title, body) = handoffPushTitleAndBody(handoff)
        return PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = pushToken,
            title = title,
            body = body,
            highRisk = false,
            deepLink = "amber://handoff/${handoff.id}",
            interruptionLevel = "active",
            type = "handoff",
            gatewayId = identity.id,
            pushProvider = provider,
            tag = "handoff:${handoff.id}",
            handoffId = handoff.id,
            handoffKind = handoff.kind,
            conversationId = handoff.targetConversationId ?: handoff.sourceConversationId,
            roundtripId = handoff.roundtripId,
        )
    }

    /**
     * Zero-body push payload for Amber Drop relay items (§2.3).
     * Strictly excludes filename, text preview, and binary content.
     */
    fun buildRelayPushPayload(
        device: PairedDevice,
        relay: RelayItemMetadata,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        return PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = pushToken,
            title = "收到来自 ${relay.sourceDeviceName} 的文件",
            body = "点击查看并处理",
            highRisk = false,
            deepLink = "amber://relay/${relay.id}",
            interruptionLevel = "active",
            type = "relay",
            gatewayId = identity.id,
            pushProvider = provider,
            tag = "relay:${relay.id}",
            relayId = relay.id,
        )
    }

    /**
     * Zero-body push payload for unified pending approvals (§2.3).
     * Strictly excludes tool arguments, detail, diffPreview, and question text;
     * high-risk approvals omit `category` and `toolCallId` so lockscreen quick-approve is impossible.
     */
    fun buildUnifiedApprovalPushPayload(
        device: PairedDevice,
        approval: PendingApprovalItem,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        return if (approval.highRisk || approval.riskLevel == "L3" || approval.requiresLocalApproval == true) {
            PushMessagePayload(
                deviceId = device.id,
                platform = device.platform,
                pushToken = pushToken,
                title = "Amber 需要确认",
                body = "高风险操作，请在 App 内核对",
                sessionKey = approval.sessionId,
                toolCallId = null,
                category = null,
                highRisk = true,
                deepLink = "amber://approval/${approval.id}",
                workItemId = approval.workItemId,
                interruptionLevel = "time-sensitive",
                type = "approval",
                gatewayId = identity.id,
                pushProvider = provider,
                tag = "approval:${approval.id}",
                approvalId = approval.id,
                conversationId = approval.conversationId,
            )
        } else {
            PushMessagePayload(
                deviceId = device.id,
                platform = device.platform,
                pushToken = pushToken,
                title = "Amber 需要确认",
                body = "有新的操作等待处理",
                sessionKey = approval.sessionId,
                toolCallId = approval.toolCallId,
                category = "amber.cloud.approval",
                highRisk = false,
                deepLink = "amber://approval/${approval.id}",
                workItemId = approval.workItemId,
                interruptionLevel = "time-sensitive",
                type = "approval",
                gatewayId = identity.id,
                pushProvider = provider,
                tag = "approval:${approval.id}",
                approvalId = approval.id,
                conversationId = approval.conversationId,
            )
        }
    }

    fun buildCloudReplyPushPayload(
        device: PairedDevice,
        workItemId: String?,
        conversationId: String?,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        return PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = pushToken,
            title = "Amber 任务有新进展",
            body = "点击查看最新结果",
            highRisk = false,
            deepLink = "amber://cloud-dialogue",
            workItemId = workItemId,
            interruptionLevel = "active",
            type = "cloud_reply",
            gatewayId = identity.id,
            pushProvider = provider,
            tag = "cloud_reply:${workItemId ?: conversationId ?: "default"}",
            conversationId = conversationId,
        )
    }

    private fun validPushToken(token: String): Boolean = token.isNotEmpty() && token.length <= 4096 &&
        token.all { it.code < 128 && (it.isLetterOrDigit() || it in ":_-.+/=") }

    @Synchronized
    fun registerPushToken(
        device: PairedDevice,
        token: String?,
        environment: String?,
        provider: String? = null,
        appId: String? = null,
    ): Pair<Int, String?> {
        if (token == null || !validPushToken(token)) {
            return 400 to "token 非法"
        }
        val normalizedProvider = provider?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
            ?: CompositePushSender.providerForPlatform(device.platform)
        if (provider != null && provider.isNotBlank() && normalizedProvider !in CompositePushSender.VALID_PROVIDERS) {
            return 400 to "invalid_push_provider"
        }
        if ((device.platform.equals("ios", ignoreCase = true) || normalizedProvider == CompositePushSender.PROVIDER_APNS) &&
            environment !in setOf("sandbox", "production")
        ) {
            return 400 to "iOS 需要 environment（sandbox / production）"
        }
        val cleanAppId = appId?.trim()?.takeIf { it.isNotEmpty() }?.take(128)
        return try {
            val devices = loadDevicesStrict()
            if (devices.none { it.id == device.id }) return 401 to "unauthorized"
            val affected = mutableListOf<PairedDevice>()
            val list = devices.map { existing ->
                when {
                    existing.id == device.id -> {
                        val updated = existing.copy(
                            pushToken = token,
                            pushEnvironment = environment,
                            pushProvider = normalizedProvider,
                            pushAppId = cleanAppId,
                        )
                        if (isDevicePushReachable(existing) != isDevicePushReachable(updated)) {
                            affected += updated
                        }
                        updated
                    }
                    existing.pushToken == token -> {
                        val cleared = existing.copy(
                            pushToken = null,
                            pushEnvironment = null,
                            pushProvider = null,
                            pushAppId = null,
                        )
                        if (isDevicePushReachable(existing) != isDevicePushReachable(cleared)) {
                            affected += cleared
                        }
                        cleared
                    }
                    else -> existing
                }
            }
            saveDevicesStrict(list)
            for (changedDevice in affected) {
                publishDevicePresenceForDevice(changedDevice)
            }
            200 to null
        } catch (e: Exception) {
            500 to "无法保存推送 token: ${e.message}"
        }
    }

    @Synchronized
    fun clearPushToken(deviceId: String, expectedToken: String? = null, reason: String = "invalid_token"): Boolean {
        val current = runCatching { loadDevicesStrict() }.getOrNull() ?: return false
        var changed = false
        var affectedDevice: PairedDevice? = null
        val updated = current.map { existing ->
            if (existing.id == deviceId && existing.pushToken != null &&
                (expectedToken == null || existing.pushToken == expectedToken)
            ) {
                changed = true
                val cleared = existing.copy(pushToken = null, pushEnvironment = null, pushProvider = null, pushAppId = null)
                if (isDevicePushReachable(existing) != isDevicePushReachable(cleared)) {
                    affectedDevice = cleared
                }
                cleared
            } else {
                existing
            }
        }
        if (!changed) return false
        saveDevicesStrict(updated)
        affectedDevice?.let(::publishDevicePresenceForDevice)
        recordAudit("push-token-cleared", mapOf("device" to deviceId, "reason" to reason))
        return true
    }

    suspend fun sendTestPush(deviceId: String): Pair<Int, String?> {
        val device = synchronized(this) {
            loadDevicesStrict().firstOrNull { it.id == deviceId }
        } ?: return 401 to "unauthorized"
        if (!pushConfigured) return 503 to "push_not_configured"
        val pushToken = device.pushToken ?: return 409 to "设备尚未上报推送 token"
        val provider = device.resolvedPushProvider()
        val currentSender = pushSender
        if (currentSender is CompositePushSender && !currentSender.isProviderConfigured(provider)) {
            return 503 to "push_provider_not_configured"
        }
        val payload = PushMessagePayload(
            deviceId = device.id,
            platform = device.platform,
            pushToken = pushToken,
            title = "Amber 云端网关",
            body = "测试推送连接正常",
            type = "generic",
            gatewayId = identity.id,
            pushProvider = provider,
            isTest = true,
        )
        return sendPush(payload).fold(
            onSuccess = { 200 to null },
            onFailure = { err ->
                if (err is PushProviderNotConfiguredException) {
                    503 to "push_provider_not_configured"
                } else {
                    502 to (err.message ?: "推送发送失败")
                }
            },
        )
    }

    /**
     * Builds a lock-screen privacy-preserving push payload (C3 §4.2 & Defect #1).
     * High-risk approvals NEVER include `category` or `toolCallId` on the lock screen!
     */
    fun buildApprovalPushPayload(
        device: PairedDevice,
        session: SessionDto,
        approval: PendingApprovalDto,
    ): PushMessagePayload? {
        val (provider, pushToken) = device.pushRegistration() ?: return null
        val approvalId = unifiedApprovalId(session.key, approval.toolCallId)
        return if (approval.highRisk || approval.riskLevel == "L3" || approval.needsLocalDecision) {
            PushMessagePayload(
                deviceId = device.id,
                platform = device.platform,
                pushToken = pushToken,
                title = "Amber 需要确认",
                body = "高风险操作，请在 App 内核对",
                sessionKey = session.key,
                toolCallId = null,
                category = null,
                highRisk = true,
                deepLink = "amber://tasks/cloud",
                interruptionLevel = "time-sensitive",
                type = "approval",
                gatewayId = identity.id,
                pushProvider = provider,
                tag = "approval:$approvalId",
                approvalId = approvalId,
                conversationId = session.conversationId,
            )
        } else {
            PushMessagePayload(
                deviceId = device.id,
                platform = device.platform,
                pushToken = pushToken,
                title = "Amber 需要确认",
                body = "有新的操作等待处理",
                sessionKey = session.key,
                toolCallId = approval.toolCallId,
                category = "amber.cloud.approval",
                highRisk = false,
                deepLink = "amber://tasks/cloud",
                interruptionLevel = "time-sensitive",
                type = "approval",
                gatewayId = identity.id,
                pushProvider = provider,
                tag = "approval:$approvalId",
                approvalId = approvalId,
                conversationId = session.conversationId,
            )
        }
    }

    fun upsertSession(session: SessionDto) {
        val emittedApproval: PendingApprovalItem? = synchronized(this) {
            val previous = sessions[session.key]
            val safeApproval = session.pendingApproval?.let {
                it.copy(
                    detail = it.detail?.let(CredentialRedactor::redact),
                    targetDevice = it.targetDevice?.let(CredentialRedactor::redact),
                    targetSummary = it.targetSummary?.let(CredentialRedactor::redact),
                    diffPreview = it.diffPreview?.let(CredentialRedactor::redact),
                )
            }
            val saved = session.copy(
                subject = CredentialRedactor.redact(session.subject),
                summary = session.summary?.let(CredentialRedactor::redact),
                pendingApproval = safeApproval,
            )
            sessions[session.key] = saved
            persistSessions()
            val isNewApproval = saved.state == "waiting" && safeApproval != null &&
                (previous?.state != "waiting" || previous.pendingApproval?.toolCallId != safeApproval.toolCallId)
            if (isNewApproval) sessionToPendingApprovalItem(saved, safeApproval) else null
        }
        if (emittedApproval != null) {
            publishApprovalCreated(emittedApproval)
        }
    }

    internal fun publishApprovalCreated(item: PendingApprovalItem) {
        eventBus.publish(
            type = CrossDeviceEventBus.EVENT_APPROVAL_CREATED,
            payload = compactJson.encodeToJsonElement(PendingApprovalItem.serializer(), item),
            targetDeviceId = null,
            conversationId = item.conversationId,
            eventId = "approval_created:${item.id}",
        )
        deviceEventBus.publish(
            type = DeviceEventTypes.APPROVAL_PENDING,
            sourceDeviceId = item.sourceDeviceId ?: "cloud-daemon",
            sourceDeviceName = item.sourceDeviceId?.let { findDeviceById(it)?.name ?: it } ?: "Amber 云端",
            sourcePlatform = item.sourcePlatform ?: inferPlatform(item.sourceDeviceId) ?: "cloud",
            entityId = item.id,
            payload = eventJson.encodeToJsonElement(PendingApprovalItem.serializer(), item).jsonObject,
        )
    }

    internal fun publishApprovalResolved(
        id: String,
        status: String,
        actorDeviceId: String,
        conversationId: String?,
        toolCallId: String?,
        ownerDeviceId: String? = null,
        toolName: String? = null,
        actorPlatform: String? = null,
        approval: StoredDeviceApproval? = null,
    ) {
        eventBus.publish(
            type = CrossDeviceEventBus.EVENT_APPROVAL_RESOLVED,
            payload = buildJsonObject {
                put("id", id)
                put("status", status)
                put("actorDeviceId", actorDeviceId)
                ownerDeviceId?.let { put("ownerDeviceId", it) }
                put("statusOnly", false)
                put("origin", "remote_decision")
                approval?.let {
                    it.runId?.let { run -> put("runId", run) }
                    it.callId?.let { call -> put("callId", call) }
                    it.roundtripId?.let { trip -> put("roundtripId", trip) }
                    it.actorPlatform?.let { platform -> put("actorPlatform", platform) }
                    put("trustedForeground", it.foregroundVerified)
                    put("biometricVerified", it.foregroundVerified)
                }
                conversationId?.let { put("conversationId", it) }
                toolCallId?.let { put("toolCallId", it) }
            },
            targetDeviceId = null,
            conversationId = conversationId,
            eventId = "approval_resolved:$id:$status",
        )
        val actorDev = findDeviceById(actorDeviceId)
        deviceEventBus.publish(
            type = DeviceEventTypes.APPROVAL_RESOLVED,
            sourceDeviceId = actorDeviceId,
            sourceDeviceName = actorDev?.name ?: actorDeviceId,
            sourcePlatform = actorPlatform ?: actorDev?.platform ?: "cloud",
            entityId = id,
            payload = buildJsonObject {
                put("id", id)
                put("status", status)
                toolCallId?.let { put("toolCallId", it) }
                toolName?.let { put("toolName", it) }
                conversationId?.let { put("conversationId", it) }
                put("actorDeviceId", actorDeviceId)
            },
        )
    }

    internal fun publishApprovalStatusSynced(
        id: String,
        status: String,
        actorDeviceId: String,
        ownerDeviceId: String,
        conversationId: String?,
        toolCallId: String?,
    ) {
        eventBus.publish(
            type = CrossDeviceEventBus.EVENT_APPROVAL_STATUS_SYNCED,
            payload = buildJsonObject {
                put("id", id)
                put("status", status)
                put("actorDeviceId", actorDeviceId)
                put("ownerDeviceId", ownerDeviceId)
                put("statusOnly", true)
                put("localSync", true)
                put("origin", "owner_local_sync")
                conversationId?.let { put("conversationId", it) }
                toolCallId?.let { put("toolCallId", it) }
            },
            targetDeviceId = null,
            conversationId = conversationId,
            eventId = "approval_status_synced:$id:$status",
        )
    }

    internal fun sessionToPendingApprovalItem(session: SessionDto, pending: PendingApprovalDto): PendingApprovalItem {
        val riskLevel = when (pending.riskLevel?.uppercase()) {
            "L1", "L2", "L3" -> pending.riskLevel.uppercase()
            else -> if (pending.highRisk) "L3" else "L2"
        }
        val workId = session.key.removePrefix("amber:work:").takeIf { session.key.startsWith("amber:work:") }
        return PendingApprovalItem(
            id = unifiedApprovalId(session.key, pending.toolCallId),
            kind = "tool_approval",
            sessionId = session.key,
            conversationId = session.conversationId,
            workItemId = workId,
            toolCallId = pending.toolCallId,
            toolName = pending.tool,
            detail = CredentialRedactor.redact(pending.detail ?: pending.targetSummary ?: session.subject).take(600),
            highRisk = pending.highRisk,
            riskLevel = riskLevel,
            requiresLocalApproval = pending.needsLocalDecision,
            sourceDeviceId = pending.targetDevice,
            sourcePlatform = inferPlatform(pending.targetDevice),
            question = null,
            options = null,
            createdAtMs = (session.updatedAt * 1_000.0).toLong(),
            expiresAtMs = null,
        )
    }

    @Synchronized
    fun getSession(sessionKey: String): SessionDto? = sessions[sessionKey]

    @Synchronized
    fun listSessions(): List<SessionDto> = sessions.values.toList()

    @Synchronized
    fun setMonitored(sessionKey: String, monitored: Boolean): Boolean {
        val existing = sessions[sessionKey]
        if (existing != null) {
            sessions[sessionKey] = existing.copy(monitored = monitored)
            persistSessions()
            recordAudit("monitor", mapOf("task" to sessionKey, "monitored" to monitored.toString()))
            return true
        }
        if (macMergeStore.setExternalSessionMonitored(sessionKey, monitored)) {
            recordAudit("monitor", mapOf("task" to sessionKey, "monitored" to monitored.toString()))
            return true
        }
        return false
    }

    @Synchronized
    fun buildStatusResponse(device: PairedDevice, nowSeconds: Double = nowEpochSeconds()): StatusResponseDto {
        val pairedDevices = runCatching { loadDevicesStrict() }.getOrDefault(emptyList())
        val freshDevice = pairedDevices.firstOrNull { it.id == device.id } ?: device
        val pairedIds = pairedDevices.mapTo(HashSet()) { it.id }
        val combinedSessions = LinkedHashMap<String, SessionDto>()
        sessions.values.forEach { combinedSessions[it.key] = it }
        macMergeStore.listExternalSessions(pairedIds).forEach { combinedSessions.putIfAbsent(it.key, it) }
        val orderedSessions = combinedSessions.values
            .sortedWith(
                compareByDescending<SessionDto> { if (it.isOpen) 1 else 0 }
                    .thenByDescending { it.updatedAt }
            )
            .take(50)
        return StatusResponseDto(
            gateway = identity,
            device = DeviceSummaryDto(
                id = freshDevice.id,
                name = freshDevice.name,
                pushRegistered = freshDevice.pushToken != null,
                features = freshDevice.features,
            ),
            serverTime = nowSeconds,
            health = HealthSnapshotDto(
                sampledAt = nowSeconds,
                diskFreeBytes = dataDir.usableSpace,
            ),
            sessions = orderedSessions,
            soulRevision = soulRevisionProvider(),
            memoryRev = memoryRevProvider(),
        )
    }

    @Synchronized
    fun buildBoardResponse(nowSeconds: Double = nowEpochSeconds()): BoardResponseDto {
        val items = mutableListOf<BoardItemDto>()
        val sevenDaysAgo = nowSeconds - 7 * 86400.0
        val twentyFourHoursAgo = nowSeconds - 24 * 3600.0

        // Keep external sessions in /v1/status for older monitors, never on the Amber task board.
        for (session in sessions.values) {
            if (session.agent != "amber") continue
            // Skip orphan open sessions older than 24h without active approval
            if (session.isOpen && session.updatedAt < twentyFourHoursAgo && session.pendingApproval == null) {
                continue
            }
            val column = when {
                session.state == "waiting" -> "needsYou"
                session.state == "running" || session.state == "stalled" -> "running"
                session.state == "completed" || session.state == "stopped" -> {
                    if (session.updatedAt < sevenDaysAgo) continue
                    "done"
                }
                else -> continue
            }
            val approval = session.pendingApproval?.let {
                BoardApprovalDto(
                    sessionKey = session.key,
                    toolCallId = it.toolCallId,
                    tool = it.tool,
                    detail = it.detail?.let(CredentialRedactor::redact),
                    highRisk = it.highRisk,
                    riskLevel = it.riskLevel ?: if (it.highRisk) "L3" else "L2",
                    targetDevice = it.targetDevice,
                    targetSummary = it.targetSummary?.let(CredentialRedactor::redact),
                    diffPreview = it.diffPreview?.let(CredentialRedactor::redact),
                    requiresLocalApproval = it.needsLocalDecision,
                )
            }
            val detail = when {
                approval != null -> "等你确认 · ${approval.tool}"
                session.state == "running" -> "正在运行"
                session.abnormal -> "执行异常"
                else -> session.summary ?: session.subject
            }
            items.add(
                BoardItemDto(
                    id = "run:${session.key.removePrefix("amber:")}",
                    kind = "run",
                    column = column,
                    title = session.subject,
                    detail = detail,
                    updatedAt = session.updatedAt,
                    conversationId = session.conversationId,
                    waitingForReply = session.state == "waiting" && session.waitReason != "permission",
                    failed = session.abnormal,
                    approval = approval,
                )
            )
        }

        for (schedule in schedules.values) {
            if (schedule.enabled && !schedule.running) {
                items.add(
                    BoardItemDto(
                        id = "schedule:${schedule.id}",
                        kind = "schedule",
                        column = "scheduled",
                        title = schedule.name,
                        detail = if (schedule.paused) "${schedule.rule} · 已暂停" else schedule.rule,
                        updatedAt = schedule.lastRunAt ?: nowSeconds,
                        scheduleId = schedule.id,
                        nextRunAt = if (schedule.paused) null else schedule.nextRunAt,
                        executionHost = schedule.executionHost ?: "cloud",
                    )
                )
            }
        }

        val pairedIds = runCatching { loadDevicesStrict().mapTo(HashSet()) { it.id } }.getOrDefault(emptySet())
        val existingBoardIds = items.mapTo(HashSet()) { it.id }
        schedules.keys.mapTo(existingBoardIds) { "schedule:$it" }

        for (macRun in macMergeStore.listSnapshotRuns(pairedIds)) {
            if (macRun.kind == "agentSession") continue
            if (existingBoardIds.add(macRun.id)) {
                items.add(macRun)
            }
        }

        for (macSchedule in macMergeStore.listSnapshotSchedules(pairedIds)) {
            val boardId = "schedule:${macSchedule.id}"
            if (existingBoardIds.add(boardId) && macSchedule.enabled && !macSchedule.running) {
                items.add(
                    BoardItemDto(
                        id = boardId,
                        kind = "schedule",
                        column = "scheduled",
                        title = macSchedule.name,
                        detail = if (macSchedule.paused) "${macSchedule.rule} · 已暂停" else macSchedule.rule,
                        updatedAt = macSchedule.lastRunAt ?: nowSeconds,
                        scheduleId = macSchedule.id,
                        nextRunAt = if (macSchedule.paused) null else macSchedule.nextRunAt,
                        executionHost = macSchedule.executionHost ?: "mac",
                    ),
                )
            }
        }

        val columnOrder = mapOf("needsYou" to 0, "running" to 1, "scheduled" to 2, "done" to 3)
        val sorted = items.sortedWith { a, b ->
            val colCmp = (columnOrder[a.column] ?: 99).compareTo(columnOrder[b.column] ?: 99)
            if (colCmp != 0) colCmp
            else if (a.column == "scheduled") {
                (a.nextRunAt ?: Double.MAX_VALUE).compareTo(b.nextRunAt ?: Double.MAX_VALUE)
            } else {
                b.updatedAt.compareTo(a.updatedAt)
            }
        }
        return BoardResponseDto(board = sorted)
    }

    /**
     * Mac-local approval stays on the target. A paired, biometrically verified foreground
     * client may approve ordinary or cloud operations. Remote denial is always available.
     */
    suspend fun processDecision(
        sessionKey: String?,
        toolCallId: String?,
        allow: Boolean?,
        actorDevice: String,
        trustedForegroundSource: Boolean,
        trustedNativeSurface: Boolean = trustedForegroundSource,
    ): DecisionHttpResult {
        if (sessionKey.isNullOrBlank() || !sessionKey.startsWith("amber:") || toolCallId.isNullOrBlank() || allow == null) {
            return DecisionHttpResult(400, "需要 sessionKey、toolCallId 与 allow")
        }
        val runId = sessionKey.removePrefix("amber:")
        val session = synchronized(this) { sessions[sessionKey] }
        val pending = session?.pendingApproval

        recordAudit(
            "amber-decision",
            buildMap {
                put("device", actorDevice)
                put("task", sessionKey)
                put("run", runId)
                put("toolCallId", toolCallId)
                put("allow", allow.toString())
                put("decision", if (allow) "allow" else "deny")
                if (pending != null) put("tool", pending.tool)
            },
        )

        if (session == null || session.state != "waiting" || pending == null || pending.toolCallId != toolCallId) {
            recordAudit(
                "amber-decision-result",
                mapOf(
                    "task" to sessionKey,
                    "run" to runId,
                    "tool" to (pending?.tool ?: ""),
                    "toolCallId" to toolCallId,
                    "allow" to allow.toString(),
                    "decision" to if (allow) "allow" else "deny",
                    "outcome" to "stale",
                    "device" to actorDevice,
                ),
            )
            return DecisionHttpResult(409, "这次审批已经结束", outcome = "stale")
        }

        val resolvedRiskLevel = pending.riskLevel?.uppercase()?.takeIf { it in setOf("L1", "L2", "L3") }
            ?: if (pending.highRisk) "L3" else "L2"
        val isHighRiskL3 = pending.highRisk || resolvedRiskLevel == "L3"
        val requiresLocal = pending.needsLocalDecision
        val missingProof = if (isHighRiskL3) {
            !trustedForegroundSource
        } else {
            !(trustedForegroundSource || trustedNativeSurface)
        }
        if (allow && (requiresLocal || missingProof)) {
            val remoteL3Suspended = !requiresLocal && isHighRiskL3
            recordAudit(
                "amber-decision-result",
                mapOf(
                    "task" to sessionKey,
                    "run" to runId,
                    "tool" to pending.tool,
                    "toolCallId" to toolCallId,
                    "allow" to "true",
                    "decision" to "allow",
                    "riskLevel" to resolvedRiskLevel,
                    "requiresLocalApproval" to (requiresLocal || remoteL3Suspended).toString(),
                    "outcome" to if (remoteL3Suspended) "remote_l3_approval_suspended" else "rejected_high_risk",
                    "device" to actorDevice,
                ),
            )
            return DecisionHttpResult(
                status = 403,
                error = when {
                    requiresLocal -> "操作（$resolvedRiskLevel）只能在目标设备本机核对后批准"
                    remoteL3Suspended -> "操作（$resolvedRiskLevel）远程批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝"
                    else -> "操作（$resolvedRiskLevel）需要已配对原生 App 核对批准"
                },
                outcome = "rejected_high_risk",
                riskLevel = resolvedRiskLevel,
                targetDevice = pending.targetDevice,
                targetSummary = pending.targetSummary,
                diffPreview = pending.diffPreview,
                requiresLocalApproval = requiresLocal || remoteL3Suspended,
                errorCode = when {
                    requiresLocal -> "requires_local_approval"
                    remoteL3Suspended -> "remote_l3_approval_suspended"
                    else -> "untrusted_approval_surface"
                },
            )
        }

        val listeners = synchronized(this) { decisionListeners.toList() }
        val handled = withContext(DecisionActorContext(actorDevice)) {
            var matched = false
            for (listener in listeners) {
                if (listener(sessionKey, toolCallId, allow)) {
                    matched = true
                    break
                }
            }
            matched
        }
        if (!handled) {
            recordAudit(
                "amber-decision-result",
                mapOf(
                    "task" to sessionKey,
                    "run" to runId,
                    "tool" to pending.tool,
                    "toolCallId" to toolCallId,
                    "allow" to allow.toString(),
                    "decision" to if (allow) "allow" else "deny",
                    "outcome" to "stale",
                    "device" to actorDevice,
                ),
            )
            return DecisionHttpResult(409, "这次审批已经结束", outcome = "stale")
        }

        val outcome = if (allow) "approved" else "denied"
        val approvalId = unifiedApprovalId(sessionKey, toolCallId)
        recordResolvedApproval(approvalId, outcome)
        publishApprovalResolved(
            id = approvalId,
            status = outcome,
            actorDeviceId = actorDevice,
            conversationId = session.conversationId,
            toolCallId = toolCallId,
            toolName = pending.tool,
        )
        recordAudit(
            "amber-decision-result",
            mapOf(
                "task" to sessionKey,
                "run" to runId,
                "tool" to pending.tool,
                "toolCallId" to toolCallId,
                "allow" to allow.toString(),
                "decision" to if (allow) "allow" else "deny",
                "outcome" to outcome,
                "device" to actorDevice,
            ),
        )
        return DecisionHttpResult(status = 200, error = null, outcome = outcome)
    }

    fun registerPendingAskUser(record: PendingAskUserRecord): PendingApprovalItem {
        val item = synchronized(this) {
            val cleanId = record.id.trim().ifEmpty { "ask_${UUID.randomUUID().toString().lowercase().take(12)}" }
            val normalized = record.copy(
                id = cleanId,
                detail = CredentialRedactor.redact(record.detail).take(600),
                question = CredentialRedactor.redact(record.question).take(600),
                options = record.options?.map { CredentialRedactor.redact(it).trim().take(120) }?.filter { it.isNotEmpty() }?.take(8),
            )
            pendingAskUsers[cleanId] = normalized
            resolvedApprovalStatuses.remove(cleanId)
            normalized.toPendingApprovalItem()
        }
        publishApprovalCreated(item)
        return item
    }

    @Synchronized
    fun removePendingAskUser(id: String) {
        pendingAskUsers.remove(id)
    }

    @Synchronized
    fun listPendingApprovals(
        nowMs: Long = (clockEpochSeconds() * 1_000.0).toLong(),
        excludeOwner: String? = null,
    ): PendingApprovalsResponse {
        deviceToolMailbox.expireStaleCalls()
        pruneExpiredAskUsersLocked(nowMs)
        val items = mutableListOf<PendingApprovalItem>()
        for (session in sessions.values) {
            val pending = session.pendingApproval ?: continue
            if (session.state != "waiting") continue
            items += sessionToPendingApprovalItem(session, pending)
        }
        for (ask in pendingAskUsers.values) {
            items += ask.toPendingApprovalItem()
        }
        items += deviceToolMailbox.pendingScreenRecordingApprovals()
        val pairedIds = runCatching { loadDevicesStrict().mapTo(HashSet()) { it.id } }.getOrDefault(emptySet())
        val existingIds = items.mapTo(HashSet()) { it.id }
        for (devApproval in macMergeStore.listPendingDeviceApprovals(pairedIds)) {
            if (devApproval.sourceDeviceId != excludeOwner && existingIds.add(devApproval.id)) {
                items += devApproval
            }
        }
        items.sortByDescending { it.createdAtMs }
        return PendingApprovalsResponse(items = items, serverTimeMs = nowMs)
    }

    data class UnifiedResolveResult(
        val id: String,
        val status: String = "",
        val httpStatus: Int = 200,
        val error: String? = null,
        val riskLevel: String? = null,
        val targetDevice: String? = null,
        val targetSummary: String? = null,
        val diffPreview: String? = null,
        val requiresLocalApproval: Boolean? = null,
        val toolName: String? = null,
        val conversationId: String? = null,
        val workItemId: String? = null,
        val approvalId: String? = null,
        val toolCallId: String? = null,
        val topicId: String? = null,
        val errorCode: String? = null,
    ) {
        val statusCode: Int get() = httpStatus
    }

    suspend fun resolveUnifiedApproval(
        id: String,
        decision: String,
        answer: String?,
        reason: String?,
        actorDeviceId: String,
        actorPlatform: String?,
        trustedForegroundSource: Boolean,
        trustedNativeSurface: Boolean,
    ): UnifiedResolveResult {
        val cleanId = id.trim()
        val normalizedDecision = decision.trim().lowercase()
        if (normalizedDecision !in setOf("approve", "deny", "answer")) {
            return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "invalid_decision")
        }
        if (cleanId.startsWith(DeviceToolMailbox.SCREEN_RECORD_APPROVAL_PREFIX)) {
            if (normalizedDecision == "answer") {
                return UnifiedResolveResult(cleanId, httpStatus = 400, error = "tool_approval_requires_approve_or_deny")
            }
            val allow = normalizedDecision == "approve"
            val callId = cleanId.removePrefix(DeviceToolMailbox.SCREEN_RECORD_APPROVAL_PREFIX)
            val approval = deviceToolMailbox.pendingScreenRecordingApprovals().firstOrNull { it.id == cleanId }
            if (approval != null && allow && !trustedForegroundSource) {
                return UnifiedResolveResult(
                    id = cleanId,
                    httpStatus = 403,
                    error = "录制屏幕（L3）远程批准已暂挂，本次请求可拒绝或等待过期",
                    riskLevel = "L3",
                    requiresLocalApproval = true,
                    errorCode = "remote_l3_approval_suspended",
                )
            }
            if (approval == null || !deviceToolMailbox.resolveScreenRecordingApproval(callId, allow)) {
                val known = deviceToolMailbox.getCallState(callId) != null
                return UnifiedResolveResult(
                    cleanId,
                    status = if (known) "already_resolved" else "",
                    httpStatus = if (known) 200 else 404,
                    error = if (known) null else "approval_not_found",
                )
            }
            val status = if (allow) "approved" else "denied"
            publishApprovalResolved(
                id = cleanId,
                status = status,
                actorDeviceId = actorDeviceId,
                conversationId = approval.conversationId,
                toolCallId = callId,
                toolName = approval.toolName,
                actorPlatform = actorPlatform,
            )
            recordAudit("amber-approval-resolve", mapOf("id" to cleanId, "status" to status, "device" to actorDeviceId))
            return UnifiedResolveResult(cleanId, status, toolName = approval.toolName, conversationId = approval.conversationId, toolCallId = callId)
        }

        val nowMs = (clockEpochSeconds() * 1_000.0).toLong()
        val askRecord = synchronized(this) {
            pruneExpiredAskUsersLocked(nowMs)
            pendingAskUsers[cleanId]
        }
        if (askRecord != null) {
            if (normalizedDecision == "approve") {
                return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "ask_user_requires_answer_or_deny")
            }
            val cleanAnswer = answer?.let { CredentialRedactor.redact(it).trim().take(4_000) }?.takeIf { it.isNotEmpty() }
            if (normalizedDecision == "answer" && cleanAnswer == null) {
                return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "empty_answer")
            }
            val resolvedStatus = if (normalizedDecision == "answer") "answered" else "denied"
            synchronized(this) {
                if (resolvedApprovalStatuses.containsKey(cleanId)) {
                    return UnifiedResolveResult(id = cleanId, status = "already_resolved", httpStatus = 200)
                }
                if (pendingAskUsers[cleanId] !== askRecord ||
                    askRecord.onAnswer?.invoke(normalizedDecision, cleanAnswer, reason, actorDeviceId) != true) {
                    return UnifiedResolveResult(id = cleanId, httpStatus = 404, error = "approval_not_found")
                }
                pendingAskUsers.remove(cleanId)
                recordResolvedApproval(cleanId, resolvedStatus)
            }
            recordAudit(
                "amber-approval-resolve",
                buildMap {
                    put("id", cleanId)
                    put("kind", "ask_user")
                    put("decision", normalizedDecision)
                    put("status", resolvedStatus)
                    put("device", actorDeviceId)
                    actorPlatform?.let { put("platform", it) }
                },
            )
            publishApprovalResolved(
                id = cleanId,
                status = resolvedStatus,
                actorDeviceId = actorDeviceId,
                conversationId = askRecord.conversationId,
                toolCallId = askRecord.toolCallId,
                toolName = askRecord.toolName,
                actorPlatform = actorPlatform,
            )
            return UnifiedResolveResult(
                id = cleanId,
                status = resolvedStatus,
                httpStatus = 200,
                toolName = askRecord.toolName,
                conversationId = askRecord.conversationId,
                workItemId = askRecord.workItemId,
                approvalId = cleanId,
                toolCallId = askRecord.toolCallId,
                topicId = askRecord.topicId,
            )
        }

        deviceToolMailbox.expireStaleCalls()
        val deviceApproval = macMergeStore.getDeviceApproval(cleanId)
        if (deviceApproval != null) {
            if (deviceApproval.status != MacGatewayMergeStore.STATUS_PENDING) {
                return UnifiedResolveResult(id = cleanId, status = "already_resolved", httpStatus = 200)
            }
            val isOwnerDeviceActor = actorDeviceId.equals(deviceApproval.ownerDeviceId, ignoreCase = true)
            val resolvedStatus: String
            if (deviceApproval.kind == "ask_user") {
                if (normalizedDecision == "approve") {
                    return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "ask_user_requires_answer_or_deny")
                }
                val cleanAnswer = answer?.let { CredentialRedactor.redact(it).trim().take(4_000) }?.takeIf { it.isNotEmpty() }
                if (normalizedDecision == "answer" && cleanAnswer == null) {
                    return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "empty_answer")
                }
                resolvedStatus = if (normalizedDecision == "answer") "answered" else "denied"
            } else {
                if (normalizedDecision == "answer") {
                    return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "tool_approval_requires_approve_or_deny")
                }
                val allow = normalizedDecision == "approve"
                val resolvedRisk = deviceApproval.riskLevel.uppercase().takeIf { it in setOf("L1", "L2", "L3") }
                    ?: if (deviceApproval.highRisk) "L3" else "L2"
                val needsHighRiskProof = deviceApproval.highRisk || resolvedRisk == "L3" || deviceApproval.requiresLocalApproval
                val isOwnerLocalSync = isOwnerDeviceActor && trustedNativeSurface
                if (allow) {
                    val permitted = if (needsHighRiskProof) {
                        trustedForegroundSource || isOwnerLocalSync
                    } else {
                        trustedForegroundSource || trustedNativeSurface
                    }
                    if (!permitted) {
                        val remoteL3Suspended = needsHighRiskProof && !isOwnerLocalSync
                        return UnifiedResolveResult(
                            id = cleanId,
                            httpStatus = 403,
                            error = if (remoteL3Suspended) {
                                "操作（$resolvedRisk）远程批准已暂挂，任务保持等待，请在目标设备本机确认或直接拒绝"
                            } else {
                                "操作（$resolvedRisk）需要已配对原生 App 核对批准"
                            },
                            riskLevel = resolvedRisk,
                            targetDevice = deviceApproval.ownerDeviceId,
                            targetSummary = deviceApproval.targetSummary,
                            diffPreview = deviceApproval.diffPreview,
                            requiresLocalApproval = deviceApproval.requiresLocalApproval || remoteL3Suspended,
                            errorCode = if (remoteL3Suspended) "remote_l3_approval_suspended" else "untrusted_approval_surface",
                        )
                    }
                }
                resolvedStatus = if (allow) "approved" else "denied"
            }

            val resolvedPair = macMergeStore.resolveDeviceApproval(
                id = cleanId,
                status = resolvedStatus,
                actorDeviceId = actorDeviceId,
                answer = answer,
                reason = reason,
                nowMs = nowMs,
                actorPlatform = actorPlatform,
                remoteDecision = !isOwnerDeviceActor,
                foregroundVerified = trustedForegroundSource,
            ) ?: return UnifiedResolveResult(id = cleanId, httpStatus = 404, error = "approval_not_found")
            if (resolvedPair.second) {
                return UnifiedResolveResult(id = cleanId, status = "already_resolved", httpStatus = 200)
            }
            recordResolvedApproval(cleanId, resolvedStatus)
            recordAudit(
                "amber-approval-resolve",
                buildMap {
                    put("id", cleanId)
                    put("kind", deviceApproval.kind)
                    put("decision", normalizedDecision)
                    put("status", resolvedStatus)
                    put("device", actorDeviceId)
                    put("ownerDevice", deviceApproval.ownerDeviceId)
                    put("ownerLocalSync", isOwnerDeviceActor.toString())
                    actorPlatform?.let { put("platform", it) }
                },
            )
            // H-03: Separate owner's own local-sync receipt into status-only `approval.status_synced`
            // so it only updates inbox/UI state and never re-enters the owner as an executable `approval.resolved`.
            if (isOwnerDeviceActor) {
                publishApprovalStatusSynced(
                    id = cleanId,
                    status = resolvedStatus,
                    actorDeviceId = actorDeviceId,
                    ownerDeviceId = deviceApproval.ownerDeviceId,
                    conversationId = deviceApproval.conversationId,
                    toolCallId = deviceApproval.toolCallId,
                )
            } else {
                publishApprovalResolved(
                    id = cleanId,
                    status = resolvedStatus,
                    actorDeviceId = actorDeviceId,
                    conversationId = deviceApproval.conversationId,
                    toolCallId = deviceApproval.toolCallId,
                    ownerDeviceId = deviceApproval.ownerDeviceId,
                    toolName = deviceApproval.toolName,
                    actorPlatform = actorPlatform,
                    approval = resolvedPair.first,
                )
            }
            return UnifiedResolveResult(
                id = cleanId,
                status = resolvedStatus,
                httpStatus = 200,
                toolName = deviceApproval.toolName,
                conversationId = deviceApproval.conversationId,
                workItemId = deviceApproval.workItemId,
                approvalId = cleanId,
                toolCallId = deviceApproval.toolCallId,
            )
        }

        val matchedSession: Pair<SessionDto, PendingApprovalDto>? = synchronized(this) {
            sessions.values.firstNotNullOfOrNull { s ->
                val p = s.pendingApproval ?: return@firstNotNullOfOrNull null
                if (s.state == "waiting" && (unifiedApprovalId(s.key, p.toolCallId) == cleanId || p.toolCallId == cleanId)) {
                    s to p
                } else null
            }
        }
        if (matchedSession == null) {
            val already = synchronized(this) { resolvedApprovalStatuses.containsKey(cleanId) }
            return if (already) {
                UnifiedResolveResult(id = cleanId, status = "already_resolved", httpStatus = 200)
            } else {
                UnifiedResolveResult(id = cleanId, httpStatus = 404, error = "approval_not_found")
            }
        }

        if (normalizedDecision == "answer") {
            return UnifiedResolveResult(id = cleanId, httpStatus = 400, error = "tool_approval_requires_approve_or_deny")
        }
        val (session, pending) = matchedSession
        val allow = normalizedDecision == "approve"
        val dec = processDecision(
            sessionKey = session.key,
            toolCallId = pending.toolCallId,
            allow = allow,
            actorDevice = actorDeviceId,
            trustedForegroundSource = trustedForegroundSource,
            trustedNativeSurface = trustedNativeSurface,
        )
        val canonicalId = unifiedApprovalId(session.key, pending.toolCallId)
        if (dec.error != null) {
            if (dec.status == 409 && synchronized(this) { resolvedApprovalStatuses.containsKey(canonicalId) }) {
                return UnifiedResolveResult(id = cleanId, status = "already_resolved", httpStatus = 200)
            }
            return UnifiedResolveResult(
                id = cleanId,
                httpStatus = dec.status,
                error = dec.error,
                riskLevel = dec.riskLevel,
                targetDevice = dec.targetDevice,
                targetSummary = dec.targetSummary,
                diffPreview = dec.diffPreview,
                requiresLocalApproval = dec.requiresLocalApproval,
                errorCode = dec.errorCode,
            )
        }
        val resolvedStatus = if (allow) "approved" else "denied"
        recordResolvedApproval(canonicalId, resolvedStatus)
        recordResolvedApproval(cleanId, resolvedStatus)
        val workId = session.key.removePrefix("amber:work:").takeIf { session.key.startsWith("amber:work:") }
        return UnifiedResolveResult(
            id = cleanId,
            status = resolvedStatus,
            httpStatus = 200,
            toolName = pending.tool,
            conversationId = session.conversationId,
            workItemId = workId,
            approvalId = canonicalId,
            toolCallId = pending.toolCallId,
        )
    }

    @Synchronized
    private fun recordResolvedApproval(id: String, status: String) {
        resolvedApprovalStatuses[id] = status
        while (resolvedApprovalStatuses.size > 256) {
            val oldest = resolvedApprovalStatuses.keys.firstOrNull() ?: break
            resolvedApprovalStatuses.remove(oldest)
        }
    }

    private fun pruneExpiredAskUsersLocked(nowMs: Long) {
        val it = pendingAskUsers.entries.iterator()
        while (it.hasNext()) {
            val exp = it.next().value.expiresAtMs
            if (exp != null && nowMs >= exp) {
                it.remove()
            }
        }
    }

    private fun PendingAskUserRecord.toPendingApprovalItem() = PendingApprovalItem(
        id = id,
        kind = "ask_user",
        sessionId = sessionId,
        conversationId = conversationId,
        workItemId = workItemId,
        toolCallId = toolCallId,
        toolName = toolName,
        detail = detail,
        highRisk = false,
        riskLevel = "L1",
        requiresLocalApproval = false,
        sourceDeviceId = sourceDeviceId,
        sourcePlatform = sourcePlatform,
        question = question,
        options = options,
        createdAtMs = createdAtMs,
        expiresAtMs = expiresAtMs,
    )

    private fun inferPlatform(targetDevice: String?): String? {
        val raw = targetDevice?.trim()?.lowercase() ?: return null
        return when {
            raw.contains("mac") -> "macos"
            raw.contains("ios") || raw.contains("iphone") || raw.contains("ipad") -> "ios"
            raw.contains("android") -> "android"
            raw.contains("harmony") -> "harmony"
            else -> null
        }
    }

    data class DecisionHttpResult(
        val status: Int,
        val error: String? = null,
        val outcome: String = "",
        val riskLevel: String? = null,
        val targetDevice: String? = null,
        val targetSummary: String? = null,
        val diffPreview: String? = null,
        val requiresLocalApproval: Boolean? = null,
        val errorCode: String? = null,
    )

    @Synchronized
    fun listSchedules(): List<ScheduleSummaryDto> {
        val out = LinkedHashMap<String, ScheduleSummaryDto>()
        for (s in schedules.values) {
            out[s.id] = s.summary()
        }
        val pairedIds = runCatching { loadDevicesStrict().mapTo(HashSet()) { it.id } }.getOrDefault(emptySet())
        for (macSched in macMergeStore.listSnapshotSchedules(pairedIds)) {
            out.putIfAbsent(macSched.id, macSched.summary())
        }
        return out.values.toList()
    }

    suspend fun dispatchMacScheduleControlIfOwned(
        requester: PairedDevice,
        scheduleId: String,
        action: String,
        enabled: Boolean? = null,
    ): Pair<Int, Any>? {
        val pairedDevices = runCatching { loadDevicesStrict() }.getOrDefault(emptyList())
        val pairedIds = pairedDevices.mapTo(HashSet()) { it.id }
        val (ownerDeviceId, schedule) = macMergeStore.findSnapshotScheduleOwner(scheduleId, pairedIds) ?: return null
        val args = buildJsonObject {
            put("action", action)
            put("scheduleId", scheduleId)
            if (enabled != null) put("enabled", enabled)
        }
        val callResp = deviceToolMailbox.invokeFromClient(
            requester = requester,
            targetDeviceId = ownerDeviceId,
            tool = "mac_schedule_control",
            arguments = args,
            waitSeconds = 0,
            conversationId = null,
            pairedDevices = pairedDevices,
        )
        if (callResp.status == "failed") {
            val code = callResp.error?.code.orEmpty()
            val statusCode = when (code) {
                "device_offline" -> 503
                "device_denied" -> 403
                "rate_limited" -> 429
                else -> 409
            }
            return statusCode to (callResp.error?.message ?: "Mac 定时任务调度失败")
        }
        val updated = when (action) {
            "set_enabled" -> schedule.copy(enabled = enabled ?: schedule.enabled)
            "run" -> schedule.copy(running = true, lastStatus = "submitting")
            else -> schedule
        }
        recordAudit(
            "mac-schedule-control",
            mapOf(
                "device" to requester.id,
                "target" to ownerDeviceId,
                "schedule" to scheduleId,
                "action" to action,
                "callId" to callResp.callId,
            ),
        )
        return 200 to updated
    }

    @Synchronized
    fun getSchedule(id: String): ScheduleSummaryDto? = schedules[id]

    private fun ScheduleSummaryDto.nextCalendarRun(nowSeconds: Double): Double? {
        val h = hour ?: return null // Older schedules used fixed intervals only.
        val m = minute ?: return null
        val today = Instant.ofEpochSecond(kotlin.math.floor(nowSeconds).toLong()).atZone(timezone).toLocalDate()
        for (offset in 0L..7L) {
            val date = today.plusDays(offset)
            val day = date.dayOfWeek.value
            if (rule == "weekdays" && day > 5) continue
            // Apple Calendar numbers Sunday as 1, java.time numbers Monday as 1.
            if (rule == "weekly" && day % 7 + 1 !in weekdays.orEmpty()) continue
            val slot = date.atTime(h, m).atZone(timezone).toEpochSecond().toDouble()
            if (slot > nowSeconds) return slot
        }
        error("定时任务没有可用的执行日期")
    }

    @Synchronized
    fun createSchedule(
        name: String?,
        prompt: String?,
        rule: String?,
        intervalMinutes: Int? = null,
        deviceId: String = "remote",
        hour: Int? = null,
        minute: Int? = null,
        weekdays: List<Int>? = null,
        uiTemplate: JsonObject? = null,
        uiTemplateDisabled: Boolean? = null,
    ): Pair<Int, Any> {
        val cleanName = name?.trim().orEmpty()
        val cleanPrompt = CredentialRedactor.redact(prompt?.trim().orEmpty())
        val cleanRule = rule?.trim().orEmpty()
        if (!NativeTaskRequest.validTitle(cleanName)) return 400 to "name 必须为 1..${NativeTaskRequest.MAX_TITLE_LENGTH} 字符"
        if (!NativeTaskRequest.validText(cleanPrompt)) return 400 to "prompt 必须为 1..${NativeTaskRequest.MAX_TEXT_LENGTH} 字符"
        if (cleanRule !in VALID_SCHEDULE_RULES) return 400 to "需要合法的 rule"
        if (intervalMinutes != null && intervalMinutes !in 15..10080) {
            return 400 to "规则间隔须为 15..10080 分钟"
        }
        if (hour != null || minute != null || weekdays != null) {
            if (cleanRule !in setOf("daily", "weekdays", "weekly") || hour !in 0..23 || minute !in 0..59) {
                return 400 to "日历任务需要有效的小时和分钟"
            }
            if (cleanRule == "weekly") {
                if (weekdays.isNullOrEmpty() || weekdays.any { it !in 1..7 }) return 400 to "请选择有效的星期"
            } else if (weekdays != null) return 400 to "只有每周任务可以指定星期"
        }
        if (uiTemplate != null && uiTemplateDisabled != null) return 400 to "ui_template 与 ui_template_disabled 互斥"
        val template = uiTemplate?.let {
            runCatching { ScheduledUi.template(it) }.getOrNull() ?: return 400 to "无效的只读 ui_template"
        }
        val resolvedInterval = when (cleanRule) {
            "interval" -> intervalMinutes ?: 60
            "hourly" -> intervalMinutes?.coerceAtLeast(15) ?: 60
            "daily", "weekdays" -> intervalMinutes?.coerceAtLeast(15) ?: 1440
            "weekly" -> intervalMinutes?.coerceAtLeast(15) ?: 10080
            else -> intervalMinutes?.coerceAtLeast(15) ?: 60
        }
        val boundOwnerDeviceId = deviceId.trim().takeIf { it.isNotEmpty() && it != "remote" }
        // C3 §5.2: Remote schedule creation NEVER enables autoApproveOrdinary or autoApproveHighRisk
        val now = clockEpochSeconds()
        val draft = ScheduleSummaryDto(
            id = UUID.randomUUID().toString().lowercase(),
            name = cleanName,
            prompt = cleanPrompt,
            rule = cleanRule,
            enabled = true,
            running = false,
            paused = false,
            hour = hour,
            minute = minute,
            weekdays = weekdays?.distinct()?.sorted(),
            autoApprovesHighRisk = false,
            ownerDeviceId = boundOwnerDeviceId,
            intervalMinutes = resolvedInterval,
            uiTemplate = template,
            uiTemplateRevision = if (template != null || uiTemplateDisabled == true) 1 else 0,
            uiTemplateDisabled = uiTemplateDisabled == true,
        )
        val schedule = draft.copy(nextRunAt = draft.nextCalendarRun(now) ?: (now + resolvedInterval * 60.0))
        persistSchedules(mapOf(schedule.id to schedule))
        recordAudit("amber-schedule-create", mapOf("device" to deviceId, "name" to schedule.name))
        return 200 to schedule
    }

    @Synchronized
    internal fun editOwnedSchedule(
        actorId: String, id: String, name: String?, prompt: String?, delete: Boolean = false,
        uiTemplate: JsonObject? = null, resetUiTemplate: Boolean = false, uiTemplateDisabled: Boolean? = null,
    ) {
        val old = schedules[id]
        require(old != null && old.ownerDeviceId == actorId)
        val edits = listOf(uiTemplate != null, resetUiTemplate, uiTemplateDisabled != null).count { it }
        require(!old.running || (!delete && name == null && prompt == null && edits == 1))
        if (delete) {
            atomicWrite(schedulesFile, json.encodeToString(schedules.values.filterNot { it.id == id }))
            schedules.remove(id)
        } else {
            require(name == null || NativeTaskRequest.validTitle(name))
            require(prompt == null || NativeTaskRequest.validText(prompt))
            require(edits <= 1)
            val layout = when {
                resetUiTemplate -> null
                uiTemplate != null -> requireNotNull(runCatching { ScheduledUi.template(uiTemplate) }.getOrNull())
                else -> old.uiTemplate
            }
            persistSchedules(mapOf(id to old.copy(
                name = name ?: old.name,
                prompt = prompt ?: old.prompt,
                uiTemplate = layout,
                hasUiTemplate = layout != null,
                uiTemplateDisabled = if (edits == 0) old.uiTemplateDisabled else uiTemplateDisabled == true,
                uiTemplateRevision = old.uiTemplateRevision + edits,
            )))
        }
        recordAudit(if (delete) "amber-schedule-delete" else "amber-schedule-edit", mapOf("device" to actorId, "schedule" to id))
    }

    @Synchronized
    fun setScheduleEnabled(id: String, enabled: Boolean, deviceId: String = "remote"): Pair<Int, Any> {
        val existing = schedules[id] ?: return 404 to "找不到这个定时任务"
        val now = clockEpochSeconds()
        val nextRunAt = if (enabled) {
            existing.nextCalendarRun(now) ?: existing.nextRunAt?.takeIf { it > now }
                ?: (now + (existing.intervalMinutes ?: 60).coerceIn(15, 10080) * 60.0)
        } else {
            existing.nextRunAt
        }
        val updated = existing.copy(
            enabled = enabled,
            paused = if (enabled) false else existing.paused,
            nextRunAt = nextRunAt,
        )
        persistSchedules(mapOf(id to updated))
        recordAudit(
            "amber-schedule-enabled",
            mapOf("device" to deviceId, "schedule" to id, "enabled" to enabled.toString()),
        )
        return 200 to updated
    }

    @Synchronized
    fun triggerScheduleNow(id: String, deviceId: String = "remote"): Pair<Int, Any> {
        if (schedules[id] == null) return 404 to "找不到这个定时任务"
        return 409 to "定时任务须通过已认证的任务执行入口运行"
    }

    data class ClaimedScheduleRun(
        val schedule: ScheduleSummaryDto,
        val ownerDevice: PairedDevice,
        val slotEpochSec: Long,
    )

    sealed interface ManualClaimResult {
        data class Claimed(val claim: ClaimedScheduleRun) : ManualClaimResult
        data class Error(val status: Int, val message: String) : ManualClaimResult
    }

    @Synchronized
    fun claimScheduleForManualRun(
        id: String,
        requesterDevice: PairedDevice,
        nowSeconds: Double = clockEpochSeconds(),
    ): ManualClaimResult {
        val existing = schedules[id] ?: return ManualClaimResult.Error(404, "找不到这个定时任务")
        if (existing.running) return ManualClaimResult.Error(409, "定时任务已在运行中")
        val ownerDevice = loadDevicesStrict().firstOrNull { it.id == requesterDevice.id }
            ?: return ManualClaimResult.Error(403, "调用设备已解绑")
        val baseEpochSec = kotlin.math.floor(nowSeconds).toLong()
        val slotEpochSec = maxOf(baseEpochSec, (existing.lastSlotEpochSec ?: 0L) + 1L)
        val claimed = existing.copy(
            running = true,
            paused = false,
            lastStatus = "submitting",
            lastWorkItemId = null,
            lastRunDeviceId = ownerDevice.id,
            lastSlotEpochSec = slotEpochSec,
            lastError = null,
            ownerDeviceId = existing.ownerDeviceId ?: ownerDevice.id,
        )
        persistSchedules(mapOf(id to claimed))
        recordAudit("amber-schedule-run", mapOf("device" to requesterDevice.id, "schedule" to id, "slot" to slotEpochSec.toString()))
        return ManualClaimResult.Claimed(ClaimedScheduleRun(claimed, ownerDevice, slotEpochSec))
    }

    @Synchronized
    fun claimDueSchedules(nowSeconds: Double = clockEpochSeconds()): List<ClaimedScheduleRun> {
        val claimed = mutableListOf<ClaimedScheduleRun>()
        val changes = mutableMapOf<String, ScheduleSummaryDto>()
        val pairedDevices = loadDevicesStrict()
        for ((id, existing) in schedules) {
            if (!existing.enabled || existing.paused) continue
            // Legacy records lack a complete execution contract and require manual binding.
            val ownerId = existing.ownerDeviceId ?: continue
            val interval = existing.intervalMinutes ?: continue
            val nextRun = existing.nextRunAt ?: continue
            if (nowSeconds < nextRun) continue
            val ownerDevice = pairedDevices.firstOrNull { it.id == ownerId }
            if (ownerDevice == null) {
                changes[id] = existing.copy(lastError = "owner_unpaired")
                continue
            }
            val stepSec = interval.coerceIn(15, 10080) * 60.0
            val future = existing.nextCalendarRun(nowSeconds)
                ?: (nextRun + (kotlin.math.floor((nowSeconds - nextRun) / stepSec) + 1) * stepSec)
            if (existing.running) {
                changes[id] = existing.copy(nextRunAt = future)
                recordAudit("amber-schedule-skipped_overlap", mapOf("schedule" to id))
            } else {
                val slot = kotlin.math.floor(nextRun).toLong()
                val updated = existing.copy(
                    enabled = if (existing.rule == "once") false else existing.enabled,
                    running = true,
                    nextRunAt = if (existing.rule == "once") null else future,
                    lastStatus = "submitting",
                    lastWorkItemId = null,
                    lastRunDeviceId = ownerId,
                    lastSlotEpochSec = slot,
                    lastError = null,
                )
                changes[id] = updated
                claimed += ClaimedScheduleRun(updated, ownerDevice, slot)
                recordAudit("amber-schedule-due-claim", mapOf("schedule" to id, "slot" to slot.toString()))
            }
        }
        if (changes.isNotEmpty()) persistSchedules(changes)
        return claimed
    }

    @Synchronized
    fun attachScheduleWorkItem(
        id: String,
        workItemId: String,
        expectedSlotEpochSec: Long? = null,
        nowSeconds: Double = clockEpochSeconds(),
    ): ScheduleSummaryDto? {
        val existing = schedules[id] ?: return null
        if (expectedSlotEpochSec != null && (!existing.running || existing.lastSlotEpochSec != expectedSlotEpochSec)) return null
        val updated = existing.copy(
            lastStatus = "running",
            lastWorkItemId = workItemId,
            lastRunAt = nowSeconds,
        )
        schedules[id] = updated
        persistSchedules()
        return updated
    }

    @Synchronized
    fun failScheduleDispatch(
        id: String,
        error: String,
        expectedSlotEpochSec: Long? = null,
        nowSeconds: Double = clockEpochSeconds(),
    ): ScheduleSummaryDto? {
        val existing = schedules[id] ?: return null
        if (expectedSlotEpochSec != null && existing.lastSlotEpochSec != expectedSlotEpochSec) return null
        // Submission may have committed before an interruption. Preserve its idempotency key.
        val updated = existing.copy(
            running = true,
            lastStatus = "submitting",
            lastRunAt = nowSeconds,
            lastError = CredentialRedactor.redact(error).take(200),
        )
        schedules[id] = updated
        persistSchedules()
        return updated
    }

    @Synchronized
    fun settleScheduleForWorkItem(
        workItemId: String,
        outcome: String,
        errorDetail: String?,
        nowSeconds: Double = clockEpochSeconds(),
        settledItem: CloudWorkItemRecord? = null,
    ): Pair<ScheduleSummaryDto, PairedDevice?>? {
        val entry = schedules.entries.firstOrNull { it.value.running && it.value.lastWorkItemId == workItemId } ?: return null
        val normalized = outcome.trim().lowercase()
        val isCompleted = normalized == "completed"
        val isBlocked = normalized == "blocked"
        // Claim and adoption share the schedule lock. A late callback can never replace an edit.
        val schedule = entry.value
        val run = settledItem?.scheduledUi
        val snapshot = settledItem?.uiSnapshot as? JsonObject
        val firstLayout = if (isCompleted && settledItem?.state == WorkItemState.COMPLETED &&
            settledItem.workItemId == workItemId && snapshot != null && run != null &&
            run.scheduleId == schedule.id && run.slotEpochSec == schedule.lastSlotEpochSec &&
            schedule.rule != "once" && schedule.uiTemplate == null && !schedule.uiTemplateDisabled &&
            run.revision == schedule.uiTemplateRevision && run.firstLayout && !settledItem.watchSilent) {
            runCatching { ScheduledUi.layoutFrom(snapshot, workItemId).takeIf(ScheduledUi::reusable) }.getOrNull()
        } else null
        val updated = schedule.copy(
            uiTemplate = firstLayout ?: schedule.uiTemplate,
            hasUiTemplate = firstLayout != null || schedule.uiTemplate != null,
            uiTemplateRevision = schedule.uiTemplateRevision + if (firstLayout == null) 0 else 1,
            running = false,
            paused = isBlocked || entry.value.paused,
            lastStatus = when {
                isCompleted -> "completed"
                isBlocked -> "blocked"
                else -> "failed"
            },
            lastRunAt = nowSeconds,
            lastError = if (isCompleted) null else errorDetail?.let(CredentialRedactor::redact)?.take(200),
        )
        persistSchedules(mapOf(entry.key to updated))
        val owner = updated.ownerDeviceId?.let { ownerId ->
            runCatching { loadDevicesStrict().firstOrNull { it.id == ownerId } }.getOrNull()
        }
        return updated to owner
    }

    @Synchronized
    fun listRunningSchedules(): List<ScheduleSummaryDto> =
        schedules.values.filter { it.running }

    @Synchronized
    fun reconcileSchedulesOnRestart(
        workersWillRelaunch: Boolean,
        lookupWorkItem: (String) -> app.amber.cloud.orchestration.CloudWorkItemRecord?,
        nowSeconds: Double = clockEpochSeconds(),
    ): List<ScheduleSummaryDto> {
        // WAITING and IDLE are live states too. Only durable worker terminal evidence settles a run.
        for (s in schedules.values.toList().filter { it.running }) {
            val workId = s.lastWorkItemId ?: continue
            val item = lookupWorkItem(workId) ?: continue
            if (item.state.isTerminal) {
                settleScheduleForWorkItem(
                    workId,
                    item.settlementOutcome ?: if (item.state == app.amber.cloud.orchestration.WorkItemState.COMPLETED) "completed" else "failed",
                    item.failureReason,
                    nowSeconds,
                    settledItem = item,
                )
            }
        }
        return schedules.values.toList()
    }

    @Synchronized
    fun pendingScheduleSubmissions(): List<ClaimedScheduleRun> = schedules.values.toList().mapNotNull { schedule ->
        if (!schedule.running || schedule.lastWorkItemId != null) return@mapNotNull null
        val slot = schedule.lastSlotEpochSec ?: return@mapNotNull null
        val deviceId = schedule.lastRunDeviceId ?: schedule.ownerDeviceId ?: return@mapNotNull null
        val device = loadDevicesStrict().firstOrNull { it.id == deviceId } ?: run {
            schedules[schedule.id] = schedule.copy(running = false, lastError = "owner_unpaired")
            persistSchedules()
            return@mapNotNull null
        }
        ClaimedScheduleRun(schedule, device, slot)
    }

    @Synchronized
    fun setScheduleNextRunAtForTesting(id: String, nextRunAt: Double?): ScheduleSummaryDto? {
        val existing = schedules[id] ?: return null
        val updated = existing.copy(nextRunAt = nextRunAt)
        schedules[id] = updated
        persistSchedules()
        return updated
    }

    @Synchronized
    fun loadDevicesStrict(): List<PairedDevice> {
        if (!devicesFile.exists()) return emptyList()
        return json.decodeFromString<List<PairedDevice>>(devicesFile.readText())
    }

    @Synchronized
    fun saveDevicesStrict(devices: List<PairedDevice>) {
        atomicWrite(devicesFile, json.encodeToString(devices))
        EnvelopeCredentialVault.setOwnerOnlyPermissions(devicesFile)
    }

    @Synchronized
    fun recordAudit(action: String, detail: Map<String, String> = emptyMap()) {
        val obj = buildJsonObject {
            put("action", action)
            put("at", Instant.now().toString())
            for ((k, v) in detail.toSortedMap()) {
                put(k, CredentialRedactor.redact(v))
            }
        }
        val line = compactJson.encodeToString(JsonObject.serializer(), obj) + "\n"
        auditFile.parentFile?.mkdirs()
        if (!auditFile.exists()) {
            auditFile.writeText("")
            EnvelopeCredentialVault.setOwnerOnlyPermissions(auditFile)
        }
        Files.writeString(auditFile.toPath(), line, StandardOpenOption.CREATE, StandardOpenOption.APPEND)
    }

    @Synchronized
    fun readAuditEntries(): List<JsonObject> {
        if (!auditFile.exists()) return emptyList()
        return auditFile.readLines()
            .filter { it.isNotBlank() }
            .mapNotNull { runCatching { compactJson.decodeFromString(JsonObject.serializer(), it) }.getOrNull() }
    }

    private fun loadSessionsFromDisk() {
        if (!sessionsFile.exists()) return
        runCatching {
            val loaded = json.decodeFromString<List<SessionDto>>(sessionsFile.readText())
            val now = nowEpochSeconds()
            // Defect #2 / Cold-start recovery: any session left in waiting/running from a previous
            // process crash cannot auto-replay unconfirmed tool calls; mark stopped/abnormal.
            for (session in loaded) {
                if (session.state == "waiting" || session.state == "running") {
                    sessions[session.key] = session.copy(
                        state = "stopped",
                        waitReason = null,
                        abnormal = true,
                        pendingApproval = null,
                        updatedAt = now,
                    )
                } else {
                    sessions[session.key] = session
                }
            }
            persistSessions()
        }
    }

    private fun persistSessions() {
        atomicWrite(sessionsFile, json.encodeToString(sessions.values.toList()))
    }

    private fun loadSchedulesFromDisk() {
        if (Files.notExists(schedulesFile.toPath(), java.nio.file.LinkOption.NOFOLLOW_LINKS)) return
        val loaded = json.decodeFromString<List<ScheduleSummaryDto>>(Files.readString(schedulesFile.toPath()))
        for (schedule in loaded) schedules[schedule.id] = schedule
    }

    private fun persistSchedules(changes: Map<String, ScheduleSummaryDto> = emptyMap()) {
        val candidate = if (changes.isEmpty()) schedules else schedules + changes
        atomicWrite(schedulesFile, json.encodeToString(candidate.values.toList()))
        schedules.putAll(changes)
    }

    private fun atomicWrite(target: File, content: String) {
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeText(content)
        Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
    }

    companion object {
        const val MAX_DEVICE_NAME_LENGTH = 64
        const val DEVICE_CALL_WAKEUP_COOLDOWN_MS = 15_000L
        val VALID_PLATFORMS = setOf("ios", "android", "harmony", "macos", "linux")
        val NATIVE_PLATFORMS = setOf("ios", "android", "harmony", "macos")
        val VALID_SCHEDULE_RULES = setOf("once", "hourly", "daily", "weekdays", "weekly", "interval")

        internal fun sanitizeDeviceName(raw: String?): String? {
            if (raw == null) return null
            val stripped = buildString(raw.length) {
                var i = 0
                while (i < raw.length) {
                    val cp = raw.codePointAt(i)
                    i += Character.charCount(cp)
                    when {
                        cp == '\r'.code || cp == '\n'.code || cp == '\t'.code || cp == 0x2028 || cp == 0x2029 -> append(' ')
                        Character.isISOControl(cp) -> Unit
                        else -> appendCodePoint(cp)
                    }
                }
            }
            val collapsed = stripped.trim().replace(Regex(" {2,}"), " ")
            if (collapsed.isEmpty()) return null
            val redacted = redactContinuityText(collapsed).trim()
            if (redacted.isEmpty()) return null
            return if (redacted.length <= MAX_DEVICE_NAME_LENGTH) {
                redacted
            } else if (Character.isHighSurrogate(redacted[MAX_DEVICE_NAME_LENGTH - 1])) {
                redacted.substring(0, MAX_DEVICE_NAME_LENGTH - 1)
            } else {
                redacted.substring(0, MAX_DEVICE_NAME_LENGTH)
            }
        }

        fun nowEpochSeconds(): Double = System.currentTimeMillis() / 1000.0

        fun unifiedApprovalId(sessionKey: String, toolCallId: String): String =
            "apr_${sha256Hex("$sessionKey:$toolCallId").take(24)}"

        fun sha256Hex(input: String): String {
            val digest = AmberNativeBridge.sha256(input.encodeToByteArray())
                ?: error("SHA-256 unavailable")
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
