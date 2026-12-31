package app.amber.cloud.runtime

import app.amber.cloud.agents.AgentProfile
import app.amber.cloud.agents.AgentRevisionConflict
import app.amber.cloud.agents.MAIN_AGENT_ID
import app.amber.cloud.channel.PRIMARY_CONVERSATION_ID
import app.amber.cloud.gateway.CloudGatewayState
import app.amber.cloud.gateway.PairedDevice
import app.amber.cloud.gateway.SyncTodoItem
import app.amber.cloud.gateway.publicSilentPool
import app.amber.cloud.gateway.isPublicMainLoop
import app.amber.cloud.gateway.isTrustedApprovalSurface
import app.amber.cloud.orchestration.OpenLoopRecord
import app.amber.cloud.orchestration.OpenLoopStore
import app.amber.cloud.config.CloudConfigurationManager
import app.amber.core.model.ConversationMemoryMode
import app.amber.cloud.orchestration.CloudPrincipal
import app.amber.cloud.orchestration.DialogueEventStore.NoteView
import app.amber.cloud.orchestration.RouterTurnAuthContext
import app.amber.cloud.orchestration.isPublicNote
import app.amber.cloud.security.CredentialRedactor
import app.amber.cloud.tasks.schema
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.serialization.json.*

internal object CloudDataManageTool {
    /** Called only from the management-authenticated storyline route. Never forward a caller-supplied domain. */
    suspend fun editStoryline(kernel: CloudAgentKernel, actor: PairedDevice, id: String, body: JsonObject): JsonObject {
        require(body.keys.all { it in setOf("action", "values", "revision") })
        require(body.text("action") in setOf("update", "unmute", "resume"))
        require(body["values"] is JsonObject)
        return CloudDataRequest(kernel, actor, buildJsonObject {
            put("domain", "storyline")
            put("id", id)
            body.forEach { (key, value) -> put(key, value) }
        }).execute()
    }

    fun definition(kernel: CloudAgentKernel) = CloudToolDefinition(
        name = "data_manage",
        description = "云端 todo、note、bot、device、schedule、inbox（限当前设备交接）、recipe、storyline、conversation（主时间线）、artifact（id 为任务编号，values.path 指定产物，已结束任务改名用 values.name，仅文件名）。先 list，再用 id + action，修改字段放 values。schedule.create 用 name、prompt、rule，可带 ui_template 或 ui_template_disabled。schedule.get/read 读取布局，update 可选一项 ui_template（nodes 数组，固定 root，展示仅 bind=/data/字段，禁止动作与静态 text）、reset_ui_template:true、ui_template_disabled 布尔值。todo.clear_completed、note.clear 须明确给 ids（1–50 条）。device.revoke 仅撤销审批和管理权，unpair 解除配对。recipe 修改需 values.expected_hash。不能代批。",
        highRisk = false, effect = ToolEffect.SIDE_EFFECT, ownerOnly = true,
        parameters = schema(
            """{"domain":{"type":"string"},"action":{"type":"string"},"id":{"type":"string"},
                "values":{"type":"object"},"state":{"type":"string","enum":["active","archived","all"]},
                "ids":{"type":"array","items":{"type":"string"},"minItems":1,"maxItems":50},
                "limit":{"type":"integer","minimum":1,"maximum":100},"revision":{"type":"integer"}}""",
            "domain", "action",
        ),
    ) { args ->
        val auth = currentCoroutineContext()[RouterTurnAuthContext]
        val input = auth?.nativeInputId?.let(kernel.orchestrationStore.dialogue::findById)
        val primary = PRIMARY_CONVERSATION_ID.toString()
        val actor = input?.deviceId?.let(kernel.gatewayState::findDeviceById)
        if (auth == null || input == null || actor == null || !actor.isTrustedApprovalSurface(null) || !auth.ownerAuthorized || !auth.directPrivateOwnerTurn ||
            !auth.nativePrivateOwnerTurn || auth.isHubIsolated || auth.turnPrivacyState?.usedPrivateDeviceData == true ||
            input.kind != "message" || input.workItemId != null || input.parentRunId != null ||
            (input.conversationId ?: primary) != primary || input.privateAudienceOnly) {
            blockError("owner_required", false)
        } else try {
            CloudDataRequest(kernel, actor, args).execute()
        } catch (e: CancellationException) {
            throw e
        } catch (_: AgentRevisionConflict) {
            blockError("conflict", false)
        } catch (_: IllegalArgumentException) {
            blockError("invalid_arguments", false)
        } catch (_: Exception) {
            blockError("operation_failed", false)
        }
    }
}

