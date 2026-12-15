package app.amber.cloud.gateway

import app.amber.cloud.security.EnvelopeCredentialVault
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.nio.file.attribute.PosixFilePermissions
import java.security.MessageDigest
import java.time.Instant
import java.time.LocalDate
import java.time.ZoneId
import java.time.ZoneOffset
import java.time.temporal.ChronoUnit

@Serializable
data class HealthSyncSourceDeviceDto(
    val deviceId: String? = null,
    val deviceName: String = "",
    val platform: String = "",
    val appVersion: String = "",
)

@Serializable
data class HealthSyncDeviceMeta(
    val deviceId: String,
    val deviceName: String,
    val platform: String,
    val appVersion: String = "",
    val timezone: String? = null,
    val lastSyncedAtEpochMs: Long,
)

@Serializable
data class HealthSyncDailySummaryDto(
    val date: String,
    val capturedAtEpochMs: Long? = null,
    val timezone: String? = null,
    val activity: JsonObject? = null,
    val heartAndVitals: JsonObject? = null,
    val sleep: JsonObject? = null,
    val bodyAndLifestyle: JsonObject? = null,
    val workouts: JsonArray? = null,
    val deviceId: String? = null,
)

@Serializable
data class HealthSyncDetailShardDto(
    val date: String,
    val domain: String,
    val capturedAtEpochMs: Long? = null,
    val payload: JsonObject,
    val deviceId: String? = null,
)

@Serializable
data class HealthSyncRequestDto(
    val schemaVersion: Int = 1,
    val sourceDevice: HealthSyncSourceDeviceDto? = null,
    val capturedAtEpochMs: Long = 0L,
    val timezone: String? = null,
    val dailySummaries: List<HealthSyncDailySummaryDto> = emptyList(),
    val details: List<HealthSyncDetailShardDto> = emptyList(),
)

@Serializable
data class HealthSyncResponseDto(
    val ok: Boolean = true,
    val schemaVersion: Int = 1,
    val deviceId: String,
    val upsertedSummaries: Int,
    val upsertedDetails: Int,
    val skippedStaleSummaries: Int,
    val skippedStaleDetails: Int,
    val prunedExpiredShards: Int,
    val serverTimeMs: Long,
)

@Serializable
data class HealthDateRangeDto(
    val startDate: String,
    val endDate: String,
)

@Serializable
data class HealthSummaryQueryResponseDto(
    val ok: Boolean = true,
    val schemaVersion: Int = 1,
    val range: HealthDateRangeDto,
    val cacheWindowDays: Int,
    val outsideCacheWindow: Boolean,
    val sourceDevices: List<HealthSyncDeviceMeta>,
    val days: List<HealthSyncDailySummaryDto>,
)

@Serializable
data class HealthDetailQueryResponseDto(
    val ok: Boolean = true,
    val schemaVersion: Int = 1,
    val domain: String,
    val range: HealthDateRangeDto,
    val cacheWindowDays: Int,
    val outsideCacheWindow: Boolean,
    val sourceDevices: List<HealthSyncDeviceMeta>,
    val items: List<HealthSyncDetailShardDto>,
)

/**
 * Dedicated file-backed health sync store isolated from the 32 KiB [DeviceContextSnapshotStore].
 *
 * Layout under [storageDir] (`0700` dirs, `0600` files):
 * - `<deviceKey>/meta.json`
 * - `<deviceKey>/summaries/<YYYY-MM-DD>.json` (default 90-day retention)
 * - `<deviceKey>/details/<YYYY-MM-DD>/<domain>.json` (default 30-day retention)
 */
