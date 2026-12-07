package app.amber.core.storage.conversation.sqlite

import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import androidx.sqlite.execSQL
import app.amber.ai.core.MessageRole
import app.amber.ai.ui.UIMessage
import app.amber.ai.ui.UIMessagePart
import app.amber.core.agent.utils.JsonInstant
import app.amber.core.model.Conversation
import app.amber.core.model.ConversationMemoryMode
import app.amber.core.model.DEFAULT_ASSISTANT_ID
import app.amber.core.model.MessageNode
import app.amber.core.storage.conversation.BlobRefMemo
import app.amber.core.storage.conversation.ConversationFile
import app.amber.core.storage.conversation.JsonConversationStorage
import app.amber.core.storage.conversation.sha256Hex
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.test.runTest
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import java.io.File
import java.nio.file.Files
import kotlin.io.encoding.Base64
import kotlin.test.Test
import kotlin.test.assertEquals
import kotlin.test.assertFailsWith
import kotlin.test.assertFalse
import kotlin.test.assertNotNull
import kotlin.test.assertNull
import kotlin.test.assertSame
import kotlin.test.assertTrue
import kotlin.time.Instant
import kotlin.uuid.Uuid

class SqliteSchemaV2AndOptimizationTest {

    private fun tempDir(prefix: String): File =
        Files.createTempDirectory(prefix).toFile()

    private fun makeMsg(role: MessageRole, text: String, id: Uuid = Uuid.random()): UIMessage =
        UIMessage(id = id, role = role, parts = listOf(UIMessagePart.Text(text)))

    private fun makePngDataUrl(seed: Int, byteSize: Int = 24_000): String {
        val bytes = ByteArray(byteSize) { idx -> ((idx * 37 + seed * 23) and 0xFF).toByte() }
        return "data:image/png;base64,${Base64.encode(bytes)}"
    }

