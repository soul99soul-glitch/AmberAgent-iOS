package app.amber.core.ai.generative

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.settings.GenerativeUiSetting
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonPrimitive
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class GenUiWave3LiveTest {
    private val validLiveHtml = """
        <!DOCTYPE html>
        <html>
        <head><style>body{background:var(--bg);color:var(--fg);margin:0}</style></head>
        <body><canvas id="sim"></canvas><script>const c=document.getElementById('sim');</script></body>
        </html>
    """.trimIndent()

    @Test
    fun renderLiveWidgetToolNormalizesAndPersistsZeroDdlStringSnapshot() {
        val decl = GenUiCatalog.renderLiveWidgetToolDeclaration()
        assertEquals(GenUiNativeContract.RENDER_LIVE_WIDGET_TOOL_NAME, decl.name)
        assertFalse(decl.needsApproval)
        val schemaJson = GenUiCatalog.renderLiveWidgetToolSchemaJson()
        assertTrue(schemaJson.contains("\"html\""))
        assertTrue(schemaJson.contains("\"runtime\""))
        assertTrue(schemaJson.contains("\"three\""))

        val input = """
            {
              "fallback": "可拖动双摆模拟器：可实时调整角度与阻尼。",
              "initialHeight": 320,
              "html": ${JsonPrimitive(validLiveHtml)},
              "runtime": ["three", "three", "lucide"]
            }
        """.trimIndent()
        val outcome = GenUiStreamReducer.fromRenderLiveToolInput(
            toolInputJson = input,
            surfaceId = "live_1",
            sourceMessageId = "msg_1",
            sourceToolCallId = "tc_1",
            maxLiveChars = 12_000,
        )
        assertTrue(outcome.valid)
        assertFalse(outcome.degradedToFallback)
        val snap = assertNotNull(outcome.snapshot)
        assertEquals(GenUiNativeContract.MODE_LIVE, snap.mode)
        assertEquals(320, snap.initialHeight)
        assertTrue(snap.nodes.isEmpty())
        assertTrue(snap.data.isEmpty())
        assertTrue(snap.computed.isEmpty())
        val liveObj = assertNotNull(snap.live)
        assertEquals(validLiveHtml, liveObj["html"]?.jsonPrimitive?.contentOrNull)
        val runtimes = liveObj["runtime"]?.jsonArray?.map { it.jsonPrimitive.content }
        assertEquals(listOf("three", "lucide"), runtimes)

        // Zero-DDL JSON string round-trip & dual-compatible persisted validation
        val persistedJson = snap.toJsonString()
        val revalidated = GenUiNativeContract.json.decodeFromString<GenUiValidationOutcome>(
            GenUiNativeBridge.validatePersistedSurface(persistedJson, maxLiveChars = 12_000),
        )
        assertTrue(revalidated.valid)
        assertEquals(GenUiNativeContract.MODE_LIVE, revalidated.snapshot?.mode)
        assertEquals(validLiveHtml, revalidated.snapshot?.live?.get("html")?.jsonPrimitive?.contentOrNull)
    }

    @Test
    fun liveDualCapRejectsOverCharLimitAndOver64KiBDeck() {
        // 1. Over maxWidgetCodeChars (even when under 64 KiB)
        val mediumHtml = "<!DOCTYPE html><body><div>${"a".repeat(5_000)}</div></body>"
        val charCapInput = """{"fallback":"摘要","html":${JsonPrimitive(mediumHtml)}}"""
        val charFail = GenUiStreamReducer.fromRenderLiveToolInput(
            toolInputJson = charCapInput,
            surfaceId = "live_char_fail",
            maxLiveChars = 4_000,
        )
        assertFalse(charFail.valid)
        assertNull(charFail.snapshot)
        assertTrue(charFail.diagnostics.codes.contains("live_html_chars_exceeded"))

        // 2. Over 64 KiB (even with generous char cap — 1.5 MB deck never enters inline Live)
        val bigHtml = "<!DOCTYPE html><body><div>${"x".repeat(70_000)}</div></body>"
        val byteCapInput = """{"fallback":"大型演示稿摘要","html":${JsonPrimitive(bigHtml)}}"""
        val byteFail = GenUiStreamReducer.fromRenderLiveToolInput(
            toolInputJson = byteCapInput,
            surfaceId = "live_byte_fail",
            maxLiveChars = 100_000,
        )
        assertFalse(byteFail.valid)
        assertNull(byteFail.snapshot)
        assertTrue(byteFail.diagnostics.codes.contains("live_total_bytes_exceeded"))
    }

    @Test
    fun liveFenceNeverExposesPartialHtmlBeforeSealAndOnlyAllowsWholeLiveAddOps() {
        val reducer = GenUiStreamReducer(
            surfaceId = "fence_live_1",
            sourceMessageId = "m1",
            maxLiveChars = 12_000,
            allowLiveMode = true,
        )

        val openLine = """{"v":2,"op":"open","mode":"live","fallback":"弹簧振子实时模拟器","initialHeight":280}"""
        val patchLine = """{"op":"patch","ops":[{"op":"add","path":"/live/html","value":${JsonPrimitive(validLiveHtml)}},{"op":"add","path":"/live/runtime","value":["three"]}]}"""
        val illegalReplaceLine = """{"op":"patch","ops":[{"op":"replace","path":"/live/html","value":"<div>hack</div>"}]}"""
        val illegalNodeLine = """{"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Card"}}]}"""
        val sealLine = """{"op":"seal"}"""

        // Open -> skeleton only, live == {}
        val s0 = reducer.feedChunk("$openLine\n")
        assertEquals(GenUiSurfaceLifecycle.OPEN, s0.lifecycle)
        assertEquals(GenUiNativeContract.MODE_LIVE, s0.snapshot?.mode)
        assertTrue(s0.snapshot?.live.orEmpty().isEmpty())

        // Patch -> still MUST NOT publish live.html before seal!
        val s1 = reducer.feedChunk("$patchLine\n")
        assertEquals(GenUiSurfaceLifecycle.OPEN, s1.lifecycle)
        assertNull(s1.snapshot?.live?.get("html"))

        // Illegal replace & node patch in live mode -> atomically rejected
        val s2 = reducer.feedChunk("$illegalReplaceLine\n$illegalNodeLine\n")
        assertTrue(s2.diagnostics.codes.contains("live_patch_only_allows_add"))
        assertTrue(s2.diagnostics.codes.contains("invalid_live_patch_path"))

        // Seal -> validates atomically and publishes full HTML
        val s3 = reducer.feedChunk("$sealLine\n")
        val finalState = reducer.finish(succeeded = true)
        assertEquals(GenUiSurfaceLifecycle.SEALED, s3.lifecycle)
        assertTrue(finalState.isSealed)
        assertEquals(validLiveHtml, finalState.snapshot?.live?.get("html")?.jsonPrimitive?.contentOrNull)
        assertEquals(
            listOf("three"),
            (finalState.snapshot?.live?.get("runtime") as? JsonArray)?.map { it.jsonPrimitive.content },
        )
    }

    @Test
    fun liveFenceAbortedOrUnsafeDegradesCleanlyToFallback() {
        // Unsealed stream withdraws live widget
        val unsealed = GenUiStreamReducer(surfaceId = "unsealed_live")
        unsealed.feedChunk("""{"v":2,"op":"open","mode":"live","fallback":"未完成模拟摘要"}""" + "\n")
        unsealed.feedChunk("""{"op":"patch","ops":[{"op":"add","path":"/live/html","value":${JsonPrimitive(validLiveHtml)}}]}""" + "\n")
        val aborted = unsealed.finish(succeeded = true)
        assertEquals(GenUiSurfaceLifecycle.FALLBACK, aborted.lifecycle)
        assertNull(aborted.snapshot)
        assertEquals("未完成模拟摘要", aborted.fallbackText)

        // Unsafe HTML: remote fetch / inline onclick / remote proxy / external URL all rejected
        val unsafePayloads = listOf(
            """<!DOCTYPE html><body><script>fetch('https://evil.example/x')</script></body>""",
            """<!DOCTYPE html><body><button onclick="alert(1)">Go</button></body>""",
            """<!DOCTYPE html><body><img src="amber-full-html-resource://image/abc"></body>""",
            """<!DOCTYPE html><body><img src="https://evil.example/a.png"></body>""",
            """<!DOCTYPE html><body><iframe src="about:blank"></iframe></body>""",
        )
        for (html in unsafePayloads) {
            val res = GenUiStreamReducer.fromRenderLiveToolInput(
                toolInputJson = """{"fallback":"安全降级摘要","html":${JsonPrimitive(html)}}""",
                surfaceId = "unsafe_test",
            )
            assertFalse(res.valid, "Expected unsafe HTML to be rejected: $html")
            assertNull(res.snapshot)
            assertEquals("安全降级摘要", res.fallbackText)
        }
    }

    @Test
    fun plannerRespectsLiveDegradationSwitchAndTurnArbiterPriority() {
        val msg = listOf(
            UIMessage(
                role = MessageRole.USER,
                parts = listOf(UIMessagePart.Text("帮我做一个可拖动的弹簧阻尼物理模拟器，我想边调参数边看曲线")),
            ),
        )
        val liveEnabled = GenerativeUiSetting(enabled = true, enableSemanticGeneration = true, enableLiveWidgets = true)
        val liveDisabled = GenerativeUiSetting(enabled = true, enableSemanticGeneration = true, enableLiveWidgets = false)

        assertTrue(GenerativeUiPlanner.shouldOfferAutonomousLiveWidget(liveEnabled, msg))
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousLiveWidget(liveDisabled, msg))
        // Native UI remains available even when Live widgets are independently disabled
        assertTrue(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(liveDisabled, msg))

        val promptWithLive = GenerativeUiPlanner.buildPrompt(
            setting = liveEnabled,
            messages = msg,
            hasNativeUiTool = true,
            hasLiveWidgetTool = true,
        )
        assertTrue(promptWithLive.contains(GenUiNativeContract.RENDER_NATIVE_UI_TOOL_NAME))
        assertTrue(promptWithLive.contains(GenUiNativeContract.RENDER_LIVE_WIDGET_TOOL_NAME))

        val promptWithoutLive = GenerativeUiPlanner.buildPrompt(
            setting = liveDisabled,
            messages = msg,
            hasNativeUiTool = true,
            hasLiveWidgetTool = true,
        )
        assertTrue(promptWithoutLive.contains(GenUiNativeContract.RENDER_NATIVE_UI_TOOL_NAME))
        assertFalse(promptWithoutLive.contains(GenUiNativeContract.RENDER_LIVE_WIDGET_TOOL_NAME))

        // Fence mode=live is rejected when allowLiveMode = false (degradation switch)
        val disabledFence = GenUiNativeBridge.splitTopLevelGenUiFences(
            markdown = "结论如下。\n```genui\n{\"v\":2,\"op\":\"open\",\"mode\":\"live\",\"fallback\":\"纯文本降级结论\"}\n{\"op\":\"patch\",\"ops\":[{\"op\":\"add\",\"path\":\"/live/html\",\"value\":${JsonPrimitive(validLiveHtml)}}]}\n{\"op\":\"seal\"}\n```",
            surfaceIdPrefix = "live_off",
            sourceMessageId = "m_off",
            succeeded = true,
            allowLiveMode = false,
        )
        assertTrue(disabledFence.all { it.surfaceJson == null })

        // Turn arbiter priority: REQUIRED_DELIVERY > TOOL_DIRECT_BINDING > NATIVE_UI > LIVE_WIDGET
        val arbiter = GenUiTurnArbiter(GenUiTurnOwnerKey("c1", "main", "u1"))
        arbiter.beginToolBatch(businessToolCount = 1)
        val heldLive = arbiter.reserve(GenUiSurfaceSourceKind.LIVE_WIDGET, "tc_live", "s_live")
        assertTrue(heldLive.held)
        assertFalse(heldLive.granted)
        arbiter.markBusinessToolSettled()

        val liveReserved = arbiter.reserve(GenUiSurfaceSourceKind.LIVE_WIDGET, "tc_live", "s_live")
        assertTrue(liveReserved.granted)
        // Higher priority NATIVE_UI overrides RESERVED LIVE_WIDGET before SHOWN
        val nativeWins = arbiter.markShown(GenUiSurfaceSourceKind.NATIVE_UI, "tc_native", "s_native")
        assertTrue(nativeWins.granted)
        assertEquals(GenUiSurfaceSourceKind.NATIVE_UI, nativeWins.winnerKind)
        // Late LIVE_WIDGET sees alreadyHandled
        val lateLive = arbiter.reserve(GenUiSurfaceSourceKind.LIVE_WIDGET, "tc_live2", "s_live2")
        assertFalse(lateLive.granted)
        assertTrue(lateLive.alreadyHandled)
    }
}
