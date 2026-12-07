# Amber iOS 单信息流 Episode + SQLite 架构冻结合同（Stage 0）

- 基线：`d20491de`（synara/b6fb1bed），2026-12-08
- 作者角色：架构总设计（只读审计，未改任何 `.swift` / `.kt`）
- 施工：`antigravity_20x / gemini-4-neon (high)` 按本合同施工 → `codex / gpt` 独立 Review + 修复 → 无线保数据覆盖装机
- 用户铁律（不得破坏）：主化身在**任意自己的会话**都能调用 `bot_create`；专职 Bot 之间可通过 `bot_send_message` 自由多跳传话（`maxRelayHops = 4`，见 `BotCollaborationTools.swift:17`、`:481-514`）。

---

## 0. 现状核查结论（带证据）

| # | 事实 | 证据 | 后果 |
|---|---|---|---|
| F1 | 每次保存都把**整个会话**重新 JSON 编码并整文件覆写 | `JsonConversationStorage.swift:353-412`（`encodeConversation` → `file.writeText`） | 2,940 条会话每次落盘（流式收尾、工具检查点、每次监控续跑）都是 MB 级写 |
| F2 | 切会话/后台写都整文件解码，内存持有全量 `messageNodes` | `JsonConversationStorage.swift:269-323`；`IOSConversationStore.swift:617-649`、`:765-775`、`:826-836` | 冷启动/切换卡顿，内存与条数线性增长 |
| F3 | 全局搜索逐个加载**所有会话**全文 | `IOSConversationContentAccess.swift:46-86`（循环内 `storage.loadConversation`） | `session_search` / 搜索页 O(全部数据) |
| F4 | `history_search` / `history_fetch` / `session_read` 在内存全量数组上线性扫描 | `ChatSessionReadTool.swift:337`、`:401`、`:452-458` | 依赖全量内存，无法窗口化 |
| F5 | 时间线**渲染**已是窗口（首屏 12 → 回填 60，上滑按 60 页揭示，靠 `HistoryRevealAnchor` 保锚） | `NativeChatTimelineView.swift:16-19`、`:728-738`、`:962-1011` | 只需把"揭示更早页"从内存索引延伸到 SQLite 游标，UI 机制可复用 |
| F6 | Episode 基础设施**已存在**：3h 空闲封段、手动新话题、确定性摘要、后台蒸馏进记忆、`episode_recall`、≤8 条/≤300 token 最近索引、上传只取热区 | `ChatEpisode/*`；`ChatRunUploadPreparation.swift:112`；`ChatContextSupport.swift:443-457` | Phase 2 **只收口和扩展**，不另起模型 |
| F7 | Episode 账本是每会话 sidecar JSON，靠 `messageIds` 数组和"消息仍在内存数组里"定位边界；时间戳表封顶 600 条 | `ChatEpisodeStore.swift:43-58`、`:95-98`、`ChatEpisodeModels.swift:43` | 窗口化后边界会失效，必须改用稳定 seq/节点 id |
| F8 | 自动封段只在**用户发送**时检查；专用自动化线 `keepsContextForNextRequest` 永不按空闲封段 | `ChatConversationMutations.swift:2008`；`ChatViewModel+Episode.swift:76-78` | 自动化/监控会话热区无限增长（截图里 2,940 条的"每日盯 AI 羊毛"） |
| F9 | 周期监控每次续跑都在**原会话**写入 `[Amber scheduled continuation]` 用户消息 + 完整助手/工具回合；`[WATCH_SILENT]` 的静默续期也照写 | `ChatScheduledWake.swift:14`、`:69-113`；`IOSWakeScheduler.swift:266-289` | 主信息流噪点的头号来源 |
| F10 | 专用手机自动化线已是独立会话（f1d1d4cf）；Bot 之间对话落在各自 Bot 会话，仅回传主化身时进主会话 | `IOSPhoneAutomationLines.swift:41-98`；`ChatBotCollaborationRunner.swift:111-203` | Phase 3 不重做这两条，只做主流卡片化与过滤 |
| F11 | Shared.framework **已内置** `androidx.sqlite` bundled 驱动（Room `agent_runtime.db`） | `core/agent-store-room/.../IosDatabaseFactory.kt`；`gradle/libs.versions.toml:16`；`shared/build.gradle.kts:12-36` | 引入 SQLite 零新增二进制依赖 |
| F12 | 备份导出直接 zip `conversations/` 目录下的 `{id}.json` | `IOSSyncBackup.swift:112-160`；`SyncBackupView.swift:637-702` | 迁移后若不改，备份会导出冻结的旧 JSON → **静默丢新数据**，Wave A 必改 |
| F13 | 旧 `JsonConversationStorage` 会删除"无对应 JSON 的 blob 目录"（>30 分钟） | `JsonConversationStorage.swift:149-163`、`:913` | 旧 JSON 不能移走/删除，否则降级或残留维护任务会删图片 |
| F14 | Recap 分支标识依赖全部带分支节点 | `ConversationRecap.swift:56-73` | 窗口化后必须由存储层给出全量分支签名 |

---

## 1. 关键架构裁决

### D1. SQLite 放在 KMP 层 `core/conversation-storage`，不放 Swift `sqlite3`
理由：
1. `Conversation` / `MessageNode` / `UIMessage` 的序列化（`JsonInstant`）与 blob 外置编解码（`ConversationBlobCodec`，`internal`）都在 KMP。Swift `sqlite3` 方案要么跨桥拿 JSON 字符串再存（双重编解码），要么在 Swift 重写 codec，都是包袱。
2. bundled SQLite 已经随 Shared.framework 出货（F11），FTS5/trigram 能力由我们固定的 SQLite 版本决定，不受系统 libsqlite3 差异影响。
3. 现有 `jvmTest`（`JsonConversationStorageTest` 1,065 行、`ConversationBlobStorageTest`）可原样扩展，用 Gradle JVM 测试快速覆盖迁移、差量写、分页，比 XCTest 快得多。
4. 符合仓库规则：`core/` 是 iOS 过渡实现；本次不提议迁往 AmberAgent Core 制品。

