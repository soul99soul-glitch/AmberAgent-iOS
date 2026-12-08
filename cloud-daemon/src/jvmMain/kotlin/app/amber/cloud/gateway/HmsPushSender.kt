package app.amber.cloud.gateway

import io.ktor.client.HttpClient
import io.ktor.client.engine.okhttp.OkHttp
import io.ktor.client.request.header
import io.ktor.client.request.post
import io.ktor.client.request.setBody
import io.ktor.client.statement.bodyAsText
import io.ktor.http.ContentType
import io.ktor.http.contentType
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject
import java.nio.charset.StandardCharsets
import java.security.MessageDigest
import java.security.Signature
import java.security.interfaces.RSAPrivateKey
import java.security.spec.MGF1ParameterSpec
import java.security.spec.PSSParameterSpec
import java.time.Duration
import java.util.Base64

data class HmsConfig(
    val projectId: String,
    val keyId: String,
    val subAccount: String,
    val privateKeyPem: String,
    val category: String = DEFAULT_CATEGORY,
) {
    override fun toString(): String =
        "HmsConfig(projectId=$projectId, keyId=$keyId, subAccount=$subAccount, category=$category, privateKeyPem=<redacted>)"

    companion object {
        const val DEFAULT_CATEGORY = "MARKETING"
        private val json = Json { ignoreUnknownKeys = true }

        fun fromServiceAccountJson(
            rawJson: String,
            projectIdOverride: String? = null,
            category: String = DEFAULT_CATEGORY,
        ): HmsConfig {
            val root = runCatching { json.parseToJsonElement(rawJson).jsonObject }.getOrNull()
                ?: throw IllegalArgumentException("invalid_hms_service_account_json")
            val keyId = root["key_id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val subAccount = root["sub_account"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val privateKeyPem = root["private_key"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val projectId = projectIdOverride?.trim()?.takeIf { it.isNotEmpty() }
                ?: root["project_id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            require(projectId.isNotEmpty() && keyId.isNotEmpty() && subAccount.isNotEmpty() && privateKeyPem.isNotEmpty()) {
                "invalid_hms_service_account_json"
            }
            return HmsConfig(
                projectId = projectId,
                keyId = keyId,
                subAccount = subAccount,
                privateKeyPem = privateKeyPem,
                category = category.trim().ifEmpty { DEFAULT_CATEGORY },
            )
        }
    }
}

/**
 * HarmonyOS Push Kit REST v3 sender (JVM Ktor OkHttp).
 *
 * - Authenticates with AGC Service Account PS256 JWT directly as Bearer token (cached 50 min).
 * - Sends `push-type: 0` notifications with `foregroundShow: false` and structured `clickAction.data`.
 * - Clears invalid device token via [onInvalidToken] when HMS returns code `80300007`.
 */
class HmsPushSender(
    private val config: HmsConfig,
    private val onInvalidToken: (deviceId: String, pushToken: String, reason: String) -> Unit = { _, _, _ -> },
    httpClient: HttpClient? = null,
    private val baseUrlOverride: String? = null,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) : PushSender {

    private val client by lazy { httpClient ?: defaultHttpClient() }
    private val privateKey: RSAPrivateKey
    private val tokenLock = Any()
    private var cachedJwt: String? = null
    private var cachedAtMs: Long = Long.MIN_VALUE

    init {
        require(config.projectId.isNotBlank()) { "hms_project_id_blank" }
        require(config.keyId.isNotBlank()) { "hms_key_id_blank" }
        require(config.subAccount.isNotBlank()) { "hms_sub_account_blank" }
        privateKey = FcmPushSender.parseRsaPrivateKey(config.privateKeyPem)
    }

    override suspend fun send(payload: PushMessagePayload): Result<Unit> {
        val token = payload.pushToken.trim()
        if (token.isEmpty()) {
            return Result.failure(IllegalArgumentException("missing_push_token"))
        }
        val jwt = try {
            getOrSignJwt(clockMs())
        } catch (_: Exception) {
            return Result.failure(IllegalStateException("hms_jwt_sign_failed"))
        }
        val bodyJson = buildHmsPayloadJson(payload, token)
        val baseUrl = baseUrlOverride?.trim()?.trimEnd('/')?.takeIf { it.isNotEmpty() } ?: DEFAULT_BASE_URL

        return try {
            withTimeoutOrNull(REQUEST_TIMEOUT_MS) {
                val response = client.post("$baseUrl/v3/${config.projectId}/messages:send") {
                    contentType(ContentType.Application.Json)
                    header("Authorization", "Bearer $jwt")
                    header("push-type", "0")
                    setBody(bodyJson)
                }
                val httpStatus = response.status.value
                val body = response.bodyAsText()
                val parsed = runCatching { compactJson.parseToJsonElement(body).jsonObject }.getOrNull()
                val hmsCode = parsed?.get("code")?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
                if (httpStatus in 200..299 && hmsCode == CODE_SUCCESS) {
                    return@withTimeoutOrNull Result.success(Unit)
                }
                if (hmsCode == CODE_ALL_TOKENS_INVALID) {
                    runCatching { onInvalidToken(payload.deviceId, token, CODE_ALL_TOKENS_INVALID) }
                }
                Result.failure(IllegalStateException("hms_rejected:$httpStatus:${hmsCode.ifBlank { "unknown" }}"))
            } ?: Result.failure(IllegalStateException("hms_transport_timeout"))
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            Result.failure(IllegalStateException("hms_transport_failed"))
        }
    }

    internal fun getOrSignJwt(nowMs: Long = clockMs(), forceRefresh: Boolean = false): String = synchronized(tokenLock) {
        val current = cachedJwt
        if (!forceRefresh && current != null && nowMs >= cachedAtMs && (nowMs - cachedAtMs) < TOKEN_CACHE_TTL_MS) {
            return@synchronized current
        }
        val signed = signPs256Jwt(nowMs / 1000L)
        cachedJwt = signed
        cachedAtMs = nowMs
        signed
    }

    private fun signPs256Jwt(issuedAtEpochSec: Long): String {
        val headerJson = compactJson.encodeToString(
            JsonObject.serializer(),
            buildJsonObject {
                put("alg", "PS256")
                put("typ", "JWT")
                put("kid", config.keyId)
            },
        )
        val claimsJson = compactJson.encodeToString(
            JsonObject.serializer(),
            buildJsonObject {
                put("iss", config.subAccount)
                put("aud", JWT_AUDIENCE)
                put("iat", issuedAtEpochSec)
                put("exp", issuedAtEpochSec + 3600L)
            },
        )
        val signingInput = "${base64Url(headerJson.toByteArray(StandardCharsets.UTF_8))}.${base64Url(claimsJson.toByteArray(StandardCharsets.UTF_8))}"
        val signer = Signature.getInstance("RSASSA-PSS")
        signer.setParameter(PSSParameterSpec("SHA-256", "MGF1", MGF1ParameterSpec.SHA256, 32, 1))
        signer.initSign(privateKey)
        signer.update(signingInput.toByteArray(StandardCharsets.US_ASCII))
        val sig = signer.sign()
        return "$signingInput.${base64Url(sig)}"
    }

    internal fun buildHmsPayloadJson(payload: PushMessagePayload, token: String): String {
        val tagKey = payload.tag?.takeIf { it.isNotBlank() }
            ?: payload.signalId?.takeIf { it.isNotBlank() }
            ?: payload.approvalId?.takeIf { it.isNotBlank() }
            ?: payload.handoffId?.takeIf { it.isNotBlank() }
            ?: payload.relayId?.takeIf { it.isNotBlank() }
            ?: payload.workItemId?.takeIf { it.isNotBlank() }
            ?: "${payload.type}:${payload.deviceId}"
        val clickDataObj = buildJsonObject {
            payload.deepLink?.takeIf { it.isNotBlank() }?.let { put("deepLink", it) }
            put("type", payload.type.ifBlank { "generic" })
            payload.approvalId?.takeIf { it.isNotBlank() }?.let { put("approvalId", it) }
            payload.handoffId?.takeIf { it.isNotBlank() }?.let { put("handoffId", it) }
            payload.handoffKind?.takeIf { it.isNotBlank() }?.let { put("handoffKind", it) }
            payload.roundtripId?.takeIf { it.isNotBlank() }?.let { put("roundtripId", it) }
            payload.relayId?.takeIf { it.isNotBlank() }?.let { put("relayId", it) }
            payload.conversationId?.takeIf { it.isNotBlank() }?.let { put("conversationId", it) }
            payload.workItemId?.takeIf { it.isNotBlank() }?.let { put("workItemId", it) }
            payload.signalId?.takeIf { it.isNotBlank() }?.let { put("signalId", it) }
            if (payload.highRisk) put("highRisk", true)
        }
        val clickDataJson = compactJson.encodeToString(JsonObject.serializer(), clickDataObj)

        val root = buildJsonObject {
            putJsonObject("payload") {
                putJsonObject("notification") {
                    put("category", config.category)
                    put("title", payload.title)
                    put("body", payload.body)
                    put("notifyId", computeNotifyId(tagKey))
                    put("foregroundShow", false)
                    putJsonObject("clickAction") {
                        put("actionType", 0)
                        put("data", clickDataJson)
                    }
                }
            }
            putJsonObject("target") {
                putJsonArray("token") {
                    add(kotlinx.serialization.json.JsonPrimitive(token))
                }
            }
            if (payload.isTest) {
                putJsonObject("pushOptions") {
                    put("testMessage", true)
                }
            }
        }
        return compactJson.encodeToString(JsonObject.serializer(), root)
    }

    companion object {
        const val DEFAULT_BASE_URL = "https://push-api.cloud.huawei.com"
        const val JWT_AUDIENCE = "https://oauth-login.cloud.huawei.com/oauth2/v3/token"
        const val CODE_SUCCESS = "80000000"
        const val CODE_ALL_TOKENS_INVALID = "80300007"
        const val TOKEN_CACHE_TTL_MS = 50 * 60_000L
        const val REQUEST_TIMEOUT_MS = 8_000L

        private val compactJson = Json { ignoreUnknownKeys = true; encodeDefaults = true }

        fun defaultHttpClient(): HttpClient = HttpClient(OkHttp) {
            engine {
                config {
                    connectTimeout(Duration.ofMillis(REQUEST_TIMEOUT_MS))
                    readTimeout(Duration.ofMillis(REQUEST_TIMEOUT_MS))
                    writeTimeout(Duration.ofMillis(REQUEST_TIMEOUT_MS))
                    callTimeout(Duration.ofMillis(REQUEST_TIMEOUT_MS))
                }
            }
        }

        internal fun computeNotifyId(key: String): Int {
            val digest = MessageDigest.getInstance("SHA-256").digest(key.toByteArray(StandardCharsets.UTF_8))
            val raw = ((digest[0].toInt() and 0xFF) shl 24) or
                ((digest[1].toInt() and 0xFF) shl 16) or
                ((digest[2].toInt() and 0xFF) shl 8) or
                (digest[3].toInt() and 0xFF)
            return (raw and 0x7FFF_FFFF).let { if (it == 0) 1 else it }
        }

        private fun base64Url(bytes: ByteArray): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }
}
