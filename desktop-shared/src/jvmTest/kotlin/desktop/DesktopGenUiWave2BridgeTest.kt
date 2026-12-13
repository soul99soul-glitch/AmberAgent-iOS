@file:OptIn(kotlin.uuid.ExperimentalUuidApi::class)

package desktop

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.ai.generative.GenUiNativeContract
import app.amber.core.ai.generative.GenUiSurfaceSnapshot
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue
import kotlin.uuid.Uuid

class DesktopGenUiWave2BridgeTest {
    private val json = Json { ignoreUnknownKeys = true }

    @Test
    fun zeroDdlSurfaceAndEventRoundTripThroughDesktopBridge() {
        val surface = GenUiSurfaceSnapshot(
            surfaceId = "s2",
            revision = 1,
            sourceMessageId = "m8",
            fallback = "住两晚，每晚 420 元，另计交通餐饮 980 元。",
            nodes = mapOf(
                "root" to buildJsonObject { put("type", "Card"); put("children", buildJsonArray { add(JsonPrimitive("t1")) }) },
                "t1" to buildJsonObject { put("type", "Text"); put("text", "预算") },
            ),
            data = mapOf("room" to JsonPrimitive(420)),
        )
        val eventJson = """{"v":2,"eventId":"e7","surfaceId":"s2","revision":1,"sourceMessageId":"m8","action":"submit","values":{"room":500},"derived":{"total":1980}}"""

        val userId = Uuid.random().toString()
        val encodedUser = DesktopProviderBridge.userMessageWithGenUiEvent(
            id = userId,
            text = "已按每晚 500 元确认预算，合计 1980 元。",
            eventJSON = eventJson,
        )
        val decodedUser = json.decodeFromString<DesktopMessage>(encodedUser)
        assertNotNull(decodedUser.canonicalJSON)
        assertNotNull(decodedUser.parts.firstOrNull()?.genUiEventJSON)
        val roundTrippedUser = decodedUser.toMessage()
        val textPart = roundTrippedUser.parts.single() as UIMessagePart.Text
        assertTrue((textPart.metadata?.get(GenUiNativeContract.EVENT_METADATA_KEY) as? JsonPrimitive)?.isString == true)

        // Attach surface to business tool output without clobbering existing search images metadata
        val searchTool = UIMessagePart.Tool(
            toolCallId = "call-search-1",
            toolName = "search_web",
            input = """{"query":"hotel"}""",
            output = listOf(
                UIMessagePart.Text(
                    text = "搜索结果摘要",
                    metadata = buildJsonObject {
                        put("app.amber.media.images", """[{"url":"https://img.example/1.jpg","title":"Hotel"}]""")
                    },
                ),
            ),
        )
        val assistantMsg = UIMessage(role = MessageRole.ASSISTANT, parts = listOf(searchTool))
        val assistantDtoJson = json.encodeToString(DesktopMessage.from(assistantMsg))
        val attachedJson = DesktopProviderBridge.attachGenUiSurfaceToToolOutput(
            messageJSON = assistantDtoJson,
            toolCallId = "call-search-1",
            surfaceJSON = surface.toJsonString(),
        )
        val attachedDto = json.decodeFromString<DesktopMessage>(attachedJson)
        val toolDto = attachedDto.tools.single()
        assertNotNull(toolDto.genUiSurfaceJSON)
        assertEquals(1, toolDto.images.size)
        assertEquals("https://img.example/1.jpg", toolDto.images.single().url)
        // Verify canonicalJSON preserves both keys
        val canonicalRestored = JsonInstant.decodeFromString<UIMessage>(attachedDto.canonicalJSON!!)
        val restoredTool = canonicalRestored.parts.single() as UIMessagePart.Tool
        val restoredOut = restoredTool.output.single() as UIMessagePart.Text
        assertNotNull(restoredOut.metadata?.get("app.amber.media.images"))
        assertTrue((restoredOut.metadata?.get(GenUiNativeContract.SURFACE_METADATA_KEY) as? JsonPrimitive)?.isString == true)

        val abortedDTO = json.decodeFromString<DesktopMessage>(
            DesktopProviderBridge.finalizeGenUiFenceInMessage(
                messageJSON = attachedJson,
                surfaceIdPrefix = "surf",
                succeeded = false,
                allowFence = false,
            ),
        )
        val abortedTool = abortedDTO.tools.single()
        assertNull(abortedTool.genUiSurfaceJSON)
        assertEquals(toolDto.images, abortedTool.images)
        val abortedCanonical = JsonInstant.decodeFromString<UIMessage>(abortedDTO.canonicalJSON!!)
        assertEquals(searchTool, abortedCanonical.parts.single())

        // Finalize top-level genui fence splits into before / fallback+surface / after without raw fence
        val fencedText = """
            前文结论。

            ```genui
            {"v":2,"op":"open","mode":"native","fallback":"住两晚，每晚 420 元。"}
            {"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Card","children":["t1"]}},{"op":"add","path":"/nodes/t1","value":{"type":"Text","text":"预算"}}]}
            {"op":"seal"}
            ```

            后文补充。
        """.trimIndent()
        val fencedMsg = UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text(fencedText)))
        val finalizedJson = DesktopProviderBridge.finalizeGenUiFenceInMessage(
            messageJSON = json.encodeToString(DesktopMessage.from(fencedMsg)),
            surfaceIdPrefix = "surf",
            succeeded = true,
        )
        val finalizedDto = json.decodeFromString<DesktopMessage>(finalizedJson)
        assertFalse(finalizedDto.text.contains("```genui"))
        assertEquals(3, finalizedDto.parts.size)
        assertEquals("前文结论。", finalizedDto.parts[0].text)
        assertEquals("住两晚，每晚 420 元。", finalizedDto.parts[1].text)
        assertNotNull(finalizedDto.parts[1].genUiSurfaceJSON)
        assertEquals("后文补充。", finalizedDto.parts[2].text)

        val unofferedFence = json.decodeFromString<DesktopMessage>(
            DesktopProviderBridge.finalizeGenUiFenceInMessage(
                messageJSON = json.encodeToString(DesktopMessage.from(fencedMsg)),
                surfaceIdPrefix = "surf",
                succeeded = true,
                allowFence = false,
            ),
        )
        assertEquals(finalizedDto.parts.map { it.text }, unofferedFence.parts.map { it.text })
        assertTrue(unofferedFence.parts.none { it.genUiSurfaceJSON != null })
        assertFalse(unofferedFence.canonicalJSON!!.contains(GenUiNativeContract.SURFACE_METADATA_KEY))

        // Live mode genui fence round-trip as zero-DDL string JSON + allowLiveFence degradation
        val liveFencedText = """
            先看结论。

            ```genui
            {"v":2,"op":"open","mode":"live","fallback":"双摆模拟器：可拖动调整角度。","initialHeight":300}
            {"op":"patch","ops":[{"op":"add","path":"/live/html","value":"<!DOCTYPE html><body><canvas id=\"c\"></canvas></body>"},{"op":"add","path":"/live/runtime","value":["three"]}]}
            {"op":"seal"}
            ```
        """.trimIndent()
        val liveMsg = UIMessage(role = MessageRole.ASSISTANT, parts = listOf(UIMessagePart.Text(liveFencedText)))
        val liveFinalized = json.decodeFromString<DesktopMessage>(
            DesktopProviderBridge.finalizeGenUiFenceInMessage(
                messageJSON = json.encodeToString(DesktopMessage.from(liveMsg)),
                surfaceIdPrefix = "live_surf",
                succeeded = true,
                allowFence = true,
                allowLiveFence = true,
            ),
        )
        assertEquals(2, liveFinalized.parts.size)
        assertEquals("双摆模拟器：可拖动调整角度。", liveFinalized.parts[1].text)
        assertTrue(liveFinalized.parts[1].genUiSurfaceJSON?.contains("\"mode\":\"live\"") == true)
        val liveCanonical = JsonInstant.decodeFromString<UIMessage>(liveFinalized.canonicalJSON!!)
        val liveMeta = (liveCanonical.parts[1] as UIMessagePart.Text).metadata?.get(GenUiNativeContract.SURFACE_METADATA_KEY)
        assertTrue((liveMeta as? JsonPrimitive)?.isString == true)

        val liveDisabled = json.decodeFromString<DesktopMessage>(
            DesktopProviderBridge.finalizeGenUiFenceInMessage(
                messageJSON = json.encodeToString(DesktopMessage.from(liveMsg)),
                surfaceIdPrefix = "live_surf",
                succeeded = true,
                allowFence = true,
                allowLiveFence = false,
            ),
        )
        assertTrue(liveDisabled.parts.none { it.genUiSurfaceJSON != null })
    }
}
