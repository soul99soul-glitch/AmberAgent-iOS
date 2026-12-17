package app.amber.cloud.config

import app.amber.cloud.channels.ChannelSecretLoader
import app.amber.cloud.channels.FeishuCalendarClient
import app.amber.cloud.channels.FeishuChannel
import app.amber.cloud.channels.OwnerBindingManager
import app.amber.cloud.channels.RedactingChannelLogger
import app.amber.cloud.channels.SecretValue
import app.amber.cloud.channels.TelegramChannel
import app.amber.cloud.gateway.ApnsConfig
import app.amber.cloud.gateway.ApnsPushSender
import app.amber.cloud.gateway.CompositePushSender
import app.amber.cloud.gateway.FcmConfig
import app.amber.cloud.gateway.FcmPushSender
import app.amber.cloud.gateway.HmsConfig
import app.amber.cloud.gateway.HmsPushSender
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.proactive.GeminiDecisionConfig
import app.amber.cloud.proactive.GeminiDecisionPreFilter
import app.amber.cloud.proactive.HeartbeatConfig
import app.amber.cloud.proactive.InterruptionBudgetConfig
import app.amber.cloud.proactive.ProactiveDecisionPreFilter
import app.amber.cloud.proactive.QuietHoursConfig
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.security.EnvelopeCredentialVault
import app.amber.cloud.security.PlaceholderCredentialException
import app.amber.core.settings.PromptRendererVersion
import app.amber.core.settings.SoulPromptV2Catalog
import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.jsonObject
import java.io.File
import java.time.LocalTime
import java.time.ZoneId

/**
 * Unified configuration snapshot for `amberd` (non-secret values only; all secrets live in [EnvelopeCredentialVault]).
 */
@Serializable
data class CloudDaemonConfig(
    val telegramBaseUrl: String = "https://api.telegram.org",
    val telegramOwnerId: String = "",
    val feishuOpenApiBaseUrl: String = "https://open.feishu.cn",
    val feishuAppId: String = "",
    val feishuWebhookUrl: String = "",
    val feishuOwnerOpenId: String = "",
    val feishuCalDavServerUrl: String = "https://caldav.feishu.cn",
    val feishuCalDavUsername: String = "",
    val proactiveL2Provider: String = "deepseek",
    val proactiveL2Model: String = "deepseek-chat",
    val proactiveL2BaseUrl: String = "https://api.deepseek.com/v1",
    val geminiDecisionsEnabled: Boolean = false,
    val geminiDecisionsModel: String = GeminiDecisionConfig.DEFAULT_MODEL,
    val geminiDecisionsEndpoint: String = GeminiDecisionConfig.DEFAULT_ENDPOINT,
    val quietHoursEnabled: Boolean = true,
    val quietHoursStart: String = "23:00",
    val quietHoursEnd: String = "08:00",
    val dailyMaxPushes: Int = 5,
    val heartbeatIntervalMinutes: Int = HeartbeatConfig.DEFAULT_INTERVAL_MINUTES,
    val heartbeatMaxDigsPerDay: Int = HeartbeatConfig.DEFAULT_MAX_DIGS_PER_DAY,
    val heartbeatMaxTokensPerDay: Int = HeartbeatConfig.DEFAULT_MAX_TOKENS_PER_DAY,
    val heartbeatMaxDeliveriesPerDay: Int = HeartbeatConfig.DEFAULT_MAX_DELIVERIES_PER_DAY,
    val searchSources: String = "bing,duckduckgo",
    val searchMode: String = "fallback",
    val modelProvider: String = "claude",
    val modelId: String = "claude-sonnet-4-5-20250929",
    val modelBaseUrl: String = "",
    val workerApprovals: Boolean = false,
    val apnsKeyId: String = "",
    val apnsTeamId: String = "",
    val apnsTopic: String = "",
    val apnsP8File: String = "",
    val fcmServiceAccountFile: String = "",
    val hmsServiceAccountFile: String = "",
    val hmsProjectId: String = "",
    val hmsCategory: String = HmsConfig.DEFAULT_CATEGORY,
    val timezone: String = DEFAULT_TIMEZONE,
    val promptRendererVersion: PromptRendererVersion = SoulPromptV2Catalog.DEFAULT_PROMPT_RENDERER_VERSION,
) {
    fun resolveZoneId(): ZoneId = parseZoneIdOrDefault(timezone)

    fun toQuietHoursConfig(zoneId: ZoneId = resolveZoneId()): QuietHoursConfig {
        val start = runCatching { LocalTime.parse(quietHoursStart.trim()) }.getOrDefault(LocalTime.of(23, 0))
        val end = runCatching { LocalTime.parse(quietHoursEnd.trim()) }.getOrDefault(LocalTime.of(8, 0))
        return QuietHoursConfig(
            enabled = quietHoursEnabled,
            start = start,
            end = end,
            zoneId = zoneId,
        )
    }

    fun toInterruptionBudgetConfig(zoneId: ZoneId = resolveZoneId()): InterruptionBudgetConfig {
        return InterruptionBudgetConfig(
            dailyMaxPushes = dailyMaxPushes.coerceAtLeast(1),
            zoneId = zoneId,
        )
    }

    fun toHeartbeatConfig(): HeartbeatConfig {
        val interval = heartbeatIntervalMinutes.takeIf {
            it == 0 || it in HeartbeatConfig.MIN_ACTIVE_INTERVAL_MINUTES..HeartbeatConfig.MAX_INTERVAL_MINUTES
        } ?: run { System.err.println("Invalid heartbeat interval, disabled"); 0 }
        val digs = heartbeatMaxDigsPerDay.coerceIn(0, HeartbeatConfig.MAX_DIGS_PER_DAY)
        val tokens = heartbeatMaxTokensPerDay.coerceIn(0, HeartbeatConfig.MAX_TOKENS_PER_DAY)
        val deliveries = heartbeatMaxDeliveriesPerDay.coerceIn(0, HeartbeatConfig.MAX_DELIVERIES_PER_DAY)
        return HeartbeatConfig(
            intervalMinutes = interval,
            maxDigsPerDay = digs,
            maxTokensPerDay = tokens,
            maxDeliveriesPerDay = deliveries,
        )
    }

    companion object {
        const val DEFAULT_TIMEZONE: String = "Asia/Shanghai"
        val DEFAULT_ZONE_ID: ZoneId = ZoneId.of(DEFAULT_TIMEZONE)

        fun parseZoneIdOrDefault(raw: String?): ZoneId {
            val trimmed = raw?.trim().orEmpty()
            if (trimmed.isEmpty()) return DEFAULT_ZONE_ID
            return runCatching { ZoneId.of(trimmed) }.getOrDefault(DEFAULT_ZONE_ID)
        }
    }
}

