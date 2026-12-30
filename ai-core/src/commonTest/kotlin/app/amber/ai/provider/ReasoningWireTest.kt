package app.amber.ai.provider

import app.amber.ai.core.ReasoningLevel
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive

class ReasoningWireTest {
    @Test
    fun frontierWireRetainsOnlySupportedFields() {
        for (id in listOf("gemini-4-neon-preview", "gemini-4-hydrogen", "gemini-4-carbon", "gemini-4-argon")) {
            val highest = if ("neon" in id || "hydrogen" in id) "xhigh" else "high"
            assertEquals("low", geminiThinkingConfig(id, ReasoningLevel.OFF).thinkingLevel)
            assertEquals(highest, geminiThinkingConfig(id, ReasoningLevel.XHIGH).thinkingLevel)
        }
        for (id in listOf("claude-opus-5-6", "claude-sonnet-5.6", "claude-fable-5-2", "claude-mythos-5-2")) {
            assertNull(claudeThinkingTypeForOff(id), id)
        }
        assertEquals("none", openAIResponsesReasoningEffort(ReasoningLevel.OFF, "openai/gpt-6.1-terra"))
        for (level in ReasoningLevel.entries) {
            for (id in listOf("MiniMax-M4-Highspeed", "step-5")) {
                val effort = when (level) {
                    ReasoningLevel.OFF -> "low"
                    ReasoningLevel.AUTO -> if (id == "step-5") "high" else "max"
                    else -> level.effort
                }
                assertEquals(OpenAICompatibleThinkingFields(reasoningEffort = effort),
                    plan("example.org", OpenAIBrand.GENERIC, id, level), id)
            }
            val qwen = plan("dashscope.aliyuncs.com", OpenAIBrand.GENERIC, "qwen-4-max", level)
            val effort = when (level) {
                ReasoningLevel.OFF -> null
                ReasoningLevel.LOW -> "low"
                ReasoningLevel.XHIGH, ReasoningLevel.MAX -> "xhigh"
                else -> "high"
            }
            assertEquals(OpenAICompatibleThinkingFields(enableThinking = level.isEnabled, reasoningEffort = effort), qwen)
            val glm = plan("api.z.ai", OpenAIBrand.ZHIPU, "glm-5-4", level)
            assertEquals("enabled", glm.thinkingType)
            assertEquals(when (level) {
                ReasoningLevel.LOW, ReasoningLevel.OFF -> "low"
                ReasoningLevel.MEDIUM, ReasoningLevel.HIGH -> "high"
                else -> "max"
            }, glm.reasoningEffort)
        }
    }

    @Test
    fun kimi32FlashOnlySendsThreeSupportedEfforts() {
        val ids = listOf("k3.2-flash", "kimi-k3.2-flash", "kimi-3.2-flash", "moonshot/k3.2-flash", "moonshot/kimi-3.2-flash")
        for (id in ids) {
            for (level in ReasoningLevel.entries) {
                val effort = when (level) {
                    ReasoningLevel.OFF, ReasoningLevel.LOW -> "low"
                    ReasoningLevel.AUTO, ReasoningLevel.MEDIUM, ReasoningLevel.HIGH -> "high"
                    ReasoningLevel.XHIGH, ReasoningLevel.MAX -> "max"
                }
                val fields = plan("api.moonshot.cn", OpenAIBrand.KIMI, id, level)
                assertEquals(OpenAICompatibleThinkingFields(reasoningEffort = effort), fields, "$id $level")
                val body = buildJsonObject { putOpenAICompatibleThinking(fields) }
                assertEquals(setOf("reasoning_effort"), body.keys)
                assertEquals(effort, body.getValue("reasoning_effort").jsonPrimitive.content)
            }
        }
    }

    @Test
    fun kimiK3SendsReasoningEffortAndOmitsThinking() {
        for (id in listOf("kimi-3.2-flash", "moonshot/kimi-3.2-flash", "kimi-k3", "k3", "k3.1", "k3.1-pro")) {
            val fields = plan(
                host = "api.moonshot.cn",
                brand = OpenAIBrand.KIMI,
                modelId = id,
                level = ReasoningLevel.HIGH,
            )
            assertNull(fields.thinkingType, id)
            assertEquals("high", fields.reasoningEffort, id)
        }
    }

