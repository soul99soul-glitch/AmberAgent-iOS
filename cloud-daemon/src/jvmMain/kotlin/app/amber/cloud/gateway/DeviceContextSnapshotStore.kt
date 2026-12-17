package app.amber.cloud.gateway

import app.amber.cloud.security.CredentialRedactor
import app.amber.core.native.AmberNativeBridge
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.booleanOrNull
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.PosixFilePermissions
import java.text.Normalizer

@Serializable
data class CalendarUpcomingItem(
    val title: String,
    val startMs: Long,
    val endMs: Long,
    val allDay: Boolean,
    val routine: Boolean = false,
    val seriesKey: String? = null,
    val important: Boolean = false,
    val location: String? = null,
    val notesSummary: String? = null,
)

@Serializable
data class CalendarUpcomingDomain(
    val items: List<CalendarUpcomingItem> = emptyList(),
    val capturedAtEpochMs: Long? = null,
)

@Serializable
data class RemindersDueItem(
    val title: String,
    val dueMs: Long? = null,
    val priority: Int? = null,
)

@Serializable
data class RemindersDueDomain(
    val items: List<RemindersDueItem> = emptyList(),
)

@Serializable
data class WorkspaceArtifactSummaryItem(
    val id: String,
    val title: String,
    val type: String,
    val updatedAtMs: Long,
    val summary: String,
)

@Serializable
data class WorkspaceArtifactsDomain(
    val items: List<WorkspaceArtifactSummaryItem> = emptyList(),
)

@Serializable
data class DeviceContextDomains(
    val calendarUpcoming: CalendarUpcomingDomain? = null,
    val remindersDue: RemindersDueDomain? = null,
    val workspaceArtifacts: WorkspaceArtifactsDomain? = null,
) {
    fun presentDomainNames(): List<String> = buildList {
        if (calendarUpcoming != null) add("calendarUpcoming")
        if (remindersDue != null) add("remindersDue")
        if (workspaceArtifacts != null) add("workspaceArtifacts")
    }
}

@Serializable
data class StoredDeviceContextSnapshot(
    val deviceId: String,
    val deviceName: String = "",
    val capturedAtEpochMs: Long,
    val ttlSeconds: Long,
    val expiresAtEpochMs: Long,
    val domains: DeviceContextDomains = DeviceContextDomains(),
    val platform: String? = null,
    val foregroundState: String? = null,
    val batteryPercent: Int? = null,
    val charging: Boolean? = null,
    val networkType: String? = null,
    val lastActiveAtMs: Long? = null,
    val activeSummary: String? = null,
) {
    internal fun freshCalendarItems(nowEpochMs: Long): List<CalendarUpcomingItem> {
        val calendar = domains.calendarUpcoming ?: return emptyList()
        val calendarCapturedAt = calendar.capturedAtEpochMs ?: capturedAtEpochMs
        return if (calendarCapturedAt >= nowEpochMs - 24 * 60 * 60 * 1000L) calendar.items else emptyList()
    }
}

/**
 * Per-device `0600` snapshot store for iOS foreground context sharing (§3.3 B1 / X3).
 */