细节：
- **不用 Room**。schema 含 FTS5 虚表和窗口差量事务，直接用 `androidx.sqlite` 的 `BundledSQLiteDriver().open(path)` + `SQLiteConnection` 手写 SQL，避免 KSP 生成与迁移链开销。
- 新代码放在 `core/conversation-storage` 新包 `app.amber.core.storage.conversation.sqlite`，直接复用 `ConversationBlobCodec`。`commonMain` 加 `implementation(libs.androidx.sqlite.bundled)`。
- 该模块还有 `macosArm64` target（desktop-shared 用 `JsonConversationStorage`，见 `DesktopBridge.kt:548`）。Wave A 第一步必须跑 `:core:conversation-storage:compileKotlinMacosArm64`；若 bundled 驱动不支持该 target，**唯一允许的退路**是把 SQLite 实现拆到新模块 `:core:conversation-store-sqlite`（jvm/iosArm64/iosSimulatorArm64），并把 codec 所需 API 改 `public` 加 `@RequiresOptIn` 注解。不得另做 expect/actual 驱动抽象。
- 桌面端继续用 `JsonConversationStorage`，不动。

### D2. 存储写法：快照接口不变，内部做行级差量（O(变更行)）
Swift 调用方现在都传完整（或窗口）快照。保持这一调用习惯，SQLite 实现内部用"节点对象同一性 + 内容哈希"做 diff，只写变化的行。这样不需要重写几十处调用方的保存逻辑。

### D3. 内存窗口：只在 Swift `IOSConversationStore` 与 `ChatViewModel` 持有热窗口
- `Conversation.messageNodes` 在当前会话里只是**热窗口**（尾部 ≥80 个节点，并保证覆盖整个当前 Episode，硬上限 400 个节点）。
- 窗口起点 `windowStartSeq` 由 Swift store 按会话登记，**不**加到 Kotlin `Conversation` 模型里。
- 需要全量历史的功能（检索、回查、导出、备份、全局搜索）一律走存储查询，不读内存数组。

### D4. 迁移原则：旧 JSON 原地冻结保留，绝不删、绝不移动
迁移完成后 `{id}.json` 原地只读保留（新版本不再读写它们）。原因是 F13：旧构建或残留维护任务看不到 JSON 时会删 blob 目录。只改一个元数据标记来声明迁移已完成。

### D5. Episode：收口现有 `ChatEpisode*`，账本挪进同一个 SQLite
只把 `ChatEpisodeLedger` 的持久化从 sidecar JSON 换成 `episodes` 表（按稳定节点 id / seq 定位）。`ChatEpisodeStore` 的 API、`ChatEpisodeDistiller`、`ChatEpisodeRecallTool`、`recentEpisodesPrompt` 保留并适配。**不新建第二套 Episode 模型**。`ConversationRecapGenerator`（用户可见的"回顾"面板）与 Episode 摘要（给上下文用）职责不同，本项目不合并。

### D6. 降噪：周期任务在独立执行线里跑，主信息流只放结论卡
执行线 = `conversations.kind = 'execution_line'` 的隐藏会话。**不复用** thread_edge 子代理机制，因为子代理会话会被当成 orchestrated child 而收紧工具权限（会连带影响 `bot_create`）。执行线以主化身身份运行，`bot_create` / `bot_send_message` 权限与原会话一致。

---

## 2. Phase 1：SQLite WAL + 游标分页 + 零丢失迁移 + 内存有界时间线

### 2.1 文件与连接
- 路径：`Documents/conversations/amber-conversations.db`（再加 `-wal` / `-shm`）。目录已经 `isExcludedFromBackup`（`IOSConversationStore.swift:197-206`），blob 目录 `{id}.blobs/` 不动。
- PRAGMA（每个连接打开时）：`journal_mode=WAL`、`synchronous=NORMAL`、`foreign_keys=ON`、`busy_timeout=5000`、`temp_store=MEMORY`。
- 每个 DB 路径进程内一个单例（仿 `IosDatabaseFactory`），持两条连接：
  - **writer**：用 `Mutex` 串行，所有写在 `BEGIN IMMEDIATE … COMMIT` 里完成；
  - **reader**：用另一个 `Mutex` 串行，负责分页、检索、导出（WAL 快照读，不被写阻塞）。
- 两条连接都在 `withContext(Dispatchers.Default)` 上执行，与现有 `loadConversation` 一致。App 只有单进程访问 `conversations/`（ShareExtension/Watch 不读写，已核查），所以不需要跨进程锁。

