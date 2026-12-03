package app.amber.cloud.gateway

class PushProviderNotConfiguredException(val provider: String) :
    IllegalStateException("push_provider_not_configured")

/**
 * Multi-platform push router (APNs for iOS/watchOS, FCM v1 for Android, HMS v3 for HarmonyOS).
 *
 * When credentials for a channel are absent:
 * - Normal background pushes silently no-op (returning success) without throwing or logging errors.
 * - Explicit test pushes (`payload.isTest == true`) return [PushProviderNotConfiguredException]
 *   so `/v1/test-push` maps cleanly to HTTP 503 `push_provider_not_configured`.
 */
class CompositePushSender(
    val apns: PushSender? = null,
    val fcm: PushSender? = null,
    val hms: PushSender? = null,
) : PushSender {

    fun hasAnyConfigured(): Boolean = apns != null || fcm != null || hms != null

    fun resolveProvider(payload: PushMessagePayload): String? {
        val explicit = payload.pushProvider?.trim()?.lowercase()?.takeIf { it.isNotEmpty() }
        if (explicit in VALID_PROVIDERS) return explicit
        return providerForPlatform(payload.platform)
    }

    fun isProviderConfigured(provider: String?): Boolean = when (provider?.trim()?.lowercase()) {
        PROVIDER_APNS -> apns != null
        PROVIDER_FCM -> fcm != null
        PROVIDER_HMS -> hms != null
        else -> false
    }

    override suspend fun send(payload: PushMessagePayload): Result<Unit> {
        val provider = resolveProvider(payload)
        val delegate = when (provider) {
            PROVIDER_APNS -> apns
            PROVIDER_FCM -> fcm
            PROVIDER_HMS -> hms
            else -> null
        }
        if (delegate == null) {
            return if (payload.isTest) {
                Result.failure(PushProviderNotConfiguredException(provider ?: "unknown"))
            } else {
                // Missing credentials for a channel must silently skip without failing.
                Result.success(Unit)
            }
        }
        return delegate.send(payload)
    }

    companion object {
        const val PROVIDER_APNS = "apns"
        const val PROVIDER_FCM = "fcm"
        const val PROVIDER_HMS = "hms"
        val VALID_PROVIDERS = setOf(PROVIDER_APNS, PROVIDER_FCM, PROVIDER_HMS)

        fun providerForPlatform(platform: String?): String? = when (platform?.trim()?.lowercase()) {
            "ios", "watchos", "watch" -> PROVIDER_APNS
            "android" -> PROVIDER_FCM
            "harmony" -> PROVIDER_HMS
            else -> null
        }
    }
}
