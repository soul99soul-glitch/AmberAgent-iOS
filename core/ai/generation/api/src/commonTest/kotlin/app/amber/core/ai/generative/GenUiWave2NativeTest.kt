package app.amber.core.ai.generative

import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.settings.GenerativeUiSetting
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.doubleOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertTrue

class GenUiWave2NativeTest {
    private fun dinnerCard(sliderBind: String, metricBind: String, extraData: String = ""): GenUiValidationOutcome {
        val input = """
            {
              "fallback": "周末聚餐预算",
              "nodes": [
                {"id":"root","type":"Card","children":["people","price","sum"]},
                {"id":"people","type":"Slider","bind":"$sliderBind","min":1,"max":20},
                {"id":"price","type":"Slider","bind":"${if (sliderBind == "people") "price" else "/data/price"}","min":20,"max":500},
                {"id":"sum","type":"Metric","bind":"$metricBind"}
              ],
              "data": {"people":4,"price":80$extraData},
              "computed": {"total":{"fn":"mul","args":[{"ref":"/data/people"},{"ref":"/data/price"}]}}
            }
        """.trimIndent()
        return GenUiStreamReducer.fromRenderNativeToolInput(input, surfaceId = "dinner")
    }

    @Test
    fun dinnerCardBindingsResolveToTheSameSurface() {
        val expected = assertNotNull(dinnerCard("/data/people", "/computed/total").snapshot)
        assertEquals(expected, dinnerCard("/data/people", "/data/total").snapshot)
        assertEquals(expected, dinnerCard("people", "total").snapshot)
        val formulas = GenUiFormulaEngine.evaluate(expected.data, expected.computed)
        assertEquals(320, formulas.values["total"]?.jsonPrimitive?.intOrNull)
    }

    @Test
    fun invalidDinnerCardBindingsPreserveTheReasonAndField() {
        val missing = dinnerCard("/data/people", "/data/missing")
        assertNull(missing.snapshot)
        assertEquals(listOf("missing_bound_reference"), missing.diagnostics.codes)
        assertTrue(missing.diagnostics.detail.orEmpty().contains("nodes.sum.bind (\"/data/missing\")"))

        val ambiguous = dinnerCard("/data/people", "total", extraData = ",\"total\":1")
        assertNull(ambiguous.snapshot)
        assertEquals(listOf("ambiguous_bound_reference"), ambiguous.diagnostics.codes)

        for (binding in listOf("total", "/computed/total", "/data/people/other")) {
            val illegalWrite = dinnerCard(binding, "/computed/total")
            assertNull(illegalWrite.snapshot)
            assertEquals(listOf("invalid_bind_path"), illegalWrite.diagnostics.codes)
            val detail = illegalWrite.diagnostics.detail.orEmpty()
            assertTrue(detail.contains(binding))
            assertTrue(detail.contains("/data/<key>"))
        }
    }

    private val blueprintVectorLines = listOf(
        """{"v":2,"seq":0,"op":"open","mode":"native","fallback":"住两晚，每晚 420 元，另计交通餐饮 980 元。","initialHeight":260}""",
        """{"seq":1,"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Card","children":["room","sum","send"]}},{"op":"add","path":"/data/room","value":420}]}""",
        """{"seq":2,"op":"patch","ops":[{"op":"add","path":"/nodes/room","value":{"type":"Slider","label":"每晚住宿","bind":"/data/room","min":240,"max":760,"step":20}},{"op":"add","path":"/computed/total","value":{"fn":"add","args":[980,{"fn":"mul","args":[2,{"ref":"/data/room"}]}]}}]}""",
        """{"seq":3,"op":"patch","ops":[{"op":"add","path":"/nodes/sum","value":{"type":"Metric","label":"合计","bind":"/computed/total","format":"CNY"}},{"op":"add","path":"/nodes/send","value":{"type":"ActionBar","label":"按这个预算安排","action":"submit","fields":["room"]}}]}""",
        """{"seq":4,"op":"seal"}""",
    )

