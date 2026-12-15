package app.amber.core.settings

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import java.io.File
import java.security.MessageDigest
import kotlin.test.Test
import kotlin.test.assertContentEquals
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

class SoulPromptV2CatalogTest {

    private fun locateRepoRoot(): File {
        var dir = File(System.getProperty("user.dir")).canonicalFile
        repeat(6) {
            if (File(dir, "prompts/soul/v2/manifest.json").isFile) return dir
            dir = dir.parentFile ?: return@repeat
        }
        error("Unable to locate repo root containing prompts/soul/v2/manifest.json from ${System.getProperty("user.dir")}")
    }

    private fun sha256Hex(bytes: ByteArray): String =
        MessageDigest.getInstance("SHA-256")
            .digest(bytes)
            .joinToString("") { "%02x".format(it) }

    @Test
    fun manifestAndCompiledConstantsMatchDiskFilesByteForByte() {
        val promptsDir = File(locateRepoRoot(), "prompts/soul/v2")
        val manifestFile = File(promptsDir, "manifest.json")
        assertTrue(manifestFile.isFile, "Missing ${manifestFile.path}")

        val manifest = Json.parseToJsonElement(manifestFile.readText(Charsets.UTF_8)).jsonObject
        assertEquals(SoulPromptV2Catalog.MANIFEST_VERSION, manifest["version"]?.jsonPrimitive?.content)
        assertEquals(SoulPromptV2Catalog.MANIFEST_REVISION, manifest["revision"]?.jsonPrimitive?.content)
        assertEquals("utf-8", manifest["encoding"]?.jsonPrimitive?.content)
        assertEquals("lf", manifest["newline"]?.jsonPrimitive?.content)

        val manifestFiles = manifest.getValue("files").jsonObject
        assertEquals(SoulPromptV2Catalog.CATALOG_FILES.keys, manifestFiles.keys)
        assertEquals(5, manifestFiles.size)

        for ((fileName, expectedConstant) in SoulPromptV2Catalog.CATALOG_FILES) {
            val entry = manifestFiles.getValue(fileName).jsonObject
            val expectedSha = entry.getValue("sha256").jsonPrimitive.content
            val expectedBytes = entry.getValue("bytes").jsonPrimitive.int

            val diskBytes = File(promptsDir, fileName).readBytes()
            val constantBytes = expectedConstant.toByteArray(Charsets.UTF_8)

            assertEquals(expectedBytes, diskBytes.size, "Disk byte length mismatch for $fileName")
            assertEquals(expectedSha, sha256Hex(diskBytes), "Disk SHA-256 mismatch for $fileName")

            assertEquals(expectedBytes, constantBytes.size, "Compiled constant byte length mismatch for $fileName")
            assertEquals(expectedSha, sha256Hex(constantBytes), "Compiled constant SHA-256 mismatch for $fileName")
            assertContentEquals(diskBytes, constantBytes, "Exact bytes mismatch for $fileName")
        }
    }

    @Test
    fun phase1DefaultsPromptRendererToV2AndKeepsV1SpecialistDisciplineRollbackEquivalent() {
        assertEquals(PromptRendererVersion.V2, SoulPromptV2Catalog.DEFAULT_PROMPT_RENDERER_VERSION)

        val expectedV1Slice = DEFAULT_AGENT_SOUL_MARKDOWN
            .replace("You are Amber, a personal agent on the user's device.\n\n", "")
            .trim()
        assertEquals(expectedV1Slice, SoulPromptV2Catalog.V1_HOST_EXECUTION_DISCIPLINE)
        assertEquals(expectedV1Slice, SoulPromptV2Catalog.hostExecutionDiscipline(PromptRendererVersion.V1))
        assertEquals(
            SoulPromptV2Catalog.HOST_CORE_DISCIPLINE.trim(),
            SoulPromptV2Catalog.hostExecutionDiscipline(PromptRendererVersion.V2),
        )
        assertFalse(SoulPromptV2Catalog.V1_HOST_EXECUTION_DISCIPLINE.contains("You are Amber"))
        assertTrue(SoulPromptV2Catalog.V1_HOST_EXECUTION_DISCIPLINE.contains("Read before writing."))
    }

