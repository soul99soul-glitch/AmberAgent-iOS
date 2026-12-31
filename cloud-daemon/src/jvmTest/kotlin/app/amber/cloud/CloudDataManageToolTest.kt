package app.amber.cloud

import app.amber.ai.ui.UIMessage
import app.amber.cloud.agents.AgentProfile
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.*
import app.amber.cloud.orchestration.*
import app.amber.cloud.runtime.CloudAgentKernel
import app.amber.cloud.runtime.CloudModelClient
import app.amber.core.model.Conversation
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import io.ktor.client.request.*
import io.ktor.client.statement.bodyAsText
import io.ktor.server.testing.testApplication
import kotlinx.coroutines.withContext
import kotlinx.serialization.json.*
import java.nio.file.Files
import kotlin.test.*

class CloudDataManageToolTest {
    @Test
    fun terminalReceiptSurvivesEitherDeliveryOrder() {
        val dir = Files.createTempDirectory("return-phase").toFile()
        val gateway = CloudGatewayState(dir)
        fun pair(name: String): PairedDevice {
            val paired = gateway.pairDevice(gateway.issuePairingTicket(), "macos", name) as CloudGatewayState.PairResult.Success
            return gateway.findDeviceById(paired.deviceId)!!
        }
        try {
            val actor = pair("Desk")
            val other = pair("Other")
            for (phase in listOf("failed", "cancelled")) for (receiptFirst in listOf(true, false)) {
                val id = "rt-$phase-$receiptFirst"
                val tasks = gateway.crossDeviceTasks
                fun deliver(from: PairedDevice, req: HandoffCreateRequest) {
                    assertIs<HandoffCreateOutcome.Created>(gateway.handoffStore.create(from, req) { tasks.handoff(it, "Desk") })
                }
                deliver(actor, HandoffCreateRequest(roundtripId = id, targetDeviceId = other.id,
                    sourceConversationId = "source", autoReturn = true, summary = "请处理"))
                val receipt = HandoffCreateRequest(kind = "return_result", roundtripId = id, targetDeviceId = actor.id,
                    targetConversationId = "source", summary = "说明", phase = if (receiptFirst) phase else null)
                if (receiptFirst) deliver(other, receipt)
                tasks.progress(other, id, false, TaskProgress(phase))
                if (!receiptFirst) deliver(other, receipt)
                val result = assertNotNull(tasks.payload(actor, id, false))
                assertEquals(JsonPrimitive(phase), result["phase"])
                assertEquals(JsonPrimitive("说明"), result.getValue("result").jsonObject["summary"])
            }
        } finally {
            gateway.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun confirmedChangesRespectSelectionRecipeVersionsAndRecipientPrivacy() = kotlinx.coroutines.runBlocking {
        val dir = Files.createTempDirectory("data-manage-p1").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> UIMessage.assistant("{}") }, masterSecretOverride = "data-tests")
        val gateway = kernel.gatewayState
        fun pair(name: String): PairedDevice {
            val paired = gateway.pairDevice(gateway.issuePairingTicket(), "macos", name) as CloudGatewayState.PairResult.Success
            return gateway.findDeviceById(paired.deviceId)!!
        }
        try {
            val actor = pair("Desk")
            val other = pair("Other")
            val primary = PRIMARY_CONVERSATION_ID.toString()
            val dialogue = kernel.orchestrationStore.dialogue
            val input = DialogueInput("input-1", actor.id, "owner-1", "message", "整理", "personal", conversationId = primary)
            dialogue.accept(input, "unique")
            val tools = kernel.toolRegistry
            var approved = false
            tools.confirmControl = { _, _, _ -> approved }
            suspend fun request(domain: String, action: String, id: String = "", values: String = "{}", ids: List<String>? = null) =
                withContext(RouterTurnAuthContext(true, primary, nativeInputId = input.id)) {
                    tools.executeGate("data_manage", buildJsonObject {
                        put("domain", domain); put("action", action); put("id", id)
                        put("values", Json.parseToJsonElement(values))
                        ids?.let { put("ids", JsonArray(it.map(::JsonPrimitive))) }
                    }, principal = CloudPrincipal.OwnerUser(actor.id, "c3"), autoApproveWrites = true).jsonObject
                }
            val statuses = mapOf("a" to "done", "b" to "archived", "c" to "open", "d" to "done")
            gateway.todoSyncStore.mergeBatch(actor, statuses.map { (id, status) ->
                SyncTodoItem(id, "任务$id", status = status, updatedAtMs = 10)
            })
            val selection = listOf("a", "b", "c")
            assertEquals(JsonPrimitive("approval_required"), request("todo", "clear_completed", ids = selection)["error"])
            assertEquals(JsonPrimitive("approval_required"), request("device", "revoke", other.id, """{"approved":true}""")["error"])
            assertEquals(JsonPrimitive("approval_required"), request("device", "unpair", other.id)["error"])
            assertEquals(true, gateway.findDeviceById(other.id)?.trustedApprovalSurface)
            approved = true
            assertEquals(JsonPrimitive(false), request("todo", "clear_completed", ids = emptyList())["ok"])
            assertEquals(JsonPrimitive(true), request("todo", "clear_completed", ids = selection)["ok"])
            val items = gateway.todoSyncStore.listSince().items
            assertEquals("a", items.single { it.deletedAtMs != null }.id)
            assertEquals("archived", items.single { it.id == "b" }.status)
            assertEquals(JsonPrimitive("unchanged"), request("todo", "clear_completed", ids = selection)["status"])

            val workId = "work:" + "b".repeat(24)
            val task = CloudWorkItemRecord(workId, "b", "s", "t", "fp", "文件测试", "交付",
                ExecutionTargetNode.CloudSubagent(""), workerSessionId = null, state = WorkItemState.WORKING, slotHeld = true,
                lastActivityAtMs = 1, sourceProvenance = listOf(SourceMessageProvenance("s", "m", actor.id, "c3",
                    rawTextHash = "h", createdAtEpochMs = 1)), createdAtMs = 1, updatedAtMs = 1)
            kernel.orchestrationStore.upsertWorkItem(task)
            val files = kernel.taskWorkspace.directory(workId)
            files.resolve("report.txt").writeText("content")
            files.resolve("existing.txt").writeText("old")
            val rename = """{"path":"report.txt","name":"new.txt"}"""
            assertEquals(JsonPrimitive("task_active"), request("artifact", "rename", workId, rename)["error"])
            kernel.orchestrationStore.upsertWorkItem(task.copy(state = WorkItemState.COMPLETED, slotHeld = false))
            assertEquals(JsonPrimitive("name_conflict"), request("artifact", "rename", workId,
                """{"path":"report.txt","name":"existing.txt"}""")["error"])
            assertEquals("old", files.resolve("existing.txt").readText())
            assertEquals(JsonPrimitive("renamed"), request("artifact", "rename", workId, rename)["status"])
            assertEquals("content", files.resolve("new.txt").readText())
            val native = task.sourceProvenance.single().copy(channelId = "app", messageId = "native:" + input.id)
            val done = task.copy(state = WorkItemState.COMPLETED, slotHeld = false)
            kernel.orchestrationStore.upsertWorkItem(done.copy(sourceProvenance = listOf(native.copy(senderId = other.id))))
            assertEquals(JsonPrimitive("not_found"), request("artifact", "list", workId)["error"])
            kernel.orchestrationStore.upsertWorkItem(done.copy(sourceProvenance = listOf(native)))
            val newPath = """{"path":"new.txt"}"""
            approved = false
            assertEquals(JsonPrimitive("download_ready"), request("artifact", "export", workId, newPath)["status"])
            assertEquals(JsonPrimitive("approval_required"), request("artifact", "delete", workId, newPath)["error"])
            assertTrue(files.resolve("new.txt").exists())
            approved = true
            assertEquals(JsonPrimitive("deleted"), request("artifact", "delete", workId, newPath)["status"])
            assertFalse(files.resolve("new.txt").exists())

            val incoming = gateway.handoffStore.create(other, HandoffCreateRequest(summary = "资料", targetDeviceId = actor.id))
                as HandoffCreateOutcome.Created
            val handoff = incoming.item.id
            assertEquals(JsonPrimitive(true), request("inbox", "mark_read", handoff)["item"]?.jsonObject?.get("read"))
            assertEquals(JsonPrimitive(true), request("inbox", "archive", handoff)["ok"])
            assertEquals(JsonPrimitive(0), request("inbox", "list")["total"])
            assertEquals(JsonPrimitive(true), request("inbox", "resolve", handoff)["item"]?.jsonObject?.get("resolved"))
            assertNotNull(gateway.handoffStore.getForTarget(handoff, actor))
            assertNull(gateway.handoffStore.inboxState(handoff, other, "read"))
            assertEquals(JsonPrimitive("unsupported"), request("inbox", "approve", handoff)["error"])

            kernel.conversationStorage.saveConversation(Conversation(PRIMARY_CONVERSATION_ID, DEFAULT_ASSISTANT_ID, messageNodes = emptyList()))
            request("conversation", "rename", primary, """{"title":"主对话"}""")
            request("conversation", "pin", primary)
            val saved = assertNotNull(kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID))
            assertEquals("主对话", saved.title)
            assertTrue(saved.isPinned)
            dialogue.append(DialogueEvent("only-me", "assistant_reply", "assistant", "保密正文", "x",
                conversationId = primary, privateAudienceOnly = true, audienceOwnerId = actor.id))
            val export = request("conversation", "export", primary).toString()
            assertTrue(export.contains("整理"))
            assertFalse(export.contains("保密正文"))
            assertEquals(JsonPrimitive("unsupported"), request("conversation", "delete", primary)["error"])
            assertEquals(JsonPrimitive("not_found"), request("artifact", "read", "unowned")["error"])

            approved = false
            val blocks = assertNotNull(tools.blocks)
            val source = """{"schema":"amber.recipe.v2","steps":[{"id":"one","tool":"history_search"}]}"""
            val initial = blocks.manage("main", "recipe_write", buildJsonObject {
                put("name", "demo"); put("recipe", Json.parseToJsonElement(source))
            }, false)
            val first = initial.getValue("hash")
            val updated = source.replace("history_search", "history_fetch")
            val second = request("recipe", "update", "demo", """{"expected_hash":$first,"recipe":$updated}""").getValue("hash")
            assertEquals(JsonPrimitive("hash_mismatch"), request("recipe", "rollback", "demo", """{"expected_hash":$first}""")["error"])
            val stopped = request("recipe", "disable", "demo", """{"expected_hash":$second}""").getValue("hash")
            assertNull(blocks.read("main", "recipe", "demo"))
            val restored = request("recipe", "rollback", "demo", """{"expected_hash":$stopped}""").getValue("hash")
            assertNull(blocks.read("main", "recipe", "demo"))
            val enabled = request("recipe", "enable", "demo", """{"expected_hash":$restored}""")
            assertEquals(first, enabled["hash"])
            assertEquals(Json.parseToJsonElement(source).jsonObject, assertNotNull(blocks.read("main", "recipe", "demo")))
            assertEquals(JsonPrimitive(true), request("recipe", "delete", "demo", """{"expected_hash":$first}""")["ok"])
            assertFalse("demo" in blocks.names("main", "recipe"))
            approved = true
            request("device", "revoke", other.id)
            assertEquals(false, gateway.findDeviceById(other.id)?.trustedApprovalSurface)
            request("device", "unpair", other.id)
            assertNull(gateway.findDeviceById(other.id))
        } finally {
            kernel.stopProactiveLoop()
            kernel.commitmentExtractor.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.supertagStore.close()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            gateway.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun nativeOwnerLifecycleAndRestorationDoesNotRedeliver() = testApplication {
        val dir = Files.createTempDirectory("data-manage").toFile()
        val kernel = CloudAgentKernel(dir, CloudModelClient { _, _ -> UIMessage.assistant("{}") }, masterSecretOverride = "data-tests")
        val gateway = kernel.gatewayState
        val device = gateway.pairDevice(gateway.issuePairingTicket(), platform = "macos", deviceName = "Desk") as CloudGatewayState.PairResult.Success
        val actor = gateway.findDeviceById(device.deviceId)!!
        val owner = CloudPrincipal.OwnerUser(actor.id, "c3")
        val dialogue = kernel.orchestrationStore.dialogue
        val primary = PRIMARY_CONVERSATION_ID.toString()
        application { configureCloudGateway(gateway, agentApi = AgentCentricApi(kernel)) }
        try {
            val input = DialogueInput("message-1", actor.id, "owner-1", "message", "整理", "personal", conversationId = primary)
            dialogue.accept(input, "unique")
            suspend fun request(domain: String, action: String, id: String, values: String = "{}") =
                withContext(RouterTurnAuthContext(true, primary, nativeInputId = input.id)) {
                    kernel.toolRegistry.executeGate("data_manage", buildJsonObject {
                        put("domain", domain); put("action", action); put("id", id)
                        put("values", Json.parseToJsonElement(values))
                    }, principal = owner, autoApproveWrites = true).jsonObject
                }
            val rename = request("device", "rename", actor.id, """{"name":"新名字"}""")
            assertEquals(JsonPrimitive(true), rename["ok"], rename.toString())
            assertEquals("新名字", gateway.findDeviceById(actor.id)?.name)
            val devices = request("device", "list", "").toString()
            assertFalse(devices.contains(device.token) || devices.contains(actor.tokenHash))
            gateway.todoSyncStore.mergeBatch(actor, listOf(SyncTodoItem("todo", "待办", status = "done", updatedAtMs = 10)))
            assertEquals(JsonPrimitive(true), request("todo", "archive", "todo")["ok"])
            val archived = gateway.todoSyncStore.listSince().items.single()
            assertEquals("archived", archived.status)
            assertNull(archived.deletedAtMs)
            assertEquals(JsonPrimitive(true), request("todo", "unarchive", "todo")["ok"])
            assertEquals("open", gateway.todoSyncStore.listSince().items.single().status)
            kernel.agentRegistry.save(owner, AgentProfile("demo", "首个助手"), 0)
            request("bot", "rename", "demo", """{"name":"专职助手"}""")
            assertEquals("专职助手", kernel.agentRegistry.get("demo")?.name)
            request("bot", "archive", "demo")
            assertNull(kernel.agentRegistry.get("demo"))
            request("bot", "unarchive", "demo")
            assertEquals("专职助手", kernel.agentRegistry.get("demo")?.name)
            val note = DialogueEvent("proactive:old", "proactive_message", "assistant", "公开提醒", "topic",
                conversationId = primary, proactive = ProactiveEventMeta("old", "insight:archive-test", "PUBLIC", "提醒"))
            assertTrue(dialogue.append(note))
            val original = dialogue.findEvent(note.id)!!
            suspend fun page() = Json.parseToJsonElement(client.get("/v2/dialogue/events?conversationId=$primary&after=${original.seq}") {
                bearerAuth(device.token); header("X-Amber-Dialogue-Version", "1")
            }.bodyAsText()).jsonObject
            request("note", "pin", "old")
            val pinnedPage = page()
            assertEquals(JsonPrimitive(true), pinnedPage.getValue("noteViews").jsonObject.getValue("old").jsonObject["pinned"])
            assertNull(pinnedPage["restoredProactiveEvents"])
            assertEquals(JsonPrimitive(true), request("note", "archive", "old")["ok"])
            assertEquals(JsonPrimitive(true), request("note", "unarchive", "old")["ok"])
            assertEquals(JsonPrimitive(true), request("note", "update", "old", """{"title":"改题","body":"新内容"}""")["ok"])
            request("note", "pin", "old")
            request("note", "mark_read", "old")
            val restored = page()
            val view = restored.getValue("noteViews").jsonObject.getValue("old").jsonObject
            assertEquals(JsonPrimitive(true), view["pinned"])
            assertEquals(JsonPrimitive(true), view["read"])
            assertEquals(JsonPrimitive("改题"), view["title"])
            assertTrue(restored.getValue("items").jsonArray.isEmpty())
            val event = restored.getValue("restoredProactiveEvents").jsonArray.single().jsonObject
            assertEquals(JsonPrimitive("新内容"), event["text"])
            assertEquals(original.seq, event.getValue("seq").jsonPrimitive.long)
            assertEquals(note.id, event.getValue("id").jsonPrimitive.content)
            assertEquals(original, dialogue.findEvent(note.id))
            val archivedNote = client.post("/v2/proactive/signals/old/feedback?conversationId=$primary") {
                bearerAuth(device.token)
                setBody("""{"action":"archive"}""")
            }
            assertEquals(200, archivedNote.status.value)
            assertEquals(JsonPrimitive("archive"), Json.parseToJsonElement(archivedNote.bodyAsText()).jsonObject["action"])
            assertEquals(setOf("old"), dialogue.dismissedSignalsIn(listOf("old")))
            assertTrue(kernel.proactiveEngine.restraintGate.statusSnapshot().mutedTopics.isEmpty())
            assertNull(page()["restoredProactiveEvents"])
            dialogue.recordProactiveDismissal("old", "mute_topic")
            assertEquals(JsonPrimitive(false), request("note", "unarchive", "old")["ok"])
            assertTrue(dialogue.append(note.copy(id = "proactive:secret", privateAudienceOnly = true, audienceOwnerId = "other")))
            assertEquals(JsonPrimitive(false), request("note", "read", "secret")["ok"])
            assertFalse(request("note", "list", "").toString().contains("secret"))
            assertTrue(gateway.unpairDevice(actor.id))
            assertEquals(JsonPrimitive(false), request("todo", "read", "todo")["ok"])
        } finally {
            kernel.stopProactiveLoop()
            kernel.commitmentExtractor.closeAndJoin()
            kernel.conversationTagger.closeAndJoin()
            kernel.supertagStore.close()
            kernel.agentRegistry.close()
            kernel.orchestrationStore.close()
            dir.deleteRecursively()
        }
    }
}