/**
 * Unified configuration & credential loader for `amberd`.
 *
 * Reads configuration from a single unified config file (`amberd.json` or `.env`/`.properties`)
 * plus environment variables, validates that no placeholder credentials are provided, and persists
 * all secret items into the unified [EnvelopeCredentialVault] (`secrets.enc.json`).
 */
object CloudConfigLoader {

    const val KEY_TELEGRAM_BOT_TOKEN = TelegramChannel.CONFIG_KEY_BOT_TOKEN
    const val ENV_TELEGRAM_BOT_TOKEN = TelegramChannel.ENV_BOT_TOKEN
    const val KEY_TELEGRAM_BASE_URL = "telegram.base_url"
    const val ENV_TELEGRAM_BASE_URL = "AMBER_TELEGRAM_BASE_URL"
    const val KEY_TELEGRAM_OWNER_ID = "telegram.owner_id"
    const val ENV_TELEGRAM_OWNER_ID = "AMBER_TELEGRAM_OWNER_ID"

    const val KEY_FEISHU_APP_ID = FeishuChannel.CONFIG_KEY_APP_ID
    const val ENV_FEISHU_APP_ID = FeishuChannel.ENV_APP_ID
    const val KEY_FEISHU_APP_SECRET = FeishuChannel.CONFIG_KEY_APP_SECRET
    const val ENV_FEISHU_APP_SECRET = FeishuChannel.ENV_APP_SECRET
    const val KEY_FEISHU_ENCRYPT_KEY = FeishuChannel.CONFIG_KEY_ENCRYPT_KEY
    const val ENV_FEISHU_ENCRYPT_KEY = FeishuChannel.ENV_ENCRYPT_KEY
    const val KEY_FEISHU_WEBHOOK_URL = "feishu.webhook_url"
    const val ENV_FEISHU_WEBHOOK_URL = "AMBER_FEISHU_WEBHOOK_URL"
    const val KEY_FEISHU_WEBHOOK_SECRET = FeishuChannel.CONFIG_KEY_WEBHOOK_SECRET
    const val ENV_FEISHU_WEBHOOK_SECRET = FeishuChannel.ENV_WEBHOOK_SECRET
    const val KEY_FEISHU_BASE_URL = "feishu.open_api_base_url"
    const val ENV_FEISHU_BASE_URL = "AMBER_FEISHU_BASE_URL"
    const val KEY_FEISHU_OWNER_OPEN_ID = "feishu.owner_open_id"
    const val ENV_FEISHU_OWNER_OPEN_ID = "AMBER_FEISHU_OWNER_OPEN_ID"

    const val KEY_FEISHU_CALDAV_URL = "feishu.caldav_server_url"
    const val ENV_FEISHU_CALDAV_URL = "AMBER_FEISHU_CALDAV_URL"
    const val KEY_FEISHU_CALDAV_USERNAME = "feishu.caldav_username"
    const val ENV_FEISHU_CALDAV_USERNAME = "AMBER_FEISHU_CALDAV_USERNAME"
    const val KEY_FEISHU_CALDAV_PASSWORD = FeishuCalendarClient.CONFIG_KEY_CALDAV_PASSWORD
    const val ENV_FEISHU_CALDAV_PASSWORD = FeishuCalendarClient.ENV_CALDAV_PASSWORD