    @Test
    fun blueprintVectorProducesIdenticalSnapshotAcrossArbitraryChunksAndToolInput() {
        val fullLf = blueprintVectorLines.joinToString("\n")
        val fullCrlfBomNoTrailingNewline = "\uFEFF" + blueprintVectorLines.joinToString("\r\n")

        val wholeReducer = GenUiStreamReducer(surfaceId = "s2", sourceMessageId = "m8")
        wholeReducer.feedCumulativeText(fullLf)
        val expected = wholeReducer.finish(succeeded = true)
        assertTrue(expected.isSealed)
        assertNotNull(expected.snapshot)

        // Split across arbitrary chunk sizes (1, 7, 29 chars) with BOM + CRLF + no trailing newline
        for (chunkSize in listOf(1, 7, 29)) {
            val reducer = GenUiStreamReducer(surfaceId = "s2", sourceMessageId = "m8")
            var offset = 0
            while (offset < fullCrlfBomNoTrailingNewline.length) {
                val end = minOf(offset + chunkSize, fullCrlfBomNoTrailingNewline.length)
                reducer.feedChunk(fullCrlfBomNoTrailingNewline.substring(offset, end))
                offset = end
            }
            val result = reducer.finish(succeeded = true)
            assertTrue(result.isSealed, "chunkSize=$chunkSize should seal")
            assertEquals(expected.snapshot, result.snapshot, "chunkSize=$chunkSize snapshot mismatch")
        }

        // Verify render_native_ui tool input produces the exact same snapshot
        val toolInput = """
        {
          "fallback": "住两晚，每晚 420 元，另计交通餐饮 980 元。",
          "initialHeight": 260,
          "nodes": [
            {"id":"root","type":"Card","children":["room","sum","send"]},
            {"id":"room","type":"Slider","label":"每晚住宿","bind":"/data/room","min":240,"max":760,"step":20},
            {"id":"sum","type":"Metric","label":"合计","bind":"/computed/total","format":"CNY"},
            {"id":"send","type":"ActionBar","label":"按这个预算安排","action":"submit","fields":["room"]}
          ],
          "data": {"room": 420},
          "computed": {"total": {"fn":"add","args":[980,{"fn":"mul","args":[2,{"ref":"/data/room"}]}]}}
        }
        """.trimIndent()
        val fromTool = GenUiStreamReducer.fromRenderNativeToolInput(
            toolInputJson = toolInput,
            surfaceId = "s2",
            sourceMessageId = "m8",
        )
        assertTrue(fromTool.valid)
        assertEquals(expected.snapshot, fromTool.snapshot)

        // Verify local formula engine: room=420 -> 1820, room=500 -> 1980 (zero provider requests)
        val snap = expected.snapshot!!
        val eval420 = GenUiFormulaEngine.evaluate(snap.data, snap.computed)
        assertFalse(eval420.hasError)
        assertEquals(1820, eval420.values["total"]?.jsonPrimitive?.intOrNull)

        val updatedData = snap.data + ("room" to JsonPrimitive(500))
        val eval500 = GenUiFormulaEngine.evaluate(
            data = updatedData,
            computed = snap.computed,
            previousValues = eval420.values,
            previousErrors = eval420.errors,
            changedDataKeys = setOf("room"),
        )
        assertFalse(eval500.hasError)
        assertEquals(1980, eval500.values["total"]?.jsonPrimitive?.intOrNull)
        assertEquals(listOf("total"), eval500.affectedComputedKeys)
    }

