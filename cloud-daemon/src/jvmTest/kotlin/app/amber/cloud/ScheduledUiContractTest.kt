package app.amber.cloud

import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.ScheduleSummaryDto
import app.amber.cloud.orchestration.*
import java.nio.file.Files
import kotlinx.serialization.json.*
import kotlin.test.*

class ScheduledUiContractTest {
    private val item = CloudWorkItemRecord(
        workItemId = "work:test", batchId = "batch", scopeKey = "scope", taskKey = "key", taskFingerprint = "hash",
        title = "test", brief = "brief", targetNode = ExecutionTargetNode.CloudSubagent(""), workerSessionId = null,
        state = WorkItemState.WORKING, slotHeld = true, lastActivityAtMs = 0, sourceProvenance = emptyList(),
        createdAtMs = 0, updatedAtMs = 0, scheduledUi = ScheduledUiRun("s", 12, 0, null),
    )
    private fun obj(text: String) = Json.parseToJsonElement(text).jsonObject
    private val root = """{"id":"root","type":"Text","bind":"/data/focus"}"""
    private fun input(nodes: String = root, value: String = "今天休假") =
        obj("""{"nodes":[$nodes],"data":{"focus":"$value"},"fallback":"**摘要**"}""")

    @Test fun rejectsActiveContentShadowValuesInvalidPathsAndHostSpoofing() {
        for (type in listOf("Button","Action","ActionBar","Input","TextField","Form","Switch","Toggle","Slider",
            "WebView","Html","Script","Live","Image","Video","Audio","MediaImage","Unknown")) {
            assertFails(type) { ScheduledUi.seal(item, input(root.replace("Text", type))) }
        }
        for (field in listOf("action","text","html","src","onClick","taskId","timestamp","live","url")) {
            assertFails(field) { ScheduledUi.seal(item, input(root.dropLast(1) + ""","$field":"x"}""")) }
        }
        for (path in listOf("/computed/focus", "focus", "/data/focus/a", "/data/__proto__", "/data/constructor", "/data/")) {
            assertFails(path) { ScheduledUi.template(obj("""{"nodes":[${root.replace("/data/focus", path)}]}""")) }
        }
        for (invalid in listOf("file:///Users/name/secrets", "<script>x</script>", "sk-1234567890abcdef")) {
            assertFails { ScheduledUi.seal(item, input(value = invalid)) }
        }
        for (bad in listOf("root", "surfaceId", "mode", "sourceMessageId", "revision", "taskTitle", "computed")) {
            assertFails { ScheduledUi.seal(item, JsonObject(input() + (bad to JsonPrimitive("fake")))) }
        }
        assertFails { ScheduledUi.seal(item, input().let { JsonObject(it + ("fallback" to JsonPrimitive(" "))) }) }
        assertFails { ScheduledUi.template(input()) }
    }

    @Test fun appleWireSampleUsesCommonComponentsAndSafeLinks() {
        val input = obj("""{"nodes":[{"id":"root","type":"Card","title":"晨报","children":["badges","plan","link"]},
            {"id":"badges","type":"BadgeRow","bind":"/data/tags"},
            {"id":"plan","type":"Timeline","bind":"/data/events"},
            {"id":"link","type":"Text","bind":"/data/link"}],
            "data":{"tags":["晴",{"label":"提醒"}],"events":[{"title":"会议","start_at":"09:00"}],"link":"http://example.org"},
            "fallback":"[查看](https://example.org)"}""")
        val snapshot = ScheduledUi.seal(item, input)
        println("AppleSample=$snapshot")
        assertTrue(ScheduledUi.reusable(ScheduledUi.layoutFrom(snapshot, item.workItemId)))
        fun changed(from: String, to: String) = ScheduledUi.seal(item, obj(input.toString().replace(from, to)))
        for (text in listOf("晴".repeat(13), "今天 9 点要开会", "今早有两场会议，带上资料")) {
            assertFalse(ScheduledUi.reusable(ScheduledUi.layoutFrom(changed("晨报", text), item.workItemId)))
        }
        changed("晨报", "晴".repeat(96))
        assertFails { changed("晨报", "晴".repeat(97)) }
        assertFails { changed("Card", "Row") }
        assertFails { changed("Card", """Callout","subtitle":"旧值""") }
        for (key in listOf("detail","location")) assertFails { changed("start_at", key) }
        for (url in listOf("smb://host","ftp://host","vbscript:x","data: text/plain,body")) {
            assertFails { changed("http://example.org", url) }
        }
    }