### 2.2 精确表结构（`schema_version = 1`）
```sql
CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
-- 'schema_version'='1'；'legacy_json_migration'='pending'|'complete'；'migration_report'=JSON

CREATE TABLE conversations (
  id TEXT PRIMARY KEY,                 -- 小写 uuid
  header_json TEXT NOT NULL,           -- Conversation(messageNodes=[]) 的 JsonInstant 编码，重建时的权威来源
  title TEXT NOT NULL, assistant_id TEXT NOT NULL,
  create_at INTEGER NOT NULL, update_at INTEGER NOT NULL,   -- epoch ms
  is_pinned INTEGER NOT NULL, memory_mode TEXT NOT NULL,
  message_count INTEGER NOT NULL,      -- 等于节点数，与 toSummary 语义一致
  has_image_generation_tool INTEGER NOT NULL,
  kind TEXT NOT NULL DEFAULT 'main',   -- 'main' | 'execution_line'（Phase 3）
  parent_conversation_id TEXT,         -- 执行线所属原会话
  next_seq INTEGER NOT NULL            -- 下一个尾部追加用的 seq
);
CREATE INDEX idx_conv_list ON conversations(kind, is_pinned DESC, update_at DESC);

CREATE TABLE messages (                -- 一行 = 一个 MessageNode（分支变体都在 node_json 里）
  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  node_id TEXT NOT NULL,
  seq INTEGER NOT NULL,                -- 稳定排序键，间隔 1024
  node_json TEXT NOT NULL,             -- 磁盘形态（amber-blob:// 引用）
  content_hash TEXT NOT NULL,          -- sha256(node_json)
  role TEXT NOT NULL,                  -- 选中变体的 role
  selected_message_id TEXT NOT NULL,
  variant_count INTEGER NOT NULL,
  created_at INTEGER NOT NULL,         -- 选中变体的 createdAt（ms）
  has_image_gen INTEGER NOT NULL,
  PRIMARY KEY (conversation_id, node_id)
);
CREATE INDEX idx_messages_seq ON messages(conversation_id, seq);   -- 不加 UNIQUE（重编号时需要）

CREATE TABLE message_ids (             -- 所有变体 message id → 节点，给 history_fetch / 锚点 / 引用用
  conversation_id TEXT NOT NULL, message_id TEXT NOT NULL, node_id TEXT NOT NULL,
  PRIMARY KEY (conversation_id, message_id)
);

CREATE TABLE blob_refs (conversation_id TEXT NOT NULL, node_id TEXT NOT NULL, blob_name TEXT NOT NULL,
  PRIMARY KEY (conversation_id, node_id, blob_name));
CREATE INDEX idx_blob_refs_name ON blob_refs(conversation_id, blob_name);

CREATE VIRTUAL TABLE message_fts USING fts5(
  text, conversation_id UNINDEXED, node_id UNINDEXED, tokenize = 'trigram');

CREATE TABLE episodes (                -- Phase 2 使用；Wave A 只建表
  conversation_id TEXT NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
  episode_id TEXT NOT NULL,            -- 'ep_0001'，与现有格式一致
  ordinal INTEGER NOT NULL,
  start_node_id TEXT NOT NULL, end_node_id TEXT NOT NULL,
  start_seq INTEGER NOT NULL, end_seq INTEGER NOT NULL,      -- 最近一次已知值，重编号时同步更新
  start_message_id TEXT NOT NULL, end_message_id TEXT NOT NULL,
  turn_count INTEGER NOT NULL, started_at INTEGER NOT NULL, sealed_at INTEGER NOT NULL,
  seal_reason TEXT NOT NULL, title TEXT NOT NULL, summary TEXT NOT NULL,
  distillation_status TEXT NOT NULL,
  PRIMARY KEY (conversation_id, episode_id)
);
CREATE INDEX idx_episodes_seq ON episodes(conversation_id, end_seq);

CREATE TABLE message_timestamps (conversation_id TEXT NOT NULL, message_id TEXT NOT NULL, ts INTEGER NOT NULL,
  PRIMARY KEY (conversation_id, message_id));  -- 取代 ledger 里封顶 600 条的 map

CREATE TABLE legacy_import (            -- 断点续迁账本
  file_name TEXT PRIMARY KEY, sha256 TEXT NOT NULL, byte_size INTEGER NOT NULL,
  node_count INTEGER, status TEXT NOT NULL,  -- 'verified' | 'decode_failed' | 'verify_failed'
  detail TEXT, updated_at INTEGER NOT NULL);
```
- 检索文本由 KMP 生成：取每个节点**所有变体**的 Text 部分、Tool 的 input 和文本型 output、Document 文件名，单行上限 32k 字符。精确片段仍由 Swift 现有投影器在取回的行上计算。
- **FTS 兜底**：Wave A 用测试确认 `PRAGMA compile_options` 含 FTS5，并能建 trigram 表。查询 ≥3 字符走 `MATCH`；<3 字符（常见的 2 字中文词）走 `text LIKE ?`（对 `message_fts` 全表扫描，十万行级别仍是毫秒级）。如果 FTS5 不可用，`message_fts` 降级成普通表，只走 LIKE，接口不变。

