package app.amber.cloud.soul

import app.amber.core.settings.PromptRendererVersion
import app.amber.core.settings.SoulPromptV2Catalog

/**
 * Cloud-daemon facade over the shared KMP [SoulPromptV2Catalog] single source of truth
 * (`prompts/soul/v2/`, revision `2026-12-11.1`).
 *
 * Phase 1 enables [PromptRendererVersion.V2] by default while preserving explicit
 * read-only rollback to [PromptRendererVersion.V1] without modifying `/v2/soul` DTOs
 * or storage schemas.
 */
object CloudSoulPromptV2 {
    const val MANIFEST_VERSION: String = SoulPromptV2Catalog.MANIFEST_VERSION
    const val MANIFEST_REVISION: String = SoulPromptV2Catalog.MANIFEST_REVISION
    const val HOST_CORE_DISCIPLINE: String = SoulPromptV2Catalog.HOST_CORE_DISCIPLINE
    const val DEFAULT_PERSONA_SOUL: String = SoulPromptV2Catalog.DEFAULT_PERSONA_SOUL
    const val OPERATING_GUIDE: String = SoulPromptV2Catalog.OPERATING_GUIDE
    const val DELEGATION_MODULE: String = SoulPromptV2Catalog.DELEGATION_MODULE
    const val VOICE_BOUNDARY_MODULE: String = SoulPromptV2Catalog.VOICE_BOUNDARY_MODULE

    val CATALOG_FILES: Map<String, String> = SoulPromptV2Catalog.CATALOG_FILES
    val DEFAULT_PROMPT_RENDERER_VERSION: PromptRendererVersion
        get() = SoulPromptV2Catalog.DEFAULT_PROMPT_RENDERER_VERSION

    fun isFrozenFactoryDefaultSoul(value: String): Boolean =
        SoulPromptV2Catalog.isFrozenFactoryDefaultSoul(value)

    fun isFactoryDefaultOrBlankSoul(value: String): Boolean =
        SoulPromptV2Catalog.isFactoryDefaultOrBlankSoul(value)

    fun resolveReadOnlyCustomSoul(
        storeSoul: String,
        legacySoul: String,
        explicitlyResetToDefault: Boolean = false,
    ): String = SoulPromptV2Catalog.resolveReadOnlyCustomSoul(
        storeSoul = storeSoul,
        legacySoul = legacySoul,
        explicitlyResetToDefault = explicitlyResetToDefault,
    )

    fun renderDefaultPersonaSoulV2(
        displayName: String = CloudSoulStore.DEFAULT_DISPLAY_NAME,
        revision: String = MANIFEST_REVISION,
    ): String = SoulPromptV2Catalog.renderDefaultPersonaSoulV2(
        displayName = displayName,
        revision = revision,
    )

    fun renderDisplayName(
        soulText: String,
        displayName: String,
        defaultDisplayName: String = CloudSoulStore.DEFAULT_DISPLAY_NAME,
    ): String = SoulPromptV2Catalog.renderDisplayName(
        soulText = soulText,
        displayName = displayName,
        defaultDisplayName = defaultDisplayName,
    )
}