    @Test
    fun malformedBatchesRollbackAtomicallyAndRejectPostSealPatches() {
        val reducer = GenUiStreamReducer(surfaceId = "s_atomic")
        reducer.feedCumulativeText(blueprintVectorLines.take(2).joinToString("\n") + "\n")
        val before = reducer.currentState().snapshot
        assertNotNull(before)

        // Batch with valid op + forbidden deep path op -> entire batch must roll back
        reducer.feedChunk(
            """{"op":"patch","ops":[{"op":"add","path":"/data/good","value":1},{"op":"add","path":"/nodes/root/children/0","value":"x"}]}""" + "\n",
        )
        assertEquals(before, reducer.currentState().snapshot)
        assertNull(reducer.currentState().snapshot?.data?.get("good"))

        // Batch with prototype key or duplicate JSON key -> rolled back
        reducer.feedChunk("""{"op":"patch","ops":[{"op":"add","path":"/data/__proto__","value":1}]}""" + "\n")
        reducer.feedChunk("""{"op":"patch","ops":[{"op":"add","path":"/data/a","value":1}],"op":"patch"}""" + "\n")
        // Control type swap on replace -> rejected
        reducer.feedChunk("""{"op":"patch","ops":[{"op":"replace","path":"/nodes/root","value":{"type":"Stack","children":[]}}]}""" + "\n")
        assertEquals(before, reducer.currentState().snapshot)

        // Complete valid lines and seal
        reducer.feedChunk(blueprintVectorLines.drop(2).joinToString("\n") + "\n")
        val sealed = reducer.finish(succeeded = true)
        assertTrue(sealed.isSealed)
        val sealedSnap = sealed.snapshot!!

        // Patch after seal must be rejected
        reducer.applyNormalizedLine("""{"op":"patch","ops":[{"op":"replace","path":"/data/room","value":999}]}""")
        assertEquals(sealedSnap, reducer.currentState().snapshot)
    }

    @Test
    fun sequenceReplayConflictGapAndPrefixRewriteDiscipline() {
        val reducer = GenUiStreamReducer(surfaceId = "s_seq", honorIncomingSeq = true)
        reducer.applyNormalizedLine(blueprintVectorLines[0])
        reducer.applyNormalizedLine(blueprintVectorLines[1])
        val afterSeq1 = reducer.currentState()
        assertEquals(2, afterSeq1.nextExpectedSeq)

        // Replay same seq + same payload -> ignored idempotently
        reducer.applyNormalizedLine(blueprintVectorLines[1])
        assertEquals(2, reducer.currentState().nextExpectedSeq)
        assertFalse(reducer.currentState().needsFullRebuild)

        // Same seq + different payload -> halts incremental and demands rebuild
        reducer.applyNormalizedLine("""{"seq":1,"op":"patch","ops":[{"op":"add","path":"/data/room","value":999}]}""")
        assertTrue(reducer.currentState().needsFullRebuild)

        // Rebuild from full text recovers cleanly
        val rebuilt = reducer.rebuildFromFullText(blueprintVectorLines.joinToString("\n"), succeeded = true)
        assertTrue(rebuilt.isSealed)
        assertFalse(rebuilt.needsFullRebuild)
        assertEquals(420, rebuilt.snapshot?.data?.get("room")?.jsonPrimitive?.intOrNull)

        // Prefix rewrite discards uncommitted preview and rebuilds
        val rewriteReducer = GenUiStreamReducer(surfaceId = "s_rewrite")
        rewriteReducer.feedCumulativeText(blueprintVectorLines.take(2).joinToString("\n") + "\n")
        assertEquals(420, rewriteReducer.currentState().snapshot?.data?.get("room")?.jsonPrimitive?.intOrNull)
        val rewritten = blueprintVectorLines.joinToString("\n").replace("420", "460")
        rewriteReducer.feedCumulativeText(rewritten)
        val finalState = rewriteReducer.finish(succeeded = true)
        assertTrue(finalState.isSealed)
        assertEquals(460, finalState.snapshot?.data?.get("room")?.jsonPrimitive?.intOrNull)
    }

    @Test
    fun truncatedPhysicalLineWithdrawsTheCardEvenWhenASealIsPresent() {
        val brokenLines = listOf("""{"op":"patch","ops":[""", """{"op":"patch","op":""")
        for ((index, brokenLine) in brokenLines.withIndex()) {
            val position = if (index == 0) 2 else blueprintVectorLines.size
            val reducer = GenUiStreamReducer(surfaceId = "s_truncated")
            val prefix = blueprintVectorLines.take(position).joinToString("\n") + "\n"
            reducer.feedChunk(prefix)
            val preview = assertNotNull(reducer.currentState().snapshot)
            reducer.feedChunk(brokenLine + "\n")
            assertEquals(preview, reducer.currentState().snapshot)
            reducer.feedChunk(blueprintVectorLines.drop(position).joinToString("\n"))
            val terminal = reducer.finish(succeeded = true)
            assertEquals(GenUiSurfaceLifecycle.FALLBACK, terminal.lifecycle)
            assertNull(terminal.snapshot)
            assertTrue(terminal.fallbackText.contains("420"))
        }
    }