### 2.3 KMP API（新增 `SqliteConversationStorage : ConversationStorageInterface`）
保留接口里全部现有方法，语义不变（metadata owner 合并规则照搬 `mergeMessageWriteWithExistingMetadata`）。新增：
```kotlin
data class ConversationWindow(
    val conversation: Conversation,   // messageNodes = 窗口内节点（已 hydrateLazy）
    val windowStartSeq: Long,         // 窗口首节点 seq；空会话为 Long.MIN_VALUE
    val hasOlder: Boolean,
    val totalNodeCount: Int,
)
data class NodePage(val nodes: List<MessageNode>, val firstSeq: Long, val hasOlder: Boolean)

suspend fun loadHotWindow(id: Uuid, minTail: Int = 80, hardCap: Int = 400): ConversationWindow?
suspend fun loadOlderNodes(id: Uuid, beforeSeq: Long, limit: Int = 60): NodePage
suspend fun saveWindow(conversation: Conversation, windowStartSeq: Long): ConversationWindow
suspend fun searchMessages(query: String, conversationId: Uuid?, limit: Int): List<MessageSearchHit> // (conversationId,nodeId,seq,text)
suspend fun fetchNodesByMessageId(id: Uuid, messageIds: List<String>): List<Pair<Long, MessageNode>>
suspend fun nodesInSeqRange(id: Uuid, fromSeq: Long, toSeq: Long, limit: Int): List<Pair<Long, MessageNode>>
suspend fun nodesAfterMessage(id: Uuid, messageId: String, limit: Int): List<Pair<Long, MessageNode>>
suspend fun branchIdentifier(id: Uuid): String       // 拼法与 ConversationRecap.branchIdentifier 完全一致（"node:msg|…" 或 "main"）
suspend fun exportConversationDocument(id: Uuid): String?  // 完整磁盘形态 JSON，给备份/导出用
suspend fun exportedConversationIds(): List<Uuid>
suspend fun createExecutionLine(id: Uuid, parentId: Uuid, title: String): Conversation  // kind='execution_line'；删除 parent 时级联删除
suspend fun executionLineIds(parentId: Uuid): List<Uuid>
// Episode CRUD（Phase 2 使用，Wave A 先实现）：episodes(id) / insertEpisode / updateEpisodeDigest / deleteEpisodes(id)
// / recordMessageTimestamp / timestamps(id, messageIds)
```
- `loadHotWindow` 的起点：`start = min(尾部 minTail 个节点的起点, 当前 Episode 起点)`，再用 hardCap 截断。当前 Episode 起点 = 最后一个 Episode 的 `end_seq` 之后的第一行；没有 Episode 时取尾部窗口。
- `saveConversation(full)` 只给**新建、fork、导入、测试**用，语义是完整替换。Swift 侧对已存在会话的消息写**一律**走 `saveWindow`。

### 2.4 `saveWindow` 差量算法（同一个 `BEGIN IMMEDIATE` 事务内）
1. 读取 `seq >= windowStartSeq` 的行（只读 `node_id, seq, content_hash`）。
2. **防错位守卫**：如果传入节点里有 node_id 存在于 `seq < windowStartSeq` 的行中，直接抛 `ConversationStorageException("stale window")`，不写任何东西。
3. 删除：窗口内已存储、但传入里没有的 node → `DELETE`（同时删 message_ids/blob_refs/fts 行，并记下 blob 候选）。
4. 排序：已存在节点保持原 seq，前提是传入顺序里它们的 seq 仍单调递增；新节点按位置取 seq——在尾部就是 `next_seq`（然后 `next_seq += 1024`），在两个已存在节点之间就取中点。如果顺序被打乱或中点间隙耗尽，把整个窗口重编号为 `windowStartSeq + i*1024`，同时更新 `episodes.start_seq/end_seq` 中落在该范围的缓存值。
5. 内容：节点对象与写缓存里的是**同一引用**就跳过；否则只对这个节点做 externalize + 编码，`content_hash` 不同才 `UPSERT`，并重写它的 message_ids/blob_refs/fts。
6. 更新 `conversations` 行（header_json、update_at、message_count = `COUNT(*)`、has_image_generation_tool = `EXISTS(has_image_gen=1)`）。
7. COMMIT 之后：对 blob 候选，在同一会话里 `NOT EXISTS(blob_refs …)` 才删文件。只要本次 externalize 出现 placeholder，就**不删任何 blob**（沿用 `JsonConversationStorage.swift:387-393` 的规则）。
8. 写缓存：每个会话保存 `nodeId → (节点引用, seq, hash)`，只存当前窗口。任何其他写路径（metadata、导入、删除）都要使该会话的缓存失效。

### 2.5 零数据丢失迁移合同
**触发**：`SqliteConversationStorage` 第一次被调用（任何方法）时，在 writer 锁内检查 `meta.legacy_json_migration`。不是 `complete` 就同步执行迁移，期间所有调用都等着。`IOSConversationStore.bootstrap` 期间根页面已经显示骨架（`isBootstrapped`），骨架上加文案"正在升级本地对话存储…(n/N)"，进度通过 `migrationProgress` 回调给出。
**步骤**（每个文件一个事务，可随时中断，下次从断点继续）：
1. 枚举 `conversations/*.json` 里文件名是 UUID 的文件（与 `scanConversationSummariesUnlocked` 的过滤规则相同）。
2. 对每个文件：读字节 → sha256。如果 `legacy_import` 已经是同 sha 的 `verified` 就跳过。
3. `JsonInstant.decodeFromString<Conversation>`。**不解析 blob**，原样保留 `amber-blob://` 引用。解码失败 → 记 `decode_failed`，文件原地保留，继续下一个（与现在"损坏文件不出现在列表"的行为一致）。
4. 一个事务里：用该会话的 id 删掉可能残留的半截行 → 插入 conversations 行和全部 messages 行（`seq = i*1024`，`next_seq = n*1024`）→ message_ids / blob_refs（从 node_json 解析 `amber-blob://` 名）/ fts。
5. 同一事务内校验：① `COUNT(messages) == messageNodes.size`；② 从行重建的 `Conversation`（`header_json` 解码再 `copy(messageNodes = rows)`）用 `JsonInstant` 编码后，与原文件解码再编码的字符串**逐字节相等**。任一不通过就 ROLLBACK，记 `verify_failed`。
6. 全部文件处理完：`verified + decode_failed + verify_failed == 文件总数`，且 `verify_failed == 0`，才写 `legacy_json_migration='complete'` 和 `migration_report`（文件数、节点总数、失败明细）。有任何 `verify_failed` 就保持 `pending`，**当次会话整体回退到 `JsonConversationStorage` 只读兼容**，并发出 `publishIOError("升级对话存储")`。下次启动重试。
7. 旧数据处理：`{id}.json`、`index.json`、`summary-cache-v1.cache` **原地保留，不删不移**。新版本迁移完成后不再读写它们。
8. 日志：`[AA-STORE-MIGRATION] files=N verified=V decodeFailed=D nodes=M ms=T`，装机线程用它和 DB 查询核对。