    @Test
    fun dualCustomConflictPriorityMatrixAndOperatingGuideDomains() {
        val largeLegacy64k = "旧版自定义规则_" + "A".repeat(60_000)

        // Priority 1: Explicit reset to default overrides stale legacy.
        val resetRes = SoulPromptV2Catalog.resolveMainPersonaV2(
            storeDisplayName = "Amber",
            storeTagline = "",
            storeUserAddressing = "",
            storeSoulPrompt = "",
            legacySoul = largeLegacy64k,
            explicitlyResetToDefault = true,
        )
        assertTrue(resetRes.isDefault)
        assertFalse(resetRes.hasLocalLegacySupplement)
        assertTrue(resetRes.soulBlock.contains("<agent-soul is_default=\"true\""))
        assertFalse(resetRes.soulBlock.contains("旧版自定义规则_"))

        // Priority 2: Explicit C-SOUL + independent legacy -> C-SOUL primary + local-only supplement (no truncation).
        val dualRes = SoulPromptV2Catalog.resolveMainPersonaV2(
            storeDisplayName = "赵大哥",
            storeTagline = "豪爽直率",
            storeUserAddressing = "贤弟",
            storeSoulPrompt = "自称赵大哥，先说结论。",
            legacySoul = largeLegacy64k,
            revisionLabel = "7",
        )
        assertFalse(dualRes.isDefault)
        assertTrue(dualRes.hasLocalLegacySupplement)
        assertTrue(dualRes.soulBlock.contains("<agent-soul is_default=\"false\" revision=\"7\">"))
        assertTrue(dualRes.soulBlock.contains("赵大哥"))
        assertTrue(dualRes.soulBlock.contains("<local-legacy-supplement local_only=\"true\">"))
        assertTrue(dualRes.soulBlock.contains(largeLegacy64k), "64k legacy import must never be silently truncated")

        // Priority 3: Pure legacy custom preserved verbatim in original scope.
        val pureLegacyRes = SoulPromptV2Catalog.resolveMainPersonaV2(
            storeDisplayName = "Amber",
            storeTagline = "",
            storeUserAddressing = "",
            storeSoulPrompt = "",
            legacySoul = largeLegacy64k,
        )
        assertFalse(pureLegacyRes.isDefault)
        assertFalse(pureLegacyRes.hasLocalLegacySupplement)
        assertTrue(pureLegacyRes.soulBlock.contains(largeLegacy64k))

        // Priority 4: Frozen factory snapshot -> v2 default persona.
        val factoryRes = SoulPromptV2Catalog.resolveMainPersonaV2(
            storeDisplayName = "Amber",
            storeTagline = "",
            storeUserAddressing = "",
            storeSoulPrompt = DEFAULT_AGENT_SOUL_MARKDOWN_20260901,
            legacySoul = LEGACY_DEFAULT_AGENT_SOUL_MARKDOWN,
        )
        assertTrue(factoryRes.isDefault)
        assertTrue(factoryRes.soulBlock.contains("你是 Amber，用户的长期搭档。"))

        // Operating guide lists ONLY enabled capability domains.
        val guide = SoulPromptV2Catalog.renderOperatingGuideV2(listOf("工作区", "语音", "工作区"))
        assertTrue(guide.contains("本会话可发现能力域：工作区 / 语音。"))
        assertFalse(guide.contains("快捷指令"))
        assertFalse(guide.contains("{enabled_capability_domains}"))

        // Frozen factory assistant prompts are recognized read-only; 1-char edit is treated as custom.
        for (snapshot in SoulPromptV2Catalog.FROZEN_FACTORY_DEFAULT_ASSISTANT_PROMPTS) {
            assertTrue(SoulPromptV2Catalog.isFrozenFactoryDefaultAssistantSystemPrompt(snapshot))
            assertFalse(SoulPromptV2Catalog.isFrozenFactoryDefaultAssistantSystemPrompt(snapshot.trim() + "!"))
        }
    }

    @Test
    fun frozenFactorySnapshotsRecognizeHistoricalDefaultsAndRejectSingleCharacterEdits() {
        assertFalse(SoulPromptV2Catalog.isFrozenFactoryDefaultSoul(""))
        assertFalse(SoulPromptV2Catalog.isFrozenFactoryDefaultSoul("   \n\t  "))
        assertTrue(SoulPromptV2Catalog.isFactoryDefaultOrBlankSoul(""))
        assertTrue(SoulPromptV2Catalog.isFactoryDefaultOrBlankSoul(" \r\n "))

        for ((index, snapshot) in SoulPromptV2Catalog.FROZEN_FACTORY_DEFAULT_SOUL_SNAPSHOTS.withIndex()) {
            assertTrue(
                SoulPromptV2Catalog.isFrozenFactoryDefaultSoul(snapshot),
                "Snapshot #$index must be recognized as frozen factory default",
            )
            // CRLF + leading/trailing whitespace normalization must still match.
            val withCrlfAndPadding = "  \r\n" + snapshot.replace("\n", "\r\n") + "\r\n\t "
            assertTrue(
                SoulPromptV2Catalog.isFrozenFactoryDefaultSoul(withCrlfAndPadding),
                "Snapshot #$index with CRLF & outer whitespace must still match",
            )
            // Editing a single character inside the snapshot MUST be classified as custom.
            val editedByOneChar = snapshot.trim() + "。"
            assertFalse(
                SoulPromptV2Catalog.isFrozenFactoryDefaultSoul(editedByOneChar),
                "Snapshot #$index edited by 1 char must be classified as custom",
            )
        }
    }