    const val KEY_PROACTIVE_L2_PROVIDER = "proactive.l2_provider"
    const val ENV_PROACTIVE_L2_PROVIDER = "AMBER_PROACTIVE_L2_PROVIDER"
    const val KEY_PROACTIVE_L2_MODEL = "proactive.l2_model"
    const val ENV_PROACTIVE_L2_MODEL = "AMBER_PROACTIVE_L2_MODEL"
    const val KEY_PROACTIVE_L2_BASE_URL = "proactive.l2_base_url"
    const val ENV_PROACTIVE_L2_BASE_URL = "AMBER_PROACTIVE_L2_BASE_URL"
    const val KEY_PROACTIVE_L2_API_KEY = "proactive.l2_api_key"
    const val ENV_PROACTIVE_L2_API_KEY = "AMBER_PROACTIVE_L2_API_KEY"

    const val KEY_GEMINI_DECISIONS_ENABLED = "proactive.gemini_decisions_enabled"
    const val ENV_GEMINI_DECISIONS_ENABLED = "AMBER_GEMINI_DECISIONS_ENABLED"
    const val KEY_GEMINI_DECISIONS_MODEL = "proactive.gemini_decisions_model"
    const val ENV_GEMINI_DECISIONS_MODEL = "AMBER_GEMINI_DECISIONS_MODEL"
    const val KEY_GEMINI_DECISIONS_ENDPOINT = "proactive.gemini_decisions_endpoint"
    const val ENV_GEMINI_DECISIONS_ENDPOINT = "AMBER_GEMINI_DECISIONS_ENDPOINT"
    const val KEY_GEMINI_DECISIONS_API_KEY = "proactive.gemini_decisions_api_key"
    const val ENV_GEMINI_DECISIONS_API_KEY = "AMBER_GEMINI_DECISIONS_API_KEY"

    const val KEY_PROACTIVE_QUIET_ENABLED = "proactive.quiet_hours_enabled"
    const val ENV_PROACTIVE_QUIET_ENABLED = "AMBER_PROACTIVE_QUIET_HOURS_ENABLED"
    const val KEY_PROACTIVE_QUIET_START = "proactive.quiet_hours_start"
    const val ENV_PROACTIVE_QUIET_START = "AMBER_PROACTIVE_QUIET_HOURS_START"
    const val KEY_PROACTIVE_QUIET_END = "proactive.quiet_hours_end"
    const val ENV_PROACTIVE_QUIET_END = "AMBER_PROACTIVE_QUIET_HOURS_END"
    const val KEY_PROACTIVE_DAILY_MAX_PUSHES = "proactive.daily_max_pushes"
    const val ENV_PROACTIVE_DAILY_MAX_PUSHES = "AMBER_PROACTIVE_DAILY_MAX_PUSHES"
    const val KEY_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES = "proactive.heartbeat_interval_minutes"
    const val ENV_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES = "AMBER_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES"
    const val KEY_PROACTIVE_HEARTBEAT_MAX_DIGS_PER_DAY = "proactive.heartbeat_max_digs_per_day"
    const val ENV_PROACTIVE_HEARTBEAT_MAX_DIGS_PER_DAY = "AMBER_PROACTIVE_HEARTBEAT_MAX_DIGS_PER_DAY"
    const val KEY_PROACTIVE_HEARTBEAT_MAX_TOKENS_PER_DAY = "proactive.heartbeat_max_tokens_per_day"
    const val ENV_PROACTIVE_HEARTBEAT_MAX_TOKENS_PER_DAY = "AMBER_PROACTIVE_HEARTBEAT_MAX_TOKENS_PER_DAY"
    const val KEY_PROACTIVE_HEARTBEAT_MAX_DELIVERIES_PER_DAY = "proactive.heartbeat_max_deliveries_per_day"
    const val ENV_PROACTIVE_HEARTBEAT_MAX_DELIVERIES_PER_DAY = "AMBER_PROACTIVE_HEARTBEAT_MAX_DELIVERIES_PER_DAY"

    const val KEY_MODEL_PROVIDER = "model.provider"
    const val ENV_MODEL_PROVIDER = "AMBER_MODEL_PROVIDER"
    const val KEY_MODEL_ID = "model.id"
    const val ENV_MODEL_ID = "AMBER_MODEL_ID"
    const val KEY_MODEL_BASE_URL = "model.base_url"
    const val ENV_MODEL_BASE_URL = "AMBER_MODEL_BASE_URL"
    const val KEY_MODEL_API_KEY = "model.api_key"
    const val ENV_MODEL_API_KEY = "AMBER_MODEL_API_KEY"

    const val KEY_APNS_KEY_ID = "push.apns_key_id"
    const val ENV_APNS_KEY_ID = "AMBER_APNS_KEY_ID"
    const val KEY_APNS_TEAM_ID = "push.apns_team_id"
    const val ENV_APNS_TEAM_ID = "AMBER_APNS_TEAM_ID"
    const val KEY_APNS_TOPIC = "push.apns_topic"
    const val ENV_APNS_TOPIC = "AMBER_APNS_TOPIC"
    const val KEY_APNS_P8_FILE = "push.apns_p8_file"
    const val ENV_APNS_P8_FILE = "AMBER_APNS_P8_FILE"
    const val KEY_APNS_P8 = "push.apns_p8"