**装机验收**（由 Codex/装机线程执行）：装机前沿用 226 份 JSON 的 SHA-256 基线。装机后：① 226 份 JSON 哈希不变（证明没动原件）；② 从容器拷出 db，`SELECT COUNT(*) FROM conversations` = 226 − decode_failed；③ 抽查 3 个会话（含 2,940 条那个），`message_count` 等于对应 JSON 的 `messageNodes` 长度；④ 首页列表数量、标题、置顶与升级前截图一致。

**降级声明**：迁移后再装旧构建，看到的是迁移时刻冻结的旧 JSON（迁移前数据完整）。新版本之后产生的内容旧构建看不到，新会话的图片 blob 可能被旧构建的孤儿清理删掉。**只支持向前升级**，装机流程不得回装旧构建。

### 2.6 孤儿 blob 清理（替代旧 reconcile）
`{id}.blobs/` 只有同时满足以下三条才删：`conversations` 表里没有这个 id，**且**不存在 `{id}.json`，**且**目录 mtime 超过 30 分钟。在 reader 扫描、writer 锁内复核后删除，节奏保持 `scheduleIndexMaintenance` 的后台低优先级。

### 2.7 Swift `IOSConversationStore` 改造合同
- `appStorage` / `storage` 类型从 `JsonConversationStorage` 换成 `SqliteConversationStorage`（测试用的 `baseDirectory` 注入保持不变）。
- 新增 `@ObservationIgnored private var windowStartSeqByConversation: [String: Int64]` 和 `hasOlderByConversation: [String: Bool]`（`hasOlder(for:)` 需要可观察，供时间线使用）。
- `selectConversationIfAvailable` / `ensureConversation` / `bootstrap`：调 `loadHotWindow`，登记 windowStartSeq。
- `persist(_:)`：已存在会话调 `saveWindow(conversation, windowStartSeq: registry[id] ?? Long.MIN)`；新建、fork、导入调 `saveConversation`。写序列、importEpoch、baseline 机制**全部保留**。
- `IOSConversationWriteBaseline` 增加 `windowStartSeq`。后台合并路径（`saveBackgroundCompletion` / `replaceBackgroundMessage` / `saveBackgroundToolCompletion`，`IOSConversationStore.swift:816-1017`）加载非当前会话时，用 `loadHotWindow` 并按 baseline 的 windowStartSeq 对齐（窗口不同就用 `nodesInSeqRange` 补齐到 baseline 起点），保证 `sameMessageIdentity` 比较的是同一起点的两份快照。
- `messages(for:)`：语义改为"热窗口消息"，doc 注释写明。
- 新增 `loadOlderPage(for id:) async -> Int`（返回本次前插的节点数）：调 `loadOlderNodes(beforeSeq: registry[id])`，前插进 `currentConversation`（`setCurrent`，**不** bump `conversationSwitchedRevision`），更新 registry 和 hasOlder。
- `refreshSummaries` / `listSummaries`：直接查 `conversations`，`WHERE kind='main'`（Phase 3 才有 execution_line，Wave A 先带上这个过滤条件）。
- `branchIdentifier(for:messages:)`（`IOSConversationStore.swift:312`）：当前会话也改为 `storage.branchIdentifier(id)`，保证 recap key 与窗口无关、与旧格式一致。
- 预留给 Phase 3：`createExecutionLine(parent:title:) async -> KotlinUuid?`（包装 KMP 同名 API，遵守 importEpoch 和删除守卫）；`deleteConversation` 同时删除 `executionLineIds(parent)`。B3 只调用这两个方法，不改本文件。
- `IOSSyncBackup.conversationsZip`：改为遍历 `exportedConversationIds()` + `exportConversationDocument(id)`，再走原有的 `inlineConversationBlobsForExport` 内联逻辑；**不得**再读目录里的 `*.json`。恢复路径 `importConversationDocuments` 不变（落到 SQLite 的 importConversations）。已知限制：备份文档不带 `kind`，从备份恢复的执行线会作为普通会话出现，可接受，不额外加 sidecar。

### 2.8 窗口内不变量（Review 重点）
- I1：VM 的 `state.messages` 与 `store.currentConversation.currentMessages` 永远是同一个窗口（同一个 windowStartSeq）。所有按 index 的编辑/重生成（例如 `ChatConversationMutations.swift:2538`）都是窗口内 index。
- I2：窗口 ⊇ 当前 Episode（由 `loadHotWindow` 保证）。因此 `activeEpisodeMessages`、压缩（按 `sourceMessageIds` 匹配，index 只作诊断）、fork（`IOSThreadOrchestrationToolService.swift:517`）结果不变。
- I3：任何"需要全量历史"的功能都不能读 `messages` 数组（清单见 Track B1）。
- I4：对已存在会话，Swift 不得调用 `saveConversation`（全量替换），只能 `saveWindow`。

---

## 3. Phase 2：隐式 Episode 自动封段 + 记忆蒸馏 + 热区上下文