    @Test fun treeAndUtf8LimitsAreAppliedToCompletePayloads() {
        fun depth(n: Int) = (1 until n).joinToString(",") {
            """{"id":"n$it","type":"Stack","children":["n${it+1}"]}"""
        }.replace("\"n1\"", "\"root\"") + "," + root.replace("root", "n$n")
        fun width(n: Int) = """{"id":"root","type":"Stack","children":[${(1 until n).joinToString { "\"c$it\"" }}]},""" +
            (1 until n).joinToString { root.replace("root", "c$it") }
        ScheduledUi.seal(item, input(depth(8)))
        ScheduledUi.seal(item, input(width(64)))
        for (nodes in listOf(depth(9), width(65), "$root,$root", root.replace("root", "wrong"),
            "$root,${root.replace("root","orphan")}", """{"id":"root","type":"Stack","children":["root"]}""",
            """{"id":"root","type":"Stack","children":["missing"]}""")) {
            assertFails { ScheduledUi.seal(item, input(nodes)) }
        }
        // 63 independent bindings keep both layouts structurally identical; only the byte budget changes.
        val leaves = (1..63).joinToString { i ->
            """{"id":"c$i","type":"Metric","label":"${"晴".repeat(96)}","bind":"/data/f$i"}"""
        }
        val nodes = width(64).substringBefore("},") + "}," + leaves
        fun layout(size: Int): JsonObject {
            val fields = (1..63).joinToString { """{"key":"f$it","description":"${"晴".repeat(size)}"}""" }
            return obj("""{"nodes":[$nodes],"fields":[$fields]}""")
        }
        ScheduledUi.template(layout(1))
        assertTrue(layout(100).toString().toByteArray().size > 32 * 1024)
        assertFails { ScheduledUi.template(layout(100)) }
        assertFails { ScheduledUi.seal(item, input(value = "晴".repeat(22000))) }
        val ok = ScheduledUi.seal(item, input(value = "晴".repeat(21000)))
        assertEquals(21000, ok.getValue("data").jsonObject.getValue("focus").jsonPrimitive.content.length)
    }

    @Test fun morningCardIsNormalizedAndOnlyCurrentTypedDataCanFillIt() {
        val first = obj("""{
            "nodes":[{"id":"root","type":"Stack","children":["title","plan","metric"]},
                     {"id":"title","type":"Text","style":"title","bind":"/data/focus"},
                     {"id":"plan","type":"Timeline","label":"日程","bind":"/data/events"},
                     {"id":"metric","type":"Metric","label":"天气","bind":"/data/weather"}],
            "data":{"focus":"休假","events":[{"title":"已交接","all_day":false,"start_at":"11:00","end_at":"12:00"}],"weather":-3},
            "fallback":"**休假**"}""")
        val snapshot = ScheduledUi.seal(item, first)
        assertEquals(JsonPrimitive("root"), snapshot["root"])
        assertFalse("id" in snapshot.getValue("nodes").jsonObject.getValue("title").jsonObject)
        val template = ScheduledUi.layoutFrom(snapshot, item.workItemId)
        assertFalse("已交接" in template.toString())
        assertEquals(listOf("string", "array", "number"),
            template.getValue("fields").jsonArray.map { it.jsonObject.getValue("type").jsonPrimitive.content })
        val frozen = item.copy(scheduledUi = item.scheduledUi!!.copy(template = template))
        val fill = obj("""{"data":{"focus":"出门","events":[],"weather":0},"fallback":"今天出门"}""")
        val next = ScheduledUi.seal(frozen, fill)
        assertEquals(snapshot["nodes"], next["nodes"])
        assertFalse("休假" in next.toString())
        assertFails { ScheduledUi.seal(frozen, first) }
        for (value in listOf("""{"events":[], "weather":5}""", """{"focus":"a","events":[],"weather":"cold"}""",
            """{"focus":"a","events":[{"title":"a","action":"click"}],"weather":5}""")) {
            assertFails { ScheduledUi.seal(frozen, JsonObject(fill + ("data" to obj(value)))) }
        }
    }

    @Test fun versionSlotAndOwnershipGateAdoptionOnRestart() {
        val dir = Files.createTempDirectory("sched-cas").toFile()
        try {
            val snapshot = ScheduledUi.seal(item, input())
            val done = item.copy(state = WorkItemState.COMPLETED, uiSnapshot = snapshot)
            val claimed = ScheduleSummaryDto(id = "s", name = "morning", rule = "daily",
                lastSlotEpochSec = 12, running = true, lastWorkItemId = item.workItemId)
            for (stored in listOf(claimed, claimed.copy(uiTemplateRevision = 1), claimed.copy(lastSlotEpochSec = 13),
                claimed.copy(uiTemplateDisabled = true), claimed.copy(rule = "once"), claimed.copy(id = "other"))) {
                dir.resolve("schedules.json").writeText(Json.encodeToString(listOf(stored)))
                CloudGatewayState(dir).use { state ->
                    state.reconcileSchedulesOnRestart(false, { done })
                    state.reconcileSchedulesOnRestart(false, { done })
                    val after = state.getSchedule(stored.id)!!
                    val expected = stored == claimed
                    assertEquals(expected, after.uiTemplate != null)
                    assertEquals(if (expected) 1 else stored.uiTemplateRevision, after.uiTemplateRevision)
                    assertFalse(after.running)
                }
            }
        } finally { dir.deleteRecursively() }
    }

    @Test fun oldRecordsAndTextReportHashStayCompatible() {
        val old = Json.decodeFromString<ScheduleSummaryDto>("""{"id":"s","name":"n","rule":"daily"}""")
        assertNull(old.uiTemplate)
        assertEquals(0, old.uiTemplateRevision)
        assertFalse(old.uiTemplateDisabled)
        val hash = OrchestrationHash.sha256Hex("work:test\ncompleted\nsummary\n\n")
        val legacy = Json.decodeFromString<WorkerSettlementReport>(
            """{"workItemId":"work:test","outcome":"completed","summary":"summary","contentSha256":"$hash"}""")
        assertNull(legacy.uiSnapshot)
        assertEquals(hash, WorkerSettlementReport("work:test","completed","summary",uiSnapshot = ScheduledUi.seal(item, input())).contentSha256)
        assertNull(item.copy(state = WorkItemState.COMPLETED, uiSnapshot = JsonPrimitive("malformed")).validatedUiSnapshot())
    }
}