    const val KEY_FCM_SERVICE_ACCOUNT_FILE = "push.fcm_service_account_file"
    const val ENV_FCM_SERVICE_ACCOUNT_FILE = "AMBER_FCM_SERVICE_ACCOUNT_FILE"
    const val KEY_FCM_SERVICE_ACCOUNT_JSON = "push.fcm_service_account_json"

    const val KEY_HMS_SERVICE_ACCOUNT_FILE = "push.hms_service_account_file"
    const val ENV_HMS_SERVICE_ACCOUNT_FILE = "AMBER_HMS_SERVICE_ACCOUNT_FILE"
    const val KEY_HMS_SERVICE_ACCOUNT_JSON = "push.hms_service_account_json"
    const val KEY_HMS_PROJECT_ID = "push.hms_project_id"
    const val ENV_HMS_PROJECT_ID = "AMBER_HMS_PROJECT_ID"
    const val KEY_HMS_CATEGORY = "push.hms_category"
    const val ENV_HMS_CATEGORY = "AMBER_HMS_CATEGORY"

    const val KEY_TIMEZONE = "timezone"
    const val ENV_TIMEZONE = "AMBER_TIMEZONE"

    private val SECRET_MAPPINGS = listOf(
        KEY_TELEGRAM_BOT_TOKEN to ENV_TELEGRAM_BOT_TOKEN,
        KEY_FEISHU_APP_SECRET to ENV_FEISHU_APP_SECRET,
        KEY_FEISHU_ENCRYPT_KEY to ENV_FEISHU_ENCRYPT_KEY,
        FeishuChannel.CONFIG_KEY_VERIFICATION_TOKEN to FeishuChannel.ENV_VERIFICATION_TOKEN,
        KEY_FEISHU_WEBHOOK_SECRET to ENV_FEISHU_WEBHOOK_SECRET,
        KEY_FEISHU_CALDAV_PASSWORD to ENV_FEISHU_CALDAV_PASSWORD,
        KEY_PROACTIVE_L2_API_KEY to ENV_PROACTIVE_L2_API_KEY,
        KEY_GEMINI_DECISIONS_API_KEY to ENV_GEMINI_DECISIONS_API_KEY,
        KEY_MODEL_API_KEY to ENV_MODEL_API_KEY,
        "search.exa_key" to "AMBER_SEARCH_EXA_KEY",
        "search.brave_key" to "AMBER_SEARCH_BRAVE_KEY",
    )

    private val json = Json { ignoreUnknownKeys = true; isLenient = true }