    @Test
    fun kimiK3OnCodingPlanHostStillUsesEffort() {
        val fields = plan(
            host = "api.kimi.com",
            brand = OpenAIBrand.KIMI,
            modelId = "kimi-k3",
            level = ReasoningLevel.MAX,
        )
        assertNull(fields.thinkingType)
        assertEquals("max", fields.reasoningEffort)
    }

    @Test
    fun kimiK3AndK31DoNotSendDisabledThinking() {
        for (id in listOf("kimi-k3", "k3.1-pro", "k3")) {
            val off = plan("api.moonshot.ai", OpenAIBrand.KIMI, id, ReasoningLevel.OFF)
            assertNull(off.thinkingType, id)
            assertEquals("low", off.reasoningEffort, id)

            val max = plan("api.moonshot.cn", OpenAIBrand.KIMI, id, ReasoningLevel.MAX)
            assertNull(max.thinkingType, id)
            assertEquals("max", max.reasoningEffort, id)
        }
    }

    @Test
    fun deepSeekV4SendsLowHighMax() {
        val low = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-v4-pro", ReasoningLevel.LOW)
        assertEquals("enabled", low.thinkingType)
        assertEquals("low", low.reasoningEffort)

        val medium = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-v4-flash", ReasoningLevel.MEDIUM)
        assertEquals("high", medium.reasoningEffort)

        val max = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-v4-pro", ReasoningLevel.MAX)
        assertEquals("max", max.reasoningEffort)

        val off = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-v4-pro", ReasoningLevel.OFF)
        assertEquals("disabled", off.thinkingType)
        assertNull(off.reasoningEffort)
    }

    @Test
    fun deepSeekFlashAliasSerializesRequestedLowHighMaxEffort() {
        for ((level, effort) in listOf(
            ReasoningLevel.LOW to "low",
            ReasoningLevel.HIGH to "high",
            ReasoningLevel.MAX to "max",
        )) {
            val fields = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-flash", level)
            val body = buildJsonObject { putOpenAICompatibleThinking(fields) }
            assertEquals("enabled", body["thinking"]?.jsonObject?.get("type")?.jsonPrimitive?.content)
            assertEquals(effort, body["reasoning_effort"]?.jsonPrimitive?.content, level.name)
        }
    }