### 3.1 账本迁移（收口，不新建模型）
- `ChatEpisodeStore` 保留 `@MainActor` 内存缓存和现有公开 API。持久化改走 KMP Episode CRUD（异步写，测试保留 `flushPendingWritesForTesting`）。
- 首次读某会话时，如果 `conversation-episodes/{id}.json` 存在且 DB 里还没有该会话的 episodes：导入（`afterMessageId` / `startMessageId` 经 `message_ids` 映射到节点和 seq，映射不到的就丢弃这条），写入 `message_timestamps`，再把 sidecar 改名为 `.imported`（不删）。
- `ChatEpisodeRecord` 加 `startSeq` / `endSeq` / `endNodeId`。`messageIds` 字段从持久化里去掉（需要时用 `nodesInSeqRange` 取）。保留 `id` 格式 `ep_%04d`。
- 边界解析改用 seq：`activeBoundary = 最后一个 episode 的 end_seq`；当前热区 = `seq > end_seq` 的行。删除边界消息不再需要 `messageIds` 回退。`timelineBoundaries` 只为锚点在窗口内的 episode 出分隔线。
- `resolvedTimestampMillis`：先查 `message_timestamps`，再退回 `finishedAt` / `createdAt`。去掉 600 条封顶。

### 3.2 自动封段条件（在追加任意新用户侧回合之前检查）
统一入口 `ChatViewModel.sealActiveEpisodeIfNeeded(trigger:, incomingMillis:)`，取代 `sealActiveEpisodeForIdleGapIfNeeded`。调用点有三个：用户发送（`ChatConversationMutations.swift:2008`）、wake 续跑追加 marker 之前（`ChatScheduledWake.swift:72` 之前）、Bot relay 追加之前（`ChatBotCollaborationRunner.swift:162` 之前）。依次判断，命中即封段：

| 原因 `ChatEpisodeSealReason` | 条件 | 适用范围 |
|---|---|---|
| `manualNewTopic`（已有） | 用户点"✦ 新话题" | 所有 |
| `idleTimeout`（已有） | 距热区最后一条可见消息 > 3h | 普通会话（专用自动化线仍豁免，保持 F8 现有语义） |
| `crossDay`（新） | 本地日期变了，且距上一条 ≥ 30 分钟（避免把跨午夜的连续聊天切开） | 普通会话 |
| `turnThreshold`（新） | 热区有效回合 ≥ 40（`countEffectiveTurns`） | **所有会话，含专用线/执行线** |
| `tokenThreshold`（新） | 热区估算 token ≥ min(24k, 当前模型 compaction 触发阈值 × 0.6) | **所有会话** |
| `legacyBackfill`（新） | 打开会话时热区节点 > 400：把"最后 40 个有效回合之前"的部分一次封成一个 episode（只用确定性摘要，不调 LLM） | 所有会话，只对存量数据触发一次 |

- 阈值写成 `ChatEpisodeConstants` 常量，不加设置项。
- 封段是同步的、零延迟（只写行 + 确定性摘要 `ChatEpisodeSummarizer`）。蒸馏走现有 `ChatEpisodeDistiller.scheduleDistillationIfEligible`，后台低优先级执行，完成后 `updateEpisodeDigest` 回写标题和摘要，并触发记忆提炼（已有链路：去重后写入 `IOSMemoryPersistence`）。`legacyBackfill` 和执行线上的封段**不触发**蒸馏（防止巡检流水污染长期记忆），状态记为 `skippedShort`。

### 3.3 LLM 请求组装口径（保持现有顺序，只确认不变量）
Soul / 系统提示 → 长期记忆（现有注入）→ `Recent Episodes Index`（≤8 条 / ≤300 token，`ChatContextSupport.swift:443`）→ 当前热区 Episode 原文（`ChatRunUploadPreparation.swift:112`，在其上叠加现有 compaction 投影）→ 常驻工具 `episode_recall` / `history_search` / `history_fetch`（`ChatGenerationRequestBuilder.swift:627-635`）。
改动只有两处：① `ChatEpisodeRecallTool.sliceMessages` 改成按 episode 的 seq 范围查 `nodesInSeqRange`，不再依赖 `allMessages`；关键词检索改走 `searchMessages` 再按 episode 范围归属。② orchestrated child 仍然拿不到索引（现有规则）。

### 3.4 单信息流跨 Episode 的时间分隔
`ChatEpisodeSealReason.timelineDividerTitle` 按原因分别处理：
- `manualNewTopic`：保留"✦ 新话题 · 前序重点已归档"；
- `idleTimeout` / `crossDay`：轻量时间分隔，如"12月7日 周日 21:40"（今天显示"今天 HH:mm"）；
- `turnThreshold` / `tokenThreshold` / `legacyBackfill`：细线 + "前文已归档"。
复用现有 `ChatContextCompactBoundary(isEpisodeBoundary: true)` 渲染通道，不新增视图类型。

---

## 4. Phase 3：单信息流降噪（结论卡化）

### 4.1 周期/定时任务（头号噪点，F9）
- `IOSWakeTask` 增加 `executionConversationID: String?`（Codable 缺省为 nil，兼容旧数据）。
- 第一次执行时，创建隐藏执行线会话：`kind='execution_line'`、`parent_conversation_id = task.conversationID`、标题 = `task.title`，再回写 `executionConversationID`。之后每轮续跑的 marker 消息和全部回合都写进执行线（`startWakeTask` 的目标会话改成执行线）。
- 每轮跑完（`recordRunTerminal`），按以下规则决定原会话里插什么：
  - `[WATCH_SILENT]` 静默续期：**原会话不写任何消息**，只更新 `task.lastCheckSummary`（现有字段）；
  - `[WATCH_TRIGGERED]`、一次性任务完成、失败或中断：在原会话追加**一条**助手结论卡消息。正文是 `IOSWakeTaskOutput.text(...)` 截断到 ≤600 字的结论；metadata 写 `amber.execution.card = {taskId, executionConversationId, runId, status}`；
  - 同一任务同一 runId 只插一次（消息 id 用 `IOSWakeTaskOutput.messageID` 同款 SHA 派生，种子 `amber-wake-card:{taskId}:{runId}`），保证幂等。