    /**
     * Loads configuration from [configFile] (optional) + [env], ingests all secrets into [vault],
     * registers secret literals on [logger], and optionally pre-binds owners in [ownerBinding].
     */
    fun loadAndIngest(
        configFile: File? = null,
        env: Map<String, String> = System.getenv(),
        vault: EnvelopeCredentialVault,
        logger: RedactingChannelLogger = RedactingChannelLogger(),
        ownerBinding: OwnerBindingManager? = null,
    ): CloudDaemonConfig {
        val fileMap = parseConfigFile(configFile)

        fun resolveValue(configKey: String, envName: String): String? {
            val fromEnv = env[envName]?.trim()?.takeIf { it.isNotEmpty() }
            if (fromEnv != null) return fromEnv
            val fromFileByKey = fileMap[configKey]?.trim()?.takeIf { it.isNotEmpty() }
            if (fromFileByKey != null) return fromFileByKey
            val fromFileByEnv = fileMap[envName]?.trim()?.takeIf { it.isNotEmpty() }
            return fromFileByEnv
        }

        val managed = CloudConfigurationManager.STATE_KEY in vault.listSecretKeys()
        // 1. Ingest all secret values into unified EnvelopeCredentialVault
        for ((configKey, envName) in SECRET_MAPPINGS) {
            val managedCredential = when (configKey) {
                KEY_PROACTIVE_L2_API_KEY -> CloudConfigurationManager.hasManagedProactiveL2(vault)
                KEY_GEMINI_DECISIONS_API_KEY -> CloudConfigurationManager.hasManagedGeminiDecisions(vault)
                else -> managed && configKey in CloudConfigurationManager.KEY_NAMES.values
            }
            val rawSecret = if (managedCredential) null else resolveValue(configKey, envName)
            if (rawSecret != null) {
                if (CredentialRedactor.isPlaceholderCredential(rawSecret)) {
                    throw PlaceholderCredentialException("配置项 $configKey / $envName 包含脱敏占位符，已拒绝写入凭据库")
                }
                vault.putSecret(configKey, rawSecret)
                logger.registerLiteral(rawSecret)
            } else {
                // If already stored in vault from previous run, register with logger for redaction
                vault.getSecret(configKey)?.let { logger.registerLiteral(it) }
            }
        }

        // 2. Build non-secret config snapshot
        val cfg = CloudDaemonConfig(
            telegramBaseUrl = resolveValue(KEY_TELEGRAM_BASE_URL, ENV_TELEGRAM_BASE_URL) ?: "https://api.telegram.org",
            telegramOwnerId = resolveValue(KEY_TELEGRAM_OWNER_ID, ENV_TELEGRAM_OWNER_ID).orEmpty(),
            feishuOpenApiBaseUrl = resolveValue(KEY_FEISHU_BASE_URL, ENV_FEISHU_BASE_URL) ?: "https://open.feishu.cn",
            feishuAppId = resolveValue(KEY_FEISHU_APP_ID, ENV_FEISHU_APP_ID).orEmpty(),
            feishuWebhookUrl = resolveValue(KEY_FEISHU_WEBHOOK_URL, ENV_FEISHU_WEBHOOK_URL).orEmpty(),
            feishuOwnerOpenId = resolveValue(KEY_FEISHU_OWNER_OPEN_ID, ENV_FEISHU_OWNER_OPEN_ID).orEmpty(),
            feishuCalDavServerUrl = resolveValue(KEY_FEISHU_CALDAV_URL, ENV_FEISHU_CALDAV_URL) ?: "https://caldav.feishu.cn",
            feishuCalDavUsername = resolveValue(KEY_FEISHU_CALDAV_USERNAME, ENV_FEISHU_CALDAV_USERNAME).orEmpty(),
            proactiveL2Provider = resolveValue(KEY_PROACTIVE_L2_PROVIDER, ENV_PROACTIVE_L2_PROVIDER) ?: "deepseek",
            proactiveL2Model = resolveValue(KEY_PROACTIVE_L2_MODEL, ENV_PROACTIVE_L2_MODEL) ?: "deepseek-chat",
            proactiveL2BaseUrl = resolveValue(KEY_PROACTIVE_L2_BASE_URL, ENV_PROACTIVE_L2_BASE_URL) ?: "https://api.deepseek.com/v1",
            geminiDecisionsEnabled = resolveValue(KEY_GEMINI_DECISIONS_ENABLED, ENV_GEMINI_DECISIONS_ENABLED)?.toBooleanStrictOrNull() ?: false,
            geminiDecisionsModel = resolveValue(KEY_GEMINI_DECISIONS_MODEL, ENV_GEMINI_DECISIONS_MODEL) ?: GeminiDecisionConfig.DEFAULT_MODEL,
            geminiDecisionsEndpoint = resolveValue(KEY_GEMINI_DECISIONS_ENDPOINT, ENV_GEMINI_DECISIONS_ENDPOINT) ?: GeminiDecisionConfig.DEFAULT_ENDPOINT,
            quietHoursEnabled = resolveValue(KEY_PROACTIVE_QUIET_ENABLED, ENV_PROACTIVE_QUIET_ENABLED)?.toBooleanStrictOrNull() ?: true,
            quietHoursStart = resolveValue(KEY_PROACTIVE_QUIET_START, ENV_PROACTIVE_QUIET_START) ?: "23:00",
            quietHoursEnd = resolveValue(KEY_PROACTIVE_QUIET_END, ENV_PROACTIVE_QUIET_END) ?: "08:00",
            dailyMaxPushes = resolveValue(KEY_PROACTIVE_DAILY_MAX_PUSHES, ENV_PROACTIVE_DAILY_MAX_PUSHES)?.toIntOrNull() ?: 5,
            heartbeatIntervalMinutes = (env[ENV_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES]
                ?: fileMap[KEY_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES] ?: fileMap[ENV_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES])
                ?.let { raw ->
                    raw.trim().toIntOrNull()?.takeIf { it == 0 || it in HeartbeatConfig.MIN_ACTIVE_INTERVAL_MINUTES..HeartbeatConfig.MAX_INTERVAL_MINUTES }
                        ?: run { System.err.println("Invalid proactive.heartbeat_interval_minutes, disabled"); 0 }
                }
                ?: HeartbeatConfig.DEFAULT_INTERVAL_MINUTES,
            heartbeatMaxDigsPerDay = resolveValue(KEY_PROACTIVE_HEARTBEAT_MAX_DIGS_PER_DAY, ENV_PROACTIVE_HEARTBEAT_MAX_DIGS_PER_DAY)?.toIntOrNull()
                ?: HeartbeatConfig.DEFAULT_MAX_DIGS_PER_DAY,
            heartbeatMaxTokensPerDay = resolveValue(KEY_PROACTIVE_HEARTBEAT_MAX_TOKENS_PER_DAY, ENV_PROACTIVE_HEARTBEAT_MAX_TOKENS_PER_DAY)?.toIntOrNull()
                ?: HeartbeatConfig.DEFAULT_MAX_TOKENS_PER_DAY,
            heartbeatMaxDeliveriesPerDay = resolveValue(KEY_PROACTIVE_HEARTBEAT_MAX_DELIVERIES_PER_DAY, ENV_PROACTIVE_HEARTBEAT_MAX_DELIVERIES_PER_DAY)?.toIntOrNull()
                ?: HeartbeatConfig.DEFAULT_MAX_DELIVERIES_PER_DAY,
            searchSources = resolveValue("search.sources", "AMBER_SEARCH_SOURCES") ?: "bing,duckduckgo",
            searchMode = resolveValue("search.mode", "AMBER_SEARCH_MODE") ?: "fallback",
            modelProvider = resolveValue(KEY_MODEL_PROVIDER, ENV_MODEL_PROVIDER) ?: "claude",
            modelId = resolveValue(KEY_MODEL_ID, ENV_MODEL_ID) ?: "claude-sonnet-4-5-20250929",
            modelBaseUrl = resolveValue(KEY_MODEL_BASE_URL, ENV_MODEL_BASE_URL).orEmpty(),
            workerApprovals = resolveValue("worker.approvals", "AMBER_WORKER_APPROVALS")?.toBooleanStrictOrNull() ?: false,
            apnsKeyId = resolveValue(KEY_APNS_KEY_ID, ENV_APNS_KEY_ID).orEmpty(),
            apnsTeamId = resolveValue(KEY_APNS_TEAM_ID, ENV_APNS_TEAM_ID).orEmpty(),
            apnsTopic = resolveValue(KEY_APNS_TOPIC, ENV_APNS_TOPIC).orEmpty(),
            apnsP8File = resolveValue(KEY_APNS_P8_FILE, ENV_APNS_P8_FILE).orEmpty(),
            fcmServiceAccountFile = resolveValue(KEY_FCM_SERVICE_ACCOUNT_FILE, ENV_FCM_SERVICE_ACCOUNT_FILE).orEmpty(),
            hmsServiceAccountFile = resolveValue(KEY_HMS_SERVICE_ACCOUNT_FILE, ENV_HMS_SERVICE_ACCOUNT_FILE).orEmpty(),
            hmsProjectId = resolveValue(KEY_HMS_PROJECT_ID, ENV_HMS_PROJECT_ID).orEmpty(),
            hmsCategory = resolveValue(KEY_HMS_CATEGORY, ENV_HMS_CATEGORY) ?: HmsConfig.DEFAULT_CATEGORY,
            timezone = CloudDaemonConfig.parseZoneIdOrDefault(resolveValue(KEY_TIMEZONE, ENV_TIMEZONE)).id,
        )
        vault.getSecret(KEY_APNS_P8)?.let { logger.registerLiteral(it) }
        vault.getSecret(KEY_FCM_SERVICE_ACCOUNT_JSON)?.let { logger.registerLiteral(it) }
        vault.getSecret(KEY_HMS_SERVICE_ACCOUNT_JSON)?.let { logger.registerLiteral(it) }

        if (ownerBinding != null) {
            if (cfg.telegramOwnerId.isNotBlank()) {
                ownerBinding.bindOwnerDirectly(TelegramChannel.CHANNEL_ID, cfg.telegramOwnerId)
            }
            if (cfg.feishuOwnerOpenId.isNotBlank()) {
                ownerBinding.bindOwnerDirectly(FeishuChannel.CHANNEL_ID, cfg.feishuOwnerOpenId)
            }
        }

        return cfg
    }