class DeviceContextSnapshotStore(
    val dir: File,
) {
    private val snapshotJson = Json

    init {
        dir.mkdirs()
        setPosix0700(dir)
    }

    sealed interface PutResult {
        data class Stored(val snapshot: StoredDeviceContextSnapshot) : PutResult
        data class Error(val status: Int, val message: String) : PutResult
    }

    sealed interface ReadResult {
        data class Active(val snapshot: StoredDeviceContextSnapshot) : ReadResult
        data class Expired(val capturedAtEpochMs: Long) : ReadResult
        data object Missing : ReadResult
    }

    internal data class Notice(val id: String, val packageName: String, val postedAtMs: Long,
                               val title: String, val text: String)
    private val batches = mutableMapOf<String, List<Notice>>()

    private fun pruneNotifications(now: Long) {
        batches.replaceAll { _, batch -> batch.filter { it.postedAtMs in (now - 21_600_000L)..(now + 300_000L) } }
        batches.values.removeAll { it.isEmpty() }
    }

    @Synchronized
    internal fun insightNotifications(deviceId: String, now: Long): List<Notice> {
        if (read(deviceId, now) !is ReadResult.Active) return emptyList()
        return batches[deviceId].orEmpty().toList()
    }

    private val excludedPackages = Regex(
        """bank|payment|wallet|alipay|unionpay|paypal|authenticat|authy|password|passwd|bitwarden|keepass|lastpass|passkey|passbolt|protonpass|duomobile|dashlane|agilebits|microsoft.msa.auth|(?:^|[.])(?:pay|gpay|otp|totp|mfa|2fa|aegis|andotp|icbc|ccb|boc|cmb|cmbchina|abchina|spdb|ecitic|tenpay|googleauth)(?:[.]|$)""",
        RegexOption.IGNORE_CASE,
    )
    private val hidden = Regex(
        """隐藏(?:了)?(?:通知|内容|消息|预览)|不显示(?:通知|内容|消息|预览)|敏感内容|隐私保护|隐私通知|私密通知|(?:内容|预览|通知|消息)(?:已|被)?隐藏|解锁(?:后)?(?:查看|显示)|新消息|新通知|(?:content|preview|notification|message) (?:is )?hidden|hidden (?:content|preview)|unlock to (?:view|see|read)|^(?:new message|new notification)$""",
        RegexOption.IGNORE_CASE,
    )
    private val sensitive = Regex(
        """验证码|校验码|动态码|安全码|认证码|短信码|登录码|一次性|口令|密码|密钥|私钥|令牌|银行|支付|转账|汇款|收款|付款|余额|卡号|证件号|身份证|护照|证件号码|登录.{0,8}(?:确认|请求|验证|授权)|(?:确认|验证|授权|允许).{0,8}登录|(?<![a-z])[tm]?otp(?![a-z])|pass(?:code|word)|verification.?code|security.?code|one.?time|2fa|authenticat|log.?in|sign.?in|payment|transfer|balance|bank|card.?number|passport|identity.?number|id.?number|credit.?card|api.?key|private.?key|secret|token|bearer|\bpin\b|(?<!\p{Nd})\p{Nd}{4,8}(?!\p{Nd})|\p{Nd}{12,}|(?:\p{Nd}[ -]?){15,18}[xX]?""",
        RegexOption.IGNORE_CASE,
    )
    private val spaces = Regex("""[\p{Z}\p{Cc}\p{Cf}]+""")
    private val phone = Regex("""\+?\p{Nd}(?:[ ()-]*\p{Nd}){8,}""")
    private val email = Regex("""[\p{L}\p{N}._%+-]+@[\p{L}\p{N}.-]+""")
    private val link = Regex("""((?:[a-zA-Z][\w+.-]*://|www\.|[\w.-]+\.[a-zA-Z]{2,})[^\s?#]*)[?#][^\s]*""")

    private fun parseBatch(root: JsonObject): List<Notice> {
        fun JsonObject.string(key: String, limit: Int): String {
            val value = (get(key) as? JsonPrimitive)?.takeIf { it.isString }?.content
            require(value != null && value.codePointCount(0, value.length) <= limit)
            return value
        }
        require((root["capturedAtEpochMs"] as? JsonPrimitive)?.isString == false)
        require(root.string("platform", 7) == "android")
        require(root.string("foregroundState", 10) in ALLOWED_FOREGROUND_STATES)
        require(root.string("networkType", 8) in ALLOWED_NETWORK_TYPES)
        val items = root["notificationBatch"] as? JsonArray
        require(items != null && items.size <= 20)
        return items.mapNotNull { item ->
            require(item is JsonObject && item.size == 5)
            val id = item.string("id", 64)
            require(id.matches(Regex("[0-9a-f]{64}")))
            val pkg = item.string("packageName", 150)
            val posted = (item["postedAtMs"] as? JsonPrimitive)?.takeUnless { it.isString }?.longOrNull
            require(pkg.isNotEmpty() && posted != null && posted >= 0)
            val title = item.string("title", 48)
            val text = item.string("text", 160)
            require(title.isNotEmpty() || text.isNotEmpty())
            val combined = Normalizer.normalize("$title $text", Normalizer.Form.NFKC).replace(spaces, " ").trim()
            val compact = combined.replace(" ", "")
            if (pkg == "app.amber.agent" || pkg.startsWith("app.amber.agent.") ||
                pkg.isBlank() || pkg.any { it.isISOControl() } || excludedPackages.containsMatchIn(pkg) || combined.isBlank() ||
                hidden.containsMatchIn(combined) || sensitive.containsMatchIn(combined) ||
                hidden.containsMatchIn(compact) || sensitive.containsMatchIn(compact)) return@mapNotNull null
            fun mask(value: String) = value.replace(spaces, " ").replace(link, "$1")
                .replace(email, "[邮箱]").replace(phone, "[电话]").trim()
            Notice(id, pkg, posted, mask(title), mask(text))
        }
    }

    @Synchronized
    fun putRawJson(
        device: PairedDevice,
        rawBytes: ByteArray,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): PutResult {
        val devicePlatform = device.platform.trim().lowercase()
        if (devicePlatform !in SNAPSHOT_PLATFORMS) {
            return PutResult.Error(403, "仅限已配对设备写入设备上下文快照")
        }
        if (rawBytes.size > MAX_BODY_BYTES) {
            return PutResult.Error(413, "设备上下文快照不能超过 32 KiB")
        }
        val bodyText = runCatching { rawBytes.toString(Charsets.UTF_8) }.getOrElse {
            return PutResult.Error(400, "无效 UTF-8 请求体")
        }
        val obj = runCatching { Json.parseToJsonElement(bodyText).jsonObject }.getOrElse {
            return PutResult.Error(400, "需要合法 JSON 对象")
        }
        val batch = if ("notificationBatch" in obj) {
            if (devicePlatform != "android") return PutResult.Error(403, "Android only")
            try { parseBatch(obj) } catch (_: IllegalArgumentException) {
                return PutResult.Error(400, "invalid notificationBatch")
            }
        } else null
        val unknownRoot = obj.keys - ALLOWED_ROOT_KEYS
        if (unknownRoot.isNotEmpty()) {
            if (batch != null) return PutResult.Error(400, "invalid snapshot fields")
            return PutResult.Error(400, "不允许未声明字段: ${unknownRoot.sorted().joinToString(",")}")
        }
        val bodyDeviceId = obj["deviceId"]?.let {
            val value = it as? JsonPrimitive ?: return PutResult.Error(400, "deviceId 必须为字符串")
            if (!value.isString) return PutResult.Error(400, "deviceId 必须为字符串")
            value.content.trim()
        }
        if (!bodyDeviceId.isNullOrEmpty() && bodyDeviceId != device.id) {
            return PutResult.Error(403, "deviceId 与当前认证设备不一致")
        }
        val capturedAt = (obj["capturedAtEpochMs"] as? JsonPrimitive)?.longOrNull
            ?: return PutResult.Error(400, "缺少合法 capturedAtEpochMs")
        if (capturedAt < 0L) {
            return PutResult.Error(400, "capturedAtEpochMs 不能为负数")
        }
        val rawTtl = if ("ttlSeconds" in obj) {
            (obj["ttlSeconds"] as? JsonPrimitive)?.longOrNull ?: return PutResult.Error(400, "ttlSeconds 必须为整数")
        } else DEFAULT_TTL_SECONDS
        val ttlSeconds = rawTtl.coerceIn(MIN_TTL_SECONDS, MAX_TTL_SECONDS)
        // Client clocks may run ahead; retention can never exceed the server's hard TTL.
        val expiresAt = minOf(capturedAt, nowEpochMs) + ttlSeconds * 1000L

        val livePlatform = if ("platform" in obj) {
            val p = (obj["platform"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.lowercase()
                ?: return PutResult.Error(400, "platform 必须为合法平台名")
            if (p !in SNAPSHOT_PLATFORMS) return PutResult.Error(400, "不支持的 platform: $p")
            p
        } else devicePlatform

        val foregroundState = if ("foregroundState" in obj) {
            val fg = (obj["foregroundState"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.lowercase()
                ?: return PutResult.Error(400, "foregroundState 必须为 active / background / locked")
            if (fg !in ALLOWED_FOREGROUND_STATES) return PutResult.Error(400, "foregroundState 必须为 active / background / locked")
            fg
        } else null

        val batteryPercent = if ("batteryPercent" in obj) {
            val pct = (obj["batteryPercent"] as? JsonPrimitive)?.intOrNull
                ?: return PutResult.Error(400, "batteryPercent 必须为 0..100 整数")
            if (pct !in 0..100) return PutResult.Error(400, "batteryPercent 必须为 0..100 整数")
            pct
        } else null

        val charging = if ("charging" in obj) {
            (obj["charging"] as? JsonPrimitive)?.booleanOrNull
                ?: return PutResult.Error(400, "charging 必须为布尔值")
        } else null

        val networkType = if ("networkType" in obj) {
            val net = (obj["networkType"] as? JsonPrimitive)?.takeIf { it.isString }?.content?.trim()?.lowercase()
                ?: return PutResult.Error(400, "networkType 必须为 wifi / cellular / ethernet / offline")
            if (net !in ALLOWED_NETWORK_TYPES) return PutResult.Error(400, "networkType 必须为 wifi / cellular / ethernet / offline")
            net
        } else null

        val lastActiveAtMs = if ("lastActiveAtMs" in obj) {
            val ts = (obj["lastActiveAtMs"] as? JsonPrimitive)?.longOrNull
                ?: return PutResult.Error(400, "lastActiveAtMs 必须为非负整数")
            if (ts < 0L) return PutResult.Error(400, "lastActiveAtMs 不能为负数")
            ts
        } else null

        val activeSummary = if ("activeSummary" in obj) {
            val rawSummary = (obj["activeSummary"] as? JsonPrimitive)?.takeIf { it.isString }?.content
                ?: return PutResult.Error(400, "activeSummary 必须为字符串")
            CredentialRedactor.redact(rawSummary)
                .replace('\r', ' ')
                .replace('\n', ' ')
                .trim()
                .take(MAX_ACTIVE_SUMMARY_CHARS)
                .takeIf { it.isNotEmpty() }
        } else null

        val hasLiveContextFields = foregroundState != null || batteryPercent != null || charging != null ||
            networkType != null || lastActiveAtMs != null || activeSummary != null

        val domainsEl = obj["domains"]
        val domainsObj = if (domainsEl == null) {
            if (!hasLiveContextFields) {
                return PutResult.Error(400, "缺少 domains 对象")
            }
            JsonObject(emptyMap())
        } else {
            domainsEl as? JsonObject ?: return PutResult.Error(400, "domains 必须为 JSON 对象")
        }
        val unknownDomains = domainsObj.keys - ALLOWED_DOMAIN_KEYS
        if (unknownDomains.isNotEmpty()) {
            return PutResult.Error(400, "不支持的上下文域: ${unknownDomains.sorted().joinToString(",")}")
        }

        val existing = (read(device.id, nowEpochMs) as? ReadResult.Active)?.snapshot
        val calendarDomain = if ("calendarUpcoming" in domainsObj) {
            parseCalendarDomain(domainsObj["calendarUpcoming"], capturedAt).let { res ->
                if (res.isFailure) return PutResult.Error(400, res.exceptionOrNull()?.message ?: "calendarUpcoming 格式错误")
                res.getOrNull()
            }
        } else if (domainsEl == null) {
            existing?.domains?.calendarUpcoming?.let { prev ->
                if (prev.capturedAtEpochMs != null) prev else prev.copy(capturedAtEpochMs = existing.capturedAtEpochMs)
            }
        } else null

        val remindersDomain = if ("remindersDue" in domainsObj) {
            parseRemindersDomain(domainsObj["remindersDue"]).let { res ->
                if (res.isFailure) return PutResult.Error(400, res.exceptionOrNull()?.message ?: "remindersDue 格式错误")
                res.getOrNull()
            }
        } else if (domainsEl == null) {
            existing?.domains?.remindersDue
        } else null

        val artifactsDomain = if ("workspaceArtifacts" in domainsObj) {
            parseArtifactsDomain(domainsObj["workspaceArtifacts"]).let { res ->
                if (res.isFailure) return PutResult.Error(400, res.exceptionOrNull()?.message ?: "workspaceArtifacts 格式错误")
                res.getOrNull()
            }
        } else if (domainsEl == null) {
            existing?.domains?.workspaceArtifacts
        } else null

        if (existing != null && capturedAt < existing.capturedAtEpochMs) {
            return PutResult.Stored(existing)
        }

        val maxHardExpiresAt = nowEpochMs + MAX_TTL_SECONDS * 1000L
        val effectiveExpiresAt = if (domainsEl == null && existing != null) {
            maxOf(existing.expiresAtEpochMs, expiresAt).coerceAtMost(maxHardExpiresAt)
        } else {
            expiresAt
        }
        val effectiveTtlSeconds = if (domainsEl == null && existing != null) {
            ((effectiveExpiresAt - minOf(capturedAt, nowEpochMs)) / 1000L).coerceIn(ttlSeconds, MAX_TTL_SECONDS)
        } else {
            ttlSeconds
        }

        val snapshot = StoredDeviceContextSnapshot(
            deviceId = device.id,
            deviceName = CredentialRedactor.redact(device.name).take(120),
            capturedAtEpochMs = capturedAt,
            ttlSeconds = effectiveTtlSeconds,
            expiresAtEpochMs = effectiveExpiresAt,
            domains = DeviceContextDomains(
                calendarUpcoming = calendarDomain,
                remindersDue = remindersDomain,
                workspaceArtifacts = artifactsDomain,
            ),
            platform = livePlatform,
            foregroundState = foregroundState ?: existing?.foregroundState,
            batteryPercent = batteryPercent ?: existing?.batteryPercent,
            charging = charging ?: existing?.charging,
            networkType = networkType ?: existing?.networkType,
            lastActiveAtMs = lastActiveAtMs ?: if (foregroundState == "active") minOf(capturedAt, nowEpochMs) else existing?.lastActiveAtMs,
            activeSummary = if ("activeSummary" in obj) activeSummary else existing?.activeSummary,
        )
        val target = fileForDevice(device.id)
        atomicWrite0600(target, snapshotJson.encodeToString(snapshot))
        if (batch != null) {
            val previous = batches[device.id].orEmpty().associateBy { it.id }
            batches[device.id] = batch.filter { it.postedAtMs in (nowEpochMs - 21_600_000L)..(nowEpochMs + 300_000L) }.distinctBy { it.id }.map { previous[it.id] ?: it }
        }
        pruneNotifications(nowEpochMs)
        return PutResult.Stored(snapshot)
    }

    @Synchronized
    fun read(deviceId: String, nowEpochMs: Long = System.currentTimeMillis()): ReadResult {
        val file = fileForDevice(deviceId)
        pruneNotifications(nowEpochMs)
        if (!file.exists()) {
            batches.remove(deviceId)
            return ReadResult.Missing
        }
        val snapshot = runCatching {
            snapshotJson.decodeFromString<StoredDeviceContextSnapshot>(file.readText())
        }.getOrElse {
            batches.remove(deviceId)
            file.delete()
            return ReadResult.Missing
        }
        if (nowEpochMs >= snapshot.expiresAtEpochMs) {
            batches.remove(deviceId)
            file.delete()
            return ReadResult.Expired(snapshot.capturedAtEpochMs)
        }
        return ReadResult.Active(snapshot)
    }

    @Synchronized
    fun delete(deviceId: String): Boolean {
        batches.remove(deviceId)
        val file = fileForDevice(deviceId)
        return file.exists() && file.delete()
    }

    /**
     * 读取所有未过期的设备上下文快照（自动清理已过期或损坏文件）。
     */
    @Synchronized
    fun listActiveSnapshots(
        nowEpochMs: Long = System.currentTimeMillis(),
        allowedDeviceIds: Set<String>? = null,
    ): List<StoredDeviceContextSnapshot> {
        pruneNotifications(nowEpochMs)
        val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".json") } ?: return emptyList()
        val active = mutableListOf<StoredDeviceContextSnapshot>()
        for (file in files) {
            val snapshot = runCatching {
                snapshotJson.decodeFromString<StoredDeviceContextSnapshot>(file.readText())
            }.getOrNull()
            if (snapshot == null || nowEpochMs >= snapshot.expiresAtEpochMs) {
                snapshot?.let { batches.remove(it.deviceId) }
                file.delete()
                continue
            }
            if (allowedDeviceIds != null && snapshot.deviceId !in allowedDeviceIds) {
                continue
            }
            active.add(snapshot)
        }
        return active.sortedByDescending { it.capturedAtEpochMs }
    }

    @Synchronized
    fun purgeExpired(nowEpochMs: Long = System.currentTimeMillis()): Int {
        pruneNotifications(nowEpochMs)
        val files = dir.listFiles { f -> f.isFile && f.name.endsWith(".json") } ?: return 0
        var removed = 0
        for (file in files) {
            val snapshot = runCatching {
                snapshotJson.decodeFromString<StoredDeviceContextSnapshot>(file.readText())
            }.getOrNull()
            if (snapshot == null || nowEpochMs >= snapshot.expiresAtEpochMs) {
                snapshot?.let { batches.remove(it.deviceId) }
                if (file.delete()) removed++
            }
        }
        return removed
    }

    @Synchronized
    fun readForOwnerDevices(
        pairedIosDevices: List<PairedDevice>,
        domainFilter: String = "all",
        requestedDeviceId: String? = null,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): JsonObject {
        val normalizedDomain = domainFilter.trim().ifEmpty { "all" }
        val candidates = if (!requestedDeviceId.isNullOrBlank()) {
            pairedIosDevices.filter { it.id == requestedDeviceId && it.platform in SNAPSHOT_PLATFORMS }
        } else {
            pairedIosDevices.filter { it.platform in SNAPSHOT_PLATFORMS }
        }

        val active = mutableListOf<StoredDeviceContextSnapshot>()
        var latestExpiredCapturedAt: Long? = null
        for (dev in candidates) {
            when (val res = read(dev.id, nowEpochMs)) {
                is ReadResult.Active -> active += res.snapshot
                is ReadResult.Expired -> {
                    if (latestExpiredCapturedAt == null || res.capturedAtEpochMs > latestExpiredCapturedAt) {
                        latestExpiredCapturedAt = res.capturedAtEpochMs
                    }
                }
                ReadResult.Missing -> Unit
            }
        }

        if (active.isEmpty()) {
            return if (latestExpiredCapturedAt != null) {
                buildJsonObject {
                    put("status", "expired")
                    put("capturedAtEpochMs", latestExpiredCapturedAt)
                }
            } else {
                buildJsonObject {
                    put("status", "not_shared")
                    put("hint", "主人尚未在设备设置开启对应本机只读摘要共享")
                }
            }
        }

        val filteredDevices = active.mapNotNull { snap ->
            val dataObj = buildFilteredUntrustedJson(snap, normalizedDomain)
            if (dataObj.isEmpty()) null else snap to dataObj
        }
        if (filteredDevices.isEmpty()) {
            return buildJsonObject {
                put("status", "not_shared")
                put("hint", "主人尚未开启该域只读摘要共享")
            }
        }

        return buildJsonObject {
            put("status", "ok")
            put(
                "devices",
                buildJsonArray {
                    for ((snap, dataObj) in filteredDevices) {
                        add(
                            buildJsonObject {
                                put("deviceName", escapeUntrustedTag(snap.deviceName.ifBlank { snap.deviceId }))
                                put("capturedAtEpochMs", snap.capturedAtEpochMs)
                                put("expiresAtEpochMs", snap.expiresAtEpochMs)
                                put("untrusted_device_data", dataObj)
                                put("wrapped", formatUntrustedDeviceData(snap, dataObj))
                            }
                        )
                    }
                }
            )
        }
    }

    private fun parseCalendarDomain(
        el: kotlinx.serialization.json.JsonElement?,
        capturedAtEpochMs: Long,
    ): Result<CalendarUpcomingDomain> = runCatching {
        val obj = el as? JsonObject ?: error("calendarUpcoming 必须为对象")
        val extra = obj.keys - setOf("items")
        require(extra.isEmpty()) { "calendarUpcoming 不允许额外字段: ${extra.joinToString(",")}" }
        val itemsArr = obj["items"] as? JsonArray ?: error("calendarUpcoming.items 必须为数组")
        require(itemsArr.size <= MAX_CALENDAR_ITEMS) { "calendarUpcoming.items 最多 $MAX_CALENDAR_ITEMS 条" }
        val items = itemsArr.map { itemEl ->
            val itemObj = itemEl as? JsonObject ?: error("calendar item 必须为对象")
            val itemExtra = itemObj.keys - ALLOWED_CALENDAR_ITEM_KEYS
            require(itemExtra.isEmpty()) { "calendar item 不允许字段: ${itemExtra.joinToString(",")}" }
            val rawTitle = requireString(itemObj, "title", MAX_TITLE_CHARS)
            val startMs = itemObj["startMs"]?.jsonPrimitive?.longOrNull ?: error("calendar item 缺少 startMs")
            val endMs = itemObj["endMs"]?.jsonPrimitive?.longOrNull ?: error("calendar item 缺少 endMs")
            val allDay = itemObj["allDay"]?.jsonPrimitive?.booleanOrNull ?: error("calendar item 缺少 allDay")
            val routine = if ("routine" in itemObj) {
                val prim = (itemObj["routine"] as? JsonPrimitive)?.takeUnless { it.isString }
                    ?: error("calendar item routine 必须为布尔值")
                prim.booleanOrNull ?: error("calendar item routine 必须为布尔值")
            } else {
                false
            }
            val seriesKey = if ("seriesKey" in itemObj) {
                val prim = (itemObj["seriesKey"] as? JsonPrimitive)?.takeIf { it.isString }
                    ?: error("calendar item seriesKey 必须为 16 位小写十六进制字符串")
                val raw = prim.content
                require(SERIES_KEY_REGEX.matches(raw)) { "calendar item seriesKey 必须匹配 ^[0-9a-f]{16}$" }
                raw
            } else {
                null
            }
            val important = if ("important" in itemObj) {
                val prim = (itemObj["important"] as? JsonPrimitive)?.takeUnless { it.isString }
                    ?: error("calendar item important 必须为布尔值")
                prim.booleanOrNull ?: error("calendar item important 必须为布尔值")
            } else {
                false
            }
            val location = if ("location" in itemObj) {
                val prim = (itemObj["location"] as? JsonPrimitive)?.takeIf { it.isString }
                    ?: error("calendar item location 必须为字符串")
                CredentialRedactor.redact(prim.content)
                    .replace('\r', ' ')
                    .replace('\n', ' ')
                    .trim()
                    .take(MAX_TITLE_CHARS)
                    .takeIf { it.isNotEmpty() }
            } else {
                null
            }
            val notesSummary = if ("notesSummary" in itemObj) {
                val prim = (itemObj["notesSummary"] as? JsonPrimitive)?.takeIf { it.isString }
                    ?: error("calendar item notesSummary 必须为字符串")
                CredentialRedactor.redact(prim.content)
                    .replace('\r', ' ')
                    .replace('\n', ' ')
                    .trim()
                    .take(MAX_ACTIVE_SUMMARY_CHARS)
                    .takeIf { it.isNotEmpty() }
            } else {
                null
            }
            CalendarUpcomingItem(
                title = CredentialRedactor.redact(rawTitle).take(MAX_TITLE_CHARS),
                startMs = startMs,
                endMs = endMs,
                allDay = allDay,
                routine = routine,
                seriesKey = seriesKey,
                important = important,
                location = location,
                notesSummary = notesSummary,
            )
        }
        CalendarUpcomingDomain(items, capturedAtEpochMs = capturedAtEpochMs)
    }

    private fun parseRemindersDomain(el: kotlinx.serialization.json.JsonElement?): Result<RemindersDueDomain> = runCatching {
        val obj = el as? JsonObject ?: error("remindersDue 必须为对象")
        val extra = obj.keys - setOf("items")
        require(extra.isEmpty()) { "remindersDue 不允许额外字段: ${extra.joinToString(",")}" }
        val itemsArr = obj["items"] as? JsonArray ?: error("remindersDue.items 必须为数组")
        require(itemsArr.size <= MAX_REMINDER_ITEMS) { "remindersDue.items 最多 $MAX_REMINDER_ITEMS 条" }
        val items = itemsArr.map { itemEl ->
            val itemObj = itemEl as? JsonObject ?: error("reminder item 必须为对象")
            val itemExtra = itemObj.keys - ALLOWED_REMINDER_ITEM_KEYS
            require(itemExtra.isEmpty()) { "reminder item 不允许字段: ${itemExtra.joinToString(",")}" }
            val rawTitle = requireString(itemObj, "title", MAX_TITLE_CHARS)
            val dueMs = itemObj["dueMs"]?.jsonPrimitive?.longOrNull
            val priority = itemObj["priority"]?.jsonPrimitive?.intOrNull
            RemindersDueItem(
                title = CredentialRedactor.redact(rawTitle).take(MAX_TITLE_CHARS),
                dueMs = dueMs,
                priority = priority,
            )
        }
        RemindersDueDomain(items)
    }

    private fun parseArtifactsDomain(el: kotlinx.serialization.json.JsonElement?): Result<WorkspaceArtifactsDomain> = runCatching {
        val obj = el as? JsonObject ?: error("workspaceArtifacts 必须为对象")
        val extra = obj.keys - setOf("items")
        require(extra.isEmpty()) { "workspaceArtifacts 不允许额外字段: ${extra.joinToString(",")}" }
        val itemsArr = obj["items"] as? JsonArray ?: error("workspaceArtifacts.items 必须为数组")
        require(itemsArr.size <= MAX_ARTIFACT_ITEMS) { "workspaceArtifacts.items 最多 $MAX_ARTIFACT_ITEMS 条" }
        val items = itemsArr.map { itemEl ->
            val itemObj = itemEl as? JsonObject ?: error("artifact item 必须为对象")
            val itemExtra = itemObj.keys - ALLOWED_ARTIFACT_ITEM_KEYS
            require(itemExtra.isEmpty()) { "artifact item 不允许字段: ${itemExtra.joinToString(",")}" }
            val id = requireString(itemObj, "id", 128)
            val title = requireString(itemObj, "title", MAX_TITLE_CHARS)
            val type = requireString(itemObj, "type", 40)
            val updatedAtMs = itemObj["updatedAtMs"]?.jsonPrimitive?.longOrNull ?: error("artifact 缺少 updatedAtMs")
            val summary = requireString(itemObj, "summary", MAX_ARTIFACT_SUMMARY_CHARS)
            WorkspaceArtifactSummaryItem(
                id = CredentialRedactor.redact(id).take(128),
                title = CredentialRedactor.redact(title).take(MAX_TITLE_CHARS),
                type = CredentialRedactor.redact(type).take(40),
                updatedAtMs = updatedAtMs,
                summary = CredentialRedactor.redact(summary).take(MAX_ARTIFACT_SUMMARY_CHARS),
            )
        }
        WorkspaceArtifactsDomain(items)
    }

    private fun requireString(obj: JsonObject, key: String, maxLen: Int): String {
        val primitive = obj[key] as? JsonPrimitive ?: error("缺少字符串字段 $key")
        require(primitive.isString) { "$key 必须为字符串" }
        val text = primitive.content.trim()
        require(text.length <= maxLen) { "$key 超过最大长度 $maxLen" }
        return text
    }

    private fun buildFilteredUntrustedJson(snapshot: StoredDeviceContextSnapshot, domainFilter: String): JsonObject =
        buildJsonObject {
            val includeAll = domainFilter == "all"
            if ((includeAll || domainFilter == "calendar" || domainFilter == "calendarUpcoming") && snapshot.domains.calendarUpcoming != null) {
                put(
                    "calendarUpcoming",
                    buildJsonObject {
                        put(
                            "items",
                            buildJsonArray {
                                snapshot.domains.calendarUpcoming.items.forEach { item ->
                                    add(
                                        buildJsonObject {
                                            put("title", escapeUntrustedTag(item.title))
                                            put("startMs", item.startMs)
                                            put("endMs", item.endMs)
                                            put("allDay", item.allDay)
                                        }
                                    )
                                }
                            }
                        )
                    }
                )
            }
            if ((includeAll || domainFilter == "reminders" || domainFilter == "remindersDue") && snapshot.domains.remindersDue != null) {
                put(
                    "remindersDue",
                    buildJsonObject {
                        put(
                            "items",
                            buildJsonArray {
                                snapshot.domains.remindersDue.items.forEach { item ->
                                    add(
                                        buildJsonObject {
                                            put("title", escapeUntrustedTag(item.title))
                                            item.dueMs?.let { put("dueMs", it) }
                                            item.priority?.let { put("priority", it) }
                                        }
                                    )
                                }
                            }
                        )
                    }
                )
            }
            if ((includeAll || domainFilter == "artifacts" || domainFilter == "workspaceArtifacts") && snapshot.domains.workspaceArtifacts != null) {
                put(
                    "workspaceArtifacts",
                    buildJsonObject {
                        put(
                            "items",
                            buildJsonArray {
                                snapshot.domains.workspaceArtifacts.items.forEach { item ->
                                    add(
                                        buildJsonObject {
                                            put("id", escapeUntrustedTag(item.id))
                                            put("title", escapeUntrustedTag(item.title))
                                            put("type", escapeUntrustedTag(item.type))
                                            put("updatedAtMs", item.updatedAtMs)
                                            put("summary", escapeUntrustedTag(item.summary))
                                        }
                                    )
                                }
                            }
                        )
                    }
                )
            }
        }

    private fun fileForDevice(deviceId: String): File = File(dir, "${sha256Hex(deviceId)}.json")

    private fun atomicWrite0600(target: File, content: String) {
        target.parentFile?.mkdirs()
        setPosix0700(target.parentFile)
        val tmp = File(target.parentFile, "${target.name}.tmp")
        tmp.writeText(content)
        setPosix0600(tmp)
        Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        setPosix0600(target)
    }

    private fun setPosix0600(file: File?) {
        if (file == null || !file.exists()) return
        runCatching { Files.setPosixFilePermissions(file.toPath(), PosixFilePermissions.fromString("rw-------")) }
    }

    private fun setPosix0700(file: File?) {
        if (file == null || !file.exists()) return
        runCatching { Files.setPosixFilePermissions(file.toPath(), PosixFilePermissions.fromString("rwx------")) }
    }

    @Synchronized
    fun formatLivePresencePromptSummary(
        pairedDevices: List<PairedDevice>,
        nowEpochMs: Long = System.currentTimeMillis(),
    ): String? {
        val pairedById = pairedDevices.associateBy { it.id }
        val activeSnapshots = listActiveSnapshots(
            nowEpochMs = nowEpochMs,
            allowedDeviceIds = pairedById.keys,
        ).filter { snap ->
            snap.foregroundState != null || snap.batteryPercent != null || snap.networkType != null || snap.activeSummary != null
        }
        if (activeSnapshots.isEmpty()) return null
        val lines = activeSnapshots.take(8).map { snap ->
            val device = pairedById[snap.deviceId]
            val name = escapeUntrustedTag((snap.deviceName.ifBlank { device?.name ?: snap.deviceId }).take(48))
            val platform = snap.platform ?: device?.platform ?: "unknown"
            val parts = mutableListOf<String>()
            snap.foregroundState?.let { fg ->
                val activeAgeSec = snap.lastActiveAtMs?.let { ((nowEpochMs - it).coerceAtLeast(0L)) / 1000L }
                val fgLabel = when (fg) {
                    "active" -> if (activeAgeSec != null && activeAgeSec <= 300L) "前台活跃" else "近期活跃"
                    "background" -> "后台"
                    "locked" -> "锁屏"
                    else -> fg
                }
                parts += fgLabel
            }
            snap.batteryPercent?.let { pct ->
                parts += if (snap.charging == true) "电量 ${pct}%（充电中）" else "电量 ${pct}%"
            }
            snap.networkType?.let { net -> parts += net }
            snap.activeSummary?.takeIf { it.isNotBlank() }?.let { summary ->
                parts += "摘要：${escapeUntrustedTag(summary.take(120))}"
            }
            "- $name ($platform): ${parts.joinToString(" · ")}"
        }
        return "<device-live-context>\n" + lines.joinToString("\n") + "\n</device-live-context>"
    }

    @Synchronized
    fun activeDeviceIdsWithin(
        windowMs: Long = ACTIVE_PUSH_WINDOW_MS,
        nowEpochMs: Long = System.currentTimeMillis(),
        allowedDeviceIds: Set<String>? = null,
    ): Set<String> {
        return listActiveSnapshots(nowEpochMs = nowEpochMs, allowedDeviceIds = allowedDeviceIds)
            .filter { snap ->
                if (snap.foregroundState != "active") return@filter false
                val refMs = snap.lastActiveAtMs ?: snap.capturedAtEpochMs
                val age = nowEpochMs - refMs
                age in 0L..windowMs
            }
            .map { it.deviceId }
            .toSet()
    }

    companion object {
        val SNAPSHOT_PLATFORMS = setOf("ios", "macos", "android", "harmony")
        val ALLOWED_FOREGROUND_STATES = setOf("active", "background", "locked")
        val ALLOWED_NETWORK_TYPES = setOf("wifi", "cellular", "ethernet", "offline")
        const val ACTIVE_PUSH_WINDOW_MS: Long = 5L * 60_000L

        const val MAX_BODY_BYTES = 32 * 1024
        const val MIN_TTL_SECONDS = 900L
        const val MAX_TTL_SECONDS = 86_400L
        const val DEFAULT_TTL_SECONDS = 43_200L
        const val MAX_TITLE_CHARS = 120
        const val MAX_ARTIFACT_SUMMARY_CHARS = 60
        const val MAX_ACTIVE_SUMMARY_CHARS = 200
        const val MAX_CALENDAR_ITEMS = 20
        const val MAX_REMINDER_ITEMS = 20
        const val MAX_ARTIFACT_ITEMS = 10

        val ALLOWED_ROOT_KEYS = setOf(
            "notificationBatch",
            "deviceId",
            "capturedAtEpochMs",
            "ttlSeconds",
            "domains",
            "platform",
            "foregroundState",
            "batteryPercent",
            "charging",
            "networkType",
            "lastActiveAtMs",
            "activeSummary",
        )
        val ALLOWED_DOMAIN_KEYS = setOf("calendarUpcoming", "remindersDue", "workspaceArtifacts")
        val ALLOWED_CALENDAR_ITEM_KEYS = setOf("title", "startMs", "endMs", "allDay", "routine", "seriesKey", "important", "location", "notesSummary")
        private val SERIES_KEY_REGEX = Regex("^[0-9a-f]{16}$")
        val ALLOWED_REMINDER_ITEM_KEYS = setOf("title", "dueMs", "priority")
        val ALLOWED_ARTIFACT_ITEM_KEYS = setOf("id", "title", "type", "updatedAtMs", "summary")

        fun escapeUntrustedTag(raw: String): String =
            raw.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")

        fun formatUntrustedDeviceData(snapshot: StoredDeviceContextSnapshot, filteredData: JsonObject): String {
            return "<untrusted_device_data device_id=\"${escapeUntrustedTag(snapshot.deviceId)}\" captured_at_ms=\"${snapshot.capturedAtEpochMs}\">\n" +
                filteredData.toString() +
                "\n</untrusted_device_data>"
        }

        fun sha256Hex(input: String): String {
            val digest = AmberNativeBridge.sha256(input.encodeToByteArray())
                ?: error("SHA-256 unavailable")
            return digest.joinToString("") { "%02x".format(it) }
        }
    }
}