    @Test
    fun schemaV1ToV2InPlaceUpgradeIsLosslessBackfillsSearchTextAndBuildsIndexes() = runTest {
        val dir = tempDir("sqlite-v1-to-v2")
        val dbPath = File(dir, ConversationSqlSchema.DB_FILENAME).absolutePath

        val convAId = Uuid.random()
        val convBId = Uuid.random()
        val execLineId = Uuid.random()
        val n1 = MessageNode.of(makeMsg(MessageRole.USER, "每日盯 AI 羊毛价格波动"))
        val n2a = makeMsg(MessageRole.ASSISTANT, "分支方案 AlphaPrimary")
        val n2b = makeMsg(MessageRole.ASSISTANT, "分支方案 BetaSecondary 遗漏回填关键词")
        val n2 = MessageNode(messages = listOf(n2a, n2b), selectIndex = 1)
        val n3 = MessageNode.of(
            UIMessage(
                role = MessageRole.ASSISTANT,
                parts = listOf(
                    UIMessagePart.Tool(
                        toolCallId = "img-1",
                        toolName = "generate_image",
                        input = """{"prompt":"sunset"}""",
                        output = listOf(UIMessagePart.Text("generated sunset")),
                    ),
                ),
            ),
        )
        val nb1 = MessageNode.of(makeMsg(MessageRole.USER, "东京拉面攻略推荐"))

        val convA = Conversation(
            id = convAId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "V1 主会话",
            messageNodes = listOf(n1, n2, n3),
            isPinned = true,
            createAt = Instant.fromEpochMilliseconds(1_700_000_001_000L),
            updateAt = Instant.fromEpochMilliseconds(1_700_000_010_000L),
        )
        val convB = Conversation(
            id = convBId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "V1 副会话",
            messageNodes = listOf(nb1),
            isPinned = false,
            createAt = Instant.fromEpochMilliseconds(1_700_000_002_000L),
            updateAt = Instant.fromEpochMilliseconds(1_700_000_005_000L),
        )
        val execConv = Conversation(
            id = execLineId,
            assistantId = DEFAULT_ASSISTANT_ID,
            title = "V1 执行线",
            messageNodes = emptyList(),
            createAt = Instant.fromEpochMilliseconds(1_700_000_003_000L),
            updateAt = Instant.fromEpochMilliseconds(1_700_000_003_000L),
        )

        // Create an authentic Schema v1 database (without messages.search_text and with v1 UNINDEXED FTS5).
        val driver = BundledSQLiteDriver()
        val rawV1 = driver.open(dbPath)
        try {
            rawV1.prepare("PRAGMA journal_mode = WAL").use { it.step() }
            rawV1.execSQL("PRAGMA foreign_keys = ON")
            rawV1.execSQL("CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
            rawV1.execSQL(
                """
                CREATE TABLE conversations (
                  id TEXT PRIMARY KEY,
                  header_json TEXT NOT NULL,
                  title TEXT NOT NULL,
                  assistant_id TEXT NOT NULL,
                  create_at INTEGER NOT NULL,
                  update_at INTEGER NOT NULL,
                  is_pinned INTEGER NOT NULL,
                  memory_mode TEXT NOT NULL,
                  message_count INTEGER NOT NULL,
                  has_image_generation_tool INTEGER NOT NULL,
                  kind TEXT NOT NULL DEFAULT 'main',
                  parent_conversation_id TEXT,
                  next_seq INTEGER NOT NULL
                )
                """.trimIndent(),
            )
            rawV1.execSQL("CREATE INDEX idx_conv_list ON conversations(kind, is_pinned DESC, update_at DESC)")
            rawV1.execSQL(
                """
                CREATE TABLE messages (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  node_id TEXT NOT NULL,
                  seq INTEGER NOT NULL,
                  node_json TEXT NOT NULL,
                  content_hash TEXT NOT NULL,
                  role TEXT NOT NULL,
                  selected_message_id TEXT NOT NULL,
                  variant_count INTEGER NOT NULL,
                  created_at INTEGER NOT NULL,
                  has_image_gen INTEGER NOT NULL,
                  PRIMARY KEY (conversation_id, node_id)
                )
                """.trimIndent(),
            )
            rawV1.execSQL("CREATE INDEX idx_messages_seq ON messages(conversation_id, seq)")
            rawV1.execSQL(
                """
                CREATE TABLE message_ids (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  message_id TEXT NOT NULL,
                  node_id TEXT NOT NULL,
                  PRIMARY KEY (conversation_id, message_id)
                )
                """.trimIndent(),
            )
            rawV1.execSQL(
                """
                CREATE TABLE blob_refs (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  node_id TEXT NOT NULL,
                  blob_name TEXT NOT NULL,
                  PRIMARY KEY (conversation_id, node_id, blob_name)
                )
                """.trimIndent(),
            )
            rawV1.execSQL("CREATE INDEX idx_blob_refs_name ON blob_refs(conversation_id, blob_name)")
            rawV1.execSQL(
                """
                CREATE TABLE episodes (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  episode_id TEXT NOT NULL,
                  ordinal INTEGER NOT NULL,
                  start_node_id TEXT NOT NULL,
                  end_node_id TEXT NOT NULL,
                  start_seq INTEGER NOT NULL,
                  end_seq INTEGER NOT NULL,
                  start_message_id TEXT NOT NULL,
                  end_message_id TEXT NOT NULL,
                  turn_count INTEGER NOT NULL,
                  started_at INTEGER NOT NULL,
                  sealed_at INTEGER NOT NULL,
                  seal_reason TEXT NOT NULL,
                  title TEXT NOT NULL,
                  summary TEXT NOT NULL,
                  distillation_status TEXT NOT NULL,
                  PRIMARY KEY (conversation_id, episode_id)
                )
                """.trimIndent(),
            )
            rawV1.execSQL("CREATE INDEX idx_episodes_seq ON episodes(conversation_id, end_seq)")
            rawV1.execSQL(
                """
                CREATE TABLE message_timestamps (
                  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
                  message_id TEXT NOT NULL,
                  ts INTEGER NOT NULL,
                  PRIMARY KEY (conversation_id, message_id)
                )
                """.trimIndent(),
            )
            rawV1.execSQL(
                """
                CREATE TABLE legacy_import (
                  file_name TEXT PRIMARY KEY,
                  sha256 TEXT NOT NULL,
                  byte_size INTEGER NOT NULL,
                  node_count INTEGER,
                  status TEXT NOT NULL,
                  detail TEXT,
                  updated_at INTEGER NOT NULL
                )
                """.trimIndent(),
            )
            rawV1.execSQL(
                "CREATE VIRTUAL TABLE message_fts USING fts5(text, conversation_id UNINDEXED, node_id UNINDEXED, tokenize = 'trigram')",
            )

            fun insertV1Conv(conv: Conversation, kind: String, parentId: String?, hasImageGen: Boolean) {
                rawV1.prepare(
                    """
                    INSERT INTO conversations VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """.trimIndent(),
                ).use { stmt ->
                    stmt.bindText(1, conv.id.toString().lowercase())
                    stmt.bindText(2, SqliteRowCodec.encodeHeader(conv))
                    stmt.bindText(3, conv.title)
                    stmt.bindText(4, conv.assistantId.toString().lowercase())
                    stmt.bindLong(5, conv.createAt.toEpochMilliseconds())
                    stmt.bindLong(6, conv.updateAt.toEpochMilliseconds())
                    stmt.bindInt(7, if (conv.isPinned) 1 else 0)
                    stmt.bindText(8, conv.memoryMode.name)
                    stmt.bindInt(9, conv.messageNodes.size)
                    stmt.bindInt(10, if (hasImageGen) 1 else 0)
                    stmt.bindText(11, kind)
                    stmt.bindOptionalText(12, parentId)
                    stmt.bindLong(13, conv.messageNodes.size.toLong() * 1024L)
                    stmt.step()
                }
            }

            fun insertV1Node(convId: Uuid, node: MessageNode, seq: Long, includeInV1Fts: Boolean) {
                val convIdText = convId.toString().lowercase()
                val nodeIdText = node.id.toString().lowercase()
                val nodeJson = JsonInstant.encodeToString(MessageNode.serializer(), node)
                val hash = sha256Hex(nodeJson.encodeToByteArray())
                val selected = node.messages[node.selectIndex]
                val hasImgGen = SqliteRowCodec.hasImageGenerationTool(node)
                rawV1.prepare(
                    "INSERT INTO messages VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
                ).use { stmt ->
                    stmt.bindText(1, convIdText)
                    stmt.bindText(2, nodeIdText)
                    stmt.bindLong(3, seq)
                    stmt.bindText(4, nodeJson)
                    stmt.bindText(5, hash)
                    stmt.bindText(6, selected.role.name)
                    stmt.bindText(7, selected.id.toString().lowercase())
                    stmt.bindInt(8, node.messages.size)
                    stmt.bindLong(9, 1_700_000_000_000L)
                    stmt.bindInt(10, if (hasImgGen) 1 else 0)
                    stmt.step()
                }
                for (m in node.messages) {
                    rawV1.prepare("INSERT INTO message_ids VALUES (?, ?, ?)").use { stmt ->
                        stmt.bindText(1, convIdText)
                        stmt.bindText(2, m.id.toString().lowercase())
                        stmt.bindText(3, nodeIdText)
                        stmt.step()
                    }
                }
                if (includeInV1Fts) {
                    rawV1.prepare("INSERT INTO message_fts (text, conversation_id, node_id) VALUES (?, ?, ?)").use { stmt ->
                        stmt.bindText(1, ConversationSearchText.extract(node))
                        stmt.bindText(2, convIdText)
                        stmt.bindText(3, nodeIdText)
                        stmt.step()
                    }
                }
            }

            insertV1Conv(convA, "main", null, hasImageGen = true)
            insertV1Conv(convB, "main", null, hasImageGen = false)
            insertV1Conv(execConv, "execution_line", convAId.toString().lowercase(), hasImageGen = false)
            insertV1Node(convAId, n1, 0L, includeInV1Fts = true)
            // Intentionally omit n2 from v1 message_fts to verify completeness backfill from node_json!
            insertV1Node(convAId, n2, 1024L, includeInV1Fts = false)
            insertV1Node(convAId, n3, 2048L, includeInV1Fts = true)
            insertV1Node(convBId, nb1, 0L, includeInV1Fts = true)

            rawV1.prepare("INSERT INTO meta VALUES ('schema_version', '1')").use { it.step() }
            rawV1.prepare("INSERT INTO meta VALUES ('legacy_json_migration', 'complete')").use { it.step() }
            rawV1.execSQL("""
                CREATE TRIGGER reject_v2_before_commit BEFORE UPDATE ON meta
                WHEN new.key = 'schema_version' AND new.value = '2'
                BEGIN SELECT RAISE(ABORT, 'injected upgrade interruption'); END
            """.trimIndent())
            val interruption = assertFailsWith<Exception> { ConversationSqlSchema.initializeSchema(rawV1) }
            assertTrue(interruption.message.orEmpty().contains("injected upgrade interruption"))
            assertEquals("1", ConversationSqlSchema.getMeta(rawV1, "schema_version"))
            assertEquals("complete", ConversationSqlSchema.getMeta(rawV1, "legacy_json_migration"))
            assertFailsWith<Exception> {
                rawV1.prepare("SELECT search_text FROM messages LIMIT 1").use { it.step() }
            }
            rawV1.prepare("SELECT count(*) FROM message_fts").use { stmt ->
                assertTrue(stmt.step())
                assertEquals(3L, stmt.getLong(0))
            }
            rawV1.execSQL("DROP TRIGGER reject_v2_before_commit")
        } finally {
            rawV1.close()
        }

        // Open with v2 SqliteConversationStorage -> triggers lossless in-place v1 -> v2 upgrade.
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            assertEquals("2", storage.inspectSchemaVersion())
            assertEquals(ConversationSqlSchema.MIGRATION_COMPLETE, storage.readMigrationState())

            // Verify all 3 new indexes exist.
            val indexes = storage.inspectIndexNames()
            assertTrue("idx_message_ids_conv_node" in indexes)
            assertTrue("idx_messages_imagegen" in indexes)
            assertTrue("idx_messages_branched" in indexes)

            // Verify lossless row & summary preservation.
            val summaries = storage.listSummaries()
            assertEquals(listOf(convAId, convBId), summaries.map { it.id })
            assertEquals(3, summaries[0].messageCount)
            assertTrue(summaries[0].hasImageGenerationTool)
            assertEquals(1, summaries[1].messageCount)
            assertEquals(listOf(execLineId), storage.executionLineIds(convAId))
            assertEquals("${n2.id}:${n2b.id}", storage.branchIdentifier(convAId))

            val reloadedA = assertNotNull(storage.loadConversation(convAId))
            assertEquals(convA.messageNodes.map { it.id }, reloadedA.messageNodes.map { it.id })

            // Verify External Content FTS5 + 2-char LIKE search on BOTH v1-FTS-present and v1-FTS-missing rows!
            assertEquals(listOf(n1.id), storage.searchMessages("羊毛", conversationId = convAId).map { it.nodeId })
            assertEquals(listOf(n1.id), storage.searchMessages("羊毛价格", conversationId = convAId).map { it.nodeId })
            assertEquals(listOf(n2.id), storage.searchMessages("遗漏回填关键词", conversationId = convAId).map { it.nodeId })
            assertEquals(listOf(n2.id), storage.searchMessages("遗漏", conversationId = convAId).map { it.nodeId })
            assertEquals(listOf(nb1.id), storage.searchMessages("拉面", conversationId = convBId).map { it.nodeId })
            assertEquals(listOf(nb1.id), storage.searchMessages("拉面攻略", conversationId = null).map { it.nodeId })
            storage.verifyFts5Integrity()

            // Verify mutations after upgrade keep External Content FTS5 consistent.
            val editedN1 = n1.copy(messages = listOf(n1.currentMessage.copy(parts = listOf(UIMessagePart.Text("已改为新暗号 DeltaNine")))))
            storage.saveConversation(reloadedA.copy(messageNodes = listOf(editedN1, n3)))
            assertTrue(storage.searchMessages("羊毛价格", conversationId = convAId).isEmpty())
            assertEquals(listOf(n1.id), storage.searchMessages("DeltaNine", conversationId = convAId).map { it.nodeId })
            storage.verifyFts5Integrity()

            storage.deleteConversation(convBId)
            assertTrue(storage.searchMessages("拉面攻略", conversationId = null).isEmpty())
            storage.verifyFts5Integrity()
        } finally {
            storage.close()
        }

        // Re-open on warm v2 DB -> cold-start fast path succeeds with zero DDL errors and intact data.
        val reopened = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            assertEquals("2", reopened.inspectSchemaVersion())
            assertEquals(listOf(convAId), reopened.listSummaries().map { it.id })
            assertEquals(listOf(n1.id), reopened.searchMessages("DeltaNine", conversationId = convAId).map { it.nodeId })
            reopened.verifyFts5Integrity()
            driver.open(dbPath).use { connection ->
                connection.prepare("PRAGMA integrity_check").use { stmt ->
                    assertTrue(stmt.step())
                    assertEquals("ok", stmt.getText(0))
                    assertFalse(stmt.step())
                }
            }
        } finally {
            reopened.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun sameNodeWritePersistsMetadataChangesInsideToolOutput() = runTest {
        val dir = tempDir("sqlite-mutable-part-metadata")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath))
        try {
            val output = UIMessagePart.Text("result")
            val tool = UIMessagePart.Tool("tool-1", "lookup", "{}", output = listOf(output))
            val conversation = Conversation(
                id = Uuid.random(),
                assistantId = DEFAULT_ASSISTANT_ID,
                messageNodes = listOf(MessageNode.of(UIMessage(role = MessageRole.ASSISTANT, parts = listOf(tool)))),
            )
            storage.saveConversation(conversation)
            output.metadata = buildJsonObject { put("receipt", "updated") }
            storage.saveConversation(conversation)

            val persisted = assertNotNull(storage.loadConversation(conversation.id))
            val persistedTool = persisted.messageNodes.single().currentMessage.parts.single() as UIMessagePart.Tool
            assertEquals(output.metadata, persistedTool.output.single().metadata)
            storage.verifyFts5Integrity()
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun cancelledWriterDoesNotLeaveCommittedMessagesHiddenByHotWindowCache() = runTest {
        val dir = tempDir("sqlite-cancelled-committed-write")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath))
        try {
            val conversation = Conversation(
                id = Uuid.random(),
                assistantId = DEFAULT_ASSISTANT_ID,
                messageNodes = listOf(MessageNode.of(makeMsg(MessageRole.USER, "before"))),
            )
            storage.saveConversation(conversation)
            assertEquals(1, storage.listSummaries().single().messageCount)
            assertEquals(1, storage.loadHotWindow(conversation.id, minTail = 80, hardCap = 400)?.totalNodeCount)

            val writer = launch(start = CoroutineStart.LAZY) {
                storage.saveConversation(conversation.copy(
                    messageNodes = conversation.messageNodes + MessageNode.of(makeMsg(MessageRole.ASSISTANT, "after")),
                ))
            }
            storage.onMessageRowUpsertedForTesting = { writer.cancel() }
            writer.start()
            writer.join()

            assertTrue(writer.isCancelled)
            assertEquals(2, storage.loadConversation(conversation.id)?.messageNodes?.size)
            assertEquals(2, storage.loadHotWindow(conversation.id, minTail = 80, hardCap = 400)?.totalNodeCount)
            assertEquals(2, storage.listSummaries().single().messageCount)
            storage.verifyFts5Integrity()
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun lightweightReadOnlyApisAndConversationWithUpdatedAtWorkAccurately() = runTest {
        val dir = tempDir("sqlite-lightweight-apis")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val convId = Uuid.random()
            val missingId = Uuid.random()
            val m0 = makeMsg(MessageRole.USER, "m0")
            val m1a = makeMsg(MessageRole.ASSISTANT, "m1a")
            val m1b = makeMsg(MessageRole.ASSISTANT, "m1b")
            val m2 = makeMsg(MessageRole.USER, "m2")
            val m3 = makeMsg(MessageRole.ASSISTANT, "m3")

            val n0 = MessageNode.of(m0)
            val n1 = MessageNode(messages = listOf(m1a, m1b), selectIndex = 1)
            val n2 = MessageNode.of(m2)
            val n3 = MessageNode.of(m3)

            val t0 = Instant.fromEpochMilliseconds(1_700_000_000_000L)
            val t1 = Instant.fromEpochMilliseconds(1_700_000_005_000L)
            val conv = Conversation(
                id = convId,
                assistantId = DEFAULT_ASSISTANT_ID,
                title = "Lightweight",
                messageNodes = listOf(n0, n1, n2, n3),
                createAt = t0,
                updateAt = t0,
            )

            // Conversation.withUpdatedAt preserves messageNodes reference and short-circuits equal instants.
            assertSame(conv, conv.withUpdatedAt(t0))
            val bumped = conv.withUpdatedAt(t1)
            assertEquals(t1, bumped.updateAt)
            assertSame(conv.messageNodes, bumped.messageNodes)

            assertFalse(storage.conversationExists(convId))
            assertFalse(storage.conversationExists(missingId))

            storage.saveConversation(bumped)
            assertTrue(storage.conversationExists(convId))
            assertFalse(storage.conversationExists(missingId))

            val execId = Uuid.random()
            storage.createExecutionLine(execId, convId, "Child Line")
            assertTrue(storage.conversationExists(execId))

            // messageSeqsInRange: fromSeq = 1024, limit = 2 nodes -> n1 (both m1a & m1b) and n2 (m2)
            val seqMap = storage.messageSeqsInRange(convId, fromSeq = 1024L, limit = 2)
            assertEquals(
                mapOf(
                    m1a.id.toString().lowercase() to 1024L,
                    m1b.id.toString().lowercase() to 1024L,
                    m2.id.toString().lowercase() to 2048L,
                ),
                seqMap,
            )

            // countAndFirstSeqInRange
            assertEquals(2L to 1024L, storage.countAndFirstSeqInRange(convId, fromSeq = 1024L, toSeq = 2048L))
            assertEquals(0L to null, storage.countAndFirstSeqInRange(convId, fromSeq = 99_000L, toSeq = 100_000L))
            assertEquals(0L to null, storage.countAndFirstSeqInRange(convId, fromSeq = 2048L, toSeq = 1024L))

            // fetchNodesByNodeIds (supports mixed/uppercase input UUIDs and ignores unknown IDs)
            val fetchedByNodeId = storage.fetchNodesByNodeIds(
                convId,
                listOf(n0.id.toString().uppercase(), n3.id.toString().lowercase(), Uuid.random().toString()),
            )
            assertEquals(2, fetchedByNodeId.size)
            assertEquals(n0.id, fetchedByNodeId[n0.id.toString().lowercase()]?.id)
            assertEquals(n3.id, fetchedByNodeId[n3.id.toString().lowercase()]?.id)

            // timestampsInSeqRange: only returns timestamps for nodes with seq >= fromSeq
            storage.recordMessageTimestamps(
                convId,
                mapOf(
                    m0.id.toString().lowercase() to 100L,
                    m1a.id.toString().lowercase() to 200L,
                    m1b.id.toString().lowercase() to 201L,
                    m2.id.toString().lowercase() to 300L,
                    m3.id.toString().lowercase() to 400L,
                ),
            )
            val windowTimestamps = storage.timestampsInSeqRange(convId, fromSeq = 2048L)
            assertEquals(
                mapOf(
                    m2.id.toString().lowercase() to 300L,
                    m3.id.toString().lowercase() to 400L,
                ),
                windowTimestamps,
            )

            storage.deleteConversation(convId)
            assertFalse(storage.conversationExists(convId))
            assertFalse(storage.conversationExists(execId))
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun lruMemoryCapsBoundCachesAndMetadataUpdatesPreserveWriteCacheAndBlobMemo() = runTest {
        val dir = tempDir("sqlite-lru-caps")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            // 1) BlobRefMemo strictly capped at 16 entries with LRU eviction
            val memo = BlobRefMemo()
            for (i in 0 until 25) {
                memo.put("data:image/png;base64,img-$i", "amber-blob://ref-$i.png")
            }
            assertEquals(BlobRefMemo.DEFAULT_MAX_ENTRIES, memo.size)
            assertNull(memo.getEntry("data:image/png;base64,img-0"))
            assertNotNull(memo.getEntry("data:image/png;base64,img-24"))

            // 2) 3-conversation LRU for writeCaches & blobMemos; 500-node cap per conversation
            val ids = (0 until 5).map { Uuid.random() }
            for ((idx, id) in ids.withIndex()) {
                val count = if (idx == 4) 600 else 5
                val nodes = (0 until count).map { j -> MessageNode.of(makeMsg(MessageRole.USER, "c$idx-m$j")) }
                storage.saveConversation(
                    Conversation(
                        id = id,
                        assistantId = DEFAULT_ASSISTANT_ID,
                        title = "Conv $idx",
                        messageNodes = nodes,
                    ),
                )
            }
            val statsAfter5 = storage.inspectCacheStats(ids[4])
            assertTrue(statsAfter5.writeCacheConversations <= 3)
            assertTrue(statsAfter5.blobMemoConversations <= 3)
            assertEquals(500, statsAfter5.writeCacheNodeCount)
            assertTrue(statsAfter5.writerStatementCount > 0)

            // 3) Metadata updates MUST NOT clear writeCache or blobMemos, while invalidating summaries & hotWindowCache
            assertEquals(5, storage.listSummaries().size)
            assertTrue(storage.inspectCacheStats(ids[4]).hasSummariesCache)

            storage.updateMetadata(ids[4], title = "Renamed 4", isPinned = true)
            val statsAfterMeta = storage.inspectCacheStats(ids[4])
            assertEquals(500, statsAfterMeta.writeCacheNodeCount, "updateMetadata must preserve writeCache")
            assertFalse(statsAfterMeta.hasSummariesCache, "updateMetadata must invalidate summariesCache")

            val updatedSummaries = storage.listSummaries()
            assertEquals(ids[4], updatedSummaries.first().id)
            assertEquals("Renamed 4", updatedSummaries.first().title)
            assertTrue(updatedSummaries.first().isPinned)

            assertTrue(storage.updateTitleIfCurrentTitleMatches(ids[4], "Matched 4", "Renamed 4"))
            assertEquals(500, storage.inspectCacheStats(ids[4]).writeCacheNodeCount)
            assertEquals("Matched 4", storage.listSummaries().first().title)

            assertTrue(storage.updateMemoryMode(ids[4], ConversationMemoryMode.POLLUTED))
            assertEquals(500, storage.inspectCacheStats(ids[4]).writeCacheNodeCount)
            assertEquals(ConversationMemoryMode.POLLUTED, storage.listSummaries().first().memoryMode)

            // 4) 2-entry hotWindowCache LRU
            val w0 = assertNotNull(storage.loadHotWindow(ids[0], minTail = 80, hardCap = 400))
            val w1 = assertNotNull(storage.loadHotWindow(ids[1], minTail = 80, hardCap = 400))
            assertEquals(2, storage.inspectCacheStats().hotWindowEntries)
            // Re-reading ids[0] hits cache and returns exact cached ConversationWindow
            val w0Hit = assertNotNull(storage.loadHotWindow(ids[0], minTail = 80, hardCap = 400))
            assertSame(w0, w0Hit)
            // Loading ids[2] evicts oldest (ids[1]) and keeps size at 2
            assertNotNull(storage.loadHotWindow(ids[2], minTail = 80, hardCap = 400))
            assertEquals(2, storage.inspectCacheStats().hotWindowEntries)
            assertEquals(5, w1.totalNodeCount)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun imageNodePreservesReferenceIdentityWithoutCacheMissPingPongAndRawExportHandlesTrickyTitle() = runTest {
        val dir = tempDir("sqlite-image-hit-export")
        val storage = SqliteConversationStorage(ConversationFile(dir.absolutePath), lazyBlobHydration = true)
        try {
            val id = Uuid.random()
            val imgNode = MessageNode.of(
                UIMessage(
                    role = MessageRole.ASSISTANT,
                    parts = listOf(UIMessagePart.Image(url = makePngDataUrl(7))),
                ),
            )
            // Tricky title containing `"messageNodes":[]` and escaped quotes to prove JSON-aware raw export splicing!
            val trickyTitle = """Draft "messageNodes":[] \"quoted\" test"""
            val saved1 = storage.saveWindow(
                Conversation(
                    id = id,
                    assistantId = DEFAULT_ASSISTANT_ID,
                    title = trickyTitle,
                    messageNodes = listOf(imgNode),
                ),
                windowStartSeq = Long.MIN_VALUE,
            )
            val lazyImgNode = saved1.conversation.messageNodes.single()
            val lazyUrl = (lazyImgNode.currentMessage.parts.single() as UIMessagePart.Image).url
            assertTrue(lazyUrl.startsWith("amber-blob://$id/"))

            // Evict all in-memory caches, then save again with the same already-qualified `lazyImgNode` reference.
            storage.clearMemoryCache()
            val upserted = mutableListOf<String>()
            storage.onMessageRowUpsertedForTesting = { upserted += it }

            val saved2 = storage.saveWindow(
                saved1.conversation,
                windowStartSeq = saved1.windowStartSeq,
            )
            // Reference MUST stay identical so writeCache stores the caller's exact reference (no ping-pong!).
            assertSame(lazyImgNode, saved2.conversation.messageNodes.single())
            assertTrue(upserted.isEmpty())

            // Append a second text node while passing the original `lazyImgNode` reference -> instant cache hit!
            val textNode = MessageNode.of(makeMsg(MessageRole.USER, "follow-up"))
            val saved3 = storage.saveWindow(
                saved1.conversation.copy(messageNodes = listOf(lazyImgNode, textNode)),
                windowStartSeq = saved2.windowStartSeq,
            )
            assertSame(lazyImgNode, saved3.conversation.messageNodes.first())
            assertEquals(listOf(textNode.id.toString().lowercase()), upserted)

            // Verify raw node_json export matches canonical encodeToString byte-for-byte even with trickyTitle.
            val rawExport = assertNotNull(storage.exportConversationDocument(id))
            val decodedExport = JsonInstant.decodeFromString<Conversation>(rawExport)
            assertEquals(trickyTitle, decodedExport.title)
            assertEquals(2, decodedExport.messageNodes.size)
            assertEquals(JsonInstant.encodeToString(decodedExport), rawExport)
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }

    @Test
    fun batchMigrationAcrossMultiple50FileChunksVerifiesAllAndRebuildsFts5() = runTest {
        val dir = tempDir("sqlite-batch-mig-120")
        val baseDir = ConversationFile(dir.absolutePath)
        val jsonStorage = JsonConversationStorage(baseDir)

        val ids = (0 until 120).map { idx ->
            val id = Uuid.random()
            jsonStorage.saveConversation(
                Conversation(
                    id = id,
                    assistantId = DEFAULT_ASSISTANT_ID,
                    title = "Batch Conv $idx",
                    messageNodes = listOf(
                        MessageNode.of(makeMsg(MessageRole.USER, "批量迁移会话 $idx 独特词 BatchToken$idx")),
                        MessageNode.of(makeMsg(MessageRole.ASSISTANT, "回复 $idx 羊毛汇总")),
                    ),
                ),
            )
            id
        }

        val storage = SqliteConversationStorage(baseDir, lazyBlobHydration = true)
        try {
            val summaries = storage.listSummaries()
            assertEquals(120, summaries.size)
            val report = assertNotNull(storage.readMigrationReport())
            assertEquals(120, report.totalFiles)
            assertEquals(120, report.verifiedFiles)
            assertEquals(0, report.decodeFailedFiles)
            assertEquals(0, report.verifyFailedFiles)
            assertEquals(240, report.totalNodes)
            assertEquals(ConversationSqlSchema.MIGRATION_COMPLETE, storage.readMigrationState())

            // Verify FTS5 rebuild indexed all batches (first batch, middle batch, last batch)
            assertEquals(1, storage.searchMessages("BatchToken0", conversationId = ids[0]).size)
            assertEquals(1, storage.searchMessages("BatchToken65", conversationId = ids[65]).size)
            assertEquals(1, storage.searchMessages("BatchToken119", conversationId = ids[119]).size)
            // Verify 2-char Chinese LIKE search scoped to a single conversation
            assertEquals(1, storage.searchMessages("羊毛", conversationId = ids[119]).size)
            storage.verifyFts5Integrity()
        } finally {
            storage.close()
            dir.deleteRecursively()
        }
    }
}