    @Test
    fun rejectedPatchLinesStillConsumeTheNativeByteBudget() {
        val pad = "x".repeat(14 * 1024)
        val rejectedPatch = """{"op":"patch","ops":[{"op":"add","path":"/data/deep/path","value":"$pad"}]}"""
        val lines = blueprintVectorLines.take(2) + List(5) { rejectedPatch } + blueprintVectorLines.drop(2)
        val terminal = GenUiStreamReducer(surfaceId = "s_budget").rebuildFromFullText(lines.joinToString("\n"))
        assertNull(terminal.snapshot)
        assertTrue("total_bytes_exceeded" in terminal.diagnostics.codes)
    }

    @Test
    fun normalizedReplayRequiresASequenceForEveryEvent() {
        val reducer = GenUiStreamReducer(surfaceId = "s_replay", honorIncomingSeq = true)
        reducer.applyNormalizedLine(blueprintVectorLines[0])
        val preview = reducer.currentState().snapshot
        reducer.applyNormalizedLine(blueprintVectorLines[1].replace("\"seq\":1,", ""))
        assertEquals(preview, reducer.currentState().snapshot)
        assertTrue(reducer.currentState().needsFullRebuild)
        blueprintVectorLines.drop(1).forEach(reducer::applyNormalizedLine)
        assertNull(reducer.finish(succeeded = true).snapshot)
    }

    @Test
    fun nativeToolRequiresTheDeclaredTopLevelFieldsAndTypes() {
        val valid = """{"fallback":"摘要","nodes":[{"id":"root","type":"Text","text":"正文"}],"data":{}}"""
        val invalid = mapOf(
            "permission field" to valid.replace("\"data\":{}", "\"data\":{},\"bypassApproval\":true"),
            "fallback type" to valid.replace("\"摘要\"", "false"),
            "computed type" to valid.replace("\"data\":{}", "\"data\":{},\"computed\":[]"),
            "height type" to valid.replace("\"data\":{}", "\"data\":{},\"initialHeight\":\"220\""),
        )
        assertTrue(GenUiStreamReducer.fromRenderNativeToolInput(valid, "s").valid)
        val unexpectedlyValid = invalid.filterValues { GenUiStreamReducer.fromRenderNativeToolInput(it, "s").valid }
        assertEquals(emptySet(), unexpectedlyValid.keys)
    }

    @Test
    fun actionsRequireAnExplicitFieldListAndEmptyTabsFallBackOnFirstValidation() {
        val action = """{"fallback":"摘要","nodes":[{"id":"root","type":"ActionBar","label":"发送","action":"ask"%s}],"data":{}}"""
        val invalid = listOf(
            action.replace("%s", ""),
            action.replace("%s", """, "fields":{}"""),
            action.replace("%s", """, "fields":["missing"]"""),
            """{"fallback":"摘要","nodes":[{"id":"root","type":"Card","children":["tabs"]},{"id":"tabs","type":"Tabs","tabs":[{"id":"a","label":"A","child":"missing"}]}],"data":{}}""",
        )
        assertTrue(GenUiStreamReducer.fromRenderNativeToolInput(action.replace("%s", """, "fields":[]"""), "s").valid)
        assertEquals(emptyList(), invalid.filter { GenUiStreamReducer.fromRenderNativeToolInput(it, "s").valid })
    }

