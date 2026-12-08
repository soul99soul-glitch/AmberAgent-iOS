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
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.longOrNull
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonObject
import java.net.URLEncoder
import java.nio.charset.StandardCharsets
import java.security.KeyFactory
import java.security.Signature
import java.security.interfaces.RSAPrivateKey
import java.security.spec.PKCS8EncodedKeySpec
import java.time.Duration
import java.util.Base64

data class FcmConfig(
    val projectId: String,
    val clientEmail: String,
    val privateKeyPem: String,
    val tokenUri: String = DEFAULT_TOKEN_URI,
) {
    override fun toString(): String =
        "FcmConfig(projectId=$projectId, clientEmail=$clientEmail, tokenUri=$tokenUri, privateKeyPem=<redacted>)"

    companion object {
        const val DEFAULT_TOKEN_URI = "https://oauth2.googleapis.com/token"
        private val json = Json { ignoreUnknownKeys = true }

        fun fromServiceAccountJson(rawJson: String): FcmConfig {
            val root = runCatching { json.parseToJsonElement(rawJson).jsonObject }.getOrNull()
                ?: throw IllegalArgumentException("invalid_fcm_service_account_json")
            val projectId = root["project_id"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val clientEmail = root["client_email"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val privateKeyPem = root["private_key"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            val tokenUri = root["token_uri"]?.jsonPrimitive?.contentOrNull?.trim()
                ?.takeIf { it.isNotEmpty() } ?: DEFAULT_TOKEN_URI
            require(projectId.isNotEmpty() && clientEmail.isNotEmpty() && privateKeyPem.isNotEmpty()) {
                "invalid_fcm_service_account_json"
            }
            return FcmConfig(
                projectId = projectId,
                clientEmail = clientEmail,
                privateKeyPem = privateKeyPem,
                tokenUri = tokenUri,
            )
        }
    }
}

/**
 * Firebase Cloud Messaging HTTP v1 data-only push sender (JVM Ktor OkHttp).
 *
 * - Exchanges an RS256 Service Account JWT at `token_uri` for a 1-hour OAuth2 access token (cached up to 59 min).
 * - Sends data-only messages (`amber_v = "1"`) aligned with Android `ProactivePushMessage`.
 * - Clears invalid device token via [onInvalidToken] when FCM returns `UNREGISTERED`.
 * - Private keys and OAuth tokens are never logged or leaked in exceptions.
 */
class FcmPushSender(
    private val config: FcmConfig,
    private val gatewayId: String = "",
    private val onInvalidToken: (deviceId: String, pushToken: String, reason: String) -> Unit = { _, _, _ -> },
    httpClient: HttpClient? = null,
    private val baseUrlOverride: String? = null,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) : PushSender {

    private val client by lazy { httpClient ?: defaultHttpClient() }
    private val privateKey: RSAPrivateKey
    private val tokenLock = Any()
    private var cachedAccessToken: String? = null
    private var cachedAccessTokenExpiresAtMs: Long = Long.MIN_VALUE

    init {
        require(config.projectId.isNotBlank()) { "fcm_project_id_blank" }
        require(config.clientEmail.isNotBlank()) { "fcm_client_email_blank" }
        require(config.tokenUri.isNotBlank()) { "fcm_token_uri_blank" }
        privateKey = parseRsaPrivateKey(config.privateKeyPem)
    }

    override suspend fun send(payload: PushMessagePayload): Result<Unit> {
        val token = payload.pushToken.trim()
        if (token.isEmpty()) {
            return Result.failure(IllegalArgumentException("missing_push_token"))
        }
        val bodyJson = buildFcmPayloadJson(payload, token)
        val firstAccessToken = getOrFetchAccessToken(forceRefresh = false)
            .getOrElse { return Result.failure(it) }
        val firstAttempt = sendOnce(firstAccessToken, bodyJson)
        if (firstAttempt.isSuccess) return Result.success(Unit)

        val err = firstAttempt.exceptionOrNull() as? FcmHttpRejectedException
        if (err != null && err.status == 401) {
            synchronized(tokenLock) {
                if (cachedAccessToken == firstAccessToken) {
                    cachedAccessToken = null
                    cachedAccessTokenExpiresAtMs = Long.MIN_VALUE
                }
            }
            val refreshed = getOrFetchAccessToken(forceRefresh = true)
                .getOrElse { return Result.failure(it) }
            val retryAttempt = sendOnce(refreshed, bodyJson)
            return handleFinalResult(payload, token, retryAttempt)
        }
        return handleFinalResult(payload, token, firstAttempt)
    }

    private fun handleFinalResult(
        payload: PushMessagePayload,
        token: String,
        attempt: Result<Unit>,
    ): Result<Unit> {
        if (attempt.isSuccess) return Result.success(Unit)
        val err = attempt.exceptionOrNull()
        if (err is FcmHttpRejectedException) {
            if (err.errorCode == "UNREGISTERED") {
                runCatching { onInvalidToken(payload.deviceId, token, "UNREGISTERED") }
            }
            return Result.failure(IllegalStateException("fcm_rejected:${err.status}:${err.errorCode.ifBlank { "unknown" }}"))
        }
        return attempt
    }

    private suspend fun sendOnce(accessToken: String, bodyJson: String): Result<Unit> {
        val baseUrl = baseUrlOverride?.trim()?.trimEnd('/')?.takeIf { it.isNotEmpty() } ?: DEFAULT_BASE_URL
        return try {
            withTimeoutOrNull(REQUEST_TIMEOUT_MS) {
                val response = client.post("$baseUrl/v1/projects/${config.projectId}/messages:send") {
                    contentType(ContentType.Application.Json)
                    header("Authorization", "Bearer $accessToken")
                    setBody(bodyJson)
                }
                val code = response.status.value
                if (code in 200..299) {
                    Result.success(Unit)
                } else {
                    val errorCode = parseFcmErrorCode(response.bodyAsText())
                    Result.failure(FcmHttpRejectedException(code, errorCode))
                }
            } ?: Result.failure(IllegalStateException("fcm_transport_timeout"))
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            Result.failure(IllegalStateException("fcm_transport_failed"))
        }
    }

    internal suspend fun getOrFetchAccessToken(forceRefresh: Boolean = false): Result<String> {
        val nowMs = clockMs()
        if (!forceRefresh) {
            synchronized(tokenLock) {
                val cached = cachedAccessToken
                if (cached != null && nowMs < cachedAccessTokenExpiresAtMs) {
                    return Result.success(cached)
                }
            }
        }
        val assertion = try {
            signServiceAccountJwt(nowMs / 1000L)
        } catch (_: Exception) {
            return Result.failure(IllegalStateException("fcm_jwt_sign_failed"))
        }
        val formBody = "grant_type=${URLEncoder.encode(JWT_BEARER_GRANT_TYPE, StandardCharsets.UTF_8)}" +
            "&assertion=${URLEncoder.encode(assertion, StandardCharsets.UTF_8)}"
        return try {
            withTimeoutOrNull(REQUEST_TIMEOUT_MS) {
                val response = client.post(config.tokenUri) {
                    contentType(ContentType.Application.FormUrlEncoded)
                    setBody(formBody)
                }
                val code = response.status.value
                val body = response.bodyAsText()
                if (code !in 200..299) {
                    return@withTimeoutOrNull Result.failure(IllegalStateException("fcm_oauth_rejected:$code"))
                }
                val parsed = runCatching { compactJson.parseToJsonElement(body).jsonObject }.getOrNull()
                    ?: return@withTimeoutOrNull Result.failure(IllegalStateException("fcm_oauth_invalid_response"))
                val accessToken = parsed["access_token"]?.jsonPrimitive?.contentOrNull?.trim()
                    ?.takeIf { it.isNotEmpty() }
                    ?: return@withTimeoutOrNull Result.failure(IllegalStateException("fcm_oauth_missing_token"))
                val expiresInSec = (parsed["expires_in"]?.jsonPrimitive?.longOrNull ?: 3600L).coerceAtLeast(120L)
                val cacheTtlMs = minOf((expiresInSec - 60L) * 1_000L, MAX_TOKEN_CACHE_TTL_MS)
                synchronized(tokenLock) {
                    cachedAccessToken = accessToken
                    cachedAccessTokenExpiresAtMs = clockMs() + cacheTtlMs
                }
                Result.success(accessToken)
            } ?: Result.failure(IllegalStateException("fcm_oauth_timeout"))
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Exception) {
            Result.failure(IllegalStateException("fcm_oauth_failed"))
        }
    }

    internal fun signServiceAccountJwt(issuedAtEpochSec: Long): String {
        val headerJson = compactJson.encodeToString(
            JsonObject.serializer(),
            buildJsonObject {
                put("alg", "RS256")
                put("typ", "JWT")
            },
        )
        val claimsJson = compactJson.encodeToString(
            JsonObject.serializer(),
            buildJsonObject {
                put("iss", config.clientEmail)
                put("scope", FCM_SCOPE)
                put("aud", config.tokenUri)
                put("iat", issuedAtEpochSec)
                put("exp", issuedAtEpochSec + 3600L)
            },
        )
        val signingInput = "${base64Url(headerJson.toByteArray(StandardCharsets.UTF_8))}.${base64Url(claimsJson.toByteArray(StandardCharsets.UTF_8))}"
        val signer = Signature.getInstance("SHA256withRSA")
        signer.initSign(privateKey)
        signer.update(signingInput.toByteArray(StandardCharsets.US_ASCII))
        val sig = signer.sign()
        return "$signingInput.${base64Url(sig)}"
    }

    internal fun buildFcmPayloadJson(payload: PushMessagePayload, token: String): String {
        val interruptionLevel = payload.interruptionLevel?.trim()?.lowercase()
            ?.takeIf { it in VALID_INTERRUPTION_LEVELS }
            ?: if (payload.silent) "passive" else "active"
        val resolvedGatewayId = payload.gatewayId?.takeIf { it.isNotBlank() } ?: gatewayId
        val tag = payload.tag?.takeIf { it.isNotBlank() }
            ?: payload.signalId?.takeIf { it.isNotBlank() }
            ?: payload.approvalId?.takeIf { it.isNotBlank() }
            ?: payload.handoffId?.takeIf { it.isNotBlank() }
            ?: payload.relayId?.takeIf { it.isNotBlank() }
            ?: payload.workItemId?.takeIf { it.isNotBlank() }
            ?: payload.type

        val root = buildJsonObject {
            putJsonObject("message") {
                put("token", token)
                putJsonObject("android") {
                    put("priority", "HIGH")
                }
                putJsonObject("data") {
                    put("amber_v", "1")
                    put("type", payload.type.ifBlank { "generic" })
                    put("title", payload.title)
                    put("body", payload.body)
                    if (resolvedGatewayId.isNotBlank()) put("gateway_id", resolvedGatewayId)
                    put("device_id", payload.deviceId)
                    payload.deepLink?.takeIf { it.isNotBlank() }?.let { put("deep_link", it) }
                    put("interruption_level", interruptionLevel)
                    put("tag", tag)
                    payload.approvalId?.takeIf { it.isNotBlank() }?.let { put("approval_id", it) }
                    payload.handoffId?.takeIf { it.isNotBlank() }?.let { put("handoff_id", it) }
                    payload.handoffKind?.takeIf { it.isNotBlank() }?.let { put("handoff_kind", it) }
                    payload.roundtripId?.takeIf { it.isNotBlank() }?.let { put("roundtrip_id", it) }
                    payload.relayId?.takeIf { it.isNotBlank() }?.let { put("relay_id", it) }
                    payload.conversationId?.takeIf { it.isNotBlank() }?.let { put("conversation_id", it) }
                    payload.workItemId?.takeIf { it.isNotBlank() }?.let { put("work_item_id", it) }
                    payload.signalId?.takeIf { it.isNotBlank() }?.let { put("signal_id", it) }
                    payload.toolName?.takeIf { it.isNotBlank() }?.let { put("tool", it) }
                    payload.toolCallId?.takeIf { it.isNotBlank() }?.let { put("call_id", it) }
                    put("high_risk", payload.highRisk.toString())
                }
            }
        }
        return compactJson.encodeToString(JsonObject.serializer(), root)
    }

    private class FcmHttpRejectedException(val status: Int, val errorCode: String) :
        RuntimeException("fcm_rejected:$status:$errorCode")

    companion object {
        const val DEFAULT_BASE_URL = "https://fcm.googleapis.com"
        const val FCM_SCOPE = "https://www.googleapis.com/auth/firebase.messaging"
        const val MAX_TOKEN_CACHE_TTL_MS = 59 * 60_000L
        const val REQUEST_TIMEOUT_MS = 8_000L

        private const val JWT_BEARER_GRANT_TYPE = "urn:ietf:params:oauth:grant-type:jwt-bearer"
        private val VALID_INTERRUPTION_LEVELS = setOf("passive", "active", "time-sensitive")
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

        internal fun parseRsaPrivateKey(pem: String): RSAPrivateKey {
            val normalized = pem
                .replace("\\n", "\n")
                .replace("-----BEGIN PRIVATE KEY-----", "")
                .replace("-----END PRIVATE KEY-----", "")
                .replace(Regex("\\s+"), "")
            require(normalized.isNotEmpty()) { "invalid_rsa_private_key" }
            return try {
                val der = Base64.getDecoder().decode(normalized)
                val key = KeyFactory.getInstance("RSA").generatePrivate(PKCS8EncodedKeySpec(der))
                require(key is RSAPrivateKey)
                key
            } catch (_: Exception) {
                throw IllegalArgumentException("invalid_rsa_private_key")
            }
        }

        private fun parseFcmErrorCode(body: String): String {
            if (body.isBlank()) return ""
            return runCatching {
                val error = compactJson.parseToJsonElement(body).jsonObject["error"]?.jsonObject ?: return ""
                val details = error["details"] as? JsonArray
                val detailCode = details?.firstNotNullOfOrNull { el ->
                    (el as? JsonObject)?.get("errorCode")?.jsonPrimitive?.contentOrNull?.trim()?.takeIf { it.isNotEmpty() }
                }
                detailCode ?: error["status"]?.jsonPrimitive?.contentOrNull?.trim().orEmpty()
            }.getOrDefault("")
        }

        private fun base64Url(bytes: ByteArray): String =
            Base64.getUrlEncoder().withoutPadding().encodeToString(bytes)
    }
}
