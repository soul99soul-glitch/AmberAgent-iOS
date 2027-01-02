package app.amber.cloud.gateway

import app.amber.cloud.runtime.ToolRiskPolicy
import app.amber.cloud.security.CredentialRedactor
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.longOrNull
import java.net.URI
import java.security.SecureRandom
import java.util.ArrayDeque

@Serializable
data class LanAccelConfig(
    val enabled: Boolean = false,
    val addresses: List<String> = emptyList(),
    val port: Int = 47823,
    val spkiFingerprint: String = "",
)

@Serializable
data class PeerDirectIdentityInfo(
    val v: Int,
    val spkiSha256: String,
) {
    fun isValid(): Boolean = v == SUPPORTED_VERSION && isValidSpkiSha256(spkiSha256)

    companion object {
        const val SUPPORTED_VERSION = 1
        private val SPKI_SHA256_REGEX = Regex("^[A-Za-z0-9+/]{43}=$")

        fun isValidSpkiSha256(value: String): Boolean {
            if (!SPKI_SHA256_REGEX.matches(value)) return false
            val decoded = runCatching { java.util.Base64.getDecoder().decode(value) }.getOrNull() ?: return false
            return decoded.size == 32 && java.util.Base64.getEncoder().encodeToString(decoded) == value
        }
    }
}

@Serializable
data class DeviceCapabilitiesRequest(
    val protocol: String = "",
    val appVersion: String = "",
    val platform: String = "",
    val deviceName: String? = null,
    val tools: List<String> = emptyList(),
    val consent: Map<String, Boolean> = emptyMap(),
    val accountBinding: String? = null,
    val lastReadAtMs: Long? = null,
    val lastErrorCategory: String? = null,
    val mailModelDestination: String? = null,
    val lanAccel: LanAccelConfig? = null,
    val toolSpecs: JsonArray? = null,
    val features: List<String>? = null,
    val peerDirect: PeerDirectIdentityInfo? = null,
)

@Serializable
data class DeviceCapabilitiesSnapshot(
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val protocol: String,
    val appVersion: String,
    val tools: List<String>,
    val consent: Map<String, Boolean>,
    val accountBinding: String? = null,
    val lastReadAtMs: Long? = null,
    val lastErrorCategory: String? = null,
    val mailModelDestination: String? = null,
    val lanAccel: LanAccelConfig? = null,
    val toolSpecs: JsonArray? = null,
    val peerDirect: PeerDirectIdentityInfo? = null,
    val live: Boolean,
    val pushReachable: Boolean = false,
    val updatedAtMs: Long,
    val features: List<String> = emptyList(),
)

@Serializable
data class DeviceCallPollItem(
    val callId: String,
    val tool: String,
    val args: JsonObject,
    val deadlineAt: Long,
    val invocationId: String? = null,
    val requesterDeviceId: String? = null,
    val originConversationId: String? = null,
    val workItemId: String? = null,
)

@Serializable
data class DeviceCallResultRequest(
    val status: String,
    val result: JsonElement = JsonObject(emptyMap()),
    val durationMs: Long? = null,
)

@Serializable
data class ClientDeviceCallError(
    val code: String,
    val message: String,
)

@Serializable
data class ClientDeviceCallResponse(
    val callId: String,
    val status: String,
    val result: JsonElement? = null,
    val error: ClientDeviceCallError? = null,
    @OptIn(kotlinx.serialization.ExperimentalSerializationApi::class)
    @EncodeDefault(EncodeDefault.Mode.NEVER)
    val originToolOnly: Boolean? = null,
)

enum class DeviceCallState {
    AWAITING_APPROVAL,
    QUEUED,
    DELIVERED,
    ACCEPTED,
    COMPLETED,
    FAILED,
    DENIED,
    EXPIRED,
    CANCELLED,
    ;

    val isTerminal: Boolean
        get() = this == COMPLETED || this == FAILED || this == DENIED || this == EXPIRED || this == CANCELLED
}

sealed interface DeviceCallSubmitOutcome {
    data class Accepted(val replayed: Boolean, val status: String) : DeviceCallSubmitOutcome
    data object Cancelled : DeviceCallSubmitOutcome
    data object Expired : DeviceCallSubmitOutcome
    data object NotFound : DeviceCallSubmitOutcome
    data class Invalid(val reason: String) : DeviceCallSubmitOutcome
}

sealed interface DeviceInvokeOutcome {
    data class Completed(
        val callId: String,
        val deviceId: String,
        val status: String,
        val result: JsonElement,
        val durationMs: Long?,
        val capturedAtMs: Long,
    ) : DeviceInvokeOutcome

    data class Error(
        val code: String,
        val message: String,
        val deviceId: String? = null,
        val callId: String? = null,
        val reason: String? = null,
        val retryAfterSeconds: Long? = null,
    ) : DeviceInvokeOutcome
}

/**
 * In-memory P3 execution queue. The gateway persists client task snapshots and validated receipts separately.
 * - Device identity comes exclusively from authenticated [PairedDevice] via Bearer token.
 * - Tool schemas/descriptions are static server-side definitions; devices only announce supported L1 tool names and consents.
 * - Two-state liveness (`live` / `offline`): live while a long-poll waiter is active or within [LIVE_GRACE_MS] of the last poll return.
 */