    @Test
    fun formulasRejectUnsafeWholeUnitValuesWithoutDisablingDecimalArithmetic() {
        val computed = mapOf(
            "unsafeLiteral" to GenUiNativeContract.json.parseToJsonElement("""{"fn":"add","args":[9007199254740992,1]}"""),
            "unsafeResult" to GenUiNativeContract.json.parseToJsonElement("""{"fn":"add","args":[9007199254740991,1]}"""),
            "overflow" to GenUiNativeContract.json.parseToJsonElement("""{"fn":"add","args":[9223372036854775807,1]}"""),
            "unsafeReference" to GenUiNativeContract.json.parseToJsonElement("""{"ref":"/data/large"}"""),
            "decimal" to GenUiNativeContract.json.parseToJsonElement("""{"fn":"div","args":[7,4]}"""),
        )
        val result = GenUiFormulaEngine.evaluate(mapOf("large" to JsonPrimitive(Long.MAX_VALUE)), computed)
        assertEquals(setOf("unsafeLiteral", "unsafeResult", "overflow", "unsafeReference"), result.errors.keys)
        assertEquals(1.75, result.values["decimal"]?.jsonPrimitive?.doubleOrNull)
    }

    @Test
    fun formulaErrorsReportUnavailableAndSelectiveRecomputeSkipsUnrelated() {
        val data = mapOf(
            "a" to JsonPrimitive(10),
            "b" to JsonPrimitive(0),
            "c" to JsonPrimitive(5),
        )
        val computed = mapOf(
            "ratio" to buildJsonObject {
                put("fn", "div")
                put("args", buildJsonArray {
                    add(buildJsonObject { put("ref", "/data/a") })
                    add(buildJsonObject { put("ref", "/data/b") })
                })
            },
            "doubledC" to buildJsonObject {
                put("fn", "mul")
                put("args", buildJsonArray {
                    add(JsonPrimitive(2))
                    add(buildJsonObject { put("ref", "/data/c") })
                })
            },
        )
        val res = GenUiFormulaEngine.evaluate(data, computed)
        assertTrue(res.hasError)
        assertEquals(GenUiNativeContract.FORMULA_ERROR_DISPLAY_TEXT, res.errors["ratio"])
        assertEquals(10, res.values["doubledC"]?.jsonPrimitive?.intOrNull)

        // Change only c -> only doubledC is recomputed
        val incremental = GenUiFormulaEngine.evaluate(
            data = data + ("c" to JsonPrimitive(7)),
            computed = computed,
            previousValues = res.values,
            previousErrors = res.errors,
            changedDataKeys = setOf("c"),
        )
        assertEquals(listOf("doubledC"), incremental.affectedComputedKeys)
        assertEquals(14, incremental.values["doubledC"]?.jsonPrimitive?.intOrNull)
        assertEquals(GenUiNativeContract.FORMULA_ERROR_DISPLAY_TEXT, incremental.errors["ratio"])
    }

    @Test
    fun validateAndAutoFixIsIdempotentAndDegradesUnsealedOrBrokenGraphs() {
        val messy = GenUiSurfaceSnapshot(
            surfaceId = "s_fix",
            fallback = "摘要文字",
            nodes = linkedMapOf(
                "root" to buildJsonObject {
                    put("type", "Card")
                    put("children", buildJsonArray {
                        add(JsonPrimitive("intro"))
                        add(JsonPrimitive("intro")) // duplicate child ref
                        add(JsonPrimitive("missingChild")) // missing decorative ref
                        add(JsonPrimitive("unknownDisplay"))
                        add(JsonPrimitive("badChart"))
                    })
                },
                "intro" to buildJsonObject { put("type", "Text"); put("text", "你好") },
                "unknownDisplay" to buildJsonObject { put("type", "FancyBanner"); put("text", "促销说明") },
                "badChart" to buildJsonObject { put("type", "ChartBasic"); put("kind", "pie"); put("label", "趋势"); put("bind", "/data/pts") },
                "orphan" to buildJsonObject { put("type", "Text"); put("text", "孤立节点") },
            ),
            data = mapOf(
                "pts" to buildJsonArray {
                    add(buildJsonObject { put("x", "周一"); put("y", 10) })
                },
            ),
        )
        val first = GenUiValidator.validateAndAutoFix(messy, isSealed = true)
        assertTrue(first.valid)
        assertNotNull(first.snapshot)
        assertTrue(first.diagnostics.fixCount > 0)
        assertFalse("orphan" in first.snapshot!!.nodes)
        assertEquals("Text", first.snapshot!!.nodes["unknownDisplay"]?.get("type")?.jsonPrimitive?.content)
        assertEquals("Text", first.snapshot!!.nodes["badChart"]?.get("type")?.jsonPrimitive?.content)

        // Second pass must be strictly idempotent with 0 additional fixes
        val second = GenUiValidator.validateAndAutoFix(first.snapshot!!, isSealed = true)
        assertTrue(second.valid)
        assertEquals(first.snapshot, second.snapshot)
        assertEquals(0, second.diagnostics.fixCount)

        // Stream error/cancel withdraws interactive controls and degrades to fallback
        val aborted = GenUiStreamReducer(surfaceId = "s_abort")
        aborted.feedCumulativeText(blueprintVectorLines.take(3).joinToString("\n") + "\n")
        val end = aborted.finish(succeeded = false)
        assertNull(end.snapshot)
        assertEquals(GenUiSurfaceLifecycle.FALLBACK, end.lifecycle)
        assertTrue(end.fallbackText.contains("420"))
    }