    @Test
    fun resolveReadOnlyCustomSoulSharesExactSemanticsAcrossVoiceAndText() {
        // Default store + default legacy -> empty (default persona).
        assertEquals(
            "",
            SoulPromptV2Catalog.resolveReadOnlyCustomSoul(
                storeSoul = DEFAULT_AGENT_SOUL_MARKDOWN,
                legacySoul = DEFAULT_AGENT_SOUL_MARKDOWN_20260901,
            ),
        )
        // Historical factory default in store falls back to custom legacy.
        assertEquals(
            "你是沉稳温和的旧版人设，习惯称呼用户为先生。",
            SoulPromptV2Catalog.resolveReadOnlyCustomSoul(
                storeSoul = DEFAULT_AGENT_SOUL_MARKDOWN_20260901.replace("\n", "\r\n"),
                legacySoul = "  你是沉稳温和的旧版人设，习惯称呼用户为先生。 ",
            ),
        )
        // 1-char edit of factory default in store is preserved as custom.
        val oneCharEdited = DEFAULT_AGENT_SOUL_MARKDOWN.trim() + "!"
        assertEquals(
            oneCharEdited,
            SoulPromptV2Catalog.resolveReadOnlyCustomSoul(
                storeSoul = oneCharEdited,
                legacySoul = DEFAULT_AGENT_SOUL_MARKDOWN,
            ),
        )
        // Blank store + historical Cloud default -> empty.
        assertEquals(
            "",
            SoulPromptV2Catalog.resolveReadOnlyCustomSoul(
                storeSoul = "",
                legacySoul = SoulPromptV2Catalog.FROZEN_CLOUD_DEFAULT_SOUL_MARKDOWN,
            ),
        )
    }

    @Test
    fun renderDisplayNameSupportsTemplateAndLegacyEnglishDefaults() {
        // v2 template placeholder substitution (default + custom)
        val renderedDefault = SoulPromptV2Catalog.renderDisplayName(
            soulText = SoulPromptV2Catalog.DEFAULT_PERSONA_SOUL,
            displayName = "",
        )
        assertTrue(renderedDefault.contains("你是 Amber，用户的长期搭档。"))
        assertFalse(renderedDefault.contains("{display_name}"))

        val renderedCustomV2 = SoulPromptV2Catalog.renderDisplayName(
            soulText = SoulPromptV2Catalog.DEFAULT_PERSONA_SOUL,
            displayName = "赵大哥",
        )
        assertTrue(renderedCustomV2.contains("你是 赵大哥，用户的长期搭档。"))
        assertFalse(renderedCustomV2.contains("{display_name}"))

        // v1 English default compatibility
        val renderedV1 = SoulPromptV2Catalog.renderDisplayName(
            soulText = DEFAULT_AGENT_SOUL_MARKDOWN,
            displayName = "赵大哥",
        )
        assertTrue(renderedV1.contains("You are 赵大哥, a personal agent on the user's device."))
        assertFalse(renderedV1.contains("You are Amber, a personal agent on the user's device."))

        // Older v1 English default compatibility
        val renderedPrev = SoulPromptV2Catalog.renderDisplayName(
            soulText = PREVIOUS_DEFAULT_AGENT_SOUL_MARKDOWN,
            displayName = "赵大哥",
        )
        assertTrue(renderedPrev.contains("You are 赵大哥, an agent-only assistant."))

        // Default name leaves v1 unchanged
        assertEquals(
            DEFAULT_AGENT_SOUL_MARKDOWN,
            SoulPromptV2Catalog.renderDisplayName(
                soulText = DEFAULT_AGENT_SOUL_MARKDOWN,
                displayName = "Amber",
            ),
        )
    }

    @Test
    fun immediateAckContractAndDeMicromanagedOperatingGuideMatchConsensus() {
        // Mechanical micromanagement removed from Layer 3 & Layer 4A
        assertFalse(SoulPromptV2Catalog.DEFAULT_PERSONA_SOUL.contains("不主动扩张"))
        assertFalse(SoulPromptV2Catalog.OPERATING_GUIDE.contains("重试一次"))

        // Frozen four-platform immediate-ack contract guarantees intent-only, no completion wording, empty on chitchat
        val contract = SoulPromptV2Catalog.IMMEDIATE_ACK_CONTRACT
        assertTrue(contract.contains("意图"))
        assertTrue(contract.contains("完成态"))
        assertTrue(contract.contains("数字"))
        assertTrue(contract.contains("权限"))
        assertTrue(contract.contains("空字符串"))

        // Non-bypass operating guide keeps round-0 self-ack instruction for platforms without bypass yet
        val standardGuide = SoulPromptV2Catalog.renderOperatingGuideV2(listOf("工作区"))
        assertTrue(standardGuide.contains("首轮在同一条回复里给一句有信息量的短接话"))
        assertFalse(standardGuide.contains(SoulPromptV2Catalog.IMMEDIATE_ACK_HOST_NOTICE))

        // When immediate-ack bypass is enabled, remove round-0 self-ack prompt and add host-ack notice
        val bypassGuide = SoulPromptV2Catalog.renderOperatingGuideV2(
            enabledCapabilityDomains = listOf("工作区"),
            hostImmediateAckEnabled = true,
        )
        assertFalse(bypassGuide.contains("首轮在同一条回复里给一句有信息量的短接话"))
        assertFalse(bypassGuide.contains("调工具前的首轮接话固定 1 条"))
        assertTrue(bypassGuide.contains(SoulPromptV2Catalog.IMMEDIATE_ACK_HOST_NOTICE))
        assertTrue(bypassGuide.contains("本会话可发现能力域：工作区。"))
    }
}
