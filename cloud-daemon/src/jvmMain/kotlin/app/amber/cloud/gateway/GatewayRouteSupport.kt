package app.amber.cloud.gateway

import app.amber.cloud.config.CloudConfigurationManager
import app.amber.cloud.config.ConfigurationApiException
import app.amber.cloud.proactive.readBoundedBody
import app.amber.cloud.security.CredentialRedactor
import io.ktor.http.ContentType
import io.ktor.http.HttpHeaders
import io.ktor.http.HttpStatusCode
import io.ktor.server.application.ApplicationCall
import io.ktor.server.request.header
import io.ktor.server.request.receiveChannel
import io.ktor.server.response.respondText
import kotlinx.coroutines.CancellationException
import kotlinx.serialization.SerializationStrategy
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put

internal val gatewayJson: Json = Json {
    ignoreUnknownKeys = true
    encodeDefaults = true
    explicitNulls = false
}

internal suspend fun ApplicationCall.respondGatewayJson(
    payload: String,
    status: HttpStatusCode = HttpStatusCode.OK,
) = respondText(payload, ContentType.Application.Json, status)

internal suspend fun <T> ApplicationCall.respondGatewayJson(
    serializer: SerializationStrategy<T>,
    value: T,
    status: HttpStatusCode = HttpStatusCode.OK,
) = respondGatewayJson(gatewayJson.encodeToString(serializer, value), status)

internal suspend fun ApplicationCall.respondGatewayError(
    code: Int,
    error: String,
    redact: Boolean = false,
) = respondGatewayJson(
    gatewayJson.encodeToString(buildJsonObject { put("error", if (redact) CredentialRedactor.redact(error) else error) }),
    HttpStatusCode.fromValue(code),
)

internal suspend fun ApplicationCall.authenticateGatewayDevice(
    state: CloudGatewayState,
    requireManagement: Boolean = false,
    corruptedMessage: String? = null,
    redactError: Boolean = false,
    recordFeatures: Boolean = false,
): PairedDevice? {
    val token = request.header(HttpHeaders.Authorization)
        ?.takeIf { it.startsWith("Bearer ", ignoreCase = true) }
        ?.substringAfter(' ')
        ?.trim()
    return when (val auth = state.authenticateBearer(token, if (recordFeatures) advertisedFeatures() else null)) {
        is CloudGatewayState.AuthResult.Authenticated -> {
            if (!requireManagement) return auth.device
            try {
                CloudConfigurationManager.requireManagementDevice(auth.device)
                auth.device
            } catch (e: ConfigurationApiException) {
                respondGatewayError(e.status, e.code, redact = redactError)
                null
            }
        }
        is CloudGatewayState.AuthResult.Unauthorized -> {
            respondGatewayError(401, "unauthorized", redact = redactError)
            null
        }
        is CloudGatewayState.AuthResult.CorruptedStore -> {
            respondGatewayError(500, corruptedMessage ?: auth.error, redact = redactError)
            null
        }
    }
}

// A Kotlin String length counts UTF-16 code units, each requiring at most three UTF-8 bytes.
internal const val MAX_SOUL_AND_TASK_BODY_CHARS = 100_000

internal suspend fun ApplicationCall.readBoundedGatewayUtf8(
    maxBytes: Int,
    invalidError: String,
    tooLargeError: String,
    tooLargeCode: Int = 413,
    throwOnInvalidSequence: Boolean = true,
): String? {
    val bytes = try {
        receiveChannel().readBoundedBody(maxBytes)
    } catch (e: CancellationException) {
        throw e
    } catch (_: Exception) {
        respondGatewayError(400, invalidError)
        return null
    } ?: run {
        respondGatewayError(tooLargeCode, tooLargeError)
        return null
    }
    return try {
        bytes.decodeToString(throwOnInvalidSequence = throwOnInvalidSequence)
    } catch (_: Exception) {
        respondGatewayError(400, invalidError)
        null
    }
}

internal suspend fun ApplicationCall.parseNonNegativeLongQuery(
    name: String,
    invalidError: String = "invalid_$name",
    blankAsDefault: Boolean = true,
): Long? {
    val raw = request.queryParameters[name]
    if (raw == null || (blankAsDefault && raw.isBlank())) return 0L
    return raw.toLongOrNull()?.takeIf { it >= 0L } ?: run {
        respondGatewayError(400, invalidError)
        null
    }
}