    @Test
    fun semanticPlanner2AllowsAutonomousDecisionAndBlocksPlainProseOrCasualChat() {
        val setting = GenerativeUiSetting(enabled = true, enableSemanticGeneration = true)
        val decisionTurn = listOf(userMessage("帮我对比北京和上海两天出差预算方案，我来调整每晚住宿预算"))
        assertTrue(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, decisionTurn))
        val decisionPrompt = GenerativeUiPlanner.buildPrompt(
            setting = setting,
            messages = decisionTurn,
            hasNativeUiTool = true,
        )
        assertTrue(decisionPrompt.contains("render_native_ui"))

        // Plain-text request, casual greeting, simple fact, disabled switch, competing surface -> zero card
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("只用文字解释一下什么是量子纠缠"))))
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("你好"))))
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, listOf(userMessage("什么是 HTTP"))))
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting.copy(enableSemanticGeneration = false), decisionTurn))
        assertFalse(GenerativeUiPlanner.shouldOfferAutonomousNativeUi(setting, decisionTurn, hasCompetingPrimarySurface = true))
    }

    @Test
    fun singleTurnArbiterStagesDirectBindingAsDelayedFallbackSoNativeUiCanWin() {
        val owner = GenUiTurnOwnerKey("conv-1", "branch-1", "user-1")
        val arbiter = GenUiTurnArbiter(owner)

        // Business tool stages a static direct-binding fallback without locking SHOWN
        val staged = arbiter.stageDirectBindingFallback(
            sourceId = "call-cal",
            candidateSurfaceId = "surf-cal",
            surfaceJson = """{"v":2,"surfaceId":"surf-cal"}""",
            revision = 1,
        )
        assertTrue(staged.granted)
        assertTrue(staged.held)
        assertEquals(GenUiTurnLockPhase.IDLE, staged.phase)
        assertTrue(arbiter.hasStagedFallback())

        // Model-authored render_native_ui in the same turn wins over staged static template
        val nativeWin = arbiter.markShown(GenUiSurfaceSourceKind.NATIVE_UI, "call-render", "surf-render", shownRevision = 1)
        assertTrue(nativeWin.granted)
        assertEquals(GenUiSurfaceSourceKind.NATIVE_UI, nativeWin.winnerKind)
        assertFalse(arbiter.hasStagedFallback())
        assertNull(arbiter.commitStagedFallbackIfIdle())

        // Checkpoint round-trip preserves winner & phase
        val restored = GenUiTurnArbiter(owner, GenUiTurnCheckpoint.fromJsonString(arbiter.checkpoint().toJsonString()))
        val late = restored.reserve(GenUiSurfaceSourceKind.NATIVE_UI, "call-late", "surf-late")
        assertTrue(late.alreadyHandled)

        // When no model-authored surface is produced, delayed fallback commits cleanly at turn end
        val fallbackArbiter = GenUiTurnArbiter(owner)
        fallbackArbiter.stageDirectBindingFallback("call-cal-2", "surf-cal-2", """{"v":2,"surfaceId":"surf-cal-2"}""", 1)
        val committed = assertNotNull(fallbackArbiter.commitStagedFallbackIfIdle())
        assertEquals("call-cal-2", committed.sourceId)
        assertEquals("surf-cal-2", committed.surfaceId)
        assertEquals(GenUiTurnLockPhase.SEALED, fallbackArbiter.checkpoint().phase)
        assertEquals(GenUiSurfaceSourceKind.TOOL_DIRECT_BINDING, fallbackArbiter.checkpoint().winnerKind)
    }

    @Test
    fun directBindersCoverTrustedExecutorsAndRejectFailures() {
        val calJson = """{"ok":true,"events":[{"event_id":"e1","title":"产品评审","start_at":"2026-12-14T10:00:00+08:00","end_at":"2026-12-14T11:00:00+08:00","all_day":false}]}"""
        val iosCal = GenUiToolDirectBinder.bindToolResult("calendar_events_list", "ios", calJson, "看我明天日程", "s_cal", "m1", "c1")
        val macCal = GenUiToolDirectBinder.bindToolResult("plugin__apple_schedule__list_events", "macos", calJson, "看我明天日程", "s_cal", "m1", "c1")
        assertNotNull(iosCal)
        assertNotNull(macCal)
        assertEquals("Timeline", iosCal.nodes["schedule"]?.get("type")?.jsonPrimitive?.content)

        val todoJson = """{"ok":true,"todos":[{"id":"t1","title":"买机票","completed":false},{"id":"t2","title":"订酒店","completed":true}]}"""
        val todo = GenUiToolDirectBinder.bindToolResult("todo_list", "ios", todoJson, "看看待办", "s_todo", "m2", "c2")
        assertNotNull(todo)
        assertEquals("Checklist", todo.nodes["todos"]?.get("type")?.jsonPrimitive?.content)

        val searchJson = """{"ok":true,"query":"降噪耳机","results":[{"title":"Sony XM6 评测","url":"https://example.com/a","source":"example.com"},{"title":"Bose QC Ultra 对比","url":"https://example.org/b","source":"example.org"}]}"""
        // No filter/compare cue -> null (stays prose)
        assertNull(GenUiToolDirectBinder.bindToolResult("search_web", "macos", searchJson, "查一下降噪耳机", "s_search", "m3", "c3"))
        // With compare/filter cue -> source selector card
        val search = GenUiToolDirectBinder.bindToolResult("search_web", "macos", searchJson, "帮我对比筛选降噪耳机来源", "s_search", "m3", "c3")
        assertNotNull(search)

        val weatherJson = """{"ok":true,"location":"上海","temperature_celsius":18,"condition":"多云","observed_at":"2026-12-13T10:00:00+08:00","forecast":[{"date":"2026-12-13","condition":"多云","high_celsius":19,"low_celsius":12,"precipitation_chance_percent":20},{"date":"2026-12-14","condition":"小雨","high_celsius":15,"low_celsius":9,"precipitation_chance_percent":75}],"attribution":{"service":"Apple Weather","legal_text":"WeatherKit"}}"""
        assertNotNull(GenUiToolDirectBinder.bindToolResult("weather_read", "ios", weatherJson, "上海天气", "s_w", "m4", "c4"))
        assertNull(GenUiToolDirectBinder.bindToolResult("weather_read", "macos", weatherJson, "上海天气", "s_w", "m4", "c4"))

        // Failed or empty tool output never masquerades as success
        assertNull(GenUiToolDirectBinder.bindToolResult("calendar_events_list", "ios", """{"ok":false,"events":[]}""", "看日程", "s_f", "m5", "c5"))
        assertNull(GenUiToolDirectBinder.bindToolResult("todo_list", "ios", """{"ok":true,"todos":[]}""", "看待办", "s_e", "m6", "c6"))
        assertNull(GenUiToolDirectBinder.bindToolResult("todo_list", "ios", todoJson, "看待办", "s_off", "m7", "c7", enabled = false))
    }

    private fun userMessage(text: String) = UIMessage(
        role = MessageRole.USER,
        parts = listOf(UIMessagePart.Text(text)),
    )
}