private fun JsonObject.text(key: String): String = (get(key) as? JsonPrimitive)
    ?.takeIf { it.isString }?.content?.trim().orEmpty()

private class CloudDataRequest(
    private val kernel: CloudAgentKernel,
    private val actor: PairedDevice,
    private val args: JsonObject,
) {
    private val gateway = kernel.gatewayState
    private val action = args.text("action")
    private val id = args.text("id")
    private val values = args["values"]?.jsonObject ?: JsonObject(emptyMap())
    private val state = args.text("state").ifEmpty { "active" }
    private val limit = args["limit"]?.jsonPrimitive?.int ?: 50

    private fun safe(value: String): String {
        if ("PRIVATE KEY-----" in value) return CredentialRedactor.MASK
        return kernel.configurationManager?.safeAgentText(value) ?: CredentialRedactor.redact(value)
    }
    private fun matches(archived: Boolean) = state == "all" || archived == (state == "archived")
    private fun success(item: JsonObject, status: String = "ok") = buildJsonObject {
        put("ok", true); put("status", status); put("item", item)
    }
    private fun rows(items: List<JsonObject>) = buildJsonObject {
        put("ok", true); put("items", JsonArray(items.take(limit))); put("total", items.size)
    }
    private fun unsupported() = blockError("unsupported", false)
    private fun missing() = blockError("not_found", false)
    private fun selectedIds(): Set<String> {
        val ids = args["ids"] as? JsonArray ?: throw IllegalArgumentException()
        require(ids.size in 1..50)
        return ids.map { value ->
            require(value is JsonPrimitive && value.isString && value.content.isNotBlank())
            value.content
        }.toSet()
    }
    private fun fields(vararg allowed: String) {
        require(values.isNotEmpty() && values.keys.all { it in allowed })
    }
    private fun field(name: String, maxLength: Int) = safe(values.text(name)).also {
        require(it.isNotBlank() && it.length <= maxLength && it != CredentialRedactor.MASK)
    }

    suspend fun execute(): JsonObject {
        require(state in setOf("active", "archived", "all") && limit in 1..100)
        val creatingSchedule = action == "create" && args.text("domain") in setOf("schedule", "cron")
        if (!creatingSchedule && action !in setOf("list", "clear", "clear_completed", "sync_status", "sync_now")) require(id.isNotBlank())
        return when (args.text("domain")) {
            "todo" -> todo()
            "device" -> device()
            "bot" -> bot()
            "note" -> note()
            "schedule", "cron" -> schedule()
            "inbox" -> inbox()
            "conversation" -> conversation()
            "recipe" -> recipe()
            "storyline" -> storyline()
            "artifact" -> artifact()
            else -> unsupported()
        }
    }

    private fun todo(): JsonObject {
        val store = gateway.todoSyncStore
        fun row(t: SyncTodoItem) = buildJsonObject {
            put("id", safe(t.id)); put("title", safe(t.title)); put("status", t.status)
            put("pinned", (t.priority ?: 0) > 0); put("updatedAtMs", t.updatedAtMs)
            t.notes?.let { put("notes", safe(it)) }
            t.deletedAtMs?.let { put("deletedAtMs", it) }
        }
        if (action == "list") return rows(store.listSince().items.filter { it.deletedAtMs == null && matches(it.status == "archived") }.map(::row))
        if (action == "read") return store.listSince().items.firstOrNull { it.id == id && it.deletedAtMs == null }
            ?.let { success(row(it)) } ?: missing()
        if (action == "clear_completed") {
            val ids = selectedIds()
            val removed = store.clearCompleted(actor, ids)
            return success(buildJsonObject {
                put("deletedIds", JsonArray(removed.map { JsonPrimitive(safe(it)) }))
                put("skippedCount", ids.size - removed.size)
            }, if (removed.isEmpty()) "unchanged" else "ok")
        }
        if (action !in setOf("reopen", "pin", "unpin", "archive", "unarchive", "delete", "update", "complete")) return unsupported()
        val result = store.change(actor, id) { old ->
            when (action) {
                "pin" -> old.copy(priority = old.priority?.takeIf { it > 0 } ?: 1)
                "unpin" -> old.copy(priority = null)
                "archive" -> old.copy(status = "archived")
                "unarchive" -> if (old.status == "archived") old.copy(status = "open") else old
                "reopen" -> old.copy(status = "open")
                "complete" -> old.copy(status = "done")
                "delete" -> old.copy(deletedAtMs = kernel.clockMs())
                else -> {
                    fields("title", "notes", "status")
                    old.copy(
                        title = if ("title" in values) field("title", 200) else old.title,
                        notes = if ("notes" in values) field("notes", 2000) else old.notes,
                        status = if ("status" in values) values.text("status") else old.status,
                    )
                }
            }
        } ?: return missing()
        return success(row(result))
    }

    private fun device(): JsonObject {
        fun row(device: PairedDevice) = buildJsonObject {
            put("id", device.id); put("name", safe(device.name)); put("platform", device.platform)
            put("lastSeenAt", device.lastSeenAt)
            put("trustedApprovalSurface", device.trustedApprovalSurface)
            put("live", gateway.deviceToolMailbox.capabilitiesOf(device.id)?.live == true)
        }
        if (action == "list" || action == "sync_status") {
            val devices = gateway.loadDevicesStrict().filter { id.isEmpty() || it.id == id }
            return if (id.isNotEmpty() && devices.isEmpty()) missing() else rows(devices.map(::row))
        }
        if (action == "sync_now") {
            if (id.isNotBlank()) return unsupported()
            gateway.publishSyncHint("proactive", kernel.clockMs())
            return success(buildJsonObject { put("domain", "proactive"); put("completed", false) }, "refresh_requested")
        }
        if (action in setOf("revoke", "unpair", "unbind")) {
            if (values.isNotEmpty()) return unsupported()
            CloudConfigurationManager.requireManagementDevice(actor)
            return gateway.withPairedDevice(actor) {
                if (gateway.findDeviceById(actor.id)?.isTrustedApprovalSurface(null) != true) blockError("owner_required", false)
                else if (action == "revoke") gateway.revokeApprovalSurface(id)?.let { success(row(it)) } ?: missing()
                else if (gateway.unpairDevice(id)) success(buildJsonObject { put("id", id); put("unpaired", true) })
                else missing()
            } ?: blockError("owner_required", false)
        }
        if (action != "rename") return unsupported()
        fields("name")
        return when (val change = gateway.renameDevice(actor, id, field("name", 64))) {
            is CloudGatewayState.RenameDeviceOutcome.Renamed -> {
                change.snapshot?.let(gateway::publishDevicePresence)
                success(row(change.device))
            }
            CloudGatewayState.RenameDeviceOutcome.NotFound -> missing()
            CloudGatewayState.RenameDeviceOutcome.InvalidName -> blockError("invalid_name", false)
            CloudGatewayState.RenameDeviceOutcome.Unauthorized -> blockError("owner_required", false)
            CloudGatewayState.RenameDeviceOutcome.StoreUnavailable -> blockError("store_unavailable", false)
        }
    }

    private fun bot(): JsonObject {
        val registry = kernel.agentRegistry
        fun row(p: AgentProfile) = buildJsonObject {
            put("id", safe(p.id)); put("name", safe(p.name)); put("revision", p.revision)
            put("pinned", p.pinned); put("archived", p.archived)
            p.modelPreference?.let { put("model", safe(it)) }
        }
        if (action == "list") return rows(registry.profiles().filter { it.id != MAIN_AGENT_ID && matches(it.archived) }
            .sortedByDescending { it.pinned }.map(::row))
        val old = registry.stored(id)?.takeUnless { it.id == MAIN_AGENT_ID || it.deleted } ?: return missing()
        if (action == "read") return success(row(old))
        val revision = args["revision"]?.jsonPrimitive?.int ?: old.revision
        if (revision != old.revision) return blockError("conflict", false)
        val owner = CloudPrincipal.OwnerUser(actor.id, "c3")
        if (action in setOf("archive", "delete") && kernel.orchestrationStore.listWorkItems().any { it.agentId == id && !it.state.isTerminal }) {
            return blockError("busy", false)
        }
        val next = when (action) {
            "rename" -> { fields("name"); old.copy(name = field("name", 80)) }
            "set_model" -> { fields("model"); old.copy(modelPreference = if (values["model"] is JsonNull) null else field("model", 200)) }
            "pin", "unpin" -> old.copy(pinned = action == "pin")
            "archive", "unarchive" -> old.copy(archived = action == "archive")
            "update" -> {
                fields("name", "instructions")
                old.copy(
                    name = if ("name" in values) field("name", 80) else old.name,
                    instructions = if ("instructions" in values) field("instructions", 32768) else old.instructions,
                )
            }
            "delete" -> {
                registry.retire(owner, id, revision)
                return success(buildJsonObject { put("id", id); put("deleted", true) })
            }
            else -> return unsupported()
        }
        return if (next == old) success(row(old), "unchanged") else success(row(registry.save(owner, next, revision)))
    }

    private fun note(): JsonObject {
        val dialogue = kernel.orchestrationStore.dialogue
        val silent = kernel.publicSilentPool().associateBy { it.signalId }
        val stored = dialogue.noteSnapshot(actor.id, includeDismissed = true, publicOnly = true).second
        // Never leak an excluded private event through a silent note with a colliding ID.
        val eligible = stored.asReversed().toMutableSet()
        eligible += silent.keys.filter { dialogue.findEvent("proactive:$it") == null }
        val views = dialogue.noteViews()
        val dismissed = eligible.chunked(200).flatMap { dialogue.dismissedSignalsIn(it) }.toSet()
        fun row(key: String, view: NoteView, archived: Boolean): JsonObject {
            val event = dialogue.findEvent("proactive:$key")?.takeIf { it.isPublicNote() }
            return buildJsonObject {
                put("id", safe(key)); put("source", "cloud")
                put("title", safe(view.title ?: event?.proactive?.title ?: silent[key]?.title.orEmpty()))
                put("body", safe(view.body ?: event?.text ?: silent[key]?.summary.orEmpty()).take(2048))
                put("read", view.read); put("pinned", view.pinned); put("archived", archived)
            }
        }
        if (action == "list") {
            val keys = eligible.filter { matches(it in dismissed) }.sortedByDescending { views[it]?.pinned == true }
            return buildJsonObject {
                put("ok", true)
                put("items", JsonArray(keys.take(limit).map { row(it, views[it] ?: NoteView(), it in dismissed) }))
                put("total", keys.size)
            }
        }
        val now = kernel.clockMs()
        if (action == "clear" || action == "archive") {
            val ids = if (action == "archive") listOf(id) else {
                if ("ids" !in args) return blockError("ids_required", false)
                selectedIds().toList()
            }
            if (ids.any { it !in eligible }) return missing()
            val changes = dialogue.transaction {
                val active = ids - dialogue.dismissedSignalsIn(ids)
                active.forEach { dialogue.recordProactiveDismissal(it, "dismiss", now) }
                active.size
            }
            if (changes > 0) gateway.publishSyncHint("proactive", now)
            return success(buildJsonObject {
                put("ids", JsonArray(ids.map { JsonPrimitive(safe(it)) })); put("archived", true); put("changed", changes)
            }, if (changes > 0) "ok" else "unchanged")
        }
        if (id !in eligible) return missing()
        val old = views[id] ?: NoteView()
        if (action == "read") return success(row(id, old, id in dismissed))
        if (action == "unarchive") {
            val changed = dialogue.restoreNote(id, now)
            if (changed) gateway.publishSyncHint("proactive", now)
            return success(row(id, old, false), if (changed) "ok" else "unchanged")
        }
        val next = when (action) {
            "pin", "unpin" -> old.copy(pinned = action == "pin")
            "mark_read" -> old.copy(read = true)
            "update" -> {
                fields("title", "body")
                old.copy(
                    title = if ("title" in values) field("title", 200) else old.title,
                    body = if ("body" in values) field("body", 2048) else old.body,
                )
            }
            else -> return unsupported()
        }
        if (next != old) {
            dialogue.saveNoteView(id, next, now)
            gateway.publishSyncHint("proactive", now)
        }
        return success(row(id, next, id in dismissed), if (next == old) "unchanged" else "ok")
    }

    private suspend fun schedule(): JsonObject {
        fun row(s: app.amber.cloud.gateway.ScheduleSummaryDto) = buildJsonObject {
            put("id", s.id); put("name", safe(s.name)); put("rule", s.rule)
            put("enabled", s.enabled); put("running", s.running)
            put("has_ui_template", s.hasUiTemplate)
            put("ui_template_revision", s.uiTemplateRevision)
            put("ui_template_disabled", s.uiTemplateDisabled)
            if (action == "read" || action == "get") put("ui_template", s.uiTemplate ?: JsonNull)
            s.lastStatus?.let { put("lastStatus", safe(it)) }
        }
        fun flag(key: String) = values[key]?.let {
            require(it is JsonPrimitive && !it.isString)
            requireNotNull(it.booleanOrNull)
        }
        fun integer(value: JsonElement): Int {
            require(value is JsonPrimitive && !value.isString)
            return requireNotNull(value.intOrNull)
        }
        if (action == "create" || action == "update") {
            require(args.keys.all { it in setOf("domain", "action", "id", "values", "state", "limit", "ids", "revision") })
        }
        if (action == "create") {
            fields("name", "prompt", "rule", "intervalMinutes", "hour", "minute", "weekdays", "ui_template", "ui_template_disabled")
            require(id.isEmpty())
            val (code, result) = gateway.createSchedule(
                name = field("name", 200), prompt = field("prompt", 24000), rule = field("rule", 20),
                intervalMinutes = values["intervalMinutes"]?.let(::integer), deviceId = actor.id,
                hour = values["hour"]?.let(::integer), minute = values["minute"]?.let(::integer),
                weekdays = values["weekdays"]?.jsonArray?.map(::integer),
                uiTemplate = values["ui_template"]?.jsonObject, uiTemplateDisabled = flag("ui_template_disabled"),
            )
            require(code == 200)
            return success(row(result as app.amber.cloud.gateway.ScheduleSummaryDto))
        }
        if (action == "list") return rows(gateway.listSchedules().filter { it.ownerDeviceId == actor.id && gateway.getSchedule(it.id) != null }.map(::row))
        val old = gateway.getSchedule(id)?.takeIf { it.ownerDeviceId == actor.id } ?: return missing()
        when (action) {
            "get", "read" -> return success(row(old))
            "enable", "disable" -> {
                if (gateway.setScheduleEnabled(id, action == "enable", actor.id).first != 200) return blockError("not_updated", false)
            }
            "run_now" -> {
                val (status, result) = kernel.scheduleRunner.triggerManual(id, actor)
                if (status != 200 || (result as? app.amber.cloud.gateway.ScheduleSummaryDto)?.lastStatus == "failed") {
                    return blockError("not_started", false)
                }
            }
            "update" -> {
                fields("name", "prompt", "ui_template", "reset_ui_template", "ui_template_disabled")
                val reset = flag("reset_ui_template")
                require(reset != false)
                gateway.editOwnedSchedule(
                    actor.id, id, values["name"]?.let { field("name", 200) },
                    values["prompt"]?.let { field("prompt", 24000) },
                    uiTemplate = values["ui_template"]?.jsonObject, resetUiTemplate = reset == true,
                    uiTemplateDisabled = flag("ui_template_disabled"),
                )
            }
            "delete" -> {
                gateway.editOwnedSchedule(actor.id, id, null, null, delete = true)
                return success(buildJsonObject { put("id", id); put("deleted", gateway.getSchedule(id) == null) })
            }
            else -> return unsupported()
        }
        return gateway.getSchedule(id)?.let { success(row(it)) } ?: missing()
    }

    private fun inbox(): JsonObject {
        val store = gateway.handoffStore
        if (action !in setOf("list", "read", "mark_read", "archive", "unarchive", "resolve") || values.isNotEmpty())
            return unsupported()
        fun row(h: app.amber.cloud.gateway.HandoffItem): JsonObject? {
            val view = store.inboxState(h.id, actor, action) ?: return null
            if (action == "list" && !matches(view.archived)) return null
            return buildJsonObject {
                put("id", h.id); put("source", safe(h.sourceDeviceName)); put("kind", h.kind)
                put("title", safe(h.title.orEmpty())); put("summary", safe(h.summary).take(500))
                put("read", view.read); put("archived", view.archived); put("resolved", view.resolved)
                put("expiresAtMs", h.expiresAtMs)
            }
        }
        if (action == "list") return rows(store.listLatestForTarget(actor).items.mapNotNull(::row))
        return store.getForTarget(id, actor)?.let(::row)?.let { success(it) } ?: missing()
    }

    private suspend fun conversation(): JsonObject {
        val primary = PRIMARY_CONVERSATION_ID.toString()
        if (action != "list" && id != primary) return missing()
        val storage = kernel.conversationStorage
        suspend fun metadata(): JsonObject? = storage.loadConversation(PRIMARY_CONVERSATION_ID)?.let {
            buildJsonObject { put("id", primary); put("title", safe(it.title)); put("pinned", it.isPinned) }
        }
        when (action) {
            "list" -> return rows(if (state == "archived") emptyList() else listOfNotNull(metadata()))
            "read" -> return metadata()?.let { success(it) } ?: missing()
            "rename", "pin", "unpin" -> {
                val title = if (action == "rename") {
                    fields("title")
                    field("title", 200)
                } else null
                val pinned = if (action == "rename") null else action == "pin"
                storage.updateMetadata(PRIMARY_CONVERSATION_ID, title, pinned)
                val actual = metadata() ?: return missing()
                if ((title != null && actual["title"] != JsonPrimitive(title)) ||
                    (pinned != null && actual["pinned"] != JsonPrimitive(pinned))) return blockError("conflict", false)
                return success(actual)
            }
            "export" -> {
                // Export only public dialogue text. Raw storage also contains tool calls and private projections.
                require(values.keys.all { it == "after" })
                val page = kernel.orchestrationStore.dialogue.page(values["after"]?.jsonPrimitive?.long ?: 0L,
                    limit, conversationId = primary, viewerDeviceId = null)
                return success(buildJsonObject {
                    put("id", primary); put("nextCursor", page.nextCursor)
                    put("messages", buildJsonArray {
                        for (event in page.items) {
                            if (event.privateAudienceOnly || event.audienceOwnerId != null ||
                                event.kind !in setOf("user_message", "assistant_reply", "followup")) continue
                            add(buildJsonObject {
                                put("seq", event.seq); put("kind", event.kind); put("text", safe(event.text))
                            })
                        }
                    })
                })
            }
            // The live primary timeline cannot be deleted or archived like a worker session.
            else -> return unsupported()
        }
    }

    private suspend fun artifact(): JsonObject {
        if (action !in setOf("list", "read", "export", "rename", "delete")) return unsupported()
        if (!kernel.toolRegistry.capabilities.isEnabled("workspace_files")) return blockError("capability_disabled", false)
        require(id.isNotBlank())
        val work = kernel.orchestrationStore.getWorkItem(id) ?: return missing()
        if (work.agentId != MAIN_AGENT_ID || work.sourceProvenance.isEmpty() || !work.sourceProvenance.all {
                it.senderId == actor.id && it.canAuthorizeNewWork && (it.channelId == "c3" ||
                    (it.channelId == "app" && it.messageId.startsWith("native:") &&
                        kernel.orchestrationStore.dialogue.findById(it.messageId.removePrefix("native:"))?.let { source ->
                            source.deviceId == actor.id && source.kind == "message" && !source.privateAudienceOnly &&
                                source.parentRunId == null && source.workItemId == null &&
                                (source.conversationId ?: PRIMARY_CONVERSATION_ID.toString()) == PRIMARY_CONVERSATION_ID.toString()
                        } == true))
            }) return missing()
        fun row(item: app.amber.cloud.tasks.TaskArtifact) = buildJsonObject {
            put("path", safe(item.path)); put("sizeBytes", item.sizeBytes); put("contentType", item.contentType)
        }
        // Files may contain credentials, so only safe metadata is exposed in model context.
        return when (action) {
            "list" -> rows(kernel.taskWorkspace.artifacts(id).map(::row))
            "read", "export", "rename", "delete" -> {
                if (action == "rename") fields("path", "name") else fields("path")
                val path = field("path", 1024)
                require(path == values.text("path") && path.split('/').none { it.startsWith('.') || it.isEmpty() })
                if (action == "rename" || action == "delete") {
                    if (!work.state.isTerminal) return blockError("task_active", false)
                    val operation = buildJsonObject {
                        put("path", path)
                        if (action == "rename") {
                            val name = field("name", 200)
                            require(name == values.text("name") && !name.startsWith('.') && '/' !in name)
                            put("name", name)
                        }
                    }
                    val changed = kernel.taskWorkspace.operation(id, "artifact_$action", operation).jsonObject
                    if (changed["conflict"] == JsonPrimitive(true)) return blockError("name_conflict", false)
                    return success(changed, when {
                        action == "delete" -> "deleted"
                        changed["changed"] == JsonPrimitive(true) -> "renamed"
                        else -> "unchanged"
                    })
                }
                val item = row(kernel.taskWorkspace.artifact(id, path))
                if (action == "read") return success(item)
                val encoded = java.net.URLEncoder.encode(path, "UTF-8")
                success(buildJsonObject {
                    item.forEach { (key, value) -> put(key, value) }
                    put("downloadPath", "/v2/work-items/$id/artifacts/download?path=$encoded")
                }, "download_ready")
            }
            else -> unsupported()
        }
    }

    private suspend fun storyline(): JsonObject {
        val store = kernel.orchestrationStore.openLoops
        val now = kernel.clockMs()
        fun eligible(loop: OpenLoopRecord) = loop.ownerId == actor.id && loop.isPublicMainLoop() &&
            loop.details.story != null && loop.expiresAtMs > now &&
            loop.status in OpenLoopStore.ACTIVE_OR_OBSERVING_STATUSES + OpenLoopRecord.STATUS_MUTED
        fun row(loop: OpenLoopRecord) = buildJsonObject {
            put("id", loop.id); put("status", loop.status); put("revision", loop.version)
            put("questionSummary", safe(loop.details.questionSummary))
            put("subjectKey", safe(loop.details.story!!.subjectKey))
        }
        if (action == "list") return rows(store.listLoops().filter(::eligible).map(::row))
        val old = store.getLoop(id)?.takeIf(::eligible) ?: return missing()
        if (action == "read") return success(row(old))
        if (action !in setOf("update", "resume", "unmute")) return unsupported()
        CloudConfigurationManager.requireManagementDevice(actor)
        val mode = kernel.conversationStorage.loadConversation(PRIMARY_CONVERSATION_ID)?.memoryMode
        if (mode != null && mode != ConversationMemoryMode.ENABLED) return blockError("memory_disabled", false)
        fields("questionSummary", "searchQuery")
        if (action != "update" && values.size != 2) return blockError("missing_storyline_fields", false)
        if (values.any { (key, _) -> values.text(key).let { it != safe(it) || it.isBlank() } }) {
            return blockError("invalid_storyline_fields", false)
        }
        val updated = store.editPublicStory(id, actor.id, args["revision"]?.jsonPrimitive?.long ?: old.version,
            action != "update", values["questionSummary"]?.let { field("questionSummary", OpenLoopStore.MAX_SUMMARY_CHARS) },
            values["searchQuery"]?.let { field("searchQuery", 240) }, now)
            ?: return blockError("storyline_unavailable", false)
        gateway.publishSyncHint("proactive", now)
        return success(row(updated))
    }

    private fun recipe(): JsonObject {
        val store = kernel.toolRegistry.blocks ?: return unsupported()
        if (action == "list") return rows(store.names(MAIN_AGENT_ID, "recipe").map { buildJsonObject { put("id", safe(it)) } })
        if (!blockName.matches(id)) return missing()
        val current = store.manage(MAIN_AGENT_ID, "recipe_read", buildJsonObject { put("name", id) }, false)
        if (current["ok"] != JsonPrimitive(true)) return missing()
        if (action == "read") {
            // Tool details can contain arbitrary inline secrets; expose shape and edit revision only.
            val recipe = current.getValue("recipe").jsonObject
            return success(buildJsonObject {
                put("id", safe(id)); put("hash", current.getValue("hash"))
                put("enabled", recipe["enabled"] != JsonPrimitive(false))
                put("stepCount", (recipe["steps"] as? JsonArray)?.size ?: 0)
            })
        }
        if (action !in setOf("update", "enable", "disable", "rollback", "delete")) return unsupported()
        if (action == "update") fields("recipe", "expected_hash") else fields("expected_hash")
        val revision = values.text("expected_hash")
        require(revision.matches(Regex("[0-9a-f]{64}")))
        if (action == "update") require(values["recipe"] is JsonObject)
        val operation = if (action == "update") "write" else action
        return store.manage(MAIN_AGENT_ID, "recipe_$operation", buildJsonObject {
            put("name", id); put("expected_hash", revision)
            if (action == "update") put("recipe", values.getValue("recipe"))
        }, false)
    }
}