    fun resolveL2ApiKey(
        vault: EnvelopeCredentialVault,
        env: Map<String, String> = System.getenv(),
        logger: RedactingChannelLogger = RedactingChannelLogger(),
    ): SecretValue? {
        val loader = ChannelSecretLoader(vault = vault, envProvider = { env[it] }, logger = logger)
        return loader.resolveOptionalSecret(KEY_PROACTIVE_L2_API_KEY, ENV_PROACTIVE_L2_API_KEY)
    }

    fun createGeminiDecisionPreFilterOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        env: Map<String, String> = System.getenv(),
        httpClient: HttpClient? = null,
    ): ProactiveDecisionPreFilter? {
        val rawKey = env[ENV_GEMINI_DECISIONS_API_KEY]?.trim()?.takeIf { it.isNotEmpty() }
            ?: vault.getSecret(KEY_GEMINI_DECISIONS_API_KEY)?.trim()?.takeIf { it.isNotEmpty() }
        return createGeminiDecisionPreFilterOrNull(config = config, rawKey = rawKey, httpClient = httpClient)
    }

    fun createGeminiDecisionPreFilterOrNull(
        config: CloudDaemonConfig,
        rawKey: String?,
        httpClient: HttpClient? = null,
    ): ProactiveDecisionPreFilter? {
        if (!config.geminiDecisionsEnabled) return null
        val key = rawKey?.trim()?.takeIf { it.isNotEmpty() }
            ?.takeUnless { CredentialRedactor.isPlaceholderCredential(it) }
            ?: return null
        val model = config.geminiDecisionsModel.trim().ifBlank { GeminiDecisionConfig.DEFAULT_MODEL }
        val endpoint = config.geminiDecisionsEndpoint.trim().ifBlank { GeminiDecisionConfig.DEFAULT_ENDPOINT }
        val decisionConfig = runCatching {
            GeminiDecisionConfig(apiKey = key, model = model, endpoint = endpoint)
        }.getOrNull() ?: return null
        return GeminiDecisionPreFilter(config = decisionConfig, httpClient = httpClient)
    }

    fun createTelegramChannelOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        ownerBinding: OwnerBindingManager,
        logger: RedactingChannelLogger,
        httpClient: HttpClient = HttpClient(OkHttp),
        env: Map<String, String> = System.getenv(),
    ): TelegramChannel? {
        val loader = ChannelSecretLoader(vault = vault, envProvider = { env[it] }, logger = logger)
        loader.resolveOptionalSecret(KEY_TELEGRAM_BOT_TOKEN, ENV_TELEGRAM_BOT_TOKEN) ?: return null
        return TelegramChannel(
            baseUrl = config.telegramBaseUrl,
            secretLoader = loader,
            ownerBinding = ownerBinding,
            logger = logger,
            httpClient = httpClient,
        )
    }

    fun createFeishuChannelOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        ownerBinding: OwnerBindingManager,
        logger: RedactingChannelLogger,
        httpClient: HttpClient = HttpClient(OkHttp),
        env: Map<String, String> = System.getenv(),
    ): FeishuChannel? {
        val loader = ChannelSecretLoader(vault = vault, envProvider = { env[it] }, logger = logger)
        val hasSecret = loader.resolveOptionalSecret(KEY_FEISHU_APP_SECRET, ENV_FEISHU_APP_SECRET) != null ||
            loader.resolveOptionalSecret(KEY_FEISHU_WEBHOOK_SECRET, ENV_FEISHU_WEBHOOK_SECRET) != null ||
            config.feishuWebhookUrl.isNotBlank()
        if (!hasSecret) return null
        return FeishuChannel(
            openApiBaseUrl = config.feishuOpenApiBaseUrl,
            appId = config.feishuAppId,
            webhookUrl = config.feishuWebhookUrl,
            secretLoader = loader,
            ownerBinding = ownerBinding,
            logger = logger,
            httpClient = httpClient,
        )
    }

    fun createFeishuCalendarClientOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        logger: RedactingChannelLogger,
        httpClient: HttpClient = HttpClient(OkHttp),
        env: Map<String, String> = System.getenv(),
    ): FeishuCalendarClient? {
        val loader = ChannelSecretLoader(vault = vault, envProvider = { env[it] }, logger = logger)
        loader.resolveOptionalSecret(KEY_FEISHU_CALDAV_PASSWORD, ENV_FEISHU_CALDAV_PASSWORD) ?: return null
        if (config.feishuCalDavUsername.isBlank()) return null
        return FeishuCalendarClient(
            calDavServerUrl = config.feishuCalDavServerUrl,
            calDavUsername = config.feishuCalDavUsername,
            secretLoader = loader,
            logger = logger,
            httpClient = httpClient,
        )
    }

    fun createApnsPushSenderOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        logger: RedactingChannelLogger = RedactingChannelLogger(),
        deviceLookup: (deviceId: String) -> PairedDevice?,
        onInvalidToken: (deviceId: String, pushToken: String, reason: String) -> Unit = { _, _, _ -> },
        httpClient: HttpClient? = null,
        baseUrlOverride: String? = null,
    ): ApnsPushSender? {
        val keyId = config.apnsKeyId.trim()
        val teamId = config.apnsTeamId.trim()
        val topic = config.apnsTopic.trim()
        if (keyId.isEmpty() || teamId.isEmpty() || topic.isEmpty()) return null

        val pemFromFile = config.apnsP8File.trim().takeIf { it.isNotEmpty() }?.let { path ->
            runCatching { File(path).takeIf { it.isFile }?.readText() }.getOrNull()
        }?.trim()?.takeIf { it.isNotEmpty() }

        val pem = pemFromFile
            ?: vault.getSecret(KEY_APNS_P8)?.trim()?.takeIf { it.isNotEmpty() }
            ?: return null

        logger.registerLiteral(pem)
        return try {
            ApnsPushSender(
                config = ApnsConfig(
                    keyId = keyId,
                    teamId = teamId,
                    topic = topic,
                    privateKeyPem = pem,
                ),
                deviceLookup = deviceLookup,
                onInvalidToken = onInvalidToken,
                httpClient = httpClient,
                baseUrlOverride = baseUrlOverride,
            )
        } catch (_: IllegalArgumentException) {
            logger.warn("APNs 配置无效，云端推送已停用；请检查签名密钥与配置。")
            null
        }
    }

    fun createFcmPushSenderOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        gatewayId: String = "",
        logger: RedactingChannelLogger = RedactingChannelLogger(),
        onInvalidToken: (deviceId: String, pushToken: String, reason: String) -> Unit = { _, _, _ -> },
        httpClient: HttpClient? = null,
        baseUrlOverride: String? = null,
    ): FcmPushSender? {
        val rawFromFile = config.fcmServiceAccountFile.trim().takeIf { it.isNotEmpty() }?.let { path ->
            runCatching { File(path).takeIf { it.isFile }?.readText() }.getOrNull()
        }?.trim()?.takeIf { it.isNotEmpty() }
        val rawJson = rawFromFile
            ?: vault.getSecret(KEY_FCM_SERVICE_ACCOUNT_JSON)?.trim()?.takeIf { it.isNotEmpty() }
            ?: return null
        logger.registerLiteral(rawJson)
        return try {
            val fcmConfig = FcmConfig.fromServiceAccountJson(rawJson)
            logger.registerLiteral(fcmConfig.privateKeyPem)
            FcmPushSender(
                config = fcmConfig,
                gatewayId = gatewayId,
                onInvalidToken = onInvalidToken,
                httpClient = httpClient,
                baseUrlOverride = baseUrlOverride,
            )
        } catch (_: IllegalArgumentException) {
            logger.warn("FCM 服务账号配置无效，Android 推送已静默停用；请检查配置。")
            null
        }
    }

    fun createHmsPushSenderOrNull(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        logger: RedactingChannelLogger = RedactingChannelLogger(),
        onInvalidToken: (deviceId: String, pushToken: String, reason: String) -> Unit = { _, _, _ -> },
        httpClient: HttpClient? = null,
        baseUrlOverride: String? = null,
    ): HmsPushSender? {
        val rawFromFile = config.hmsServiceAccountFile.trim().takeIf { it.isNotEmpty() }?.let { path ->
            runCatching { File(path).takeIf { it.isFile }?.readText() }.getOrNull()
        }?.trim()?.takeIf { it.isNotEmpty() }
        val rawJson = rawFromFile
            ?: vault.getSecret(KEY_HMS_SERVICE_ACCOUNT_JSON)?.trim()?.takeIf { it.isNotEmpty() }
            ?: return null
        logger.registerLiteral(rawJson)
        return try {
            val hmsConfig = HmsConfig.fromServiceAccountJson(
                rawJson = rawJson,
                projectIdOverride = config.hmsProjectId.trim().takeIf { it.isNotEmpty() },
                category = config.hmsCategory,
            )
            logger.registerLiteral(hmsConfig.privateKeyPem)
            HmsPushSender(
                config = hmsConfig,
                onInvalidToken = onInvalidToken,
                httpClient = httpClient,
                baseUrlOverride = baseUrlOverride,
            )
        } catch (_: IllegalArgumentException) {
            logger.warn("HMS 服务账号配置无效，鸿蒙推送已静默停用；请检查配置。")
            null
        }
    }

    fun createCompositePushSender(
        config: CloudDaemonConfig,
        vault: EnvelopeCredentialVault,
        gatewayId: String = "",
        logger: RedactingChannelLogger = RedactingChannelLogger(),
        deviceLookup: (deviceId: String) -> PairedDevice?,
        onInvalidToken: (deviceId: String, pushToken: String, reason: String) -> Unit = { _, _, _ -> },
        httpClient: HttpClient? = null,
    ): CompositePushSender {
        val apns = createApnsPushSenderOrNull(
            config = config,
            vault = vault,
            logger = logger,
            deviceLookup = deviceLookup,
            onInvalidToken = onInvalidToken,
            httpClient = httpClient,
        )
        val fcm = createFcmPushSenderOrNull(
            config = config,
            vault = vault,
            gatewayId = gatewayId,
            logger = logger,
            onInvalidToken = onInvalidToken,
            httpClient = httpClient,
        )
        val hms = createHmsPushSenderOrNull(
            config = config,
            vault = vault,
            logger = logger,
            onInvalidToken = onInvalidToken,
            httpClient = httpClient,
        )
        return CompositePushSender(apns = apns, fcm = fcm, hms = hms)
    }

    private fun parseConfigFile(configFile: File?): Map<String, String> {
        if (configFile == null || !configFile.isFile) return emptyMap()
        val raw = configFile.readText().trim()
        if (raw.isEmpty()) return emptyMap()
        if (raw.startsWith("{")) {
            val root = runCatching { json.parseToJsonElement(raw).jsonObject }.getOrElse {
                System.err.println("Invalid daemon configuration, heartbeat disabled")
                return mapOf(KEY_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES to "0")
            }
            val out = LinkedHashMap<String, String>()
            flattenJson("", root, out)
            return out
        }
        val out = LinkedHashMap<String, String>()
        for (line in raw.lines()) {
            val trimmed = line.trim()
            if (trimmed.isEmpty() || trimmed.startsWith("#") || trimmed.startsWith("//")) continue
            val normalized = trimmed.removePrefix("export ").trim()
            val eqIdx = normalized.indexOf('=')
            if (eqIdx <= 0) continue
            val k = normalized.substring(0, eqIdx).trim()
            val v = normalized.substring(eqIdx + 1).trim().removeSurrounding("\"").removeSurrounding("'")
            out[k] = v
        }
        return out
    }

    private fun flattenJson(prefix: String, obj: JsonObject, dest: MutableMap<String, String>) {
        for ((k, v) in obj) {
            val fullKey = if (prefix.isEmpty()) k else "$prefix.$k"
            if (fullKey == KEY_PROACTIVE_HEARTBEAT_INTERVAL_MINUTES && v !is JsonPrimitive) {
                dest[fullKey] = "invalid"
                continue
            }
            when (v) {
                is JsonPrimitive -> dest[fullKey] = v.content
                is JsonObject -> flattenJson(fullKey, v, dest)
                else -> Unit
            }
        }
    }
}