class HealthSyncStore(
    val storageDir: File,
    internal val clockMs: () -> Long = System::currentTimeMillis,
    val summaryRetentionDays: Int = DEFAULT_SUMMARY_RETENTION_DAYS,
    val detailRetentionDays: Int = DEFAULT_DETAIL_RETENTION_DAYS,
) {
    private val lock = Any()
    private val json = Json {
        ignoreUnknownKeys = true
        encodeDefaults = true
        explicitNulls = false
    }

    sealed interface UpsertOutcome {
        data class Accepted(val response: HealthSyncResponseDto) : UpsertOutcome
        data class Invalid(val status: Int, val error: String) : UpsertOutcome
    }

    sealed interface QueryOutcome<out T> {
        data class Ok<T>(val data: T) : QueryOutcome<T>
        data class Invalid(val status: Int, val error: String) : QueryOutcome<Nothing>
    }

    fun upsert(device: PairedDevice, request: HealthSyncRequestDto): UpsertOutcome {
        if (request.schemaVersion != SCHEMA_VERSION) {
            return UpsertOutcome.Invalid(400, "unsupported_health_schema_version")
        }
        if (request.dailySummaries.size > MAX_SUMMARIES_PER_SYNC) {
            return UpsertOutcome.Invalid(400, "too_many_health_summaries")
        }
        if (request.details.size > MAX_DETAILS_PER_SYNC) {
            return UpsertOutcome.Invalid(400, "too_many_health_details")
        }
        val nowMs = clockMs()
        val defaultCapturedMs = request.capturedAtEpochMs.takeIf { it > 0L } ?: nowMs
        if (request.capturedAtEpochMs < 0L) {
            return UpsertOutcome.Invalid(400, "invalid_captured_at")
        }
        val cleanTimezone = request.timezone?.trim()?.take(64)?.takeIf { it.isNotEmpty() }

        for (summary in request.dailySummaries) {
            if (!isValidIsoDate(summary.date)) {
                return UpsertOutcome.Invalid(400, "invalid_summary_date")
            }
            if ((summary.capturedAtEpochMs ?: defaultCapturedMs) < 0L) {
                return UpsertOutcome.Invalid(400, "invalid_captured_at")
            }
        }
        for (detail in request.details) {
            if (!isValidIsoDate(detail.date)) {
                return UpsertOutcome.Invalid(400, "invalid_detail_date")
            }
            if (detail.domain !in CANONICAL_DETAIL_DOMAINS) {
                return UpsertOutcome.Invalid(400, "invalid_health_domain")
            }
            if ((detail.capturedAtEpochMs ?: defaultCapturedMs) < 0L) {
                return UpsertOutcome.Invalid(400, "invalid_captured_at")
            }
        }

        return synchronized(lock) {
            ensureOwnerOnlyDir(storageDir)
            val devDir = deviceDirectory(device.id)
            ensureOwnerOnlyDir(devDir)
            val summariesDir = File(devDir, "summaries")
            val detailsRoot = File(devDir, "details")
            ensureOwnerOnlyDir(summariesDir)
            ensureOwnerOnlyDir(detailsRoot)

            val today = currentReferenceDate(nowMs, cleanTimezone)
            val summaryCutoff = today.minusDays((summaryRetentionDays - 1).toLong())
            val detailCutoff = today.minusDays((detailRetentionDays - 1).toLong())

            var upsertedSummaries = 0
            var skippedStaleSummaries = 0
            var upsertedDetails = 0
            var skippedStaleDetails = 0

            for (rawSummary in request.dailySummaries) {
                val parsedDate = LocalDate.parse(rawSummary.date)
                if (parsedDate.isBefore(summaryCutoff)) {
                    continue
                }
                val incomingTs = rawSummary.capturedAtEpochMs ?: defaultCapturedMs
                val shardFile = File(summariesDir, "${rawSummary.date}.json")
                val existing = readJsonFile<HealthSyncDailySummaryDto>(shardFile)
                val existingTs = existing?.capturedAtEpochMs ?: -1L
                if (existing != null && incomingTs < existingTs) {
                    skippedStaleSummaries++
                    continue
                }
                val normalized = rawSummary.copy(
                    capturedAtEpochMs = incomingTs,
                    timezone = rawSummary.timezone?.trim()?.take(64)?.takeIf { it.isNotEmpty() } ?: cleanTimezone,
                    deviceId = device.id,
                )
                writeAtomicOwnerOnly(shardFile, json.encodeToString(normalized))
                upsertedSummaries++
            }

            for (rawDetail in request.details) {
                val parsedDate = LocalDate.parse(rawDetail.date)
                if (parsedDate.isBefore(detailCutoff)) {
                    continue
                }
                val incomingTs = rawDetail.capturedAtEpochMs ?: defaultCapturedMs
                val dayDir = File(detailsRoot, rawDetail.date)
                ensureOwnerOnlyDir(dayDir)
                val shardFile = File(dayDir, "${rawDetail.domain}.json")
                val existing = readJsonFile<HealthSyncDetailShardDto>(shardFile)
                val existingTs = existing?.capturedAtEpochMs ?: -1L
                if (existing != null && incomingTs < existingTs) {
                    skippedStaleDetails++
                    continue
                }
                val normalized = rawDetail.copy(
                    capturedAtEpochMs = incomingTs,
                    deviceId = device.id,
                )
                writeAtomicOwnerOnly(shardFile, json.encodeToString(normalized))
                upsertedDetails++
            }

            val meta = HealthSyncDeviceMeta(
                deviceId = device.id,
                deviceName = request.sourceDevice?.deviceName?.trim()?.takeIf { it.isNotEmpty() }?.take(120) ?: device.name,
                platform = device.platform.trim().lowercase().ifEmpty {
                    request.sourceDevice?.platform?.trim()?.lowercase().orEmpty()
                },
                appVersion = request.sourceDevice?.appVersion?.trim()?.take(48).orEmpty(),
                timezone = cleanTimezone,
                lastSyncedAtEpochMs = nowMs,
            )
            writeAtomicOwnerOnly(File(devDir, "meta.json"), json.encodeToString(meta))

            val pruned = pruneDeviceLocked(devDir, summaryCutoff, detailCutoff)

            UpsertOutcome.Accepted(
                HealthSyncResponseDto(
                    ok = true,
                    schemaVersion = SCHEMA_VERSION,
                    deviceId = device.id,
                    upsertedSummaries = upsertedSummaries,
                    upsertedDetails = upsertedDetails,
                    skippedStaleSummaries = skippedStaleSummaries,
                    skippedStaleDetails = skippedStaleDetails,
                    prunedExpiredShards = pruned,
                    serverTimeMs = nowMs,
                )
            )
        }
    }

    fun querySummary(
        pairedDeviceIds: Set<String>,
        days: Int? = null,
        startDate: String? = null,
        endDate: String? = null,
        requestedDeviceId: String? = null,
        includeWorkouts: Boolean = true,
    ): QueryOutcome<HealthSummaryQueryResponseDto> {
        return synchronized(lock) {
            val targetIds = selectDeviceIdsLocked(pairedDeviceIds, requestedDeviceId)
            // A merged query follows the most recently synced source's calendar.
            val metas = targetIds.mapNotNull { id ->
                readJsonFile<HealthSyncDeviceMeta>(File(deviceDirectory(id), "meta.json"))
            }.sortedByDescending { it.lastSyncedAtEpochMs }
            val nowMs = clockMs()
            val today = currentReferenceDate(nowMs, metas.firstOrNull()?.timezone)
            val range = resolveDateRange(
                today = today,
                days = days,
                startDate = startDate,
                endDate = endDate,
                defaultDays = 7,
                maxSpanDays = 365,
            ) ?: return QueryOutcome.Invalid(400, "invalid_date_range")

            val earliestCached = today.minusDays((summaryRetentionDays - 1).toLong())
            val outsideCacheWindow = range.first.isBefore(earliestCached)

            val bestByDate = LinkedHashMap<String, HealthSyncDailySummaryDto>()

            for (devId in targetIds) {
                val devDir = deviceDirectory(devId)
                val summariesDir = File(devDir, "summaries")
                if (!summariesDir.isDirectory) continue

                var cursor = maxOf(range.first, earliestCached)
                while (!cursor.isAfter(range.second)) {
                    val dayStr = cursor.toString()
                    val shard = readJsonFile<HealthSyncDailySummaryDto>(File(summariesDir, "$dayStr.json"))
                    if (shard != null) {
                        val existing = bestByDate[dayStr]
                        val existingTs = existing?.capturedAtEpochMs ?: -1L
                        val shardTs = shard.capturedAtEpochMs ?: 0L
                        if (existing == null || shardTs >= existingTs) {
                            bestByDate[dayStr] = if (includeWorkouts) shard else shard.copy(workouts = null)
                        }
                    }
                    cursor = cursor.plusDays(1)
                }
            }

            QueryOutcome.Ok(
                HealthSummaryQueryResponseDto(
                    ok = true,
                    schemaVersion = SCHEMA_VERSION,
                    range = HealthDateRangeDto(range.first.toString(), range.second.toString()),
                    cacheWindowDays = summaryRetentionDays,
                    outsideCacheWindow = outsideCacheWindow,
                    sourceDevices = metas,
                    days = bestByDate.values.sortedBy { it.date },
                )
            )
        }
    }

    fun queryDetail(
        pairedDeviceIds: Set<String>,
        domain: String,
        date: String? = null,
        startDate: String? = null,
        endDate: String? = null,
        workoutId: String? = null,
        requestedDeviceId: String? = null,
    ): QueryOutcome<HealthDetailQueryResponseDto> {
        val cleanDomain = domain.trim()
        if (cleanDomain !in CANONICAL_DETAIL_DOMAINS) {
            return QueryOutcome.Invalid(400, "invalid_health_domain")
        }
        return synchronized(lock) {
            val targetIds = selectDeviceIdsLocked(pairedDeviceIds, requestedDeviceId)
            // A merged query follows the most recently synced source's calendar.
            val metas = targetIds.mapNotNull { id ->
                readJsonFile<HealthSyncDeviceMeta>(File(deviceDirectory(id), "meta.json"))
            }.sortedByDescending { it.lastSyncedAtEpochMs }
            val nowMs = clockMs()
            val today = currentReferenceDate(nowMs, metas.firstOrNull()?.timezone)
            val effectiveStart = startDate?.trim()?.takeIf { it.isNotEmpty() } ?: date?.trim()?.takeIf { it.isNotEmpty() }
            val effectiveEnd = endDate?.trim()?.takeIf { it.isNotEmpty() } ?: date?.trim()?.takeIf { it.isNotEmpty() }
            val range = resolveDateRange(
                today = today,
                days = if (effectiveStart == null && effectiveEnd == null) 1 else null,
                startDate = effectiveStart,
                endDate = effectiveEnd,
                defaultDays = 1,
                maxSpanDays = 31,
            ) ?: return QueryOutcome.Invalid(400, "invalid_date_range")

            val earliestCached = today.minusDays((detailRetentionDays - 1).toLong())
            val outsideCacheWindow = range.first.isBefore(earliestCached)
            val cleanWorkoutId = workoutId?.trim()?.takeIf { it.isNotEmpty() }

            val items = ArrayList<HealthSyncDetailShardDto>()

            for (devId in targetIds) {
                val devDir = deviceDirectory(devId)
                val detailsRoot = File(devDir, "details")
                if (!detailsRoot.isDirectory) continue

                var cursor = maxOf(range.first, earliestCached)
                while (!cursor.isAfter(range.second)) {
                    val dayStr = cursor.toString()
                    val shardFile = File(File(detailsRoot, dayStr), "$cleanDomain.json")
                    val shard = readJsonFile<HealthSyncDetailShardDto>(shardFile)
                    if (shard != null) {
                        val filtered = if (cleanDomain == "workouts_detail" && cleanWorkoutId != null) {
                            filterWorkoutDetail(shard, cleanWorkoutId)
                        } else {
                            shard
                        }
                        if (filtered != null) items += filtered
                    }
                    cursor = cursor.plusDays(1)
                }
            }

            QueryOutcome.Ok(
                HealthDetailQueryResponseDto(
                    ok = true,
                    schemaVersion = SCHEMA_VERSION,
                    domain = cleanDomain,
                    range = HealthDateRangeDto(range.first.toString(), range.second.toString()),
                    cacheWindowDays = detailRetentionDays,
                    outsideCacheWindow = outsideCacheWindow,
                    sourceDevices = metas,
                    items = items.sortedWith(compareBy({ it.date }, { it.deviceId.orEmpty() })),
                )
            )
        }
    }

    fun deleteDevice(deviceId: String): Boolean = synchronized(lock) {
        val dir = deviceDirectory(deviceId)
        if (!dir.exists()) return false
        dir.deleteRecursively()
    }

    fun purgeExpired(): Int = synchronized(lock) {
        if (!storageDir.isDirectory) return 0
        val nowMs = clockMs()
        var total = 0
        storageDir.listFiles()?.forEach { child ->
            if (child.isDirectory) {
                val meta = readJsonFile<HealthSyncDeviceMeta>(File(child, "meta.json"))
                val today = currentReferenceDate(nowMs, meta?.timezone)
                total += pruneDeviceLocked(child, today.minusDays((summaryRetentionDays - 1).toLong()),
                    today.minusDays((detailRetentionDays - 1).toLong()))
            }
        }
        total
    }

    internal fun deviceDirectory(deviceId: String): File {
        val digest = MessageDigest.getInstance("SHA-256")
            .digest(deviceId.toByteArray(Charsets.UTF_8))
            .take(16)
            .joinToString("") { "%02x".format(it) }
        val dir = File(storageDir, "dev-$digest")
        require(dir.canonicalPath.startsWith(storageDir.canonicalPath)) { "invalid device path" }
        return dir
    }

    private fun selectDeviceIdsLocked(pairedDeviceIds: Set<String>, requestedDeviceId: String?): List<String> {
        val requested = requestedDeviceId?.trim()?.takeIf { it.isNotEmpty() }
        if (requested != null) {
            return if (requested in pairedDeviceIds) listOf(requested) else emptyList()
        }
        return pairedDeviceIds.sorted()
    }

    private fun filterWorkoutDetail(shard: HealthSyncDetailShardDto, workoutId: String): HealthSyncDetailShardDto? {
        val workouts = shard.payload["workouts"] as? JsonArray ?: return null
        val matched = workouts.filter { elem ->
            ((elem as? JsonObject)?.get("id") as? JsonPrimitive)?.contentOrNull == workoutId
        }
        if (matched.isEmpty()) return null
        val filteredPayload = buildJsonObject {
            put("workouts", JsonArray(matched))
        }
        return shard.copy(payload = filteredPayload)
    }

    private fun pruneDeviceLocked(devDir: File, summaryCutoff: LocalDate, detailCutoff: LocalDate): Int {
        var pruned = 0
        val summariesDir = File(devDir, "summaries")
        if (summariesDir.isDirectory) {
            summariesDir.listFiles()?.forEach { f ->
                val dateName = f.name.removeSuffix(".json")
                val parsed = runCatching { LocalDate.parse(dateName) }.getOrNull()
                if (parsed != null && parsed.isBefore(summaryCutoff) && f.delete()) {
                    pruned++
                }
            }
        }
        val detailsRoot = File(devDir, "details")
        if (detailsRoot.isDirectory) {
            detailsRoot.listFiles()?.forEach { dayDir ->
                val parsed = runCatching { LocalDate.parse(dayDir.name) }.getOrNull()
                if (parsed != null && parsed.isBefore(detailCutoff)) {
                    val count = dayDir.listFiles()?.size ?: 0
                    if (dayDir.deleteRecursively()) {
                        pruned += maxOf(count, 1)
                    }
                }
            }
        }
        return pruned
    }

    private inline fun <reified T> readJsonFile(file: File): T? {
        if (!file.isFile) return null
        return runCatching { json.decodeFromString<T>(file.readText()) }.getOrNull()
    }

    private fun writeAtomicOwnerOnly(target: File, content: String) {
        target.parentFile?.let { ensureOwnerOnlyDir(it) }
        val tmp = File(target.parentFile, ".${target.name}.${System.nanoTime()}.tmp")
        tmp.writeText(content)
        EnvelopeCredentialVault.setOwnerOnlyPermissions(tmp)
        Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        EnvelopeCredentialVault.setOwnerOnlyPermissions(target)
    }

    private fun ensureOwnerOnlyDir(dir: File) {
        if (!dir.exists()) {
            dir.mkdirs()
        }
        runCatching {
            Files.setPosixFilePermissions(dir.toPath(), PosixFilePermissions.fromString("rwx------"))
        }
    }

    private fun currentReferenceDate(nowMs: Long, timezone: String?): LocalDate {
        val zone = timezone?.let { runCatching { ZoneId.of(it) }.getOrNull() } ?: ZoneOffset.UTC
        return Instant.ofEpochMilli(nowMs).atZone(zone).toLocalDate()
    }

    private fun resolveDateRange(
        today: LocalDate,
        days: Int?,
        startDate: String?,
        endDate: String?,
        defaultDays: Int,
        maxSpanDays: Int,
    ): Pair<LocalDate, LocalDate>? {
        val parsedStart = startDate?.let { if (isValidIsoDate(it)) LocalDate.parse(it) else return null }
        val parsedEnd = endDate?.let { if (isValidIsoDate(it)) LocalDate.parse(it) else return null }

        val start: LocalDate
        val end: LocalDate
        when {
            parsedStart != null && parsedEnd != null -> {
                start = parsedStart
                end = parsedEnd
            }
            parsedStart != null -> {
                val span = (days ?: defaultDays).coerceIn(1, maxSpanDays)
                start = parsedStart
                val candidateEnd = parsedStart.plusDays((span - 1).toLong())
                end = if (candidateEnd.isAfter(today)) today else candidateEnd
            }
            parsedEnd != null -> {
                val span = (days ?: defaultDays).coerceIn(1, maxSpanDays)
                end = parsedEnd
                start = parsedEnd.minusDays((span - 1).toLong())
            }
            else -> {
                val span = (days ?: defaultDays).coerceIn(1, maxSpanDays)
                end = today
                start = today.minusDays((span - 1).toLong())
            }
        }
        if (start.isAfter(end)) return null
        val spanDays = ChronoUnit.DAYS.between(start, end) + 1
        val clampedEnd = if (spanDays > maxSpanDays) start.plusDays((maxSpanDays - 1).toLong()) else end
        return start to clampedEnd
    }

    private fun isValidIsoDate(raw: String): Boolean {
        if (!ISO_DATE_REGEX.matches(raw)) return false
        return runCatching { LocalDate.parse(raw).toString() == raw }.getOrDefault(false)
    }

    companion object {
        const val SCHEMA_VERSION: Int = 1
        const val DEFAULT_SUMMARY_RETENTION_DAYS: Int = 90
        const val DEFAULT_DETAIL_RETENTION_DAYS: Int = 30
        const val MAX_SYNC_BODY_BYTES: Int = 4 * 1024 * 1024
        const val MAX_SUMMARIES_PER_SYNC: Int = 120
        const val MAX_DETAILS_PER_SYNC: Int = 400

        private val ISO_DATE_REGEX = Regex("""^\d{4}-\d{2}-\d{2}$""")

        val CANONICAL_DETAIL_DOMAINS: Set<String> = setOf(
            "sleep_stages",
            "heart_rate_series",
            "hrv_series",
            "workouts_detail",
            "vitals",
            "body_composition",
            "nutrition",
            "activity_hourly",
        )
    }
}