class DeviceToolMailbox(
    private val relayStore: RelayStore? = null,
    internal val clockMs: () -> Long = System::currentTimeMillis,
) {
    internal val lock = Any()
    internal var tasks: CrossDeviceTasks? = null
    private val secureRandom = SecureRandom()

    internal data class StoredCapabilities(
        val deviceId: String,
        val deviceName: String,
        val platform: String,
        val protocol: String,
        val appVersion: String,
        val tools: Set<String>,
        val consent: Map<String, Boolean>,
        val accountBinding: String?,
        val mailModelDestination: String?,
        val lastReadAtMs: Long?,
        val lastErrorCategory: String?,
        val lanAccel: LanAccelConfig?,
        val toolSpecs: JsonArray?,
        val peerDirect: PeerDirectIdentityInfo? = null,
        val updatedAtMs: Long,
    )

    private data class DeviceLiveness(
        var activePollers: Int = 0,
        var activeSseConnections: Int = 0,
        var lastPollReturnMs: Long = 0L,
        var lastActiveAtMs: Long = 0L,
        var waiter: CompletableDeferred<Unit>? = null,
        val liveWaiters: MutableList<CompletableDeferred<Unit>> = mutableListOf(),
    )

    @Volatile
    var onCallQueued: ((deviceId: String, item: DeviceCallPollItem, conversationId: String?) -> Unit)? = null

    @Volatile
    internal var onVideoCallCancelled: ((deviceId: String, callId: String) -> Unit)? = null

    @Volatile
    var onCallSettled: ((requesterDeviceId: String, response: ClientDeviceCallResponse, conversationId: String?) -> Unit)? = null
    internal var onScreenRecordingApproval: (suspend (PendingApprovalItem) -> Unit)? = null

    @Volatile
    var pushReachableCheck: ((PairedDevice) -> Boolean)? = null

    @Volatile
    var onWakeStandbyDevice: (suspend (deviceId: String, tool: String) -> Boolean)? = null

    private data class CallRecord(
        val callId: String,
        val deviceId: String,
        val tool: String,
        val args: JsonObject,
        val background: Boolean,
        val accountBinding: String?,
        val mailModelDestination: String?,
        val createdAtMs: Long,
        var deadlineAtMs: Long,
        val requester: PairedDevice? = null,
        val conversationId: String? = null,
        val invocationId: String? = null,
        val macTaskWorkerId: String? = null,
        var state: DeviceCallState = if (tool == SCREEN_RECORD_TOOL) DeviceCallState.AWAITING_APPROVAL else DeviceCallState.QUEUED,
        var deliveredViaSse: Boolean = false,
        val autonomous: Boolean = false,
        var terminalAtMs: Long? = null,
        var submittedStatus: String? = null,
        var submittedResult: JsonElement? = null,
        var submittedDurationMs: Long? = null,
        var macWorkItemId: String? = null,
        val completion: CompletableDeferred<DeviceInvokeOutcome> = CompletableDeferred(),
    ) {
        val policy get() = RPC_POLICIES[tool]
        val originToolOnly get() = autonomous || policy?.originToolOnly == true
        val taskRequester get() = requester.takeUnless { originToolOnly }

        fun toPollItem(): DeviceCallPollItem = DeviceCallPollItem(
            callId = callId,
            tool = tool,
            args = args,
            deadlineAt = deadlineAtMs,
            invocationId = invocationId,
            originConversationId = conversationId,
            workItemId = macTaskWorkerId,
            requesterDeviceId = requester?.id
                ?: if (tool == ToolRiskPolicy.BLOCK_RUN || tool in ToolRiskPolicy.P3_MINIAPP_TOOLS) "cloud" else null,
        )
    }

    private fun registerCall(record: CallRecord, name: String, workerStep: TaskStep? = null, report: ReportStart? = null) {
        val requester = record.taskRequester
        if (requester != null) {
            val recording = record.state == DeviceCallState.AWAITING_APPROVAL
            val snap = TaskSnapshot(
                taskId = record.callId, callId = record.callId, conversationId = record.conversationId,
                originDeviceId = requester.id, targetDeviceId = record.deviceId, targetDeviceName = name,
                startedAtMs = record.createdAtMs, workItemId = record.macTaskWorkerId,
                phase = if (recording) "waiting_approval" else "queued",
                approvalId = if (recording) SCREEN_RECORD_APPROVAL_PREFIX + record.callId else null,
                steps = listOfNotNull(workerStep), revision = report?.revision ?: 0,
            )
            tasks?.begin(StoredTask(snap, record.deadlineAtMs, tool = record.tool,
                workerId = record.macTaskWorkerId, workerStepId = workerStep?.stepId,
                fixedDeadline = record.invocationId != null, report = report),
                if (report == null) null else (record.args["task"] as? JsonPrimitive)?.takeIf { it.isString })
        }
        callsById[record.callId] = record
    }

    // Reattach result validation only. Never redispatch a potentially side-effecting operation after a restart.
    internal fun restoreCall(task: StoredTask, requester: PairedDevice) = synchronized(lock) {
        val snap = task.snapshot
        val id = requireNotNull(snap.callId)
        callsById[id] = CallRecord(
            callId = id, deviceId = snap.targetDeviceId, tool = requireNotNull(task.tool),
            args = JsonObject(emptyMap()), background = false, accountBinding = null, mailModelDestination = null,
            createdAtMs = task.createdMs, deadlineAtMs = task.deadlineMs, requester = requester,
            conversationId = snap.conversationId, macWorkItemId = task.acceptedWorkId,
            state = if (task.acceptedWorkId != null) DeviceCallState.ACCEPTED else DeviceCallState.DELIVERED,
        )
        if (snap.approvalId == SCREEN_RECORD_APPROVAL_PREFIX + id) cancelCall(id)
    }

    internal fun renewCall(id: String, deadline: Long) = synchronized(lock) {
        callsById[id]?.let { if (!it.state.isTerminal) it.deadlineAtMs = deadline }
    }

    // Publish the new state to readers and waiters only after the authoritative write succeeds.
    private fun finishLocked(
        record: CallRecord, state: DeviceCallState, now: Long, eventId: String? = null,
        status: String? = null, result: JsonElement? = null, duration: Long? = null,
    ) {
        val next = record.copy(state = state, terminalAtMs = now, submittedStatus = status,
            submittedResult = result, submittedDurationMs = duration)
        persistTerminal(next, eventId)
        record.state = state
        record.terminalAtMs = now
        record.submittedStatus = status
        record.submittedResult = result
        record.submittedDurationMs = duration
    }

    private fun persistTerminal(record: CallRecord, eventId: String? = null) {
        if (record.taskRequester == null) return
        val phase = when (record.state) {
            DeviceCallState.COMPLETED -> "completed"
            DeviceCallState.CANCELLED -> "cancelled"
            else -> "failed"
        }
        tasks?.settle(toClientCallResponseLocked(record), phase, record.state == DeviceCallState.EXPIRED,
            record.submittedDurationMs, eventId)
    }

    private enum class RateLimitBucket(val maxCallsPerMinute: Int) {
        DEFAULT(MAX_CALLS_PER_MINUTE),
        INTERACTIVE_VIRTUAL_SCREEN(INTERACTIVE_VIRTUAL_SCREEN_MAX_CALLS_PER_MINUTE),
    }

    private val capabilitiesByDevice = LinkedHashMap<String, StoredCapabilities>()
    private val livenessByDevice = LinkedHashMap<String, DeviceLiveness>()
    private val callsById = LinkedHashMap<String, CallRecord>()
    private val rateWindowByDevice = LinkedHashMap<Pair<String, RateLimitBucket>, ArrayDeque<Long>>()
    private val clientRateWindowByRequester = LinkedHashMap<Pair<String, RateLimitBucket>, ArrayDeque<Long>>()

    private fun rateLimitBucketForTool(tool: String): RateLimitBucket =
        if (tool.trim() in INTERACTIVE_VIRTUAL_SCREEN_RATE_LIMIT_TOOLS) {
            RateLimitBucket.INTERACTIVE_VIRTUAL_SCREEN
        } else {
            RateLimitBucket.DEFAULT
        }

    fun updateCapabilities(device: PairedDevice, request: DeviceCapabilitiesRequest): Result<DeviceCapabilitiesSnapshot> =
        prepareCapabilities(device, request).map(::commitCapabilities)

    internal fun prepareCapabilities(
        device: PairedDevice,
        request: DeviceCapabilitiesRequest,
    ): Result<StoredCapabilities> {
        val protocol = request.protocol.trim()
        if (protocol != PROTOCOL_VERSION) {
            return Result.failure(IllegalArgumentException("invalid_protocol"))
        }
        val normalizedPlatform = device.platform.trim().lowercase().ifEmpty { request.platform.trim().lowercase() }
        if (normalizedPlatform !in ALLOWED_PLATFORMS) {
            return Result.failure(IllegalArgumentException("invalid_platform"))
        }
        // Only known static device tools are accepted; unknown/unlisted tools are silently dropped here and rejected at call time.
        val filteredTools = request.tools
            .map { it.trim() }
            .filter {
                it in ToolRiskPolicy.P3_CLIENT_CALLABLE_TOOLS &&
                    (normalizedPlatform == "macos" || it !in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS) &&
                    (normalizedPlatform == "macos" || it !in ToolRiskPolicy.P3_MAC_DELEGATED_TOOLS) &&
                    (RPC_POLICIES[it]?.platform ?: normalizedPlatform) == normalizedPlatform &&
                    (normalizedPlatform == "android" || it !in ToolRiskPolicy.P3_VIRTUAL_SCREEN_TOOLS) &&
                    (normalizedPlatform == "android" || it != DEVICE_WAKE_TOOL) &&
                    (normalizedPlatform == "ios" || it !in ToolRiskPolicy.P3_HEALTH_TOOLS) &&
                    (normalizedPlatform == "ios" || it !in ToolRiskPolicy.P3_MINIAPP_TOOLS) &&
                    (it != SCREEN_RECORD_TOOL || normalizedPlatform in setOf("android", "macos"))
            }
            .toSet()
        val normalizedConsent = buildMap {
            for ((k, v) in request.consent) {
                val key = k.trim()
                if (key in ALLOWED_CONSENT_KEYS) put(key, v)
            }
            // Existing Mac builds serialize the macRunTask switch as mac_run_task.
            if (MAC_RUN_TASK in this && filteredTools.any { RPC_POLICIES[it]?.consent == "macRunTask" }) {
                put("macRunTask", get(MAC_RUN_TASK) == true && get("macRunTask") != false)
            }
        }
        val safeBinding = request.accountBinding
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?.let { CredentialRedactor.redact(it).take(160) }
        val safeErrorCategory = request.lastErrorCategory
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
            ?.let { CredentialRedactor.redact(it).take(64) }
        val normalizedLanAccel = request.lanAccel?.let { raw ->
            if (!raw.enabled) {
                LanAccelConfig(enabled = false, addresses = emptyList(), port = raw.port.coerceIn(1, 65535), spkiFingerprint = "")
            } else {
                val cleanAddrs = raw.addresses
                    .map { it.trim() }
                    .filter { it.isNotEmpty() && it.length <= 255 && it.none(Char::isISOControl) }
                    .distinct()
                    .take(16)
                val cleanFp = raw.spkiFingerprint.trim()
                if (cleanAddrs.isEmpty() || raw.port !in 1..65535 || cleanFp.isEmpty() || cleanFp.length > 128 || cleanFp.any(Char::isISOControl)) {
                    return Result.failure(IllegalArgumentException("invalid_lan_accel"))
                }
                LanAccelConfig(
                    enabled = true,
                    addresses = cleanAddrs,
                    port = raw.port,
                    spkiFingerprint = cleanFp,
                )
            }
        }

        val rawToolSpecs = request.toolSpecs
        if (rawToolSpecs != null && rawToolSpecs.toString().toByteArray(Charsets.UTF_8).size > MAX_TOOL_SPECS_BYTES) {
            return Result.failure(IllegalArgumentException("tool_specs_too_large"))
        }
        val normalizedPeerDirect = request.peerDirect?.also { pd ->
            if (!pd.isValid()) {
                return Result.failure(IllegalArgumentException("invalid_peer_direct"))
            }
        }

        val resolvedName = if (device.nameCustomized) {
            device.name
        } else {
            CloudGatewayState.sanitizeDeviceName(request.deviceName) ?: device.name
        }
        val now = clockMs()
        return Result.success(
            StoredCapabilities(
                deviceId = device.id,
                deviceName = resolvedName,
                platform = normalizedPlatform,
                protocol = protocol,
                appVersion = request.appVersion.trim().take(48),
                tools = filteredTools,
                consent = normalizedConsent,
                accountBinding = safeBinding,
                mailModelDestination = request.mailModelDestination?.takeIf { it.length in 1..2048 && it.none(Char::isISOControl) },
                lastReadAtMs = request.lastReadAtMs?.takeIf { it >= 0L },
                lastErrorCategory = safeErrorCategory,
                lanAccel = normalizedLanAccel,
                toolSpecs = rawToolSpecs,
                peerDirect = normalizedPeerDirect,
                updatedAtMs = now,
            ),
        )
    }

    internal fun commitCapabilities(stored: StoredCapabilities): DeviceCapabilitiesSnapshot =
        synchronized(lock) {
            capabilitiesByDevice[stored.deviceId] = stored
            callsById.values.filter { it.deviceId == stored.deviceId && !it.state.isTerminal }.forEach { call ->
                if (call.tool !in stored.tools || !isToolConsentSatisfied(call.tool, stored.consent) ||
                    (call.accountBinding != null && (call.accountBinding != stored.accountBinding ||
                        call.mailModelDestination != stored.mailModelDestination))) {
                    cancelCall(call.callId)
                }
            }
            val liveness = livenessByDevice.getOrPut(stored.deviceId) { DeviceLiveness() }
            liveness.lastActiveAtMs = maxOf(liveness.lastActiveAtMs, stored.updatedAtMs)
            toSnapshotLocked(stored, stored.updatedAtMs)
        }

    fun updateDeviceName(deviceId: String, deviceName: String): DeviceCapabilitiesSnapshot? = synchronized(lock) {
        val existing = capabilitiesByDevice[deviceId] ?: return@synchronized null
        val updated = if (existing.deviceName == deviceName) existing else existing.copy(deviceName = deviceName)
        capabilitiesByDevice[deviceId] = updated
        toSnapshotLocked(updated, clockMs())
    }

    fun removeDevice(deviceId: String) {
        val removedLiveness: DeviceLiveness?
        synchronized(lock) {
            capabilitiesByDevice.remove(deviceId)
            removedLiveness = livenessByDevice.remove(deviceId)
            callsById.values.filter {
                !it.state.isTerminal && (it.deviceId == deviceId || it.requester?.id == deviceId)
            }.forEach { cancelCall(it.callId) }
            tasks?.unpair(deviceId)
            RateLimitBucket.entries.forEach { bucket ->
                rateWindowByDevice.remove(deviceId to bucket)
                clientRateWindowByRequester.remove(deviceId to bucket)
            }
        }
        removedLiveness?.waiter?.complete(Unit)
        removedLiveness?.liveWaiters?.forEach { it.complete(Unit) }
        removedLiveness?.liveWaiters?.clear()
    }

    fun capabilitiesOf(deviceId: String): DeviceCapabilitiesSnapshot? = synchronized(lock) {
        val now = clockMs()
        capabilitiesByDevice[deviceId]?.let { toSnapshotLocked(it, now) }
    }

    fun registerSseConnection(deviceId: String) {
        val waitersToNotify: List<CompletableDeferred<Unit>>
        synchronized(lock) {
            val now = clockMs()
            val liveness = livenessByDevice.getOrPut(deviceId) { DeviceLiveness() }
            liveness.activeSseConnections += 1
            liveness.lastActiveAtMs = maxOf(liveness.lastActiveAtMs, now)
            waitersToNotify = drainLiveWaitersLocked(liveness)
        }
        waitersToNotify.forEach { it.complete(Unit) }
    }

    fun unregisterSseConnection(deviceId: String) = synchronized(lock) {
        val now = clockMs()
        val liveness = livenessByDevice[deviceId] ?: return@synchronized
        liveness.activeSseConnections = maxOf(0, liveness.activeSseConnections - 1)
        liveness.lastActiveAtMs = maxOf(liveness.lastActiveAtMs, now)
    }

    fun isLive(deviceId: String): Boolean = synchronized(lock) {
        isLiveLocked(deviceId, clockMs())
    }

    internal suspend fun waitForDeviceLive(deviceId: String, timeoutMs: Long): Boolean {
        if (timeoutMs <= 0L) return isLive(deviceId)
        val deferred = synchronized(lock) {
            if (isLiveLocked(deviceId, clockMs())) return true
            val liveness = livenessByDevice.getOrPut(deviceId) { DeviceLiveness() }
            CompletableDeferred<Unit>().also { liveness.liveWaiters.add(it) }
        }
        try {
            withTimeoutOrNull(timeoutMs) { deferred.await() }
        } finally {
            synchronized(lock) {
                livenessByDevice[deviceId]?.liveWaiters?.remove(deferred)
            }
        }
        return isLive(deviceId)
    }

    private fun drainLiveWaitersLocked(liveness: DeviceLiveness): List<CompletableDeferred<Unit>> {
        if (liveness.liveWaiters.isEmpty()) return emptyList()
        val copy = liveness.liveWaiters.toList()
        liveness.liveWaiters.clear()
        return copy
    }

    internal fun hasSseConnection(deviceId: String): Boolean = synchronized(lock) {
        (livenessByDevice[deviceId]?.activeSseConnections ?: 0) > 0
    }

    private fun isLiveLocked(deviceId: String, now: Long): Boolean {
        val state = livenessByDevice[deviceId] ?: return false
        if (state.activePollers > 0 || state.activeSseConnections > 0) return true
        return state.lastPollReturnMs > 0L && (now - state.lastPollReturnMs) <= LIVE_GRACE_MS
    }

    /** Match the original grant without exposing the mailbox address or endpoint in dialogue history. */
    fun authorizedMailQuoteSource(receipt: String?, destination: String?): Pair<String, String>? {
        if (receipt == null || destination == null) return null
        for (caps in listCapabilities()) {
            val binding = caps.accountBinding ?: continue
            if (!caps.live || caps.platform != "macos" || caps.mailModelDestination != destination) continue
            for (consent in listOf("mailRead", "mailWatch")) {
                val hasReader = if (consent == "mailWatch") "local_mail_delta" in caps.tools
                    else "local_mail_read" in caps.tools || "local_mail_search" in caps.tools
                if (hasReader && caps.consent[consent] == true && mailReceipt(caps.deviceId, binding, destination, consent) == receipt) {
                    return caps.deviceId to binding
                }
            }
        }
        return null
    }

    fun listCapabilities(): List<DeviceCapabilitiesSnapshot> = synchronized(lock) {
        val now = clockMs()
        capabilitiesByDevice.values.map { toSnapshotLocked(it, now) }
    }

    /**
     * Ktor suspending long-poll for `GET /v2/devices/self/calls?wait=0..25`.
     * Atomically transitions drained calls from `QUEUED` to `DELIVERED`, prioritizing foreground calls.
     */
    suspend fun pollCalls(device: PairedDevice, waitSeconds: Int): List<DeviceCallPollItem> {
        require(waitSeconds in 0..MAX_LONG_POLL_SECONDS) { "invalid_wait" }
        var waiter: CompletableDeferred<Unit>? = null
        var liveWaitersToNotify: List<CompletableDeferred<Unit>> = emptyList()
        val immediate = synchronized(lock) {
            val now = clockMs()
            expireStaleCallsLocked(now)
            val liveness = livenessByDevice.getOrPut(device.id) { DeviceLiveness() }
            liveness.activePollers += 1
            liveness.lastActiveAtMs = now
            liveWaitersToNotify = drainLiveWaitersLocked(liveness)
            val drained = drainQueuedForDeviceLocked(device.id, now)
            if (drained.isEmpty() && waitSeconds > 0) {
                val existing = liveness.waiter
                waiter = if (existing != null && !existing.isCompleted) {
                    existing
                } else {
                    CompletableDeferred<Unit>().also { liveness.waiter = it }
                }
            }
            drained
        }
        liveWaitersToNotify.forEach { it.complete(Unit) }
        try {
            if (immediate.isNotEmpty() || waitSeconds == 0) {
                return immediate
            }
            withTimeoutOrNull(waitSeconds * 1_000L) {
                waiter?.await()
            }
            return synchronized(lock) {
                val now = clockMs()
                expireStaleCallsLocked(now)
                drainQueuedForDeviceLocked(device.id, now)
            }
        } finally {
            synchronized(lock) {
                val now = clockMs()
                val liveness = livenessByDevice[device.id] ?: return@synchronized
                liveness.activePollers = maxOf(0, liveness.activePollers - 1)
                liveness.lastPollReturnMs = now
                liveness.lastActiveAtMs = now
                if (liveness.activePollers == 0) {
                    liveness.waiter = null
                }
            }
        }
    }

    private fun drainQueuedForDeviceLocked(deviceId: String, now: Long): List<DeviceCallPollItem> {
        val pending = callsById.values
            .filter { it.deviceId == deviceId && it.state == DeviceCallState.QUEUED && it.deadlineAtMs > now }
            .sortedWith(compareBy<CallRecord> { it.background }.thenBy { it.createdAtMs })
        if (pending.isEmpty()) return emptyList()
        return pending.map { rec ->
            rec.state = DeviceCallState.DELIVERED
            rec.toPollItem()
        }
    }

    internal fun deliverSseCall(deviceId: String, callId: String): DeviceCallPollItem? = synchronized(lock) {
        val now = clockMs()
        expireStaleCallsLocked(now)
        val record = callsById[callId] ?: return@synchronized null
        if (record.deviceId != deviceId ||
            (record.state != DeviceCallState.QUEUED &&
                !(record.state == DeviceCallState.DELIVERED && record.deliveredViaSse))
        ) return@synchronized null
        record.state = DeviceCallState.DELIVERED
        // An interrupted autonomous delivery is unknown. No second delivery on SSE reconnect.
        record.deliveredViaSse = !record.autonomous
        record.toPollItem()
    }

    internal fun pendingScreenRecordingApprovals(): List<PendingApprovalItem> = synchronized(lock) {
        expireStaleCallsLocked(clockMs())
        callsById.values.filter { it.state == DeviceCallState.AWAITING_APPROVAL }.map { it.recordingApproval() }
    }

    internal fun resolveScreenRecordingApproval(callId: String, allow: Boolean): Boolean = synchronized(lock) {
        expireStaleCallsLocked(clockMs())
        val record = callsById[callId]?.takeIf { it.state == DeviceCallState.AWAITING_APPROVAL }
            ?: return@synchronized false
        if (allow) {
            record.state = DeviceCallState.QUEUED
            tasks?.recordingApproved(callId)
            livenessByDevice[record.deviceId]?.waiter?.complete(Unit)
            publishQueuedCall(record)
        } else {
            cancelCall(callId)
        }
        true
    }

    private fun CallRecord.recordingApproval() = PendingApprovalItem(
        id = SCREEN_RECORD_APPROVAL_PREFIX + callId,
        kind = "tool_approval",
        conversationId = conversationId,
        toolCallId = callId,
        toolName = SCREEN_RECORD_TOOL,
        detail = "录制 ${args["seconds"]} 秒屏幕画面 · ${deviceId}",
        highRisk = true,
        riskLevel = "L3",
        requiresLocalApproval = false,
        createdAtMs = createdAtMs,
        expiresAtMs = deadlineAtMs,
    )

    private suspend fun publishNewCall(record: CallRecord) {
        if (record.tool == SCREEN_RECORD_TOOL) {
            onScreenRecordingApproval?.invoke(record.recordingApproval())
        } else {
            publishQueuedCall(record)
        }
    }

    private fun publishQueuedCall(record: CallRecord) {
        runCatching {
            onCallQueued?.invoke(
                record.deviceId,
                record.toPollItem(),
                record.conversationId,
            )
        }
    }

    /**
     * Submits a device result for `POST /v2/devices/self/calls/{callId}/result`.
     * - Unknown or cross-device callId -> [DeviceCallSubmitOutcome.NotFound] (404, indistinguishable)
     * - Cancelled -> [DeviceCallSubmitOutcome.Cancelled] (409)
     * - Expired -> [DeviceCallSubmitOutcome.Expired] (410)
     * - First valid submission wins and replays on duplicate submissions (200).
     */
    fun submitResult(
        device: PairedDevice,
        callId: String,
        request: DeviceCallResultRequest,
        eventId: String? = null,
    ): DeviceCallSubmitOutcome {
        val status = request.status.trim().lowercase()
        if (status != "accepted" && status !in VALID_RESULT_STATUSES) {
            return DeviceCallSubmitOutcome.Invalid("invalid_result_status")
        }
        val cleanCallId = callId.trim()
        if (cleanCallId.isEmpty() || cleanCallId.length > 128) {
            return DeviceCallSubmitOutcome.NotFound
        }
        var toComplete: Pair<CompletableDeferred<DeviceInvokeOutcome>, DeviceInvokeOutcome>? = null
        var settledNotify: Triple<String, ClientDeviceCallResponse, String?>? = null
        val outcome: DeviceCallSubmitOutcome = synchronized(lock) {
            val now = clockMs()
            expireStaleCallsLocked(now)
            val record = callsById[cleanCallId] ?: return@synchronized DeviceCallSubmitOutcome.NotFound
            if (record.deviceId != device.id || (record.autonomous && record.state == DeviceCallState.QUEUED)) {
                // Deliberately indistinguishable from unknown callId.
                return@synchronized DeviceCallSubmitOutcome.NotFound
            }
            if (status == "accepted") {
                return@synchronized acceptMacTaskLocked(record, request.result, now)
            }
            when (record.state) {
                DeviceCallState.AWAITING_APPROVAL -> DeviceCallSubmitOutcome.Invalid("approval_required")
                DeviceCallState.CANCELLED -> DeviceCallSubmitOutcome.Cancelled
                DeviceCallState.EXPIRED -> DeviceCallSubmitOutcome.Expired
                DeviceCallState.COMPLETED, DeviceCallState.FAILED, DeviceCallState.DENIED -> {
                    DeviceCallSubmitOutcome.Accepted(
                        replayed = true,
                        status = record.submittedStatus ?: status,
                    )
                }
                DeviceCallState.QUEUED, DeviceCallState.DELIVERED, DeviceCallState.ACCEPTED -> {
                    if (now >= record.deadlineAtMs) {
                        markExpiredLocked(record, now)
                        return@synchronized DeviceCallSubmitOutcome.Expired
                    }
                    if (record.state == DeviceCallState.ACCEPTED) {
                        if (status != "ok" && status != "error") {
                            return@synchronized DeviceCallSubmitOutcome.Invalid("invalid_result_status")
                        }
                        if (macWorkItemId(request.result) != record.macWorkItemId) {
                            return@synchronized DeviceCallSubmitOutcome.Invalid("invalid_result_payload")
                        }
                    }
                    if (record.policy?.hasCredentials?.invoke(request.result) == true) {
                        return@synchronized DeviceCallSubmitOutcome.Invalid("invalid_result_payload")
                    }
                    val requester = record.requester
                    if (record.tool == SCREEN_RECORD_TOOL && status == "ok" &&
                        (requester == null || !screenRecordingResultValid(request.result, device.id, requester))
                    ) return@synchronized DeviceCallSubmitOutcome.Invalid("invalid_screen_recording_result")
                    if (requester != null && status == "ok" && request.result != JsonNull) {
                        val result = request.result as? JsonObject
                            ?: return@synchronized DeviceCallSubmitOutcome.Invalid("invalid_result_payload")
                        val privateScreen = record.tool == SCREEN_SNAPSHOT_TOOL || record.tool == SCREEN_RECORD_TOOL
                        if (!clientResultRelaysValid(result, device.id, requester, privateScreen)) {
                            return@synchronized DeviceCallSubmitOutcome.Invalid("invalid_result_relay_id")
                        }
                    }
                    try {
                        finishLocked(record, when (status) {
                            "ok" -> DeviceCallState.COMPLETED
                            "denied" -> DeviceCallState.DENIED
                            else -> DeviceCallState.FAILED
                        }, now, eventId, status, request.result, request.durationMs?.coerceAtLeast(0L))
                    } catch (_: ReportConflict) {
                        return@synchronized DeviceCallSubmitOutcome.Invalid("delivery_conflict")
                    }
                    val invokeOutcome = DeviceInvokeOutcome.Completed(
                        callId = record.callId,
                        deviceId = record.deviceId,
                        status = status,
                        result = request.result,
                        durationMs = record.submittedDurationMs,
                        capturedAtMs = now,
                    )
                    toComplete = record.completion to invokeOutcome
                    record.taskRequester?.let { req ->
                        settledNotify = Triple(req.id, toClientCallResponseLocked(record), record.conversationId)
                    }
                    DeviceCallSubmitOutcome.Accepted(replayed = false, status = status)
                }
            }
        }
        toComplete?.let { (deferred, value) -> deferred.complete(value) }
        settledNotify?.let { (reqId, resp, convId) -> runCatching { onCallSettled?.invoke(reqId, resp, convId) } }
        return outcome
    }

    private fun acceptMacTaskLocked(record: CallRecord, result: JsonElement, now: Long): DeviceCallSubmitOutcome {
        if (record.tool != MAC_RUN_TASK) return DeviceCallSubmitOutcome.Invalid("invalid_result_status")
        when (record.state) {
            DeviceCallState.EXPIRED -> return DeviceCallSubmitOutcome.Expired
            DeviceCallState.CANCELLED -> return DeviceCallSubmitOutcome.Cancelled
            else -> Unit
        }
        val accepted = (result as? JsonObject)?.get("accepted") as? JsonPrimitive
        val workItemId = macWorkItemId(result)
        if (accepted == null || accepted.isString || accepted.booleanOrNull != true || workItemId == null) {
            return DeviceCallSubmitOutcome.Invalid("invalid_result_payload")
        }
        if (workItemId == record.macWorkItemId) {
            return DeviceCallSubmitOutcome.Accepted(replayed = true, status = "accepted")
        }
        if (record.state != DeviceCallState.QUEUED && record.state != DeviceCallState.DELIVERED) {
            return DeviceCallSubmitOutcome.Invalid("invalid_result_status")
        }
        val deadline = minOf(record.createdAtMs + MAX_TASK_MS, now + IDLE_MS)
        try {
            tasks?.accepted(record.callId, workItemId, deadline)
        } catch (_: ReportConflict) {
            return DeviceCallSubmitOutcome.Invalid("delivery_conflict")
        }
        record.state = DeviceCallState.ACCEPTED
        record.macWorkItemId = workItemId
        record.deadlineAtMs = deadline
        return DeviceCallSubmitOutcome.Accepted(replayed = false, status = "accepted")
    }

    private fun macWorkItemId(result: JsonElement): String? =
        ((result as? JsonObject)?.get("workItemId") as? JsonPrimitive)
            ?.takeIf { it.isString && it.content.isNotBlank() }?.content

    private fun screenRecordingResultValid(result: JsonElement, executorId: String, requester: PairedDevice): Boolean {
        val fields = result as? JsonObject ?: return false
        val id = (fields["relayId"] as? JsonPrimitive)?.contentOrNull ?: return false
        val video = relayStore?.getMetadata(id, requester) ?: return false
        if (video.sourceDeviceId != executorId || video.targetDeviceId != requester.id ||
            video.kind != "video" || video.mimeType != "video/mp4" ||
            (fields["sizeBytes"] as? JsonPrimitive)?.longOrNull != video.byteSize
        ) return false
        val durationMs = (fields["durationMs"] as? JsonPrimitive)?.longOrNull ?: return false
        if (durationMs !in 1..30_000) return false
        val posterRef = fields["posterRef"]?.takeUnless { it == JsonNull } ?: return true
        val posterId = (posterRef as? JsonPrimitive)?.contentOrNull ?: return false
        val poster = relayStore.getMetadata(posterId, requester) ?: return false
        return poster.sourceDeviceId == executorId && poster.targetDeviceId == requester.id && poster.kind == "image"
    }

    private fun clientResultRelaysValid(result: JsonObject, executorId: String, requester: PairedDevice, privateScreen: Boolean): Boolean {
        val pending = ArrayDeque<JsonElement>().apply { add(result) }
        while (pending.isNotEmpty()) {
            when (val value = pending.removeLast()) {
                is JsonObject -> {
                    value["relayId"]?.let { ref ->
                        val id = (ref as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return false
                        val relay = relayStore?.getMetadata(id, requester) ?: return false
                        if (relay.sourceDeviceId != executorId || (privateScreen && relay.targetDeviceId != requester.id)) {
                            return false
                        }
                    }
                    pending.addAll(value.values)
                }
                is JsonArray -> pending.addAll(value)
                else -> Unit
            }
        }
        return true
    }

    /**
     * Explicitly cancels an in-flight call (e.g. turn stop/cancel). Late results will receive HTTP 409.
     */
    fun cancelCall(callId: String): Boolean = cancelCall(callId, clientRequester = null) != null

    internal fun cancelClientSilentCall(requester: PairedDevice, callId: String): ClientDeviceCallResponse? =
        cancelCall(callId, clientRequester = requester)

    private fun cancelCall(callId: String, clientRequester: PairedDevice?): ClientDeviceCallResponse? {
        val notifyExecutor: Boolean
        val response: ClientDeviceCallResponse
        val record = synchronized(lock) {
            val call = callsById[callId] ?: return null
            val now = clockMs()
            if (clientRequester != null) {
                if (!call.originToolOnly || call.requester?.id != clientRequester.id) return null
                if (now >= call.deadlineAtMs) markExpiredLocked(call, now)
            }
            // Client retries return the winning terminal response. Internal callers track transitions only.
            if (call.state.isTerminal) return if (clientRequester == null) null else toClientCallResponseLocked(call)
            notifyExecutor = call.policy?.originToolOnly == true && call.state == DeviceCallState.DELIVERED
            finishLocked(call, DeviceCallState.CANCELLED, now)
            response = toClientCallResponseLocked(call)
            call
        }
        record.completion.complete(DeviceInvokeOutcome.Error("call_cancelled", "设备调用已取消", record.deviceId, callId))
        if (notifyExecutor) runCatching { onVideoCallCancelled?.invoke(record.deviceId, callId) }
        record.taskRequester?.let { req ->
            runCatching { onCallSettled?.invoke(req.id, response, record.conversationId) }
        }
        return response
    }

    fun getCallState(callId: String): DeviceCallState? = synchronized(lock) {
        expireStaleCallsLocked(clockMs())
        callsById[callId]?.state
    }

    /**
     * Selects a target device for `device = "auto"` or an explicit `deviceId`.
     *
     * Rules:
     * - Mail tools (`local_mail_search`, `local_mail_read`) are pinned to the authorized Mac device + `accountBinding`.
     *   Even if another Mac is live, it will NEVER substitute for a pinned Mac or a different binding.
     * - Calendar/reminders prefer live `ios`, then `macos`.
     * - History/memory prefer live `macos`, then `ios`.
     */
    fun selectTargetDevice(
        requestedDevice: String,
        tool: String,
        pairedDevices: List<PairedDevice>,
        requiredAccountBinding: String? = null,
        targetPlatform: String? = null,
    ): DeviceSelectionResult = synchronized(lock) {
        val now = clockMs()
        val pairedById = pairedDevices.associateBy { it.id }
        val consentKey = consentKeyForTool(tool)
        val isMailTool = tool in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS
        val normalizedTargetPlatform = targetPlatform?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }

        if (normalizedTargetPlatform != null && normalizedTargetPlatform !in ALLOWED_PLATFORMS) {
            return@synchronized DeviceSelectionResult.Error("invalid_args", "不支持的目标平台: $normalizedTargetPlatform")
        }

        if (requestedDevice != "auto") {
            val paired = pairedById[requestedDevice]
                ?: return@synchronized DeviceSelectionResult.Error("no_capable_device", "目标设备未配对或不存在")
            val caps = capabilitiesByDevice[paired.id]
                ?: return@synchronized DeviceSelectionResult.Error(
                    if (isLiveLocked(paired.id, now)) "device_unsupported" else "device_offline",
                    "目标设备当前未声明能力或已离线",
                    deviceId = paired.id,
                )
            if (normalizedTargetPlatform != null && caps.platform != normalizedTargetPlatform) {
                return@synchronized DeviceSelectionResult.Error(
                    "device_unsupported",
                    "目标设备平台（${caps.platform}）与请求的 $normalizedTargetPlatform 不匹配",
                    deviceId = paired.id,
                )
            }
            if (tool !in caps.tools) {
                return@synchronized DeviceSelectionResult.Error("device_unsupported", "目标设备不支持 $tool", deviceId = paired.id)
            }
            if (consentKey != null && caps.consent[consentKey] != true) {
                return@synchronized DeviceSelectionResult.Error("device_denied", "目标设备未开启 $consentKey 授权开关", deviceId = paired.id)
            }
            if (isMailTool && (caps.accountBinding == null || (requiredAccountBinding != null && caps.accountBinding != requiredAccountBinding))) {
                return@synchronized DeviceSelectionResult.Error(
                    "device_denied",
                    "目标设备的邮件账号绑定与当前授权不一致",
                    deviceId = paired.id,
                )
            }
            if (!isLiveLocked(paired.id, now)) {
                return@synchronized DeviceSelectionResult.Offline(paired.id, caps.platform)
            }
            return@synchronized DeviceSelectionResult.Selected(paired.id, caps.platform, caps.accountBinding)
        }

        val capable = capabilitiesByDevice.values.filter { caps ->
            caps.deviceId in pairedById &&
                (normalizedTargetPlatform == null || caps.platform == normalizedTargetPlatform) &&
                tool in caps.tools &&
                (consentKey == null || caps.consent[consentKey] == true) &&
                (!isMailTool || (caps.platform == "macos" && caps.accountBinding != null && (requiredAccountBinding == null || caps.accountBinding == requiredAccountBinding)))
        }
        if (capable.isEmpty()) {
            // Check whether a device exists with the tool but consent disabled, so error is accurate.
            val deniedDevice = capabilitiesByDevice.values.firstOrNull { caps ->
                caps.deviceId in pairedById &&
                    (normalizedTargetPlatform == null || caps.platform == normalizedTargetPlatform) &&
                    tool in caps.tools &&
                    consentKey != null &&
                    caps.consent[consentKey] != true
            }
            if (deniedDevice != null) {
                return@synchronized DeviceSelectionResult.Error(
                    "device_denied",
                    "设备 ${deniedDevice.deviceName} 已关闭 $consentKey 授权开关",
                    deviceId = deniedDevice.deviceId,
                )
            }
            return@synchronized DeviceSelectionResult.Error("no_capable_device", "当前没有已授权并支持 $tool 的已配对设备")
        }

        if (isMailTool && requiredAccountBinding == null) {
            // Personal mail must be pinned to a single authorized Mac binding; never cross-substitute between multiple Macs.
            val distinctBindings = capable.map { it.deviceId to it.accountBinding }.distinct()
            if (distinctBindings.size > 1) {
                return@synchronized DeviceSelectionResult.Error(
                    "no_capable_device",
                    "检测到多台授权邮件的 Mac，请明确指定目标设备 ID 以维持账号绑定边界",
                )
            }
            val bound = capable.single()
            return@synchronized if (isLiveLocked(bound.deviceId, now)) {
                DeviceSelectionResult.Selected(bound.deviceId, bound.platform, bound.accountBinding)
            } else {
                DeviceSelectionResult.Offline(bound.deviceId, bound.platform)
            }
        }

        val preferredPlatform = normalizedTargetPlatform ?: when (tool) {
            "local_calendar_list", "local_reminders_list" -> "ios"
            "local_history_search", "local_memory_search", "local_mail_search", "local_mail_read", "local_mail_delta" -> "macos"
            "android_virtual_screen_screenshot", "android_virtual_screen_run", DEVICE_WAKE_TOOL -> "android"
            else -> ""
        }
        val liveCapable = capable.filter { isLiveLocked(it.deviceId, now) }
        if (liveCapable.isEmpty()) {
            val canWake = !isWakeupForbiddenTool(tool)
            val recent = capable.sortedWith(
                compareByDescending<StoredCapabilities> { caps ->
                    canWake && pairedById[caps.deviceId]?.let { pushReachableCheck?.invoke(it) == true } == true
                }.thenByDescending { it.platform == preferredPlatform }
                    .thenByDescending { livenessByDevice[it.deviceId]?.lastActiveAtMs ?: it.updatedAtMs }
            ).first()
            return@synchronized DeviceSelectionResult.Offline(recent.deviceId, recent.platform)
        }
        val chosen = liveCapable.sortedWith(
            compareByDescending<StoredCapabilities> { it.platform == preferredPlatform }
                .thenByDescending { livenessByDevice[it.deviceId]?.lastActiveAtMs ?: it.updatedAtMs }
        ).first()
        DeviceSelectionResult.Selected(chosen.deviceId, chosen.platform, chosen.accountBinding)
    }

    sealed interface DeviceSelectionResult {
        data class Selected(val deviceId: String, val platform: String, val accountBinding: String?) : DeviceSelectionResult
        data class Offline(val deviceId: String, val platform: String) : DeviceSelectionResult
        data class Error(val code: String, val message: String, val deviceId: String? = null) : DeviceSelectionResult
    }

    private enum class WakeAttemptResult {
        NOT_ATTEMPTED,
        WOKE_UP,
        TIMED_OUT,
    }

    private suspend fun attemptWakeStandbyDevice(
        deviceId: String,
        tool: String,
        deadlineAtMs: Long,
    ): WakeAttemptResult {
        if (isWakeupForbiddenTool(tool)) return WakeAttemptResult.NOT_ATTEMPTED
        val wake = onWakeStandbyDevice ?: return WakeAttemptResult.NOT_ATTEMPTED
        val sent = try {
            wake(deviceId, tool)
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            false
        }
        if (!sent) return if (isLive(deviceId)) WakeAttemptResult.WOKE_UP else WakeAttemptResult.NOT_ATTEMPTED
        if (isLive(deviceId)) return WakeAttemptResult.WOKE_UP
        val remainingMs = (deadlineAtMs - clockMs()).coerceAtMost(WAKEUP_WAIT_TIMEOUT_MS)
        if (remainingMs <= 0L) return WakeAttemptResult.TIMED_OUT
        return if (waitForDeviceLive(deviceId, remainingMs)) {
            WakeAttemptResult.WOKE_UP
        } else {
            WakeAttemptResult.TIMED_OUT
        }
    }

    /**
     * Enqueues a call to a `live` device and suspends until result, timeout, or coroutine cancellation.
     * For standby push-reachable devices on background-safe tools, attempts one silent APNs wakeup
     * and waits up to [WAKEUP_WAIT_TIMEOUT_MS] (clamped by remaining deadline) before failing with `device_offline`.
     */
    suspend fun invoke(
        deviceId: String,
        tool: String,
        args: JsonObject,
        timeoutMs: Long = RPC_POLICIES[tool.trim()]?.timeoutMs ?: DEFAULT_TIMEOUT_MS,
        background: Boolean = false,
        requiredAccountBinding: String? = null,
        requiredMailDestination: String? = null,
        requester: PairedDevice? = null,
        conversationId: String? = null,
        macTaskWorkerId: String? = null,
        workerStepId: String? = null,
        workerStepTitle: String? = null,
    ): DeviceInvokeOutcome {
        val normalizedTool = tool.trim()
        val policy = RPC_POLICIES[normalizedTool]
        if (policy != null && !policy.accepts(args)) {
            return DeviceInvokeOutcome.Error("invalid_args", "视频参数无效", deviceId)
        }
        val maxAllowedTimeout = when {
            policy != null -> policy.timeoutMs
            normalizedTool in ToolRiskPolicy.P3_VIRTUAL_SCREEN_TOOLS ||
                normalizedTool in ToolRiskPolicy.P3_CROSS_DEVICE_SCREEN_TOOLS ||
                normalizedTool == "mac_run_task" -> MAX_VIRTUAL_SCREEN_TIMEOUT_MS
            normalizedTool == DEVICE_WAKE_TOOL -> MAX_WAKE_TIMEOUT_MS
            else -> MAX_TIMEOUT_MS
        }
        val clampedTimeoutMs = timeoutMs.coerceIn(MIN_TIMEOUT_MS, maxAllowedTimeout)
        val consentKey = consentKeyForTool(normalizedTool)
        val isMailTool = normalizedTool in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS
        if (normalizedTool == ToolRiskPolicy.BLOCK_RUN && blockArguments(args) == null)
            return DeviceInvokeOutcome.Error("invalid_args", "积木名称、输入或深度无效", deviceId)
        val recordingArgs = if (normalizedTool == SCREEN_RECORD_TOOL) {
            val recordingDevice = requester
                ?: return DeviceInvokeOutcome.Error("device_tool_forbidden", "录屏需要从已配对的设备发起", deviceId)
            screenRecordingArgs(args, recordingDevice.id)
                ?: return DeviceInvokeOutcome.Error("invalid_args", "录屏时长必须为 1–30 秒", deviceId)
        } else null

        val startedAtMs = clockMs()
        val overallDeadlineAtMs = startedAtMs + clampedTimeoutMs

        fun tryCreateInvokeCall(allowWakeup: Boolean, offlineMessage: String): Any = synchronized(lock) {
            val now = clockMs()
            expireStaleCallsLocked(now)
            pruneOldTerminalCallsLocked(now)

            val caps = capabilitiesByDevice[deviceId]
                ?: return@synchronized DeviceInvokeOutcome.Error(
                    code = if (isLiveLocked(deviceId, now)) "device_unsupported" else "device_offline",
                    message = "目标设备未上报能力或当前离线",
                    deviceId = deviceId,
                )
            if (normalizedTool !in caps.tools) {
                return@synchronized DeviceInvokeOutcome.Error("device_unsupported", "目标设备不支持 $normalizedTool", deviceId = deviceId)
            }
            if (!isToolConsentSatisfied(normalizedTool, caps.consent)) {
                return@synchronized DeviceInvokeOutcome.Error("device_denied", "目标设备未开启 ${consentKey ?: normalizedTool} 授权开关", deviceId = deviceId)
            }
            if (isMailTool && (caps.accountBinding == null || (requiredAccountBinding != null && caps.accountBinding != requiredAccountBinding))) {
                return@synchronized DeviceInvokeOutcome.Error("device_denied", "目标设备邮件账号绑定不一致", deviceId = deviceId)
            }
            if (isMailTool && (requiredMailDestination == null || caps.mailModelDestination != requiredMailDestination)) {
                return@synchronized DeviceInvokeOutcome.Error("mail_destination_unconfirmed", "请在已配对 Mac 确认当前主模型的邮件接收地址", deviceId = deviceId)
            }
            if (!isLiveLocked(deviceId, now)) {
                if (allowWakeup && !isWakeupForbiddenTool(normalizedTool) && onWakeStandbyDevice != null) {
                    return@synchronized WakeAttemptResult.NOT_ATTEMPTED
                }
                return@synchronized DeviceInvokeOutcome.Error("device_offline", offlineMessage, deviceId = deviceId)
            }
            if (now >= overallDeadlineAtMs) {
                return@synchronized DeviceInvokeOutcome.Error(
                    code = "device_timeout",
                    message = "设备调用在 ${clampedTimeoutMs}ms 内未返回结果",
                    deviceId = deviceId,
                )
            }

            // Concurrency limit: max 2 in-flight per device; max 1 background to preserve 1 foreground slot.
            val inflight = callsById.values.filter { it.deviceId == deviceId && !it.state.isTerminal }
            if (inflight.size >= MAX_CONCURRENT_PER_DEVICE) {
                return@synchronized DeviceInvokeOutcome.Error("rate_limited", "设备并发调用已达上限（≤$MAX_CONCURRENT_PER_DEVICE）", deviceId = deviceId)
            }
            if (background && inflight.count { it.background } >= MAX_BACKGROUND_CONCURRENT_PER_DEVICE) {
                return@synchronized DeviceInvokeOutcome.Error("rate_limited", "设备后台读并发已达上限（为前台保留 1 个执行位）", deviceId = deviceId)
            }

            // Rate limit per device & tool bucket (default 6/min; interactive virtual screen & wake/status 30/min).
            val rateBucket = rateLimitBucketForTool(normalizedTool)
            val maxCallsPerMinute = rateBucket.maxCallsPerMinute
            val window = rateWindowByDevice.getOrPut(deviceId to rateBucket) { ArrayDeque() }
            while (window.isNotEmpty() && now - window.first() >= RATE_LIMIT_WINDOW_MS) {
                window.removeFirst()
            }
            if (window.size >= maxCallsPerMinute) {
                return@synchronized DeviceInvokeOutcome.Error(
                    "rate_limited",
                    "设备调用频率超限（每分钟最多 $maxCallsPerMinute 次）",
                    deviceId = deviceId,
                )
            }
            if (!makeRoomForCallLocked()) {
                return@synchronized DeviceInvokeOutcome.Error("rate_limited", "设备调用队列已满", deviceId = deviceId)
            }
            window.addLast(now)

            val callId = generateCallId()
            val record = CallRecord(
                callId = callId,
                deviceId = deviceId,
                tool = normalizedTool,
                args = recordingArgs ?: if (normalizedTool == ToolRiskPolicy.BLOCK_RUN) requireNotNull(blockArguments(args)) else if (isMailTool) JsonObject(args + mapOf(
                    "accountBinding" to JsonPrimitive(caps.accountBinding),
                    "mailModelDestination" to JsonPrimitive(requiredMailDestination),
                )) else args,
                mailModelDestination = requiredMailDestination.takeIf { isMailTool },
                accountBinding = caps.accountBinding.takeIf { isMailTool },
                background = background,
                createdAtMs = now,
                deadlineAtMs = overallDeadlineAtMs,
                requester = requester,
                conversationId = conversationId,
                macTaskWorkerId = macTaskWorkerId,
            )
            registerCall(record, caps.deviceName, workerStepId?.let {
                TaskStep(it, taskLabel(workerStepTitle, "处理任务"), "running")
            })
            livenessByDevice[deviceId]?.waiter?.complete(Unit)
            record
        }

        val created: CallRecord = when (val first = tryCreateInvokeCall(allowWakeup = true, offlineMessage = "目标设备当前离线")) {
            is CallRecord -> first
            is DeviceInvokeOutcome.Error -> return first
            else -> when (attemptWakeStandbyDevice(deviceId, normalizedTool, overallDeadlineAtMs)) {
                WakeAttemptResult.NOT_ATTEMPTED ->
                    return DeviceInvokeOutcome.Error("device_offline", "目标设备当前离线", deviceId = deviceId)
                WakeAttemptResult.TIMED_OUT ->
                    return DeviceInvokeOutcome.Error("device_offline", STANDBY_WAKEUP_TIMEOUT_MESSAGE, deviceId = deviceId)
                WakeAttemptResult.WOKE_UP -> when (val retry = tryCreateInvokeCall(allowWakeup = false, offlineMessage = STANDBY_WAKEUP_TIMEOUT_MESSAGE)) {
                    is CallRecord -> retry
                    is DeviceInvokeOutcome.Error -> return retry
                    else -> return DeviceInvokeOutcome.Error("device_offline", STANDBY_WAKEUP_TIMEOUT_MESSAGE, deviceId = deviceId)
                }
            }
        }

        return try {
            publishNewCall(created)
            awaitResult(created, clampedTimeoutMs)
        } catch (ce: CancellationException) {
            cancelCall(created.callId)
            throw ce
        }
    }

    private suspend fun awaitResult(record: CallRecord, timeoutMs: Long): DeviceInvokeOutcome {
        // The executor can extend the deadline while this coroutine is asleep.
        while (true) {
            val deadline = synchronized(lock) { record.deadlineAtMs }
            withTimeoutOrNull((deadline - clockMs()).coerceAtLeast(1L)) { record.completion.await() }?.let { return it }
            synchronized(lock) {
                if (record.deadlineAtMs <= deadline && !record.state.isTerminal) {
                    markExpiredLocked(record, clockMs())
                    if (record.tool != MAC_RUN_TASK) {
                        return DeviceInvokeOutcome.Error("device_timeout", "设备调用在 ${timeoutMs}ms 内未返回结果",
                            deviceId = record.deviceId, callId = record.callId)
                    }
                }
            }
            if (record.completion.isCompleted) return record.completion.await()
        }
    }

    private sealed interface ClientCallAttempt {
        data class Created(val record: CallRecord) : ClientCallAttempt
        data class Reused(val record: CallRecord) : ClientCallAttempt
        data class ImmediateResponse(val response: ClientDeviceCallResponse) : ClientCallAttempt
        data object NeedsWakeup : ClientCallAttempt
    }

    /**
     * Client-initiated cross-device tool call (`POST /v2/devices/{targetDeviceId}/calls`).
     *
     * Reuses the same mailbox delivery, liveness, concurrency, and rate-limit rules as [invoke],
     * but if [waitSeconds] elapses before completion, leaves the call pending so the initiator can
     * poll `GET /v2/devices/calls/{callId}` or `GET /v2/cross-device/inbox?since=`.
     */
    suspend fun invokeFromClient(
        requester: PairedDevice,
        targetDeviceId: String,
        tool: String,
        arguments: JsonObject,
        waitSeconds: Int,
        conversationId: String? = null,
        pairedDevices: List<PairedDevice>,
        invocationId: String? = null,
        deadlineAtMs: Long? = null,
        report: ReportStart? = null,
        autonomy: AutonomyCall? = null,
    ): ClientDeviceCallResponse {
        if (autonomy != null) {
            require(autonomy.valid() && tool == autonomy.tool && arguments == autonomy.arguments &&
                report == null && invocationId == null && conversationId == null && deadlineAtMs == null)
        }
        if (report != null && (tool != MAC_RUN_TASK || !report.valid(requester.id, targetDeviceId, conversationId))) {
            throw ReportConflict()
        }
        require(waitSeconds in 0..MAX_LONG_POLL_SECONDS) { "invalid_wait_seconds" }
        val normalizedTool = tool.trim()
        val policy = RPC_POLICIES[normalizedTool]
        fun reject(code: String, message: String) =
            clientCallFailed("", code, message).withPolicy(policy)
        val consentKey = consentKeyForTool(normalizedTool)
        val isMailTool = normalizedTool in ToolRiskPolicy.P3_PERSONAL_MAIL_TOOLS
        val recordingArgs = if (normalizedTool == SCREEN_RECORD_TOOL) {
            screenRecordingArgs(arguments, requester.id)
                ?: return reject("invalid_args", "录屏时长必须为 1–30 秒")
        } else null
        if (policy != null && !policy.accepts(arguments)) {
            return reject("invalid_args", "视频参数无效")
        }
        val executionTimeoutMs = when {
            policy != null -> policy.timeoutMs
            normalizedTool in ToolRiskPolicy.P3_VIRTUAL_SCREEN_TOOLS ||
                normalizedTool in ToolRiskPolicy.P3_CROSS_DEVICE_SCREEN_TOOLS ||
                normalizedTool == MAC_RUN_TASK -> MAX_VIRTUAL_SCREEN_TIMEOUT_MS
            else -> CLIENT_CALL_EXECUTION_TIMEOUT_MS
        }
        val effectiveArgs = recordingArgs ?: when (normalizedTool) {
            ToolRiskPolicy.BLOCK_RUN -> blockArguments(arguments)
                ?: return reject("invalid_args", "积木名称、输入或深度无效")
            SCREEN_SNAPSHOT_TOOL, "mac_run_task" -> JsonObject(arguments + ("targetDeviceId" to JsonPrimitive(requester.id)))
            LEGACY_SCREEN_SNAPSHOT_TOOL -> JsonObject(arguments + ("uploadToRelay" to JsonPrimitive(false)))
            else -> arguments
        }

        val startedAtMs = clockMs()
        val clientWaitDeadlineAtMs = if (waitSeconds > 0) startedAtMs + waitSeconds * 1_000L else null
        val wakeupDeadlineAtMs = if (deadlineAtMs != null) {
            minOf(clientWaitDeadlineAtMs ?: deadlineAtMs, deadlineAtMs)
        } else {
            clientWaitDeadlineAtMs ?: (startedAtMs + executionTimeoutMs)
        }

        fun tryCreateClientCall(allowWakeup: Boolean, offlineMessage: String): ClientCallAttempt = synchronized(lock) {
            val now = clockMs()
            expireStaleCallsLocked(now)
            pruneOldTerminalCallsLocked(now)

            if (pairedDevices.none { it.id == requester.id } || pairedDevices.none { it.id == targetDeviceId }) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("device_not_found", "目标设备未配对或不存在")
                )
            }

            if (report != null) {
                val tracker = tasks
                val previous = tracker?.knownReport(report.taskId)
                if (previous != null) {
                    if (!previous.negotiated || previous.start != report) throw ReportConflict()
                    DeliveryCounts.add("duplicate_suppressed")
                    return@synchronized ClientCallAttempt.ImmediateResponse(
                        getClientCall(requester, report.taskId) ?: tracker.replayCall(previous)
                    )
                }
                if (report.taskId in callsById || tasks?.hasTask(report.taskId) == true) throw ReportConflict()
            }
            if (invocationId != null) {
                val existing = callsById.values.firstOrNull {
                    it.invocationId == invocationId &&
                        it.requester?.id == requester.id &&
                        it.deviceId == targetDeviceId
                }
                if (existing != null) {
                    val requestedDeadline = deadlineAtMs
                    if (existing.tool != normalizedTool || existing.args != effectiveArgs ||
                        (policy != null && existing.conversationId != conversationId) ||
                        (requestedDeadline != null && existing.deadlineAtMs != requestedDeadline)
                    ) {
                        return@synchronized ClientCallAttempt.ImmediateResponse(
                            reject("invocation_conflict", "同一调用标识对应的请求参数或截止时间不一致")
                        )
                    }
                    return@synchronized ClientCallAttempt.Reused(existing)
                }
                val requestedDeadline = deadlineAtMs
                    ?: return@synchronized ClientCallAttempt.ImmediateResponse(
                        reject("invalid_deadline_at", "缺少有效的调用截止时间")
                    )
                if (requestedDeadline <= now) {
                    return@synchronized ClientCallAttempt.ImmediateResponse(
                        reject("device_timeout", "调用已超过截止时间")
                    )
                }
                if (requestedDeadline > now + executionTimeoutMs) {
                    return@synchronized ClientCallAttempt.ImmediateResponse(
                        reject("invalid_deadline_at", "调用截止时间超出该工具允许上限")
                    )
                }
            }

            val caps = capabilitiesByDevice[targetDeviceId]
            if (invocationId != null && caps != null && caps.peerDirect?.v != PeerDirectIdentityInfo.SUPPORTED_VERSION) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("peer_direct_unsupported", "目标设备当前版本不支持去重重投")
                )
            }
            if (!isLiveLocked(targetDeviceId, now)) {
                if (allowWakeup &&
                    caps != null &&
                    (invocationId == null || caps.peerDirect?.v == PeerDirectIdentityInfo.SUPPORTED_VERSION) &&
                    normalizedTool in caps.tools &&
                    isToolConsentSatisfied(normalizedTool, caps.consent) &&
                    !isMailTool &&
                    !isWakeupForbiddenTool(normalizedTool) &&
                    onWakeStandbyDevice != null
                ) {
                    return@synchronized ClientCallAttempt.NeedsWakeup
                }
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("device_offline", offlineMessage)
                )
            }
            if (invocationId != null && (caps == null || caps.peerDirect?.v != PeerDirectIdentityInfo.SUPPORTED_VERSION)) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("peer_direct_unsupported", "目标设备当前版本不支持去重重投")
                )
            }
            if (caps == null || normalizedTool !in caps.tools) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("device_unsupported", "目标设备未开放该能力：$normalizedTool")
                )
            }
            if (!isToolConsentSatisfied(normalizedTool, caps.consent)) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("device_denied", "目标设备未开启 ${consentKey ?: normalizedTool} 授权开关")
                )
            }
            if (isMailTool) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("device_denied", "私人邮件能力暂不支持从其他设备直接调用")
                )
            }
            val inflight = callsById.values.filter { it.deviceId == targetDeviceId && !it.state.isTerminal }
            if (inflight.size >= MAX_CONCURRENT_PER_DEVICE) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("rate_limited", "目标设备当前并发调用已达上限（≤$MAX_CONCURRENT_PER_DEVICE）")
                )
            }

            val rateBucket = rateLimitBucketForTool(normalizedTool)
            val maxCallsPerMinute = rateBucket.maxCallsPerMinute
            val window = rateWindowByDevice.getOrPut(targetDeviceId to rateBucket) { ArrayDeque() }
            while (window.isNotEmpty() && now - window.first() >= RATE_LIMIT_WINDOW_MS) {
                window.removeFirst()
            }
            if (window.size >= maxCallsPerMinute) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("rate_limited", "目标设备调用频率超限（每分钟最多 $maxCallsPerMinute 次）")
                )
            }
            val requesterWindow = clientRateWindowByRequester.getOrPut(requester.id to rateBucket) { ArrayDeque() }
            while (requesterWindow.isNotEmpty() && now - requesterWindow.first() >= RATE_LIMIT_WINDOW_MS) {
                requesterWindow.removeFirst()
            }
            if (requesterWindow.size >= maxCallsPerMinute) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("rate_limited", "跨设备调用过于频繁（每分钟最多 $maxCallsPerMinute 次），请稍后再试")
                )
            }
            if (!makeRoomForCallLocked()) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("rate_limited", "设备调用队列已满")
                )
            }
            val callId = autonomy?.callId ?: report?.taskId ?: generateCallId()
            if (autonomy != null && (callId in callsById || tasks?.hasTask(callId) == true ||
                    tasks?.claimAutonomy(autonomy.workKey, callId) != true)) {
                return@synchronized ClientCallAttempt.ImmediateResponse(
                    reject("already_claimed", "该事项已认领，未重复执行")
                )
            }
            window.addLast(now)
            requesterWindow.addLast(now)
            val record = CallRecord(
                callId = callId,
                deviceId = targetDeviceId,
                tool = normalizedTool,
                args = effectiveArgs,
                background = false,
                accountBinding = null,
                mailModelDestination = null,
                createdAtMs = now,
                deadlineAtMs = if (policy != null) {
                    // Waking a standby Mac consumes part of the caller's three-minute budget.
                    minOf(startedAtMs + executionTimeoutMs, deadlineAtMs ?: Long.MAX_VALUE)
                } else deadlineAtMs ?: (now + executionTimeoutMs),
                requester = requester,
                conversationId = conversationId,
                invocationId = invocationId,
                autonomous = autonomy != null,
            )
            registerCall(record, caps.deviceName, report = report)
            livenessByDevice[targetDeviceId]?.waiter?.complete(Unit)
            ClientCallAttempt.Created(record)
        }

        val (targetRecord, isNewRecord) = when (val first = tryCreateClientCall(allowWakeup = autonomy == null, offlineMessage = "目标设备当前不在线")) {
            is ClientCallAttempt.Created -> first.record to true
            is ClientCallAttempt.Reused -> first.record to false
            is ClientCallAttempt.ImmediateResponse -> return first.response
            ClientCallAttempt.NeedsWakeup -> when (attemptWakeStandbyDevice(targetDeviceId, normalizedTool, wakeupDeadlineAtMs)) {
                WakeAttemptResult.NOT_ATTEMPTED ->
                    return reject("device_offline", "目标设备当前不在线")
                WakeAttemptResult.TIMED_OUT ->
                    return reject("device_offline", STANDBY_WAKEUP_TIMEOUT_MESSAGE)
                WakeAttemptResult.WOKE_UP -> when (val retry = tryCreateClientCall(allowWakeup = false, offlineMessage = STANDBY_WAKEUP_TIMEOUT_MESSAGE)) {
                    is ClientCallAttempt.Created -> retry.record to true
                    is ClientCallAttempt.Reused -> retry.record to false
                    is ClientCallAttempt.ImmediateResponse -> return retry.response
                    ClientCallAttempt.NeedsWakeup -> return reject("device_offline", STANDBY_WAKEUP_TIMEOUT_MESSAGE)
                }
            }
        }

        if (isNewRecord) {
            publishNewCall(targetRecord)
        }

        if (clientWaitDeadlineAtMs != null && !targetRecord.completion.isCompleted) {
            val remainingWaitMs = minOf(clientWaitDeadlineAtMs, targetRecord.deadlineAtMs) - clockMs()
            if (remainingWaitMs > 0L) {
                withTimeoutOrNull(remainingWaitMs) {
                    targetRecord.completion.await()
                }
            }
        }

        return synchronized(lock) {
            val now = clockMs()
            expireStaleCallsLocked(now)
            toClientCallResponseLocked(targetRecord)
        }
    }

    /**
     * Reads a client-initiated call status/result (`GET /v2/devices/calls/{callId}`).
     * Only the initiating device may read it; unknown or cross-device callIds return null (404).
     */
    fun getClientCall(requester: PairedDevice, callId: String): ClientDeviceCallResponse? = synchronized(lock) {
        val cleanCallId = callId.trim()
        if (cleanCallId.isEmpty() || cleanCallId.length > 128) return@synchronized null
        val now = clockMs()
        expireStaleCallsLocked(now)
        pruneOldTerminalCallsLocked(now)
        val record = callsById[cleanCallId] ?: return@synchronized tasks?.receipt(requester, cleanCallId)
        if (record.requester?.id != requester.id) return@synchronized null
        toClientCallResponseLocked(record)
    }

    /**
     * Lists terminal call receipts initiated by [requester] settled strictly after [sinceMs], newest first.
     */
    fun listClientCallReceipts(requester: PairedDevice, sinceMs: Long = 0L): List<ClientDeviceCallResponse> = synchronized(lock) {
        val now = clockMs()
        expireStaleCallsLocked(now)
        pruneOldTerminalCallsLocked(now)
        tasks?.let { return@synchronized it.receipts(requester, sinceMs) }
        callsById.values
            .asSequence()
            .filter { it.taskRequester?.id == requester.id && it.state.isTerminal }
            .filter { (it.terminalAtMs ?: it.createdAtMs) > sinceMs }
            .sortedByDescending { it.terminalAtMs ?: it.createdAtMs }
            .map { toClientCallResponseLocked(it) }
            .toList()
    }

    private fun toClientCallResponseLocked(record: CallRecord): ClientDeviceCallResponse = when (record.state) {
        DeviceCallState.AWAITING_APPROVAL, DeviceCallState.QUEUED, DeviceCallState.DELIVERED,
        DeviceCallState.ACCEPTED,
        -> ClientDeviceCallResponse(
            callId = record.callId,
            status = "pending",
            result = null,
            error = null,
        )
        DeviceCallState.COMPLETED -> ClientDeviceCallResponse(
            callId = record.callId,
            status = "completed",
            result = record.submittedResult ?: JsonObject(emptyMap()),
            error = null,
        )
        DeviceCallState.DENIED -> clientCallFailed(
            callId = record.callId,
            code = "device_denied",
            message = extractResultString(record.submittedResult, "message", 240) ?: "目标设备拒绝了此次调用",
        )
        DeviceCallState.FAILED -> {
            val code = when (record.submittedStatus) {
                "unsupported" -> "device_unsupported"
                "device_locked" -> "device_locked"
                else -> deviceErrorCode(record.submittedResult)
            }
            val message = extractResultString(record.submittedResult, "message", 240)
                ?: extractResultString(record.submittedResult, "summary", 240).takeIf { record.tool == MAC_RUN_TASK }
                ?: when (record.submittedStatus) {
                    "unsupported" -> "目标设备不支持该工具"
                    "device_locked" -> "目标设备已锁屏，暂时无法执行"
                    else -> "目标设备执行失败"
                }
            clientCallFailed(callId = record.callId, code = code, message = message)
        }
        DeviceCallState.EXPIRED -> clientCallFailed(
            callId = record.callId,
            code = "device_timeout",
            message = if (record.macWorkItemId != null) record.timeoutMessage() else "目标设备在规定时间内未返回结果",
        )
        DeviceCallState.CANCELLED -> clientCallFailed(
            callId = record.callId,
            code = "call_cancelled",
            message = "设备调用已取消",
        )
    }.let { if (record.originToolOnly) it.copy(originToolOnly = true) else it }

    private fun ClientDeviceCallResponse.withPolicy(policy: RpcPolicy?) =
        if (policy?.originToolOnly == true) copy(originToolOnly = true) else this

    private fun clientCallFailed(callId: String, code: String, message: String): ClientDeviceCallResponse =
        ClientDeviceCallResponse(
            callId = callId,
            status = "failed",
            result = null,
            error = ClientDeviceCallError(code = code, message = CredentialRedactor.redact(message)),
        )

    internal fun deviceErrorCode(result: JsonElement?): String =
        extractResultString(result, "code", 64)
            ?: extractResultString(result, "error", 64)
            ?: extractResultString((result as? JsonObject)?.get("error"), "code", 64)
            ?: extractResultString(result, "status", 64)
            ?: "device_error"

    private fun extractResultString(result: JsonElement?, key: String, maxLen: Int): String? {
        val obj = result as? JsonObject ?: return null
        val raw = (obj[key] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim() ?: return null
        if (raw.isEmpty()) return null
        return CredentialRedactor.redact(raw).take(maxLen)
    }

    /**
     * Renders compact tail roster for `<connected-devices>...</connected-devices>`,
     * injected only on the last user turn so the L0 system prompt prefix stays cache-hot.
     */
    fun renderConnectedDevicesTail(
        pairedDevices: List<PairedDevice>,
        isPushReachable: (PairedDevice) -> Boolean = { pushReachableCheck?.invoke(it) == true },
    ): String? = synchronized(lock) {
        val now = clockMs()
        val pairedById = pairedDevices.associateBy { it.id }
        val lines = capabilitiesByDevice.values
            .filter { it.deviceId in pairedById }
            .sortedWith(
                compareBy<StoredCapabilities> { caps ->
                    val live = isLiveLocked(caps.deviceId, now)
                    val standby = !live && isPushReachable(pairedById.getValue(caps.deviceId))
                    when {
                        live -> 0
                        standby -> 1
                        else -> 2
                    }
                }.thenBy { it.deviceName }
            )
            .map { caps ->
                val live = isLiveLocked(caps.deviceId, now)
                val standby = !live && isPushReachable(pairedById.getValue(caps.deviceId))
                val stateLabel = when {
                    live -> "live"
                    standby -> "standby(push)"
                    else -> "offline"
                }
                val enabledCapabilities = buildList {
                    if (caps.mailModelDestination != null && "local_mail_search" in caps.tools && caps.consent["mailRead"] == true) add("mail")
                    if (caps.mailModelDestination != null && "local_mail_delta" in caps.tools && caps.consent["mailWatch"] == true) add("mailWatch")
                    if ("local_calendar_list" in caps.tools && caps.consent["calendar"] == true) add("calendar")
                    if ("local_reminders_list" in caps.tools && caps.consent["reminders"] == true) add("reminders")
                    if ("local_history_search" in caps.tools && caps.consent["history"] == true) add("history")
                    if ("local_memory_search" in caps.tools && caps.consent["memory"] == true) add("memory")
                    if ("device_status" in caps.tools && caps.consent["deviceStatus"] == true) add("deviceStatus")
                    if (DEVICE_WAKE_TOOL in caps.tools && caps.consent["remoteWake"] == true) add("remoteWake")
                    if (("device_clipboard_read" in caps.tools || "device_clipboard_write" in caps.tools) && caps.consent["clipboard"] == true) add("clipboard")
                    if (("device_media_search" in caps.tools || "device_media_latest" in caps.tools || "device_media_read" in caps.tools) && caps.consent["mediaBridge"] == true) add("mediaBridge")
                    if (("android_virtual_screen_screenshot" in caps.tools || "android_virtual_screen_run" in caps.tools) && caps.consent["virtualScreen"] == true) add("virtualScreen")
                }.ifEmpty { listOf("none") }.joinToString("/")
                val safeName = CredentialRedactor.redact(caps.deviceName).replace("\n", " ").take(48)
                    .replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
                "- $safeName (${caps.deviceId})·$stateLabel·$enabledCapabilities"
            }
        if (lines.isEmpty()) return@synchronized null
        buildString {
            append("<connected-devices>\n")
            lines.forEach { append(it).append('\n') }
            append("</connected-devices>")
        }
    }

    private fun toSnapshotLocked(stored: StoredCapabilities, now: Long): DeviceCapabilitiesSnapshot =
        DeviceCapabilitiesSnapshot(
            deviceId = stored.deviceId,
            deviceName = stored.deviceName,
            platform = stored.platform,
            protocol = stored.protocol,
            appVersion = stored.appVersion,
            tools = stored.tools.sorted(),
            consent = stored.consent,
            accountBinding = stored.accountBinding,
            mailModelDestination = stored.mailModelDestination,
            lastReadAtMs = stored.lastReadAtMs,
            lastErrorCategory = stored.lastErrorCategory,
            lanAccel = stored.lanAccel,
            toolSpecs = stored.toolSpecs,
            peerDirect = stored.peerDirect,
            live = isLiveLocked(stored.deviceId, now),
            updatedAtMs = stored.updatedAtMs,
        )

    internal fun expireStaleCalls() = synchronized(lock) {
        val time = clockMs()
        expireStaleCallsLocked(time)
        tasks?.expire(time)
    }

    internal fun isWorkerAwaitingMacTask(workItemId: String): Boolean = synchronized(lock) {
        val now = clockMs()
        callsById.values.any { it.macTaskWorkerId == workItemId && !it.state.isTerminal && now < it.deadlineAtMs &&
            (it.state == DeviceCallState.ACCEPTED || it.tool == ToolRiskPolicy.BLOCK_RUN && it.deadlineAtMs > it.createdAtMs + MAX_TIMEOUT_MS) }
    }

    private fun expireStaleCallsLocked(now: Long) {
        for (record in callsById.values) {
            if (!record.state.isTerminal && now >= record.deadlineAtMs) {
                markExpiredLocked(record, now)
            }
        }
    }

    private fun CallRecord.timeoutMessage() =
        if (deadlineAtMs >= createdAtMs + MAX_TASK_MS) "Mac 任务已达到 300 分钟上限" else MAC_TASK_TIMEOUT_MESSAGE

    private fun markExpiredLocked(record: CallRecord, now: Long) {
        if (record.state.isTerminal) return
        finishLocked(record, DeviceCallState.EXPIRED, now)
        record.completion.complete(
            DeviceInvokeOutcome.Error(
                code = "device_timeout",
                message = if (record.macWorkItemId != null) record.timeoutMessage() else "设备调用已过期",
                deviceId = record.deviceId,
                callId = record.callId,
            )
        )
        if (record.macWorkItemId != null) {
            record.taskRequester?.let { requester ->
                runCatching { onCallSettled?.invoke(requester.id, toClientCallResponseLocked(record), record.conversationId) }
            }
        }
    }

    private fun pruneOldTerminalCallsLocked(now: Long) {
        val iterator = callsById.entries.iterator()
        while (iterator.hasNext()) {
            val entry = iterator.next().value
            val terminalAt = entry.terminalAtMs ?: continue
            if (now - terminalAt >= TERMINAL_RETENTION_MS) {
                iterator.remove()
            }
        }
    }

    private fun makeRoomForCallLocked(): Boolean {
        if (callsById.size < MAX_RETAINED_CALLS) return true
        val oldestTerminal = callsById.values.firstOrNull { it.state.isTerminal } ?: return false
        callsById.remove(oldestTerminal.callId)
        return true
    }

    private fun generateCallId(): String {
        val bytes = ByteArray(16)
        secureRandom.nextBytes(bytes)
        return bytes.joinToString("") { "%02x".format(it) }
    }

    companion object {
        fun mailReceipt(deviceId: String, binding: String, destination: String, consent: String): String =
            app.amber.cloud.orchestration.OrchestrationHash.sha256Hex(listOf(deviceId, binding.lowercase(), destination, consent).joinToString("\u0000"))

        const val PROTOCOL_VERSION = "device-tool/1"
        const val DEVICE_WAKE_TOOL = "device_wake"
        const val SCREEN_SNAPSHOT_TOOL = "screen.snapshot"
        const val SCREEN_RECORD_TOOL = "screen.record"
        const val VIDEO_WATCH_TOOL = ToolRiskPolicy.VIDEO_WATCH_TOOL
        const val VIDEO_WATCH_EXECUTION_TIMEOUT_MS = 180_000L

        // Server-owned read-only RPCs. Device capabilities never supply execution policy.
        private data class RpcPolicy(
            val platform: String,
            val consent: String,
            val timeoutMs: Long,
            val validArguments: (JsonObject) -> Boolean,
            val hasCredentials: (JsonElement) -> Boolean,
            val originToolOnly: Boolean,
        ) {
            fun accepts(args: JsonObject) = validArguments(args) && !hasCredentials(args)
        }

        private val RPC_POLICIES = mapOf(
            VIDEO_WATCH_TOOL to RpcPolicy("macos", "macRunTask", VIDEO_WATCH_EXECUTION_TIMEOUT_MS,
                ::validVideoArguments, ::hasVideoCredentials, originToolOnly = true),
        )
        private val SOURCE_REF = Regex("[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}", RegexOption.IGNORE_CASE)
        internal const val MAC_RUN_TASK = "mac_run_task"
        private const val MAC_TASK_TIMEOUT_MESSAGE = "Mac 没有在 30 分钟内返回结果"
        internal const val SCREEN_RECORD_APPROVAL_PREFIX = "screen_record:"
        const val LEGACY_SCREEN_SNAPSHOT_TOOL = "android_virtual_screen_screenshot"
        const val MAX_TOOL_SPECS_BYTES = 16 * 1024
        const val DEFAULT_TIMEOUT_MS = 8_000L
        const val DEFAULT_WAKE_TIMEOUT_MS = 30_000L
        const val DEFAULT_VIRTUAL_SCREEN_TIMEOUT_MS = 45_000L
        const val CLIENT_CALL_EXECUTION_TIMEOUT_MS = 30_000L
        const val MIN_TIMEOUT_MS = 200L
        const val MAX_TIMEOUT_MS = 15_000L
        const val MAX_WAKE_TIMEOUT_MS = 30_000L
        const val MAX_VIRTUAL_SCREEN_TIMEOUT_MS = 60_000L
        const val MAX_LONG_POLL_SECONDS = 25
        const val LIVE_GRACE_MS = 30_000L
        const val WAKEUP_WAIT_TIMEOUT_MS = 10_000L
        const val STANDBY_WAKEUP_TIMEOUT_MESSAGE = "目标设备当前待机，已尝试推送唤醒但未在 10 秒内重连"
        const val MAX_CALLS_PER_MINUTE = 6
        const val INTERACTIVE_VIRTUAL_SCREEN_MAX_CALLS_PER_MINUTE = 30
        val INTERACTIVE_VIRTUAL_SCREEN_RATE_LIMIT_TOOLS = setOf(
            "android_virtual_screen_run",
            LEGACY_SCREEN_SNAPSHOT_TOOL,
            "android_virtual_screen_close",
            DEVICE_WAKE_TOOL,
            "device_status",
        )
        const val RATE_LIMIT_WINDOW_MS = 60_000L
        const val MAX_CONCURRENT_PER_DEVICE = 2
        const val MAX_BACKGROUND_CONCURRENT_PER_DEVICE = 1
        const val MAX_RESULT_PAYLOAD_BYTES = 65_536
        const val MAX_CLIENT_CALL_BODY_BYTES = 65_536
        internal const val TERMINAL_RETENTION_MS = 10 * 60_000L
        private const val MAX_RETAINED_CALLS = 512

        val ALLOWED_PLATFORMS = setOf("ios", "macos", "android", "harmony")
        val ALLOWED_CONSENT_KEYS = setOf(
            "history",
            "memory",
            "calendar",
            "reminders",
            "health",
            "mailRead",
            "mailWatch",
            "deviceStatus",
            "remoteWake",
            "clipboard",
            "mediaBridge",
            "miniApps",
            "virtualScreen",
            SCREEN_SNAPSHOT_TOOL,
            "screenSnapshot",
            SCREEN_RECORD_TOOL,
            "screenRecord",
            ToolRiskPolicy.BLOCK_RUN,
            "mac_run_task",
            "macRunTask",
            "mac_open_url",
        )
        val VALID_RESULT_STATUSES = setOf("ok", "error", "denied", "unsupported", "device_locked")

        internal fun blockArguments(args: JsonObject, depth: Int? = null): JsonObject? {
            if (args.keys.any { it !in setOf("name", "inputs", "depth") }) return null
            val name = (args["name"] as? JsonPrimitive)?.takeIf { it.isString }?.content ?: return null
            if (!Regex("[A-Za-z][A-Za-z0-9_-]{0,63}").matches(name)) return null
            if (args["inputs"] !is JsonObject) return null
            val actualDepth = depth ?: if ("depth" !in args) 1 else
                (args["depth"] as? JsonPrimitive)?.takeUnless { it.isString }?.intOrNull ?: return null
            if (actualDepth !in 1..4) return null
            return JsonObject(args + ("depth" to JsonPrimitive(actualDepth)))
        }

        // JsonPrimitive.doubleOrNull also accepts JVM literals such as 1f.
        private val JSON_NUMBER = Regex("""-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?""")
        private const val VIDEO_SECRET = """(?:sessdata|bili[_-]?jct|dedeuserid|access[_-]?token|authorization|(?:set-)?cookie|sig|session[_-]?id|xsec[_-]?token|auth[_-]?key)"""
        private val VIDEO_CREDENTIAL_KEYS = listOf("cookie", "sessdata", "authorization", "bilijct", "accesstoken", "dedeuserid")
        private val VIDEO_CREDENTIAL_KEY = Regex(VIDEO_SECRET, RegexOption.IGNORE_CASE)
        private val VIDEO_CREDENTIAL_TEXT = Regex(
            """(?<![a-z0-9_])$VIDEO_SECRET["']?\s*[:=]|[?&#;]$VIDEO_SECRET(?=[&#;]|$)""",
            RegexOption.IGNORE_CASE,
        )
        private val BARE_PERCENT = Regex("""%(?![0-9a-fA-F]{2})""")

        private fun videoCredential(value: String, key: Boolean = false): Boolean {
            var text = value
            for (round in 0..2) {
                if (VIDEO_CREDENTIAL_TEXT.containsMatchIn(text)) return true
                if (key) {
                    // Preserve compound header keys, but never match a short name like sig inside design.
                    val normalized = text.filter(Char::isLetterOrDigit).lowercase()
                    if (VIDEO_CREDENTIAL_KEYS.any { it in normalized } || VIDEO_CREDENTIAL_KEY.matches(text.trim())) return true
                }
                if (round == 2 || '%' !in text) break
                text = java.net.URLDecoder.decode(BARE_PERCENT.replace(text, "%25"), Charsets.UTF_8)
            }
            return false
        }

        private fun hasVideoCredentials(payload: JsonElement): Boolean {
            val pending = ArrayDeque<JsonElement>()
            pending.add(payload)
            while (pending.isNotEmpty()) {
                when (val value = pending.removeLast()) {
                    is JsonObject -> {
                        if (value.keys.any { videoCredential(it, key = true) }) return true
                        pending.addAll(value.values)
                    }
                    is JsonArray -> pending.addAll(value)
                    is JsonPrimitive -> if (value.isString && videoCredential(value.content)) return true
                }
            }
            return false
        }

        private fun validVideoArguments(args: JsonObject): Boolean {
            for ((key, value) in args) {
                if (value !is JsonPrimitive) return false
                val valid = when (key) {
                    "url", "question", "prefetched_title" -> value.isString
                    "source_ref" -> value.isString && SOURCE_REF.matches(value.content)
                    "prefetched_subtitles" -> value.isString && value.content.toByteArray(Charsets.UTF_8).size <= 24 * 1024
                    "focus_start_sec", "focus_end_sec" ->
                        !value.isString && JSON_NUMBER.matches(value.content) && value.doubleOrNull?.isFinite() == true
                    "include_frames" -> !value.isString && value.content.toBooleanStrictOrNull() != null
                    else -> false
                }
                if (!valid) return false
            }
            val url = (args["url"] as? JsonPrimitive)?.content?.takeIf { it.isNotBlank() } ?: return false
            if (args.toString().toByteArray().size > MAX_CLIENT_CALL_BODY_BYTES) return false
            val uri = runCatching { URI(url) }.getOrNull() ?: return false
            return (uri.scheme.equals("https", true) || uri.scheme.equals("http", true)) &&
                !uri.host.isNullOrBlank() && uri.userInfo == null &&
                listOfNotNull(uri.rawQuery, uri.rawFragment).none { part ->
                    part.split('&', ';', '?').any { videoCredential(it.substringBefore('='), key = true) }
                }
        }

        private fun screenRecordingArgs(args: JsonObject, requesterId: String): JsonObject? {
            val seconds = args["seconds"]?.let { value ->
                (value as? JsonPrimitive)?.takeUnless { it.isString }?.intOrNull ?: return null
            } ?: 10
            if (seconds !in 1..30) return null
            return JsonObject(mapOf("seconds" to JsonPrimitive(seconds), "targetDeviceId" to JsonPrimitive(requesterId)))
        }

        fun isWakeupForbiddenTool(tool: String): Boolean {
            val normalized = tool.trim().lowercase()
            return normalized == "screen_record" ||
                normalized.startsWith("screen.") ||
                normalized.startsWith("ui.") ||
                normalized.startsWith("virtual_display.") ||
                normalized in ToolRiskPolicy.P3_CROSS_DEVICE_SCREEN_TOOLS ||
                normalized in ToolRiskPolicy.P3_VIRTUAL_SCREEN_TOOLS
        }

        fun consentKeyForTool(tool: String): String? = when (tool) {
            "local_mail_search", "local_mail_read" -> "mailRead"
            "local_mail_delta" -> "mailWatch"
            "local_calendar_list" -> "calendar"
            "local_reminders_list" -> "reminders"
            "health_summary_read", "health_detail_read" -> "health"
            "local_history_search" -> "history"
            "local_memory_search" -> "memory"
            "device_status" -> "deviceStatus"
            DEVICE_WAKE_TOOL -> "remoteWake"
            "device_clipboard_read", "device_clipboard_write" -> "clipboard"
            "device_media_search", "device_media_latest", "device_media_read" -> "mediaBridge"
            LEGACY_SCREEN_SNAPSHOT_TOOL, "android_virtual_screen_run" -> "virtualScreen"
            in ToolRiskPolicy.P3_MINIAPP_TOOLS -> "miniApps"
            ToolRiskPolicy.BLOCK_RUN, "mac_run_task", "mac_open_url" -> tool
            "mac_schedule_control" -> "mac_run_task"
            else -> RPC_POLICIES[tool]?.consent
        }

        fun isToolConsentSatisfied(tool: String, consent: Map<String, Boolean>): Boolean {
            val consentKey = consentKeyForTool(tool)
            if (consentKey != null) return consent[consentKey] == true
            if (tool == SCREEN_SNAPSHOT_TOOL) {
                val primary = consent[SCREEN_SNAPSHOT_TOOL]
                val alias = consent["screenSnapshot"]
                return (primary ?: alias) == true && alias != false
            }
            if (tool == SCREEN_RECORD_TOOL) {
                val primary = consent[SCREEN_RECORD_TOOL]
                val alias = consent["screenRecord"]
                return (primary ?: alias) == true && alias != false
            }
            return true
        }
    }
}