- 结论卡渲染为紧凑卡片：标题 + 状态 + 结论 +"查看执行过程"，点击打开执行线的只读时间线（执行线会话本身就能用 `NativeChatTimelineView` 打开）。结论卡是普通助手消息，所以会进 LLM 上下文，原会话的连贯性不丢。
- `scheduledWakeContextPrompt` 里的 "Write progress and results back to this original conversation" 改为说明"本轮在任务执行线中运行，结论会由系统汇总回原会话"。
- `IOSWakeTaskOutput.text(for:in:)` 冷读改为对执行线做 `nodesAfterMessage(markerId)`（`executionConversationID == nil` 的老任务继续读原会话）。
- 存量：**不搬迁**历史消息。"每日盯 AI 羊毛"这类旧会话靠 Phase 2 的 `legacyBackfill` 变轻，下一轮续跑起就进执行线。
- 执行线以主化身身份运行，不是 orchestrated child：`bot_create` / `bot_send_message` / `wake_*` 工具暴露与原会话一致。执行线不进首页列表（`kind` 过滤）。在"任务"页 / 任务详情里可以进入（`IOSWakeTasksSection.swift` 加入口）。删除原会话时级联删除它的执行线。

### 4.2 手机自动化
- 专用线（`isDedicated`）已经是独立会话，**不改**。
- 普通会话里的临时手机任务：步骤是同一条助手消息里的工具 part，现在已经由 `ChatPhoneToolGrouping` 合并展示。**本项目不改**，避免过度工程。存储膨胀由 Phase 1 的行级写和 blob 外置解决。

### 4.3 专职 Bot
- Bot 之间的往来已经落在各 Bot 自己的会话里（F10），**不改调度语义**。`maxRelayHops = 4`、`replyToSender`、主化身任意会话都能 `bot_create`（`BotCollaborationTools.swift:497-514`）原样保留。
- 传回主会话的 relay 用户消息（`makeRelayUserMessage`，带 relay metadata）在主时间线里渲染成紧凑"来自 {Bot名} 的消息"卡片，默认折叠长正文（只改展示，消息与 LLM 上下文不变）。
- Bot 会话 `kind` 仍是 `main`（保持现有 Bot 页和列表行为），本项目不改。

---

## 5. Stage 1 施工分轨与零冲突文件归属

### Wave A：地基（单线程，必须先完成并合入）
**负责**：KMP SQLite 引擎 + 迁移 + 窗口 API；Swift 存储切换 + 备份导出修复。
- 新增：`core/conversation-storage/src/commonMain/kotlin/app/amber/core/storage/conversation/sqlite/{SqliteConversationStorage.kt, ConversationSqlSchema.kt, LegacyJsonMigration.kt, ConversationNodeDiff.kt, ConversationSearchText.kt, ConversationEpisodeRows.kt}`
- 新增：`core/conversation-storage/src/jvmTest/.../sqlite/{SqliteConversationStorageTest.kt, LegacyJsonMigrationTest.kt, SaveWindowDiffTest.kt, SqliteSearchTest.kt}`
- 修改：`core/conversation-storage/build.gradle.kts`（加 sqlite-bundled 依赖）、`ConversationBlobs.kt`（只允许加一个按节点提取 blob 名的 internal helper）
- 修改：`iosApp/iosApp/IOSConversationStore.swift`、`iosApp/iosApp/Chat/Storage/IOSConversationContentAccess.swift`（全局搜索改 FTS）、`iosApp/iosApp/IOSSyncBackup.swift`、`iosApp/iosApp/SyncBackupView.swift`（只改导出数据源）、根页面骨架迁移文案所在视图（只加一行进度文案）
- XCTest：`IOSConversationStoreTests` / `IOSConversationStorePersistenceTests` / `IOSConversationStoreConcurrencyTests` / `IOSConversationStoreBranchingTests` / `IOSSyncBackupTests` / `IOSP1BackupTests` 全绿，并新增 `IOSConversationSqliteMigrationTests.swift`
- 必过验收：
  1. 迁移：构造 3 份 JSON（含分支变体、blob 引用、一份损坏文件）→ 校验 verified=2、decode_failed=1、JSON 原件字节不变；中途抛异常模拟崩溃后重跑，结果幂等；
  2. 往返：迁移后 `loadConversation` 编码结果与原 JSON 解码再编码**字节相等**；
  3. 差量：2,000 节点会话里只改最后一个节点 → 只写 1 行（用测试钩子计数）；
  4. 窗口：`saveWindow` 不会删除 `seq < windowStartSeq` 的任何行；错位窗口抛 `stale window`；
  5. blob：删除节点后只回收无人引用的 blob；有 placeholder 时一个都不删；
  6. 搜索：2 字中文、3 字以上中英文都能命中；
  7. `branchIdentifier` 与 `ConversationRecap.branchIdentifier(for:)` 对同一会话输出完全相同；
  8. 备份 zip 包含迁移后新写入的消息；
  9. `:core:conversation-storage:jvmTest`、`compileKotlinIosArm64`、`compileKotlinMacosArm64` 全部通过。

### Wave B：三轨并行（基于 Wave A 合入后的提交，文件零交叉）