    @Test
    fun deepSeekFlashAliasKeepsAutoDefaultAndExplicitOff() {
        val auto = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-flash", ReasoningLevel.AUTO)
        assertEquals("enabled", auto.thinkingType)
        assertNull(auto.reasoningEffort)

        val off = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, "deepseek-flash", ReasoningLevel.OFF)
        assertEquals("disabled", off.thinkingType)
        assertNull(off.reasoningEffort)
    }

    @Test
    fun legacyDeepSeekModelsAndUnrecognizedFlashNamesDoNotSendEffort() {
        for (id in listOf(
            "deepseek-chat", "deepseek-reasoner", "deepseek-v3", "deepseek-v3.2",
            "deepseek-v3-flash", "deepseek-flash-lite", "deepseek-pro", "other-flash",
        )) {
            for (level in ReasoningLevel.entries) {
                val fields = plan("api.deepseek.com", OpenAIBrand.DEEPSEEK, id, level)
                assertEquals(if (level.isEnabled) "enabled" else "disabled", fields.thinkingType, id)
                assertNull(fields.reasoningEffort, "$id / $level")
            }
        }
    }

    @Test
    fun glm53NeverDisablesThinking() {
        val off = plan("open.bigmodel.cn", OpenAIBrand.ZHIPU, "glm-5.3", ReasoningLevel.OFF)
        assertEquals("enabled", off.thinkingType)
        assertEquals("low", off.reasoningEffort)

        val max = plan("open.bigmodel.cn", OpenAIBrand.ZHIPU, "glm-5.3", ReasoningLevel.MAX)
        assertEquals("enabled", max.thinkingType)
        assertEquals("max", max.reasoningEffort)
    }

    @Test
    fun qwen38MaxSendsEffortNotBudget() {
        val fields = plan(
            host = "dashscope.aliyuncs.com",
            brand = OpenAIBrand.GENERIC,
            modelId = "qwen3.8-max",
            level = ReasoningLevel.XHIGH,
        )
        assertEquals(true, fields.enableThinking)
        assertEquals("xhigh", fields.reasoningEffort)
        assertNull(fields.thinkingBudget)
    }

    @Test
    fun qwen38MaxOffDisablesThinking() {
        val fields = plan("dashscope.aliyuncs.com", OpenAIBrand.GENERIC, "qwen3.8-max", ReasoningLevel.OFF)
        assertEquals(false, fields.enableThinking)
        assertNull(fields.reasoningEffort)
        assertNull(fields.thinkingBudget)
    }

    @Test
    fun openAiSendsXhighAndMaxUnchanged() {
        val xhigh = plan("api.openai.com", OpenAIBrand.OPENAI, "gpt-5.6", ReasoningLevel.XHIGH)
        assertEquals("xhigh", xhigh.reasoningEffort)
        val max = plan("api.openai.com", OpenAIBrand.OPENAI, "gpt-5.6", ReasoningLevel.MAX)
        assertEquals("max", max.reasoningEffort)
        val none = plan("api.openai.com", OpenAIBrand.OPENAI, "gpt-5.6", ReasoningLevel.OFF)
        assertEquals("none", none.reasoningEffort)
    }

    @Test
    fun openAiGpt6MapsOffToLowAndGrok47UsesGrokEffort() {
        for (id in listOf("gpt-6", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-6.1-mini", "gpt-6-sol", "gpt-6-luna")) {
            assertEquals("low", openAIResponsesReasoningEffort(ReasoningLevel.OFF, id), id)
            assertEquals("low", plan("api.openai.com", OpenAIBrand.OPENAI, id, ReasoningLevel.OFF).reasoningEffort, id)
            assertEquals("high", plan("api.openai.com", OpenAIBrand.OPENAI, id, ReasoningLevel.HIGH).reasoningEffort, id)
        }
        assertEquals("low", plan("api.x.ai", OpenAIBrand.GENERIC, "grok-4.7", ReasoningLevel.OFF).reasoningEffort)
        assertEquals("xhigh", plan("api.x.ai", OpenAIBrand.GENERIC, "grok-4.7", ReasoningLevel.XHIGH).reasoningEffort)
    }

    @Test
    fun gemini37FlashOmitsThinkingLevelForAuto() {
        val auto = geminiThinkingConfig("gemini-3.7-flash", ReasoningLevel.AUTO)
        assertNull(auto.thinkingLevel)
        val low = geminiThinkingConfig("gemini-3.7-flash", ReasoningLevel.LOW)
        assertEquals("low", low.thinkingLevel)
        val off = geminiThinkingConfig("gemini-3.7-flash", ReasoningLevel.OFF)
        assertEquals("low", off.thinkingLevel)
    }

    @Test
    fun gemini3ProOnlyLowOrHigh() {
        assertEquals("low", geminiThinkingConfig("gemini-3-pro-preview", ReasoningLevel.MEDIUM).thinkingLevel)
        assertEquals("high", geminiThinkingConfig("gemini-3-pro-preview", ReasoningLevel.MAX).thinkingLevel)
    }

    @Test
    fun gemini36OffMapsToMinimal() {
        assertEquals("minimal", geminiThinkingConfig("gemini-3.6-flash", ReasoningLevel.OFF).thinkingLevel)
    }

    private fun plan(
        host: String,
        brand: OpenAIBrand,
        modelId: String,
        level: ReasoningLevel,
    ): OpenAICompatibleThinkingFields =
        planOpenAICompatibleThinking(host, brand, modelId, level)
}