**Track B1：分页时间线 + 检索直查**
- 修改：`Chat/Timeline/NativeChatTimelineView.swift`、`Chat/Timeline/NativeTimelineProjectionCache.swift`、`ChatViewportCoordinator.swift`（新增 `ChatEvent.historyPrepended`）、`Chat/Timeline/ChatTimelineUpdates.swift`、`ChatViewModel.swift`（只加 `loadOlderPage()` 和 `ChatMessageUpdateSignal.prependedCount`）、`AgentRuntime/Tools/Runtime/ChatSessionReadTool.swift`、`Automation/IOSWakeScheduler.swift`（只改 `reconcileInterruptedTasksIfNeeded` 的读取方式）
- 时间线规则：`loadEarlierMessages` 在 `startIndex == 0 && store.hasOlder(for:)` 时调用 `loadOlderPage()`。前插后 `historyStartIndex = max(0, prependedCount - historyPageSize)`，`HistoryRevealAnchor` 指向前插前的首条可见消息 id。`projectionCache` 对前插做失效重建（不做 index 平移优化）。顶部同时只允许一次前插请求在途，到顶后不再触发。
- 检索规则：`history_search` → `searchMessages(conversationId)` 取候选，再在 Swift 侧用 `projectMessageText` 计算片段和 stale 标记；`history_fetch` / `session_read(message_id)` → `fetchNodesByMessageId`；`session_read` 最新 N 条 → 热窗口尾部。
- XCTest：`ChatNativeTimelineReplayHistoryTests` 增加"SQLite 前插保锚 0 跳动"用例（锚点消息前插前后 `minY` 偏差 ≤ 0.5pt）；`IOSHistoryToolTests` 覆盖窗口外命中；`ColdStartAndLargeSessionScalePerfTests` 增加 3,000 节点会话的冷切换（只加载 ≤400 节点，断言内存中节点数）。

**Track B2：隐式 Episode 自动封段 + 热区上下文**
- 修改：`ChatEpisode/ChatEpisodeStore.swift`、`ChatEpisode/ChatEpisodeModels.swift`、`ChatEpisode/ChatViewModel+Episode.swift`、`ChatEpisode/ChatEpisodeRecallTool.swift`、`ChatEpisode/ChatEpisodeContextSupport.swift`、`Chat/Session/ChatConversationMutations.swift`（只改 :2008 一处调用）
- 不改 `ChatEpisodeDistiller.swift` 的蒸馏逻辑，只在调用侧按 `sealReason` 决定是否调度。
- XCTest：`ChatEpisodeTests` 扩展——sidecar 导入幂等；crossDay（23:50 → 00:10 不切，23:00 → 次日 08:00 切）；第 40 个回合触发 turnThreshold；专用线触发 turnThreshold 但不触发 idle；legacyBackfill 只触发一次且不调度蒸馏；删除边界消息后热区仍正确；`episode_recall` 能读取窗口外的 episode 原文。

**Track B3：Phase 3 降噪与结论卡**
- 修改：`Automation/IOSWakeTaskStore.swift`（新字段）、`Automation/IOSWakeTaskOutput.swift`、`Chat/Session/ChatScheduledWake.swift`、`Automation/IOSWakeScheduler.swift`（只改 `recordRunTerminal`，与 B1 的改动不在同一函数；合并时由后合者 rebase）、`Automation/IOSWakeTasksSection.swift`（执行线入口）、`SpecialistBot/ChatBotCollaborationRunner.swift`（只在 relay 追加前调用 B2 的封段入口——**依赖 B2**，B3 先留 `// B2-HOOK` 调用点，最后合并时接上）、结论卡和 relay 卡渲染所在的时间线消息视图（新建 `Chat/Timeline/ChatExecutionCardView.swift`，只在 `ChatTimelineChunkView.swift` 的分发处加一个分支）
- 执行线的会话创建/列表过滤需要的 store 方法（`createExecutionLine(parent:title:)`）由 **Wave A 预留**在 `IOSConversationStore.swift`，B3 不改该文件。
- XCTest：`ChatScheduledWakeTests` 扩展——SILENT 一轮原会话节点数不变；TRIGGERED 一轮原会话 +1 结论卡；同一 run 重放幂等；老任务（无 executionConversationID）兼容；执行线不在 `summaries` 里；在执行线里调用 `bot_create` 成功、`bot_send_message` 4 跳成功、第 5 跳被拒（`SpecialistBotAndReactionsTests` 增补）。

**冲突说明**：`IOSWakeScheduler.swift` 是唯一被两轨触及的文件（B1 改 `reconcileInterruptedTasksIfNeeded`，B3 改 `recordRunTerminal`），两处函数不重叠。合并顺序：B2 → B1 → B3。

### 收尾（Codex 独立 Review + 修复）
按"真问题 / 假阳性 / by design"三分类后再定点修复。重点审：§2.8 的 I1–I4、迁移校验与回退分支、备份数据源、blob 回收条件、执行线权限没有被收紧。

### 装机
按既有 Xcode CoreDevice 无线保数据覆盖安装流程执行，验收清单见 §2.5，另加：主会话发一条消息 + 上滑翻页 + 打开"每日盯 AI 羊毛"会话，首屏 < 1s、无跳动。

---

## 6. 明确不做（防过度工程）
- 不做 Room、不做 Swift sqlite3 并行实现、不做驱动抽象层。
- 不迁移 sidecar（list-previews、artifact-shelf、recaps、message-interactions、task-ui-drafts、compacts）。
- 不搬迁存量自动化消息，不改临时手机任务展示，不改 Bot 调度语义。
- 不删除、不移动任何旧 JSON；不提供"清理旧存储"按钮（将来单独立项）。
- 窗口不做向下裁剪：本次会话里上滑加载的页一直保留，切换会话或冷启动后回到热窗口。
