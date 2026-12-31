import Foundation
import Observation
import UIKit
@preconcurrency import Shared

// MARK: - IOSUserVisibleError

enum IOSUserVisibleErrorSeverity: String, Equatable {
    case info
    case warning
    case error
}

/// A user-facing error that can be surfaced through the app-level alert bus.
/// Keep it domain-neutral so storage, workspace sync, MCP, memory, and board
/// failures can share the same visible channel without inventing new alerts.
struct IOSUserVisibleError: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let message: String
    let severity: IOSUserVisibleErrorSeverity
}

// MARK: - IOSConversationIOError

/// A storage I/O failure surfaced to the UI (disk full / write failed /
/// corruption). Bound to a top-level `.alert(item:)` so the user learns a
/// save/delete/rename failed instead of silently believing it succeeded.
struct IOSConversationIOError: Identifiable, Equatable {
    let id = UUID()
    let operation: String        // e.g. "save", "delete", "rename"
    let detail: String           // human-readable summary

    var message: String {
        IOSAppLocalization.formatted(
            "会话存储「%@」失败：%@。请检查存储空间后重试。",
            defaultValue: "会话存储「%@」失败：%@。请检查存储空间后重试。",
            arguments: [
                IOSAppLocalization.string(operation, defaultValue: operation),
                detail,
            ]
        )
    }

    var userVisibleError: IOSUserVisibleError {
        IOSUserVisibleError(
            title: IOSAppLocalization.string("会话存储出错", defaultValue: "会话存储出错"),
            message: message,
            severity: .error
        )
    }
}

private struct IOSConversationImportInProgressError: LocalizedError {
    var errorDescription: String? {
        "会话恢复正在进行，请等待完成后再试。"
    }
}

private final class IOSConversationMigrationRelay: @unchecked Sendable {
    var onProgress: (@MainActor @Sendable (Int, Int) -> Void)?
    var onFallback: (@MainActor @Sendable (String) -> Void)?
}

/// Top-level `nonisolated` factory so Swift 6 does not infer `@MainActor` isolation
/// onto the KMP ObjC blocks invoked from Kotlin `Dispatchers.Default`.
private func makeSqliteConversationStorage(
    baseDirPath: String,
    lazyBlobHydration: Bool,
    relay: IOSConversationMigrationRelay
) -> SqliteConversationStorage {
    SqliteConversationStorage(
        baseDir: ConversationFile(path: baseDirPath),
        lazyBlobHydration: lazyBlobHydration,
        migrationProgress: { completed, total in
            let done = completed.intValue
            let count = total.intValue
            Task { @MainActor in
                relay.onProgress?(done, count)
            }
        },
        onMigrationFallback: { detail in
            Task { @MainActor in
                relay.onFallback?(detail)
            }
        }
    )
}

// MARK: - IOSConversationStore

struct IOSConversationWriteBaseline: Equatable {
    fileprivate let key: String
    fileprivate let sequence: UInt64
    /// A restore replaces persisted documents as a coherent user-visible snapshot.
    /// A run that captured its baseline before that replacement must not write
    /// its old transcript back after the import finishes.
    fileprivate let importEpoch: UInt64
    /// Hot window start seq at the time this baseline was captured (§2.7).
    fileprivate let windowStartSeq: Int64
    fileprivate let firstMessageID: KotlinUuid?
}

/// iOS 端会话生命周期管理器。把 [SqliteConversationStorage]（KMP SQLite WAL 存储）包成
/// SwiftUI 可观察的状态：持有当前会话热窗口 + 会话摘要列表。
///
/// 本类的可观察状态由 MainActor 持有；存储内部用 writer/reader Mutex 串行化 WAL 读写。
/// 完整会话读取与解码在 KMP 后台 dispatcher 完成，再回主线程提交状态。
@MainActor
@Observable
final class IOSConversationStore {

    private static let defaultHotWindowMinTail: Int32 = 80
    private static let defaultHotWindowHardCap: Int32 = 400
    private static let coldStartTailLimit: Int32 = 24
    private static let olderPageSize: Int32 = 60

    private static let appMigrationRelay = IOSConversationMigrationRelay()

    @ObservationIgnored weak var chatSyncGateway: MacGatewayStore?
    let artifactStore: IOSConversationArtifactStore
    let recapStore: IOSConversationRecapStore
    let intelligentUIStateStore: IOSIntelligentUIStateStore
    let interactionStore: IOSMessageInteractionStore

    /// Shared by the foreground panel and background completion callbacks.
    /// The generator holds this store as unowned to keep ownership one-way.
    @ObservationIgnored lazy var recapGenerator: ConversationRecapGenerator = {
        ConversationRecapGenerator(
            conversationStore: self,
            recapStore: recapStore,
            textProvider: OpenAIKmpProviderAdapter()
        )
    }()

    // MARK: - Observable state

    /// 当前选中的会话。App 启动时由 [bootstrap] 选最近一条或新建。
    private(set) var currentConversation: Conversation?

    /// 当前会话的轻量标题投影：仅在标题真正变化时写入，供 `ChatView.body` 订阅，
    /// 避免同会话落盘替换 `currentConversation` / bump `currentRevision` 触发整棵视图树重算。
    private(set) var currentTitle: String?

    /// 当前会话的轻量 ID 投影：仅在切换/清空会话时写入，供 `ChatView` 的 timeline `.id(...)` 订阅，
    /// 避免同会话落盘触发 `ChatView.body` 重算。
    private(set) var currentConversationID: KotlinUuid?

    @ObservationIgnored private var cachedRecapBranchIDEntry: (revision: Int, value: String?)?
    @ObservationIgnored private var cachedBranchIdentifierByConversation: [String: String] = [:]

    var currentRecapBranchID: String? {
        let rev = currentRevision
        if let cached = cachedRecapBranchIDEntry, cached.revision == rev {
            return cached.value
        }
        let resolved: String?
        if let currentConversation {
            let key = sequenceKey(for: currentConversation.id)
            resolved = cachedBranchIdentifierByConversation[key]
                ?? ConversationRecap.branchIdentifier(for: currentConversation)
        } else {
            resolved = nil
        }
        cachedRecapBranchIDEntry = (rev, resolved)
        return resolved
    }

    /// 会话摘要列表（按 updateAt 倒序、置顶优先，由 KMP 层排序）。
    private(set) var summaries: [ConversationSummary] = []

    /// 启动引导是否已经走完一次（成功或失败都算结束）。
    /// 根聊天页用它区分「历史还没读上来」和「这个会话真的没有消息」，
    /// 前者展示与最终页同构的中性骨架，后者才展示欢迎空态。
    private(set) var isBootstrapped = false

    /// 首次启动从旧 JSON 迁移到 SQLite 期间的进度文案，例如「正在升级本地对话存储…(12/226)」。
    private(set) var migrationStatusText: String?

    /// 热窗口是否还有更早的历史节点可上滑翻页（可观察，供时间线使用，§2.7）。
    private(set) var hasOlderByConversation: [String: Bool] = [:]

    /// 每个会话当前热窗口的起点 seq（§2.7）。
    @ObservationIgnored private var windowStartSeqByConversation: [String: Int64] = [:]
    @ObservationIgnored private var executionLineIDs: Set<String> = []
    @ObservationIgnored private var totalNodeCountByConversation: [String: Int32] = [:]
    @ObservationIgnored private var coldStartTailOnlyConversationIDs: Set<String> = []
    @ObservationIgnored private var coldStartReconciliationTask: Task<Void, Never>?
    @ObservationIgnored private var coldStartCacheRefreshTask: Task<Void, Never>?
    @ObservationIgnored private var lastSyncedColdStartTopID: String?
    @ObservationIgnored private var deferredAuxiliaryHydrationStarted = false

    func isColdStartTailOnly(for id: KotlinUuid) -> Bool {
        coldStartTailOnlyConversationIDs.contains(sequenceKey(for: id))
    }

    func isExecutionLine(_ id: KotlinUuid) -> Bool {
        executionLineIDs.contains(sequenceKey(for: id))
    }

    func hasOlder(for id: KotlinUuid) -> Bool {
        hasOlderByConversation[sequenceKey(for: id)] ?? false
    }

    func windowStartSeq(for id: KotlinUuid) -> Int64 {
        windowStartSeqByConversation[sequenceKey(for: id)] ?? Int64.min
    }

    /// 全部已持久化会话摘要。子代理会话不进入 [summaries]，但仍保留在这里供
    /// 编排详情、存储统计和清理操作按明确目标访问。
    private(set) var allSummaries: [ConversationSummary] = []

    /// 单调递增的摘要列表修订号：每次 summaries / allSummaries 变化时 +1。
    /// 供视图层 O(1) 监听摘要集合变更，避免每次 body 重算都遍历 261 条摘要做 Hasher。
    private(set) var summariesRevision: Int = 0

    /// 首页列表 meta 用的 LLM 浓缩预览（会话 id 字符串 → 单行文案）。
    /// 与 KMP `ConversationSummary` 解耦：不改 index schema，落盘在 conversations/list-previews.json。
    private(set) var listPreviewsByConversationId: [String: String] = [:]

    /// 标题 LLM 一并选出的列表图标 key（`HomeConversationIcon.llmCatalog`）。
    /// 不改 conversation schema，落盘在 conversations/list-icons.json。
    private(set) var listIconsByConversationId: [String: String] = [:]

    /// 单调递增的修订号：每次 currentConversation 被替换（新建/切换/删除回退/落盘/分支）时 +1。
    /// 供需要感知「当前会话内容可能变了」的 UI 观察（如 island 标题）。
    /// 注意：它对「同会话落盘」也会 +1，因此不能用它判断「是否切到了别的会话」——
    /// 那是 conversationSwitchedRevision 的职责。把两者混淆会导致 viewport 误把落盘当切会话，
    /// 重建 ScrollView → 抖动 + 上滑看历史被甩回锚点。
    private(set) var currentRevision: Int = 0

    /// 单调递增的「切会话」修订号：**只在真正切换到另一个会话时** +1
    /// （newConversation / selectConversation / 删除当前后退到别的会话）。
    /// 同会话落盘、分支编辑、重命名、置顶**不** bump 它。
    /// 供 viewport/ChatView 观察以判断是否需要重灌历史 + 重新从底部实现落位。
    private(set) var conversationSwitchedRevision: Int = 0

    /// 后台生成/后台工具回填落盘完成的定向信号。只在后台路径 bump——
    /// 普通前台落盘绝不碰它,否则会复发"每次落盘重灌历史"的甩回老 bug。
    private(set) var backgroundContentRevision: Int = 0
    /// 待通知的后台内容落盘会话集合。集合(而非单值)天然免疫同 tick 多会话
    /// 落盘的观察合并;消费由 ChatView 显式调用 consume,门控跳过时不消费,
    /// 生成收尾事件会补查——两类丢通知(覆盖/消费无重试)都由此闭环。
    private(set) var pendingBackgroundContentConversationIds: Set<String> = []

    /// ChatView 在真正完成"上屏"处理后调用，把该会话从待通知集合里移除。
    /// 门控跳过（前台生成中）时不应调用——保留待通知状态，等收尾事件补查。
    func consumeBackgroundContentNotification(for conversationId: String) {
        pendingBackgroundContentConversationIds.remove(conversationId)
    }

    /// 最近一次存储 I/O 错误（磁盘满/写失败/损坏）。绑定到顶层 `.alert(item:)`
    /// 让用户看到失败，避免"以为保存了实际没保存"的静默丢数据。nil = 无未读错误。
    /// 成功刷新列表不会自动清空它；只有用户 dismiss alert 时才清空。
    private(set) var lastIOError: IOSConversationIOError?

    /// App-level visible error bus. `lastIOError` remains for compatibility and
    /// tests, while new domains should publish here directly.
    private(set) var lastUserVisibleError: IOSUserVisibleError?

    /// Dismiss the current IO error (called by the alert's OK action).
    func clearIOError() {
        clearUserVisibleError()
    }

    func clearUserVisibleError() {
        lastIOError = nil
        lastUserVisibleError = nil
    }

    func publishUserVisibleError(_ error: IOSUserVisibleError) {
        lastUserVisibleError = error
    }

    func publishIOError(operation: String, detail: String) {
        let error = IOSConversationIOError(operation: operation, detail: detail)
        lastIOError = error
        publishUserVisibleError(error.userVisibleError)
    }

    // MARK: - Private

    // App Intents and background entry points can create another Swift store in the
    // same process. Share the disk owner (and its operation mutex) for the app directory.
    private static let appDirectory: URL = {
        let documents = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        var directory = documents.appendingPathComponent("conversations")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? directory.setResourceValues(values)
        return directory
    }()
    private static let appStorage: SqliteConversationStorage = makeSqliteConversationStorage(
        baseDirPath: appDirectory.path,
        lazyBlobHydration: true,
        relay: appMigrationRelay
    )
    let storage: SqliteConversationStorage
    let storageDirectoryURL: URL
    @ObservationIgnored private var indexMaintenanceTask: Task<Void, Never>?
    private let listPreviewsFileURL: URL
    private let listIconsFileURL: URL
    private let latestImageGenerationFileURL: URL
    @ObservationIgnored private let listPreviewsSnapshotFile: DebouncedSnapshotFile?
    @ObservationIgnored private let listIconsSnapshotFile: DebouncedSnapshotFile?
    @ObservationIgnored private let latestImageGenerationSnapshotFile: DebouncedSnapshotFile?
    @ObservationIgnored private var hasPendingListPreviewsWrite = false
    @ObservationIgnored private var hasPendingListIconsWrite = false
    @ObservationIgnored private var hasPendingLatestImageGenWrite = false
    @ObservationIgnored nonisolated(unsafe) private var auxiliaryBackgroundObserver: NSObjectProtocol?
    @ObservationIgnored private var latestImageGenerationStore = IOSLatestImageGenerationStoreState()
    @ObservationIgnored private var metadataHydrationTask: Task<Void, Never>?
    @ObservationIgnored private var dirtyListPreviewKeys: Set<String> = []
    @ObservationIgnored private var dirtyListIconKeys: Set<String> = []
    @ObservationIgnored private var didMutateLatestImageGenerationStore = false
    private let subagentConversationIDsProvider: () async throws -> Set<String>
    private let threadEdgeDaoProvider: (() -> ThreadEdgeDao)?
    private var deletedConversationIds: Set<String> = []
    private var subagentConversationIDs: Set<String> = []
    private(set) var didLoadSummaries = false
    private var writeSequences: [String: UInt64] = [:]
    @ObservationIgnored var branchMutationConversationIDs: Set<String> = []
    @ObservationIgnored var messageSnapshotWriteCounts: [String: Int] = [:]
    private(set) var importEpoch: UInt64 = 0
    /// A restore must first drain snapshot writers that have already crossed
    /// into the Store, then keep newly-started writers out until the restored
    /// document is selected into `currentConversation`.
    private(set) var isImportingConversationDocuments = false
    private var inFlightConversationWrites = 0
    private var conversationWriteDrainContinuations: [CheckedContinuation<Void, Never>] = []

#if DEBUG
    var beforePersistForTesting: ((Conversation) async -> Void)?
    var afterPersistReservationForTesting: ((Conversation) async -> Void)?
    var beforeDeleteForTesting: (() async throws -> Void)?
    var beforeMessageLoadForTesting: ((KotlinUuid) -> Void)?
#endif

    // MARK: - Init

    init(
        baseDirectory: URL? = nil,
        subagentConversationIDsProvider: (() async throws -> Set<String>)? = nil,
        threadEdgeDaoProvider: (() -> ThreadEdgeDao)? = nil,
        lazyBlobHydration: Bool? = nil,
        asyncAuxiliaryPersistence: Bool? = nil
    ) {
        // Documents/conversations/ —— iOS Documents 目录会被 iTunes 文件共享暴露，
        // 第一版可接受（便于调试）；后续如要隐藏可换 Application Support。
        let directory = baseDirectory ?? Self.appDirectory
        self.storageDirectoryURL = directory
        let previewsURL = directory.appendingPathComponent("list-previews.json")
        let iconsURL = directory.appendingPathComponent("list-icons.json")
        let latestImageGenURL = directory.appendingPathComponent("latest-image-gen-v1.json")
        let effectiveLazyBlobs = lazyBlobHydration ?? (baseDirectory == nil)
        let migrationRelay: IOSConversationMigrationRelay
        if let baseDirectory {
            let isolatedRelay = IOSConversationMigrationRelay()
            migrationRelay = isolatedRelay
            self.storage = makeSqliteConversationStorage(
                baseDirPath: baseDirectory.path,
                lazyBlobHydration: effectiveLazyBlobs,
                relay: isolatedRelay
            )
            if effectiveLazyBlobs {
                IOSConversationBlobResolver.registerBaseDirectory(baseDirectory)
            }
        } else {
            migrationRelay = Self.appMigrationRelay
            self.storage = Self.appStorage
        }
        self.artifactStore = IOSConversationArtifactStore(
            fileURL: directory.appendingPathComponent("artifact-shelf.json")
        )
        self.recapStore = IOSConversationRecapStore(
            fileURL: directory.appendingPathComponent("conversation-recaps.json")
        )
        self.intelligentUIStateStore = IOSIntelligentUIStateStore(
            fileURL: directory.appendingPathComponent("task-ui-drafts.json")
        )
        self.interactionStore = IOSMessageInteractionStore(
            fileURL: directory.appendingPathComponent("message-interactions-v1.json")
        )
        self.listPreviewsFileURL = previewsURL
        self.listIconsFileURL = iconsURL
        self.latestImageGenerationFileURL = latestImageGenURL
        // App storage has a lifecycle flush. Isolated stores may be reopened immediately by their owner.
        let useAsyncAuxiliary = asyncAuxiliaryPersistence ?? (baseDirectory == nil)
        if useAsyncAuxiliary {
            let previewsFile = DebouncedSnapshotFile(url: previewsURL)
            previewsFile.delay = .milliseconds(300)
            let iconsFile = DebouncedSnapshotFile(url: iconsURL)
            iconsFile.delay = .milliseconds(300)
            let latestImageFile = DebouncedSnapshotFile(url: latestImageGenURL)
            latestImageFile.delay = .milliseconds(300)
            self.listPreviewsSnapshotFile = previewsFile
            self.listIconsSnapshotFile = iconsFile
            self.latestImageGenerationSnapshotFile = latestImageFile
        } else {
            self.listPreviewsSnapshotFile = nil
            self.listIconsSnapshotFile = nil
            self.latestImageGenerationSnapshotFile = nil
        }
        let edgeDao: (() -> ThreadEdgeDao)? = threadEdgeDaoProvider
            ?? (baseDirectory == nil ? { IosDatabaseFactory.shared.createDatabase().threadEdgeDao() } : nil)
        self.threadEdgeDaoProvider = edgeDao
        if let subagentConversationIDsProvider {
            self.subagentConversationIDsProvider = subagentConversationIDsProvider
        } else if let edgeDao {
            self.subagentConversationIDsProvider = {
                Set(try await edgeDao().allEdges().map { $0.childThreadId.lowercased() })
            }
        } else {
            // Isolated test stores must not read the app's production Room database.
            self.subagentConversationIDsProvider = { [] }
        }
        // Defer Home-only auxiliary JSON reads (`list-previews`, `list-icons`, `latest-image-gen`)
        // until after first-screen chat history commits, avoiding disk contention during cold start.
        migrationRelay.onProgress = { [weak self] completed, total in
            self?.handleMigrationProgress(completed: completed, total: total)
        }
        migrationRelay.onFallback = { [weak self] detail in
            self?.publishIOError(operation: "升级对话存储", detail: detail)
        }
        if let error = artifactStore.storageError {
            publishIOError(operation: "读取产物架", detail: error.localizedDescription)
        }
        if let error = recapStore.storageError {
            publishIOError(operation: "读取回顾", detail: error.localizedDescription)
        }
        if let error = intelligentUIStateStore.storageError {
            publishIOError(operation: "读取任务卡草稿", detail: error)
        }
        if useAsyncAuxiliary {
            auxiliaryBackgroundObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.flushPendingAuxiliaryWritesSync()
                }
            }
        }
    }

    deinit {
        if let observer = auxiliaryBackgroundObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func flushAuxiliarySnapshots() async {
        await metadataHydrationTask?.value
        if let task = listPreviewsSnapshotFile?.pending {
            await task.value
        }
        if let task = listIconsSnapshotFile?.pending {
            await task.value
        }
        if let task = latestImageGenerationSnapshotFile?.pending {
            await task.value
        }
    }

    func flushPendingAuxiliaryWritesSync() {
        if hasPendingListPreviewsWrite, let snapshotFile = listPreviewsSnapshotFile {
            snapshotFile.cancel()
            hasPendingListPreviewsWrite = false
            do {
                try DebouncedSnapshotFile.write(
                    try JSONEncoder().encode(listPreviewsByConversationId),
                    to: listPreviewsFileURL
                )
            } catch {
                publishIOError(operation: "保存会话预览", detail: "\(error)")
            }
        }
        if hasPendingListIconsWrite, let snapshotFile = listIconsSnapshotFile {
            snapshotFile.cancel()
            hasPendingListIconsWrite = false
            do {
                try DebouncedSnapshotFile.write(
                    try JSONEncoder().encode(listIconsByConversationId),
                    to: listIconsFileURL
                )
            } catch {
                publishIOError(operation: "保存会话图标", detail: "\(error)")
            }
        }
        if hasPendingLatestImageGenWrite, let snapshotFile = latestImageGenerationSnapshotFile {
            snapshotFile.cancel()
            hasPendingLatestImageGenWrite = false
            do {
                try DebouncedSnapshotFile.write(
                    try JSONEncoder().encode(latestImageGenerationStore),
                    to: latestImageGenerationFileURL
                )
            } catch {
                // Derived projection cache must never fail a canonical save.
            }
        }
    }

    private func handleMigrationProgress(completed: Int, total: Int) {
        if total > 0 && completed < total {
            migrationStatusText = "正在升级本地对话存储…(\(completed)/\(total))"
        } else {
            migrationStatusText = nil
        }
    }

    /// Resolve the selected-variant fingerprint across the ENTIRE conversation in SQLite
    /// so recap keys remain window-independent and match `ConversationRecap.branchIdentifier` (§2.7).
    func branchIdentifier(for conversationID: KotlinUuid, messages: [UIMessage]? = nil) async -> String? {
        guard !isDeletedConversation(conversationID) else { return nil }
        do {
            let resolved: String
            if let messages {
                resolved = try await storage.branchIdentifierForMessages(
                    id: conversationID,
                    overrideMessageIds: messages.map { $0.id.toHexDashString() }
                )
            } else {
                resolved = try await storage.branchIdentifier(id: conversationID)
                cachedBranchIdentifierByConversation[sequenceKey(for: conversationID)] = resolved
                if currentConversation?.id == conversationID {
                    cachedRecapBranchIDEntry = (currentRevision, resolved)
                }
            }
            return resolved
        } catch {
            publishIOError(operation: "读取回顾分支", detail: "\(conversationID): \(error)")
            return nil
        }
    }

    /// Update the visible projection after the edge is durable and before the
    /// first child save, so the current list never briefly shows the child.
    func registerSubagentConversation(id: KotlinUuid) {
        subagentConversationIDs.insert(subagentConversationKey(for: id))
        applySummaryVisibility()
    }

    /// Re-read the durable `thread_edge` projection. The provider is injected by
    /// the composition root so isolated stores can remain independent of the
    /// production Room database.
    func refreshSubagentConversationVisibility() async throws {
        let discovered = try await subagentConversationIDsProvider()
        subagentConversationIDs.formUnion(discovered.map { $0.lowercased() })
        applySummaryVisibility()
    }

    // MARK: - Bootstrap

    /// Fast-lane cold-start entry point used by `AppShell.prepareRuntime()`.
    ///
    /// - Tier 0 (cache hit, ~1–3 ms): reads `{baseDir}/cold-start-tail-v1.bin` directly without
    ///   opening SQLite, running PRAGMAs, or scanning all 228 summaries, commits the latest 24
    ///   nodes immediately (`isBootstrapped = true`), then reconciles full summaries + validation
    ///   stamp + auxiliary metadata in the background.
    /// - Tier 1 (cache miss / corrupt): loads summaries without waiting on Home-only metadata,
    ///   decodes only the latest 24 tail nodes (skipping full episode expansion & branch scan on
    ///   the critical path), commits Frame 1, and warms the binary cache in the background.
    func bootstrapForColdStart(allowNewConversationDuringImport: Bool = false) async {
        coldStartReconciliationTask?.cancel()
        coldStartReconciliationTask = nil
        didLoadSummaries = false
        isBootstrapped = false

        let selectionRevision = conversationSwitchedRevision
        let selectionUnchanged = { self.conversationSwitchedRevision == selectionRevision }
        let startEpoch = importEpoch

        // Tier 0: Direct binary tail cache hit (0 SQLite open, 0 PRAGMAs, 0 full-summary scan).
        if let snapshot = try? await storage.readColdStartTailCache(),
           selectionUnchanged(),
           acceptsImportEpoch(startEpoch, allowDuringImport: allowNewConversationDuringImport),
           !isDeletedConversation(snapshot.window.conversation.id) {
            let conv = snapshot.window.conversation
            let key = sequenceKey(for: conv.id)
            recordWindow(snapshot.window)
            cachedBranchIdentifierByConversation[key] = snapshot.branchIdentifier
            if snapshot.window.hasOlder {
                coldStartTailOnlyConversationIDs.insert(key)
            } else {
                coldStartTailOnlyConversationIDs.remove(key)
            }
            // Seed preliminary summary list with the cached conversation; keep `didLoadSummaries = false`
            // so `visibleSummariesForListing()` / deep links await the background full-summary load.
            allSummaries = [snapshot.summary]
            summaries = [snapshot.summary]
            summariesRevision &+= 1
            lastSyncedColdStartTopID = key
            setCurrentAsSwitch(conv)
            migrationStatusText = nil
            isBootstrapped = true

            let committedSelectionRevision = conversationSwitchedRevision
            let initialWriteSeq = writeSequences[key, default: 0]
            coldStartReconciliationTask = Task(priority: .utility) { [weak self] in
                await self?.reconcileColdStartSnapshotInBackground(
                    snapshot: snapshot,
                    selectionRevision: committedSelectionRevision,
                    startEpoch: startEpoch,
                    initialWriteSeq: initialWriteSeq
                )
            }
            return
        }

        // Tier 1: Cache miss or corrupted cache — load summaries + 24-node tail only.
        defer {
            migrationStatusText = nil
            isBootstrapped = true
            ensureAuxiliaryMetadataHydrationStarted()
        }
        _ = await loadSummaryProjectionIfNeeded()
        if storage.isReadOnlyLegacyFallback {
            publishIOError(operation: "升级对话存储", detail: "历史对话暂以只读方式打开，下次启动会重新尝试升级。")
        }
        guard didLoadSummaries, selectionUnchanged() else { return }

        if let first = summaries.first,
           let tailWindow = try? await storage.loadColdStartTailWindow(
               id: first.id,
               limit: Self.coldStartTailLimit
           ),
           !isDeletedConversation(first.id),
           acceptsImportEpoch(startEpoch, allowDuringImport: allowNewConversationDuringImport),
           selectionUnchanged() {
            let key = sequenceKey(for: first.id)
            recordWindow(tailWindow)
            if tailWindow.hasOlder {
                coldStartTailOnlyConversationIDs.insert(key)
            } else {
                coldStartTailOnlyConversationIDs.remove(key)
            }
            setCurrentAsSwitch(tailWindow.conversation)
            coldStartReconciliationTask = Task(priority: .utility) { [weak self] in
                await self?.completeColdStartCacheMissFollowUp(for: first.id, startEpoch: startEpoch)
            }
            return
        }

        // Empty or dangling index fallback (identical to standard bootstrap).
        await scheduleIndexMaintenance().value
        guard didLoadSummaries, selectionUnchanged() else { return }
        for candidate in summaries {
            if let tailWindow = try? await storage.loadColdStartTailWindow(
                id: candidate.id,
                limit: Self.coldStartTailLimit
            ),
               !isDeletedConversation(candidate.id),
               acceptsImportEpoch(startEpoch, allowDuringImport: allowNewConversationDuringImport),
               selectionUnchanged() {
                let key = sequenceKey(for: candidate.id)
                recordWindow(tailWindow)
                if tailWindow.hasOlder {
                    coldStartTailOnlyConversationIDs.insert(key)
                } else {
                    coldStartTailOnlyConversationIDs.remove(key)
                }
                setCurrentAsSwitch(tailWindow.conversation)
                coldStartReconciliationTask = Task(priority: .utility) { [weak self] in
                    await self?.completeColdStartCacheMissFollowUp(for: candidate.id, startEpoch: startEpoch)
                }
                return
            }
            guard selectionUnchanged() else { return }
        }
        await newConversation(commitIf: selectionUnchanged, allowDuringImport: allowNewConversationDuringImport)
    }

    /// Ensures the full summary projection (all conversations + Room subagent filtering) has
    /// finished loading before Home listing, deep-link routing, or startup reconciliation inspects it.
    func awaitFullSummariesLoadedIfNeeded() async {
        if let reconciliation = coldStartReconciliationTask, !didLoadSummaries {
            await reconciliation.value
        }
        if !didLoadSummaries {
            await refreshSummaries()
        }
    }

    /// Waits for any in-flight cold-start background reconciliation (used by tests/diagnostics).
    func awaitColdStartReconciliationForTesting() async {
        await coldStartReconciliationTask?.value
        await coldStartCacheRefreshTask?.value
    }

    private func reconcileColdStartSnapshotInBackground(
        snapshot: ColdStartTailSnapshot,
        selectionRevision: Int,
        startEpoch: UInt64,
        initialWriteSeq: UInt64
    ) async {
        guard !Task.isCancelled else { return }
        let cachedID = snapshot.summary.id
        let cachedKey = sequenceKey(for: cachedID)

        await refreshSummaries()
        guard !Task.isCancelled, acceptsImportEpoch(startEpoch) else { return }
        if storage.isReadOnlyLegacyFallback {
            publishIOError(operation: "升级对话存储", detail: "历史对话暂以只读方式打开，下次启动会重新尝试升级。")
        }
        ensureAuxiliaryMetadataHydrationStarted()

        let stillIdleOnCached = {
            self.conversationSwitchedRevision == selectionRevision
                && self.currentConversation?.id == cachedID
                && self.writeSequences[cachedKey, default: 0] == initialWriteSeq
                && !self.isMessageMutationInProgress(for: cachedID)
                && self.messageSnapshotWriteCounts[cachedKey, default: 0] == 0
                && !self.isDeletedConversation(cachedID)
        }

        guard stillIdleOnCached() else {
            _ = scheduleIndexMaintenance(delayNanoseconds: 2_000_000_000)
            return
        }

        guard let topSummary = summaries.first else {
            await scheduleIndexMaintenance().value
            guard !Task.isCancelled, acceptsImportEpoch(startEpoch), stillIdleOnCached() else { return }
            if let recovered = summaries.first {
                await replaceColdStartConversation(with: recovered.id, isSameConversation: recovered.id == cachedID, startEpoch: startEpoch, guardIdle: stillIdleOnCached)
            } else {
                try? await storage.invalidateColdStartTailCache(ifMatchesId: nil)
                lastSyncedColdStartTopID = nil
                await newConversation(commitIf: stillIdleOnCached)
            }
            return
        }

        if topSummary.id == cachedID {
            let stamp = try? await storage.readColdStartValidationStamp(id: cachedID)
            guard !Task.isCancelled, acceptsImportEpoch(startEpoch) else { return }
            if let stamp, stamp.matches(snapshot: snapshot) {
                // Fast-lane cache is 100% authoritative — zero reload, zero UI flicker.
                _ = scheduleIndexMaintenance(delayNanoseconds: 2_000_000_000)
                return
            }
            // External or interrupted mutation detected: auto-heal silently and rebuild cache.
            if stillIdleOnCached() {
                await replaceColdStartConversation(
                    with: cachedID,
                    isSameConversation: true,
                    startEpoch: startEpoch,
                    guardIdle: stillIdleOnCached
                )
            }
            _ = try? await storage.refreshColdStartTailCache(id: cachedID, limit: Self.coldStartTailLimit)
        } else {
            // Another main conversation is now top (or cached conversation was deleted externally).
            if stillIdleOnCached() {
                await replaceColdStartConversation(
                    with: topSummary.id,
                    isSameConversation: false,
                    startEpoch: startEpoch,
                    guardIdle: stillIdleOnCached
                )
            }
            lastSyncedColdStartTopID = sequenceKey(for: topSummary.id)
            _ = try? await storage.refreshColdStartTailCache(id: topSummary.id, limit: Self.coldStartTailLimit)
        }

        _ = scheduleIndexMaintenance(delayNanoseconds: 2_000_000_000)
    }

    private func replaceColdStartConversation(
        with id: KotlinUuid,
        isSameConversation: Bool,
        startEpoch: UInt64,
        guardIdle: () -> Bool
    ) async {
        guard let freshWindow = try? await storage.loadColdStartTailWindow(
            id: id,
            limit: Self.coldStartTailLimit
        ) else { return }
        let fullBranchID = try? await storage.branchIdentifier(id: id)
        guard !Task.isCancelled,
              acceptsImportEpoch(startEpoch),
              !isDeletedConversation(id),
              guardIdle() else { return }
        let key = sequenceKey(for: id)
        if let fullBranchID {
            cachedBranchIdentifierByConversation[key] = fullBranchID
        }
        recordWindow(freshWindow)
        if freshWindow.hasOlder {
            coldStartTailOnlyConversationIDs.insert(key)
        } else {
            coldStartTailOnlyConversationIDs.remove(key)
        }
        if isSameConversation {
            setCurrent(freshWindow.conversation)
            pendingBackgroundContentConversationIds.insert(String(describing: id))
            backgroundContentRevision &+= 1
        } else {
            setCurrentAsSwitch(freshWindow.conversation)
        }
    }

    private func completeColdStartCacheMissFollowUp(for id: KotlinUuid, startEpoch: UInt64) async {
        guard !Task.isCancelled, acceptsImportEpoch(startEpoch), !isDeletedConversation(id) else { return }
        if let fullBranchID = try? await storage.branchIdentifier(id: id),
           !Task.isCancelled,
           acceptsImportEpoch(startEpoch) {
            let key = sequenceKey(for: id)
            cachedBranchIdentifierByConversation[key] = fullBranchID
            if currentConversation?.id == id {
                cachedRecapBranchIDEntry = (currentRevision, fullBranchID)
            }
        }
        if !Task.isCancelled, acceptsImportEpoch(startEpoch), !isDeletedConversation(id) {
            lastSyncedColdStartTopID = sequenceKey(for: id)
            _ = try? await storage.refreshColdStartTailCache(id: id, limit: Self.coldStartTailLimit)
        }
        _ = scheduleIndexMaintenance(delayNanoseconds: 2_000_000_000)
    }

    /// When the active conversation was opened via the 24-node cold-start tail cache and still
    /// has older persisted nodes, fetches the active hot-window prefix from SQLite off-main so
    /// an immediate LLM send right after cold start retains complete active-episode context.
    func activeContextMessages(
        for id: KotlinUuid,
        currentWindowMessages: [UIMessage]
    ) async -> [UIMessage] {
        let key = sequenceKey(for: id)
        guard coldStartTailOnlyConversationIDs.contains(key),
              hasOlderByConversation[key] == true,
              !isDeletedConversation(id) else {
            return currentWindowMessages
        }
        guard let hotWindow = try? await storage.loadHotWindow(
            id: id,
            minTail: Self.defaultHotWindowMinTail,
            hardCap: Self.defaultHotWindowHardCap
        ) else {
            return currentWindowMessages
        }
        let hotMessages = hotWindow.conversation.currentMessages as? [UIMessage] ?? []
        guard !hotMessages.isEmpty else { return currentWindowMessages }
        if let firstCurrentID = currentWindowMessages.first?.id,
           let overlapIndex = hotMessages.firstIndex(where: { $0.id == firstCurrentID }) {
            guard overlapIndex > 0 else { return currentWindowMessages }
            return Array(hotMessages.prefix(overlapIndex)) + currentWindowMessages
        }
        let currentIDs = Set(currentWindowMessages.map(\.id))
        let prefix = hotMessages.filter { !currentIDs.contains($0.id) }
        return prefix.isEmpty ? currentWindowMessages : (prefix + currentWindowMessages)
    }

    private func scheduleColdStartTailCacheRefresh(for id: KotlinUuid) {
        let targetKey = sequenceKey(for: id)
        let epoch = importEpoch
        coldStartCacheRefreshTask?.cancel()
        coldStartCacheRefreshTask = Task(priority: .utility) { [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.acceptsImportEpoch(epoch),
                  !self.isDeletedConversation(id),
                  self.lastSyncedColdStartTopID == targetKey else { return }
            _ = try? await self.storage.refreshColdStartTailCache(
                id: id,
                limit: Self.coldStartTailLimit
            )
        }
    }

    private func syncColdStartCacheIfTopChanged() {
        guard didLoadSummaries else { return }
        if let top = summaries.first {
            let topKey = sequenceKey(for: top.id)
            if lastSyncedColdStartTopID != topKey {
                lastSyncedColdStartTopID = topKey
                scheduleColdStartTailCacheRefresh(for: top.id)
            }
        } else if lastSyncedColdStartTopID != nil {
            lastSyncedColdStartTopID = nil
            coldStartCacheRefreshTask?.cancel()
            coldStartCacheRefreshTask = Task(priority: .utility) { [weak self] in
                try? await self?.storage.invalidateColdStartTailCache(ifMatchesId: nil)
            }
        }
    }

    /// App 启动时调用（保留完整热窗口语义，供导入重载与单测使用）：加载摘要列表，选最近一条作为 current；无历史则新建空会话。
    func bootstrap(allowNewConversationDuringImport: Bool = false) async {
        coldStartReconciliationTask?.cancel()
        coldStartReconciliationTask = nil
        didLoadSummaries = false
        isBootstrapped = false
        defer {
            migrationStatusText = nil
            isBootstrapped = true
            ensureAuxiliaryMetadataHydrationStarted()
        }
        let selectionRevision = conversationSwitchedRevision
        let selectionUnchanged = { self.conversationSwitchedRevision == selectionRevision }
        _ = await loadSummaryProjectionIfNeeded()
        if storage.isReadOnlyLegacyFallback {
            publishIOError(operation: "升级对话存储", detail: "历史对话暂以只读方式打开，下次启动会重新尝试升级。")
        }
        guard didLoadSummaries, selectionUnchanged() else { return }

        if let first = summaries.first,
           await selectConversationIfAvailable(
               id: first.id, commitIf: selectionUnchanged, allowDuringImport: allowNewConversationDuringImport
           ) {
            _ = scheduleIndexMaintenance()
            return
        }

        // An empty or dangling index can be the result of an interrupted canonical write.
        // Resolve that ambiguity before creating the user's first durable conversation.
        await scheduleIndexMaintenance().value
        guard didLoadSummaries, selectionUnchanged() else { return }
        for candidate in summaries {
            if await selectConversationIfAvailable(
                id: candidate.id, commitIf: selectionUnchanged, allowDuringImport: allowNewConversationDuringImport
            ) { return }
            guard selectionUnchanged() else { return }
        }
        await newConversation(commitIf: selectionUnchanged, allowDuringImport: allowNewConversationDuringImport)
    }

    private func scheduleIndexMaintenance(delayNanoseconds: UInt64 = 0) -> Task<Void, Never> {
        if let indexMaintenanceTask { return indexMaintenanceTask }
        let task = Task(priority: .background) { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self, !Task.isCancelled else { return }
            do {
                if try await storage.reconcileIndex().boolValue { await refreshSummaries() }
            } catch {
                publishIOError(operation: "核对会话索引", detail: "\(error)")
            }
        }
        indexMaintenanceTask = task
        return task
    }

    func clearMemoryCache() async {
        do { try await storage.clearMemoryCache() }
        catch { publishIOError(operation: "释放会话缓存", detail: "\(error)") }
    }

    /// 首页 meta 交错用的浓缩预览；无则返回空串。
    func listPreview(for id: KotlinUuid) -> String {
        listPreviewsByConversationId[sequenceKey(for: id)] ?? ""
    }

    /// 写入 LLM 浓缩预览（与标题生成同链路产出）。空串会清除该会话预览。
    /// 已删除会话的 tombstone 会拒绝迟到写入，避免 orphan key 复活。
    func setListPreview(id: KotlinUuid, preview: String) {
        ensureAuxiliaryMetadataHydrationStarted()
        let key = sequenceKey(for: id)
        guard !deletedConversationIds.contains(key) else { return }
        if metadataHydrationTask != nil {
            dirtyListPreviewKeys.insert(key)
        }
        let cleaned = preview.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.isEmpty {
            guard listPreviewsByConversationId.removeValue(forKey: key) != nil else { return }
        } else if listPreviewsByConversationId[key] == cleaned {
            return
        } else {
            listPreviewsByConversationId[key] = cleaned
        }
        persistListPreviews()
    }

    /// 标题 LLM 选出的列表图标 key；空串清除。
    func listIconKey(for id: KotlinUuid) -> String? {
        listIconsByConversationId[sequenceKey(for: id)]
    }

    func setListIconKey(id: KotlinUuid, key: String?) {
        ensureAuxiliaryMetadataHydrationStarted()
        let storageKey = sequenceKey(for: id)
        guard !deletedConversationIds.contains(storageKey) else { return }
        if metadataHydrationTask != nil {
            dirtyListIconKeys.insert(storageKey)
        }
        let cleaned = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleaned.isEmpty {
            guard listIconsByConversationId.removeValue(forKey: storageKey) != nil else { return }
        } else if listIconsByConversationId[storageKey] == cleaned {
            return
        } else {
            listIconsByConversationId[storageKey] = cleaned
        }
        persistListIcons()
    }

    /// Imports complete Conversation JSON documents through the storage owner.
    /// The KMP implementation validates the whole batch before taking any write
    /// and rebuilds index.json under the same operation mutex.
    @discardableResult
    func importConversationDocuments(
        _ documents: [String],
        threadEdges: [IOSConversationThreadEdge]? = nil
    ) async throws -> Int {
        guard !documents.isEmpty else { return 0 }
        guard !isImportingConversationDocuments else {
            throw IOSConversationImportInProgressError()
        }
        isImportingConversationDocuments = true
        defer { isImportingConversationDocuments = false }

        let restoredIds = Set(documents.compactMap { document -> String? in
            guard let data = document.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? String else { return nil }
            return id.lowercased()
        })
        let edgeDao = threadEdges == nil ? nil : threadEdgeDaoProvider?()
        let restoredEdges: [IOSConversationThreadEdge]?
        if let threadEdges {
            guard let edgeDao else {
                throw NSError(domain: "IOSConversationStore", code: 1,
                              userInfo: [NSLocalizedDescriptionKey: "编排关系存储不可用。"])
            }
            let existingEdges = try await edgeDao.allEdges().map(IOSConversationThreadEdge.init(entity:))
            restoredEdges = try IOSConversationThreadEdge.validated(
                threadEdges, documentIDs: restoredIds,
                existingEdges: existingEdges.filter { !restoredIds.contains($0.childThreadId) }
            )
        } else {
            restoredEdges = nil
        }
        await waitForConversationWritesToDrain()
        try await storage.importConversations(serializedConversations: documents)
        interactionStore.removeConversations(restoredIds)
        await clearIntelligentUIDrafts(for: restoredIds)
        // 被备份覆盖的会话，其消息 ID 与本机收藏不再对应；收藏不随备份恢复。
        recapGenerator.invalidate(
            conversationIDs: Array(restoredIds),
            reason: "对话已恢复，请重新生成回顾。"
        )
        do {
            for id in restoredIds { try await artifactStore.removeConversation(id) }
        } catch {
            publishIOError(operation: "清理产物架", detail: error.localizedDescription)
        }
        do {
            for id in restoredIds { try await recapStore.removeConversation(id) }
        } catch {
            publishIOError(operation: "清理回顾", detail: error.localizedDescription)
        }
        do {
            try IOSContextCompactionCoordinator.shared.removeCompacts(
                conversationIds: Array(restoredIds)
            )
        } catch {
            publishIOError(operation: "清理上下文摘要", detail: error.localizedDescription)
        }
        var relationRestoreError: Error?
        if let restoredEdges, let edgeDao {
            do {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    edgeDao.restoreEdges(conversationIds: Array(restoredIds), edges: restoredEdges.map { $0.toEntity() }) { error in
                        if let error { continuation.resume(throwing: error) }
                        else { continuation.resume() }
                    }
                }
                subagentConversationIDs.subtract(restoredIds)
                subagentConversationIDs.formUnion(restoredEdges.map(\.childThreadId))
            } catch {
                relationRestoreError = error
            }
        }
        coldStartReconciliationTask?.cancel()
        coldStartReconciliationTask = nil
        ensureAuxiliaryMetadataHydrationStarted()
        await metadataHydrationTask?.value
        deletedConversationIds.removeAll()
        writeSequences.removeAll()
        windowStartSeqByConversation.removeAll()
        executionLineIDs.removeAll()
        hasOlderByConversation.removeAll()
        totalNodeCountByConversation.removeAll()
        coldStartTailOnlyConversationIDs.removeAll()
        lastSyncedColdStartTopID = nil
        cachedBranchIdentifierByConversation.removeAll()
        importEpoch &+= 1
        for id in restoredIds {
            listPreviewsByConversationId.removeValue(forKey: id)
            listIconsByConversationId.removeValue(forKey: id)
        }
        persistListPreviews()
        persistListIcons()
        resetLatestImageGenerationStore()
        // Keep the gate up through the reload. Otherwise a new run could
        // observe the new epoch while `currentConversation` still holds the
        // pre-restore document and write that old snapshot back.
        await bootstrap(allowNewConversationDuringImport: true)
        if let relationRestoreError {
            throw NSError(domain: "IOSConversationStore", code: 2, userInfo: [
                NSLocalizedDescriptionKey: "会话文件已恢复，但子代理关系恢复失败，请重新导入备份：\(relationRestoreError.localizedDescription)"
            ])
        }
        return documents.count
    }

    func orchestrationEdgesForBackup() async throws -> [IOSConversationThreadEdge] {
        guard let dao = threadEdgeDaoProvider?() else { return [] }
        return try await dao.allEdges().map(IOSConversationThreadEdge.init(entity:))
    }

    // MARK: - CRUD

    /// 新建空会话：生成新 Conversation（assistantId = DEFAULT_ASSISTANT_ID），落盘，设为 current。
    @discardableResult
    func newConversation(
        commitIf: () -> Bool = { true },
        allowDuringImport: Bool = false,
        expectedImportEpoch: UInt64? = nil
    ) async -> Bool {
        let operationImportEpoch = expectedImportEpoch ?? importEpoch
        guard acceptsImportEpoch(operationImportEpoch, allowDuringImport: allowDuringImport) else {
            return false
        }
        let conversation = Conversation.companion.ofId(
            id: KotlinUuid.companion.random(),
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            messages: [],
            newConversation: true
        )
        let persisted = await persist(
            conversation,
            expectedImportEpoch: operationImportEpoch,
            allowDuringImport: allowDuringImport,
            isFullReplace: true
        )
        guard let persisted else {
            // Preserve the established in-memory fallback for a genuine disk
            // error, but never commit a document that was rejected by restore.
            guard acceptsImportEpoch(operationImportEpoch, allowDuringImport: allowDuringImport) else {
                return false
            }
            return await commitNewConversation(conversation, commitIf: commitIf)
        }
        return await commitNewConversation(persisted, commitIf: commitIf)
    }

    private func commitNewConversation(_ conversation: Conversation, commitIf: () -> Bool) async -> Bool {
        guard commitIf() else { return false }
        setCurrentAsSwitch(conversation)
        await upsertSummaryOrRefresh(for: conversation)
        return true
    }

    /// 用户入口的“新建对话”：优先复用当前或最近的空会话，避免连续点击新建制造垃圾空文件。
    /// 底层 `newConversation()` 保持强制新建语义，供测试、删除回退等内部场景使用。
    @discardableResult
    func startNewConversationReusingEmpty(commitIf: () -> Bool = { true }) async -> Bool {
        let operationImportEpoch = importEpoch
        guard acceptsImportEpoch(operationImportEpoch) else { return false }
        if let currentConversation, Self.isReusableEmptyConversation(currentConversation) {
            return true
        }

        let sourceSummaries = await visibleSummariesForListing()
        guard acceptsImportEpoch(operationImportEpoch) else { return false }

        if let mostRecent = sourceSummaries.first,
           currentConversation?.id != mostRecent.id,
           !isDeletedConversation(mostRecent.id),
           let window = try? await storage.loadHotWindow(
               id: mostRecent.id,
               minTail: Self.defaultHotWindowMinTail,
               hardCap: Self.defaultHotWindowHardCap
           ),
           acceptsImportEpoch(operationImportEpoch),
           !window.hasOlder,
           Self.isReusableEmptyConversation(window.conversation) {
            guard commitIf() else { return false }
            recordWindow(window)
            setCurrentAsSwitch(window.conversation)
            return true
        }

        return await newConversation(
            commitIf: commitIf,
            expectedImportEpoch: operationImportEpoch
        )
    }

    /// Read-only projection for App Entity queries. It deliberately avoids
    /// bootstrap so querying Shortcuts never creates or selects a conversation.
    func appIntentSummaries(limit: Int? = 20) async -> [ConversationSummary] {
        let source = await visibleSummariesForListing()
        guard let limit else { return source }
        let boundedLimit = max(0, min(limit, 50))
        return Array(source.prefix(boundedLimit))
    }

    /// 切换到指定会话：从磁盘 load 完整对象，设为 current。
    func selectConversation(id: KotlinUuid) async {
        _ = await selectConversationIfAvailable(id: id)
    }

    @discardableResult
    func selectConversationIfAvailable(
        id: KotlinUuid,
        commitIf: () -> Bool = { true },
        allowDuringImport: Bool = false
    ) async -> Bool {
        let operationImportEpoch = importEpoch
        guard acceptsImportEpoch(operationImportEpoch, allowDuringImport: allowDuringImport) else {
            return false
        }
        guard !isDeletedConversation(id) else { return false }
        let loadedWindow: ConversationWindow?
        do {
            loadedWindow = try await storage.loadHotWindow(
                id: id,
                minTail: Self.defaultHotWindowMinTail,
                hardCap: Self.defaultHotWindowHardCap
            )
        } catch {
            publishIOError(operation: "加载会话", detail: "\(id): \(error)")
            loadedWindow = nil
        }
        guard !isDeletedConversation(id),
              acceptsImportEpoch(operationImportEpoch, allowDuringImport: allowDuringImport) else {
            return false
        }
        if let loadedWindow, commitIf() {
            let fullBranchID = try? await storage.branchIdentifier(id: id)
            guard !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch, allowDuringImport: allowDuringImport),
                  commitIf() else { return false }
            cachedBranchIdentifierByConversation[sequenceKey(for: id)] = fullBranchID
            coldStartTailOnlyConversationIDs.remove(sequenceKey(for: id))
            recordWindow(loadedWindow)
            setCurrentAsSwitch(loadedWindow.conversation)
            return true
        }
        // load 失败时不切换 current，保留上一个；UI 层可提示。
        return false
    }

    /// Loads an existing conversation hot window with the given UUID or creates & persists a fresh one
    /// with that exact UUID (used for on-device Specialist Bots so each bot owns a stable conversation).
    func ensureConversation(id: KotlinUuid, title: String = "") async -> Conversation? {
        let operationImportEpoch = importEpoch
        guard acceptsImportEpoch(operationImportEpoch), !isDeletedConversation(id) else {
            return nil
        }
        if let current = currentConversation, current.id == id {
            return current
        }
        let baseline = writeBaseline(for: id)
        do {
            let existingWindow = try await storage.loadHotWindow(
                id: id,
                minTail: Self.defaultHotWindowMinTail,
                hardCap: Self.defaultHotWindowHardCap
            )
            guard acceptsImportEpoch(operationImportEpoch), !isDeletedConversation(id) else {
                return nil
            }
            if let existingWindow {
                recordWindow(existingWindow)
                return existingWindow.conversation
            }
        } catch {
            publishIOError(operation: "加载会话", detail: "\(id): \(error)")
            return nil
        }
        var created = Conversation.companion.ofId(
            id: id,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            messages: [],
            newConversation: true
        )
        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTitle.isEmpty {
            created = retitledCopy(of: created, title: trimmedTitle)
        }
        guard let persisted = await persist(
            created,
            ifUnchangedSince: baseline,
            expectedImportEpoch: operationImportEpoch,
            isFullReplace: true
        ) else {
            // A concurrent creator may have won after this call read a missing document.
            if acceptsImportEpoch(operationImportEpoch), !isDeletedConversation(id),
               writeBaseline(for: id).sequence != baseline.sequence {
                return await loadEnsuredConversation(id: id, importEpoch: operationImportEpoch)
            }
            return nil
        }
        await upsertSummaryOrRefresh(for: persisted)
        guard acceptsImportEpoch(operationImportEpoch), !isDeletedConversation(id) else { return nil }
        if writeBaseline(for: id).sequence != baseline.sequence &+ 1 {
            return await loadEnsuredConversation(id: id, importEpoch: operationImportEpoch)
        }
        return persisted
    }

    private func loadEnsuredConversation(id: KotlinUuid, importEpoch: UInt64) async -> Conversation? {
        guard let window = try? await storage.loadHotWindow(
            id: id,
            minTail: Self.defaultHotWindowMinTail,
            hardCap: Self.defaultHotWindowHardCap
        ) else { return nil }
        guard acceptsImportEpoch(importEpoch), !isDeletedConversation(id) else { return nil }
        recordWindow(window)
        return window.conversation
    }

    /// Loads one older page (60 nodes) from SQLite and prepends it to `currentConversation`
    /// without bumping `conversationSwitchedRevision` (§2.7). Returns prepended node count.
    @discardableResult
    func loadOlderPage(for id: KotlinUuid) async -> Int {
        let operationImportEpoch = importEpoch
        let key = sequenceKey(for: id)
        let switchRevision = conversationSwitchedRevision
        let baseline = writeBaseline(for: id)
        guard acceptsImportEpoch(operationImportEpoch),
              !isDeletedConversation(id),
              !isMessageMutationInProgress(for: id),
              messageSnapshotWriteCounts[key, default: 0] == 0,
              currentConversation?.id == id,
              hasOlderByConversation[key] == true else {
            return 0
        }
        let currentStartSeq = windowStartSeqByConversation[key] ?? Int64.min
        guard currentStartSeq != Int64.min else {
            hasOlderByConversation[key] = false
            return 0
        }
        let page: NodePage
        do {
            page = try await storage.loadOlderNodes(
                id: id,
                beforeSeq: currentStartSeq,
                limit: Self.olderPageSize
            )
        } catch {
            publishIOError(operation: "加载更早历史", detail: "\(id): \(error)")
            return 0
        }
        guard acceptsWrite(to: id, baseline: baseline, expectedImportEpoch: operationImportEpoch),
              !isDeletedConversation(id),
              !isMessageMutationInProgress(for: id),
              messageSnapshotWriteCounts[key, default: 0] == 0,
              conversationSwitchedRevision == switchRevision,
              let current = currentConversation,
              current.id == id else {
            return 0
        }
        // Only apply if another call did not already advance the window start earlier.
        guard (windowStartSeqByConversation[key] ?? Int64.min) == currentStartSeq else {
            return 0
        }
        guard !page.nodes.isEmpty else {
            hasOlderByConversation[key] = false
            return 0
        }
        let existingNodeIDs = Set(current.messageNodes.map { $0.id.toHexDashString().lowercased() })
        let freshNodes = page.nodes.filter { !existingNodeIDs.contains($0.id.toHexDashString().lowercased()) }
        windowStartSeqByConversation[key] = page.firstSeq
        hasOlderByConversation[key] = page.hasOlder
        if !page.hasOlder {
            coldStartTailOnlyConversationIDs.remove(key)
        }
        guard !freshNodes.isEmpty else { return 0 }
        let updated = conversationWithNodes(current, nodes: freshNodes + current.messageNodes, preserveUpdateTime: true)
        setCurrent(updated)
        return freshNodes.count
    }

    /// Phase 3 reserved API (§2.7): creates a hidden `kind='execution_line'` conversation
    /// attached to `parent` so scheduled wake continuations stay out of the main timeline.
    func createExecutionLine(parent parentID: KotlinUuid, title: String) async -> KotlinUuid? {
        let operationImportEpoch = importEpoch
        guard !isDeletedConversation(parentID),
              beginConversationWrite(expectedImportEpoch: operationImportEpoch, allowDuringImport: false) else {
            return nil
        }
        defer { finishConversationWrite() }
        let lineID = KotlinUuid.companion.random()
        do {
            _ = try await storage.createExecutionLine(id: lineID, parentId: parentID, title: title)
            let key = sequenceKey(for: lineID)
            executionLineIDs.insert(key)
            windowStartSeqByConversation[key] = Int64.min
            hasOlderByConversation[key] = false
            totalNodeCountByConversation[key] = 0
            return lineID
        } catch {
            publishIOError(operation: "创建执行线", detail: "\(parentID): \(error)")
            return nil
        }
    }

    func loadHotWindowConversation(id: KotlinUuid, operation: String) async -> Conversation? {
        guard !isDeletedConversation(id) else { return nil }
        do {
            guard let window = try await storage.loadHotWindow(
                id: id,
                minTail: Self.defaultHotWindowMinTail,
                hardCap: Self.defaultHotWindowHardCap
            ) else { return nil }
            recordWindow(window)
            return window.conversation
        } catch {
            publishIOError(operation: operation, detail: "\(id): \(error)")
            return nil
        }
    }

    private func loadWindowAligned(
        for id: KotlinUuid,
        toWindowStartSeq targetStartSeq: Int64?,
        anchorMessageID: String? = nil,
        operation: String
    ) async -> Conversation? {
        if currentConversation?.id == id {
            return currentConversation
        }
        guard !isDeletedConversation(id) else { return nil }
        do {
            guard let window = try await storage.loadHotWindow(
                id: id,
                minTail: Self.defaultHotWindowMinTail,
                hardCap: Self.defaultHotWindowHardCap
            ) else { return nil }
            var desiredStartSeq: Int64? = targetStartSeq.flatMap { $0 > Int64.min ? $0 : nil }
            if let anchorMessageID,
               !window.conversation.currentMessages.contains(where: { String(describing: $0.id) == anchorMessageID }) {
                let fetched = try await storage.fetchNodesByMessageId(id: id, messageIds: [anchorMessageID])
                if let anchorSeq = fetched.first?.first?.int64Value {
                    desiredStartSeq = desiredStartSeq.map { min($0, anchorSeq) } ?? anchorSeq
                }
            }
            if let desiredStartSeq,
               window.windowStartSeq > desiredStartSeq {
                let prefixPairs = try await storage.nodesInSeqRange(
                    id: id,
                    fromSeq: desiredStartSeq,
                    toSeq: window.windowStartSeq - 1,
                    limit: window.totalNodeCount
                )
                let prefixNodes = prefixPairs.compactMap { $0.second }
                if !prefixNodes.isEmpty, let firstSeq = prefixPairs.first?.first?.int64Value {
                    let merged = conversationWithNodes(
                        window.conversation,
                        nodes: prefixNodes + window.conversation.messageNodes,
                        preserveUpdateTime: true
                    )
                    let key = sequenceKey(for: id)
                    windowStartSeqByConversation[key] = firstSeq
                    hasOlderByConversation[key] = firstSeq > 0
                    totalNodeCountByConversation[key] = window.totalNodeCount
                    return merged
                }
            }
            recordWindow(window)
            return window.conversation
        } catch {
            publishIOError(operation: operation, detail: "目标 \(id): \(error)")
            return nil
        }
    }

    private func recordWindow(_ window: ConversationWindow) {
        let key = sequenceKey(for: window.conversation.id)
        if window.isExecutionLine { executionLineIDs.insert(key) }
        windowStartSeqByConversation[key] = window.windowStartSeq
        hasOlderByConversation[key] = window.hasOlder
        totalNodeCountByConversation[key] = window.totalNodeCount
    }

    @discardableResult
    func ensureAndSelectConversation(
        id: KotlinUuid,
        title: String = "",
        commitIf: () -> Bool = { true }
    ) async -> Bool {
        let operationImportEpoch = importEpoch
        guard let conversation = await ensureConversation(id: id, title: title),
              acceptsImportEpoch(operationImportEpoch), !isDeletedConversation(id),
              commitIf() else {
            return false
        }
        if currentConversation?.id != conversation.id {
            setCurrentAsSwitch(conversation)
        }
        return true
    }

    /// A dated sync insert is a structural edit. Reserve the same exclusive writer as a variant
    /// switch; never run it through regeneration or append a stale snapshot over a live run.
    func mergeSyncedMessages(_ incoming: [UIMessage], into id: KotlinUuid, model: ChatViewModel,
                             check: () throws -> Void) async throws -> Bool {
        let epoch = importEpoch
        let baseline = writeBaseline(for: id)
        guard let oldest = incoming.map(\.createdAt).min(by: { $0.compareTo(other: $1) < 0 }),
              var conversation = await conversationForMessageMutation(id: id, operation: "同步对话") else { return false }
        let original = conversation.currentMessages
        var start = windowStartSeq(for: id)
        var older = hasOlder(for: id)
        // Extend the writable window only as far as the first backfilled message.
        while older, let first = conversation.messageNodes.first,
              first.currentMessage.createdAt.compareTo(other: oldest) > 0 {
            try check()
            let page = try await storage.loadOlderNodes(id: id, beforeSeq: start, limit: 100)
            guard !page.nodes.isEmpty, page.firstSeq < start else { return false }
            conversation = conversationWithNodes(conversation, nodes: page.nodes + conversation.messageNodes, preserveUpdateTime: true)
            start = page.firstSeq
            older = page.hasOlder
        }
        try check()
        guard !model.isBusyForChatSync(id), acceptsImportEpoch(epoch),
              writeBaseline(for: id).sequence == baseline.sequence,
              messageSnapshotWriteCounts[sequenceKey(for: id), default: 0] == 0,
              !isMessageMutationInProgress(for: id) else { return false }
        let owner = model.runRegistry.run(for: id)?.state
        if currentConversation?.id == id {
            guard currentMessages.map(\.id) == original.map(\.id),
                  owner == nil || owner?.messages.map(\.id) == original.map(\.id) else { return false }
        }
        guard beginBranchMutation(for: id) else { return false }
        defer { finishBranchMutation(for: id) }
        let revision = owner?.messagesMutationRevision
        let merged = IOSChatSync.merged(conversation.currentMessages, with: incoming)
        let updated = conversation.updateCurrentMessages(messages: merged).withUpdatedAt(updateAt: nowInstant())
        guard let persisted = await persist(updated, ifUnchangedSince: baseline, expectedImportEpoch: epoch,
                                            ownsBranchMutation: true, windowStartOverride: start),
              acceptsImportEpoch(epoch), !isDeletedConversation(id) else { return false }
        if currentConversation?.id == id { setCurrent(persisted) }
        if let state = model.runRegistry.run(for: id)?.state, !model.isBusyForChatSync(id),
           state !== owner || state.messagesMutationRevision == revision {
            state.messages = persisted.currentMessages
            if model.currentConversationId == id { model.bumpMessageRevision(reason: .branchChange) }
        }
        await upsertSummaryOrRefresh(for: persisted)
        return true
    }

    /// 把当前内存里的 [messages] 回填进 currentConversation（节点合并），落盘，刷新 index。
    /// 流式结束后调用一次（不在每个 chunk 调，避免写盘抖动）。
    func saveCurrent(messages: [UIMessage]) async {
        guard let id = currentConversation?.id else { return }
        await save(messages: messages, to: id)
    }

    func writeBaseline(for id: KotlinUuid) -> IOSConversationWriteBaseline {
        let key = sequenceKey(for: id)
        return IOSConversationWriteBaseline(
            key: key,
            sequence: writeSequences[key, default: 0],
            importEpoch: importEpoch,
            windowStartSeq: windowStartSeqByConversation[key] ?? Int64.min,
            firstMessageID: currentConversation?.id == id ? currentConversation?.messageNodes.first?.currentMessage.id : nil
        )
    }

    func canApplyAuxiliaryResult(since baseline: IOSConversationWriteBaseline) -> Bool {
        acceptsImportEpoch(baseline.importEpoch) && !deletedConversationIds.contains(baseline.key)
    }

    /// 把 [messages] 保存到指定会话 id。用于生成回调按 run 发起时的 conversation 归属落盘，
    /// 避免用户在流式生成期间切换/新建会话后把旧 run 写进当前新会话。
    @discardableResult
    func save(
        messages: [UIMessage],
        to id: KotlinUuid,
        ifUnchangedSince baseline: IOSConversationWriteBaseline? = nil,
        expectedImportEpoch: UInt64? = nil
    ) async -> Bool {
        await saveReturningPersistedMessages(
            messages: messages,
            to: id,
            ifUnchangedSince: baseline,
            expectedImportEpoch: expectedImportEpoch
        ) != nil
    }

    /// 同 [save]，成功落盘后返回存储层最终持有的 `currentMessages`（含刚完成 inline→blob
    /// 外部化的 `UIMessage` 引用），供运行态同步替换，终结含图节点 cache-miss 乒乓。
    func saveReturningPersistedMessages(
        messages: [UIMessage],
        to id: KotlinUuid,
        ifUnchangedSince baseline: IOSConversationWriteBaseline? = nil,
        expectedImportEpoch: UInt64? = nil
    ) async -> [UIMessage]? {
        let operationImportEpoch = expectedImportEpoch ?? importEpoch
        guard beginMessageSnapshotWrite(to: id) else { return nil }
        var snapshotWriteReleased = false
        defer { if !snapshotWriteReleased { finishMessageSnapshotWrite(to: id) } }
        guard !isDeletedConversation(id) else { return nil }
        guard acceptsWrite(
            to: id,
            baseline: baseline,
            expectedImportEpoch: operationImportEpoch
        ) else { return nil }
        let conversation: Conversation?
        if currentConversation?.id == id {
            conversation = currentConversation
        } else {
            conversation = await loadWindowAligned(
                for: id,
                toWindowStartSeq: baseline?.windowStartSeq,
                anchorMessageID: messages.first.map { String(describing: $0.id) },
                operation: "保存会话"
            )
        }
        guard let conversation, !isDeletedConversation(id) else { return nil }
        guard acceptsWrite(
            to: id,
            baseline: baseline,
            expectedImportEpoch: operationImportEpoch
        ) else { return nil }

        var snapshot = messages
        // A queued snapshot can predate a history prepend without any durable write.
        // Preserve the newly loaded prefix when committing that older snapshot.
        if currentConversation?.id == id,
           let baseline, baseline.windowStartSeq > windowStartSeq(for: id),
           let firstID = baseline.firstMessageID,
           let index = conversation.currentMessages.firstIndex(where: { $0.id == firstID }) {
            let prefix = conversation.currentMessages.prefix(index)
            let incomingIDs = Set(snapshot.map(\.id))
            if !prefix.contains(where: { incomingIDs.contains($0.id) }) {
                snapshot = Array(prefix) + snapshot
            }
        }

        // updateCurrentMessages 已做 identity 短路：消息没变时返回同一引用，节省落盘；
        // 使用 Opt-1 `withUpdatedAt` 原地刷新时间戳，消除 `messageNodes` 2N 次双程桥接。
        var updated = conversation.updateCurrentMessages(messages: snapshot)
        if updated !== conversation {
            updated = updated.withUpdatedAt(updateAt: nowInstant())
        }

        // 标题派生（PLAN 阶段4的简化版，放在这里因为这是最低成本的标题来源，且与 save 同一调用点）：
        // 首条 user message 后若标题仍空，取前 30 字。后续若需小模型总结再升级。
        if updated.title.isEmpty {
            let firstUserText = messages
                .first(where: { $0.role == MessageRole.user })?
                .toText()
            if let title = firstUserText, !title.isEmpty {
                updated = retitledCopy(of: updated, title: String(title.prefix(30)))
            }
        }

        guard let persisted = await persist(
            updated,
            ifUnchangedSince: baseline,
            expectedImportEpoch: operationImportEpoch
        ) else { return nil }
        if currentConversation?.id == id {
            setCurrent(persisted)
        }
        finishMessageSnapshotWrite(to: id)
        snapshotWriteReleased = true
        let windowSummary = persisted.toSummary()
        recordPersistedImageGenerationProjection(for: persisted, precomputedSummary: windowSummary)
        await upsertSummaryOrRefresh(for: persisted, precomputedSummary: windowSummary)
        guard acceptsImportEpoch(operationImportEpoch) else { return nil }
        if let cloud = chatSyncGateway, cloud.cloudChatSyncEnabled {
            // Several queued user sends can share a single durable snapshot.
            let previous = Set(conversation.currentMessages.map(\.id))
            for user in persisted.currentMessages where user.role == .user && !previous.contains(user.id) {
                cloud.chatSync.enqueue(user, in: id, gateway: cloud)
            }
        }
        return persisted.currentMessages
    }

    @discardableResult
    func saveBackgroundCompletion(
        baseMessages: [UIMessage],
        completedMessages: [UIMessage],
        to id: KotlinUuid
    ) async -> Bool {
        let operationImportEpoch = importEpoch
        for _ in 0..<3 {
            guard !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch) else { return false }
            let baseline = writeBaseline(for: id)
            let conversation = await loadWindowAligned(
                for: id,
                toWindowStartSeq: baseline.windowStartSeq,
                anchorMessageID: baseMessages.first.map { String(describing: $0.id) },
                operation: "保存后台回复"
            )
            guard let conversation,
                  !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch) else { return false }

            let current = conversation.currentMessages
            var nextMessages: [UIMessage]
            if Self.sameMessageIdentity(current, baseMessages) {
                nextMessages = completedMessages
                // The task baseline carries a reduced image receipt under the original ID.
                // An unchanged reference must never replace the full stored assistant turn.
                if let index = baseMessages.lastIndex(where: { message in
                    message.role == .assistant && message.getTools().contains {
                        $0.toolName == "generate_image" && $0.isExecuted
                    }
                }), nextMessages.indices.contains(index), nextMessages[index] == baseMessages[index] {
                    nextMessages[index] = current[index]
                }
            } else {
                // Drain envelopes keep their persisted identity. A generated assistant may
                // already be checkpointed with that same UUID, so its terminal projection
                // must replace the checkpoint rather than disappear as a duplicate.
                let generatedSuffix = Array(completedMessages.dropFirst(baseMessages.count))
                let baseIDs = Set(baseMessages.map { String(describing: $0.id) })
                let completedAssistants = generatedSuffix.reduce(into: [String: UIMessage]()) { result, message in
                    let messageID = String(describing: message.id)
                    if message.role == .assistant, !baseIDs.contains(messageID) {
                        result[messageID] = message
                    }
                }
                let baselineAssistants = baseMessages.reduce(into: [String: UIMessage]()) { result, message in
                    if message.role == .assistant { result[String(describing: message.id)] = message }
                }
                let terminalAssistants = completedMessages.reduce(into: [String: UIMessage]()) { result, message in
                    if message.role == .assistant { result[String(describing: message.id)] = message }
                }
                let mergedCurrent = current.map { message -> UIMessage in
                    guard message.role == .assistant else { return message }
                    let messageID = String(describing: message.id)
                    if let generated = completedAssistants[messageID] { return generated }
                    guard let checkpoint = baselineAssistants[messageID],
                          let terminal = terminalAssistants[messageID] else { return message }
                    return Self.messageByApplyingIntelligentUITerminalMetadata(
                        to: message, checkpoint: checkpoint, terminal: terminal
                    )
                }
                let currentIds = Set(current.map { String(describing: $0.id) })
                let freshSuffix = generatedSuffix.filter { !currentIds.contains(String(describing: $0.id)) }
                let completedIds = Set(completedMessages.map { String(describing: $0.id) })
                let differenceIsOnlyDrain = current.dropFirst(baseMessages.count).allSatisfy {
                    completedIds.contains(String(describing: $0.id))
                }
                if freshSuffix.isEmpty {
                    nextMessages = mergedCurrent
                } else if differenceIsOnlyDrain {
                    // 磁盘差异只是后台自己折入的信封：无用户侧新内容，不插 notice。
                    nextMessages = mergedCurrent + freshSuffix
                } else {
                    let notice = UIMessage.companion.assistant(prompt: IOSAppLocalization.string(
                        "后台生成已完成；当前会话期间已有新内容，以下是后台完成的结果。",
                        defaultValue: "后台生成已完成；当前会话期间已有新内容，以下是后台完成的结果。"
                    ))
                    nextMessages = mergedCurrent + [notice] + freshSuffix
                }
            }
            guard await save(
                messages: nextMessages,
                to: id,
                ifUnchangedSince: baseline,
                expectedImportEpoch: operationImportEpoch
            ) else {
                guard acceptsImportEpoch(operationImportEpoch) else { return false }
                continue
            }
            pendingBackgroundContentConversationIds.insert(String(describing: id))
            backgroundContentRevision &+= 1
            return true
        }
        print("[AA-STORE] background completion save skipped after retries id=\(sequenceKey(for: id))")
        return false
    }

    /// Replaces one background-owned message by id without replaying an old
    /// full conversation snapshot. This preserves messages or branches added
    /// while the background job was running.
    @discardableResult
    func replaceBackgroundMessage(_ replacement: UIMessage, in id: KotlinUuid) async -> Bool {
        let replacementId = String(describing: replacement.id)
        let operationImportEpoch = importEpoch
        for _ in 0..<3 {
            guard !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch) else { return false }
            let baseline = writeBaseline(for: id)
            let conversation = await loadWindowAligned(
                for: id,
                toWindowStartSeq: baseline.windowStartSeq,
                anchorMessageID: replacementId,
                operation: "更新后台回复"
            )
            guard let conversation,
                  !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch) else { return false }
            var messages = conversation.currentMessages
            guard let index = messages.firstIndex(where: {
                String(describing: $0.id) == replacementId
            }) else {
                return false
            }
            messages[index] = replacement
            guard await save(
                messages: messages,
                to: id,
                ifUnchangedSince: baseline,
                expectedImportEpoch: operationImportEpoch
            ) else {
                guard acceptsImportEpoch(operationImportEpoch) else { return false }
                continue
            }
            pendingBackgroundContentConversationIds.insert(String(describing: id))
            backgroundContentRevision &+= 1
            return true
        }
        print("[AA-STORE] background message replacement skipped after retries id=\(sequenceKey(for: id))")
        return false
    }

    @discardableResult
    func saveBackgroundToolCompletion(
        baseMessages: [UIMessage],
        completedMessages: [UIMessage],
        to id: KotlinUuid
    ) async -> Bool {
        let operationImportEpoch = importEpoch
        for _ in 0..<3 {
            guard !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch) else { return false }
            let baseline = writeBaseline(for: id)
            let conversation = await loadWindowAligned(
                for: id,
                toWindowStartSeq: baseline.windowStartSeq,
                anchorMessageID: baseMessages.first.map { String(describing: $0.id) },
                operation: "保存后台工具结果"
            )
            guard let conversation,
                  !isDeletedConversation(id),
                  acceptsImportEpoch(operationImportEpoch) else { return false }

            let current = conversation.currentMessages
            let nextMessages: [UIMessage]
            if Self.sameMessageIdentity(current, baseMessages) {
                nextMessages = completedMessages
            } else {
                let outputs = Self.completedToolOutputs(in: completedMessages)
                let patched = Self.messagesByApplyingToolOutputs(outputs, to: current)
                if patched.didApply {
                    nextMessages = patched.messages
                } else {
                    let notice = UIMessage.companion.assistant(prompt: IOSAppLocalization.string(
                        "后台工具执行已完成；当前会话期间已有新内容，以下是后台完成的结果。",
                        defaultValue: "后台工具执行已完成；当前会话期间已有新内容，以下是后台完成的结果。"
                    ))
                    let toolMessages = Self.messagesContainingToolOutputs(outputs, in: completedMessages)
                    nextMessages = current + [notice] + toolMessages
                }
            }
            guard await save(
                messages: nextMessages,
                to: id,
                ifUnchangedSince: baseline,
                expectedImportEpoch: operationImportEpoch
            ) else {
                guard acceptsImportEpoch(operationImportEpoch) else { return false }
                continue
            }
            pendingBackgroundContentConversationIds.insert(String(describing: id))
            backgroundContentRevision &+= 1
            return true
        }
        print("[AA-STORE] background tool completion save skipped after retries id=\(sequenceKey(for: id))")
        return false
    }

    // MARK: - P1-c 线程编排（fork 会话持久化）

    /// 保存一个已构造好的 Conversation（P1-c fork 结果）。与 [save] 不同：目标
    /// 会话文件尚不存在，没有「消息写保留 metadata owner 字段」语义，直接落盘
    /// 并刷新索引。仅当目标是当前会话时才切换 current（fork 目标是新会话，不会）。
    @discardableResult
    func saveForkedConversation(_ conversation: Conversation) async -> Bool {
        let operationImportEpoch = importEpoch
        guard !isDeletedConversation(conversation.id) else { return false }
        guard let persisted = await persist(
            conversation,
            expectedImportEpoch: operationImportEpoch,
            isFullReplace: true
        ) else { return false }
        if currentConversation?.id == conversation.id {
            setCurrent(persisted)
        }
        let windowSummary = persisted.toSummary()
        recordPersistedImageGenerationProjection(for: persisted, precomputedSummary: windowSummary)
        await upsertSummaryOrRefresh(for: persisted, precomputedSummary: windowSummary)
        return acceptsImportEpoch(operationImportEpoch)
    }

    /// 轻量会话存在性查询（零 JSON 解码）：优先查 `summaries` 内存缓存，未命中则调 SQLite `SELECT 1`。
    func conversationExists(id: KotlinUuid) async -> Bool {
        (try? await conversationExistsOrThrow(id: id)) ?? false
    }

    /// 供编排与跨端恢复使用的可抛错存在性查询，区分存储 I/O 错误与会话已删除。
    func conversationExistsOrThrow(id: KotlinUuid) async throws -> Bool {
        let operationImportEpoch = importEpoch
        guard acceptsImportEpoch(operationImportEpoch) else { return false }
        guard !isDeletedConversation(id) else { return false }
        if didLoadSummaries, summaries.contains(where: { $0.id == id }) {
            return true
        }
        let exists = try await storage.conversationExists(id: id).boolValue
        guard acceptsImportEpoch(operationImportEpoch) else { return false }
        return exists
    }

    /// 按 id 读取完整 Conversation（P1-c fork 源读取；当前会话优先走内存）。
    func loadConversationForOrchestration(_ id: KotlinUuid) async throws -> Conversation? {
        let operationImportEpoch = importEpoch
        guard acceptsImportEpoch(operationImportEpoch) else { return nil }
        guard !isDeletedConversation(id) else { return nil }
        let conversation = try await storage.loadConversation(id: id)
        guard acceptsImportEpoch(operationImportEpoch) else { return nil }
        return conversation
    }

    /// Resolve a saved return excerpt against its durable source without loading the whole thread.
    func loadSubAgentReportMessage(
        reference: IOSSubAgentOutputProjection.ReportReference,
        parentID: KotlinUuid,
        authorPath: String
    ) async throws -> UIMessage? {
        let epoch = importEpoch
        let childHex = reference.conversationID.uuidString.lowercased()
        let childID = KotlinUuid.companion.parse(uuidString: childHex)
        guard acceptsImportEpoch(epoch), !isDeletedConversation(childID),
              let dao = threadEdgeDaoProvider?(),
              let edge = try await dao.edgeFor(childThreadId: childHex),
              edge.parentThreadId == parentID.toHexDashString(),
              edge.agentPath == authorPath else { return nil }
        let messageID = reference.messageID.uuidString.lowercased()
        let nodes = try await storage.fetchNodesByMessageId(id: childID, messageIds: [messageID])
        guard acceptsImportEpoch(epoch), !isDeletedConversation(childID) else { return nil }
        return nodes.compactMap(\.second).flatMap(\.messages).first {
            $0.role == .assistant && $0.id.toHexDashString().lowercased() == messageID
        }
    }

    // MARK: - P2-a 会话记忆污染（memoryMode）

    /// harness 置位：ENABLED→POLLUTED（KMP 层原子 RMW，幂等只升不降，不会被
    /// 并发消息写回滚）。失败记日志不抛——置位不得阻塞工具结果。
    @discardableResult
    func markConversationMemoryPolluted(_ id: KotlinUuid) async -> Bool {
        let operationImportEpoch = importEpoch
        guard beginConversationWrite(expectedImportEpoch: operationImportEpoch, allowDuringImport: false) else {
            return false
        }
        defer { finishConversationWrite() }
        do {
            let updated = try await storage.updateMemoryMode(id: id, memoryMode: .polluted).boolValue
            if updated {
                advanceWriteSequence(for: id)
                await refreshMemoryMode(.polluted, for: id, expectedImportEpoch: operationImportEpoch)
            }
            return updated
        } catch {
            publishIOError(operation: "标记会话记忆污染", detail: "目标 \(id): \(error)")
            return false
        }
    }

    /// 用户手动复位：POLLUTED→ENABLED（KMP 层唯一允许的降级路径）。
    @discardableResult
    func resetConversationMemoryPollution(_ id: KotlinUuid) async -> Bool {
        let operationImportEpoch = importEpoch
        guard beginConversationWrite(expectedImportEpoch: operationImportEpoch, allowDuringImport: false) else {
            return false
        }
        defer { finishConversationWrite() }
        do {
            let updated = try await storage.updateMemoryMode(id: id, memoryMode: .enabled).boolValue
            if updated {
                advanceWriteSequence(for: id)
                await refreshMemoryMode(.enabled, for: id, expectedImportEpoch: operationImportEpoch)
            }
            return updated
        } catch {
            publishIOError(operation: "恢复会话记忆", detail: "目标 \(id): \(error)")
            return false
        }
    }

    private func refreshMemoryMode(_ mode: ConversationMemoryMode, for id: KotlinUuid, expectedImportEpoch: UInt64) async {
        // Sealed episodes may finish distilling after the user switches chats.
        if allSummaries.first(where: { $0.id == id })?.memoryMode != mode {
            await patchSummaryOrRefresh(id: id) { existing in
                ConversationSummary(
                    id: existing.id,
                    title: existing.title,
                    assistantId: existing.assistantId,
                    createAt: existing.createAt,
                    updateAt: existing.updateAt,
                    isPinned: existing.isPinned,
                    messageCount: existing.messageCount,
                    memoryMode: mode,
                    hasImageGenerationTool: existing.hasImageGenerationTool
                )
            }
        }
        guard currentConversation?.id == id else { return }
        let baseline = writeBaseline(for: id)
        do {
            guard let storedWindow = try await storage.loadHotWindow(id: id, minTail: 1, hardCap: 1),
                  acceptsWrite(to: id, baseline: baseline, expectedImportEpoch: expectedImportEpoch),
                  let current = currentConversation, current.id == id,
                  current.memoryMode != storedWindow.conversation.memoryMode else { return }
            // Only this metadata field belongs to the completed write. Preserve
            // messages and other fields that may have changed while reading it.
            setCurrent(Conversation(
                id: current.id,
                assistantId: current.assistantId,
                title: current.title,
                messageNodes: current.messageNodes,
                chatSuggestions: current.chatSuggestions,
                isPinned: current.isPinned,
                autoApproveToolCalls: current.autoApproveToolCalls,
                memoryMode: storedWindow.conversation.memoryMode,
                createAt: current.createAt,
                updateAt: current.updateAt,
                newConversation: current.newConversation
            ))
        } catch {
            publishIOError(operation: "刷新会话记忆状态", detail: "目标 \(id): \(error)")
        }
    }

    /// 只列出 POLLUTED 会话（设置页「受外部内容影响的会话」列表投影）。实时读盘，
    /// 不依赖内存 currentConversation。
    func pollutedConversationSummaries() async -> [ConversationSummary] {
        do {
            try await refreshSubagentConversationVisibility()
            await refreshSummaries()
        } catch {
            publishIOError(operation: "读取子代理关系", detail: "\(error)")
        }
        return summaries.filter { $0.memoryMode == .polluted }
    }

    /// 重建一个仅 title 不同的 Conversation（Swift 侧无 partial copy，用全字段构造器）。
    /// 所有其他字段保持原值；updateAt 刷新到当前时刻以反映「最近修改」。
    private func retitledCopy(of conversation: Conversation, title: String) -> Conversation {
        Conversation(
            id: conversation.id,
            assistantId: conversation.assistantId,
            title: title,
            messageNodes: conversation.messageNodes,
            chatSuggestions: conversation.chatSuggestions,
            isPinned: conversation.isPinned,
            autoApproveToolCalls: conversation.autoApproveToolCalls,
            memoryMode: conversation.memoryMode,
            createAt: conversation.createAt,
            updateAt: nowInstant(),
            newConversation: conversation.newConversation
        )
    }

    /// 当前时刻的 KotlinInstant。用 epoch 毫秒构造，避免 ISO 字符串 parse 的边界风险
    ///（不同平台对 fractional seconds / 时区偏移的容忍度不一致）。KotlinInstant companion
    /// 的 fromEpochMilliseconds 是无歧义的。
    func nowInstant() -> KotlinInstant {
        let epochMs = Int64(Date().timeIntervalSince1970 * 1000)
        return KotlinInstant.companion.fromEpochMilliseconds(epochMilliseconds: epochMs)
    }

    /// 删除会话：只有磁盘删除确认后才执行 owner 清理并切换 current。
    @discardableResult
    func deleteConversation(
        id: KotlinUuid,
        onlyIfInactiveLeaf: Bool = false,
        onDeletionCommitted: ([KotlinUuid]) -> Void = { _ in }
    ) async -> Bool {
        let operationImportEpoch = importEpoch
        ensureAuxiliaryMetadataHydrationStarted()
        await metadataHydrationTask?.value
        let descendants: [KotlinUuid]
        do {
            if let dao = threadEdgeDaoProvider?() {
                descendants = try await dao.descendantsOf(rootThreadId: id.toHexDashString())
                    .map { KotlinUuid.companion.parse(uuidString: $0.childThreadId) }
            } else {
                descendants = []
            }
        } catch {
            publishIOError(operation: "读取关联子任务，删除未执行", detail: "\(error)")
            return false
        }
        var executionLines: [KotlinUuid]
        let directLineCount: Int
        do {
            executionLines = try await storage.executionLineIds(parentId: id)
            directLineCount = executionLines.count
            var index = 0
            while index < executionLines.count {
                let children = try await storage.executionLineIds(parentId: executionLines[index])
                executionLines.append(contentsOf: children)
                index += 1
            }
        } catch {
            publishIOError(operation: "读取关联执行线，删除未执行", detail: "\(error)")
            return false
        }
        if onlyIfInactiveLeaf {
            guard descendants.isEmpty, executionLines.isEmpty,
                  currentConversation?.id != id,
                  IOSOrchestrationEphemeralRegistry.viewedChildID != id.toHexDashString() else { return false }
        }
        guard beginConversationWrite(expectedImportEpoch: operationImportEpoch, allowDuringImport: false) else {
            return false
        }
        defer { finishConversationWrite() }
        markDeletedConversation(id)
        for lineID in executionLines {
            markDeletedConversation(lineID)
        }
        do {
#if DEBUG
            if let beforeDeleteForTesting {
                try await beforeDeleteForTesting()
            }
#endif
            // SQLite cascades only one level. Remove legacy nested lines
            // deepest first so their parent links remain usable on retry.
            for nestedLine in executionLines.dropFirst(directLineCount).reversed() {
                try await storage.deleteConversation(id: nestedLine)
            }
            try await storage.deleteConversation(id: id)
        } catch {
            let conversationStillExists: Bool
            do {
                conversationStillExists = try await storage.conversationExists(id: id).boolValue
            } catch {
                conversationStillExists = true
            }
            guard !conversationStillExists else {
                unmarkDeletedConversation(id)
                for lineID in executionLines { unmarkDeletedConversation(lineID) }
                publishIOError(operation: "删除会话", detail: "\(id): \(error)")
                return false
            }
            publishIOError(operation: "删除会话", detail: "\(id): \(error)")
        }

        let allDeletedIDs = [id] + descendants + executionLines
        for deletedID in allDeletedIDs {
            let key = sequenceKey(for: deletedID)
            windowStartSeqByConversation.removeValue(forKey: key)
            hasOlderByConversation.removeValue(forKey: key)
            totalNodeCountByConversation.removeValue(forKey: key)
            coldStartTailOnlyConversationIDs.remove(key)
            cachedBranchIdentifierByConversation.removeValue(forKey: key)
            executionLineIDs.remove(key)
        }

        // The storage transaction also orphans any unconfirmed deliveries for these conversations.
        chatSyncGateway?.collabBoardRevision &+= 1
        onDeletionCommitted(allDeletedIDs)
        let deletedConversationKeys = allDeletedIDs.map { $0.toHexDashString() }
        recapGenerator.invalidate(conversationIDs: deletedConversationKeys)
        interactionStore.removeConversations(Set(deletedConversationKeys))
        for deletedKey in deletedConversationKeys {
            IOSCrossDeviceContinuityStore.shared.remove(for: deletedKey)
            IOSHandoffOriginStore.remove(for: deletedKey)
        }
        await clearIntelligentUIDrafts(for: Set(deletedConversationKeys))
        do {
            for deletedID in allDeletedIDs {
                try await artifactStore.removeConversation(deletedID.toHexDashString())
            }
        } catch {
            publishIOError(operation: "清理产物架", detail: error.localizedDescription)
        }
        do {
            for conversationID in deletedConversationKeys {
                try await recapStore.removeConversation(conversationID)
            }
        } catch {
            publishIOError(operation: "清理回顾", detail: error.localizedDescription)
        }
        do {
            try IOSContextCompactionCoordinator.shared.removeCompacts(
                conversationIds: allDeletedIDs.map { String(describing: $0) }
            )
        } catch {
            publishIOError(operation: "清理上下文摘要", detail: error.localizedDescription)
        }
        pendingBackgroundContentConversationIds.remove(String(describing: id))
        if listPreviewsByConversationId.removeValue(forKey: sequenceKey(for: id)) != nil {
            persistListPreviews()
        }
        if listIconsByConversationId.removeValue(forKey: sequenceKey(for: id)) != nil {
            persistListIcons()
        }
        recordDeletedConversationForImageGenerationProjection(id: id)
        await removeSummaryOrRefresh(id: id)

        if currentConversation?.id == id {
            if let next = summaries.first {
                await selectConversation(id: next.id)
            } else {
                await newConversation()
            }
        }
        return true
    }

    /// Local drafts do not follow restored documents or survive deletion of their source.
    private func clearIntelligentUIDrafts(for conversationIDs: Set<String>) async {
        await intelligentUIStateStore.removeConversations(conversationIDs)
        do {
            try await intelligentUIStateStore.flush()
        } catch {
            publishIOError(operation: "清理任务卡草稿", detail: error.localizedDescription)
        }
    }

    /// 重命名：partial update，不改 messages。
    func renameConversation(id: KotlinUuid, title: String) async {
        _ = await updateConversationTitle(id: id, title: title, expectedCurrentTitle: nil)
    }

    /// 自动标题只能替换生成开始时看到的标题，避免迟到结果覆盖用户手工重命名。
    @discardableResult
    func renameConversation(
        id: KotlinUuid,
        title: String,
        ifCurrentTitleMatches expectedTitle: String
    ) async -> Bool {
        await updateConversationTitle(
            id: id,
            title: title,
            expectedCurrentTitle: expectedTitle
        )
    }

    private func updateConversationTitle(
        id: KotlinUuid,
        title: String,
        expectedCurrentTitle: String?
    ) async -> Bool {
        let operationImportEpoch = importEpoch
        guard beginConversationWrite(expectedImportEpoch: operationImportEpoch, allowDuringImport: false) else {
            return false
        }
        defer { finishConversationWrite() }
        do {
            if let expectedCurrentTitle {
                let didUpdate = try await storage.updateTitleIfCurrentTitleMatches(
                    id: id,
                    title: title,
                    expectedTitle: expectedCurrentTitle
                ).boolValue
                guard didUpdate else { return false }
            } else {
                try await storage.updateMetadata(id: id, title: title, isPinned: nil)
            }
            advanceWriteSequence(for: id)
        } catch {
            publishIOError(operation: "重命名", detail: "\(id): \(error)")
            return false
        }
        await patchSummaryOrRefresh(id: id) { existing in
            ConversationSummary(
                id: existing.id,
                title: title,
                assistantId: existing.assistantId,
                createAt: existing.createAt,
                updateAt: existing.updateAt,
                isPinned: existing.isPinned,
                messageCount: existing.messageCount,
                memoryMode: existing.memoryMode,
                hasImageGenerationTool: existing.hasImageGenerationTool
            )
        }
        if let current = currentConversation, current.id == id {
            setCurrent(Conversation(
                id: current.id,
                assistantId: current.assistantId,
                title: title,
                messageNodes: current.messageNodes,
                chatSuggestions: current.chatSuggestions,
                isPinned: current.isPinned,
                autoApproveToolCalls: current.autoApproveToolCalls,
                memoryMode: current.memoryMode,
                createAt: current.createAt,
                updateAt: current.updateAt,
                newConversation: current.newConversation
            ))
        }
        return true
    }

    /// 置顶/取消置顶切换。
    func togglePin(id: KotlinUuid) async {
        let operationImportEpoch = importEpoch
        guard beginConversationWrite(expectedImportEpoch: operationImportEpoch, allowDuringImport: false) else {
            return
        }
        defer { finishConversationWrite() }
        let currentPinned = allSummaries.first(where: { $0.id == id })?.isPinned ?? false
        let newPinnedBool = !currentPinned
        let newPinned = KotlinBoolean(value: newPinnedBool)
        var didUpdateMetadata = false
        do {
            try await storage.updateMetadata(id: id, title: nil, isPinned: newPinned)
            advanceWriteSequence(for: id)
            didUpdateMetadata = true
        } catch {
            publishIOError(operation: "置顶", detail: "\(id): \(error)")
        }
        if didUpdateMetadata {
            await patchSummaryOrRefresh(id: id) { existing in
                ConversationSummary(
                    id: existing.id,
                    title: existing.title,
                    assistantId: existing.assistantId,
                    createAt: existing.createAt,
                    updateAt: existing.updateAt,
                    isPinned: newPinnedBool,
                    messageCount: existing.messageCount,
                    memoryMode: existing.memoryMode,
                    hasImageGenerationTool: existing.hasImageGenerationTool
                )
            }
        } else {
            await refreshSummaries()
        }
        if didUpdateMetadata, let current = currentConversation, current.id == id {
            setCurrent(Conversation(
                id: current.id,
                assistantId: current.assistantId,
                title: current.title,
                messageNodes: current.messageNodes,
                chatSuggestions: current.chatSuggestions,
                isPinned: newPinnedBool,
                autoApproveToolCalls: current.autoApproveToolCalls,
                memoryMode: current.memoryMode,
                createAt: current.createAt,
                updateAt: current.updateAt,
                newConversation: current.newConversation
            ))
        }
    }

    // MARK: - Loading messages into ChatViewModel

    /// 当前会话的热窗口 messages，供 ChatViewModel 在切换会话时灌入。
    var currentMessages: [UIMessage] {
        currentConversation?.currentMessages as? [UIMessage] ?? []
    }

    /// 返回指定会话的**热窗口**消息（尾部 ≥80 条并覆盖当前 Episode，硬上限 400；§2.7）。
    /// 需要全量历史的功能不得读此数组，应直接查 SQLite 存储 API。
    func messages(for id: KotlinUuid) async -> [UIMessage]? {
        if currentConversation?.id == id {
            return currentMessages
        }
        guard !isDeletedConversation(id) else { return nil }
        do {
#if DEBUG
            beforeMessageLoadForTesting?(id)
#endif
            guard let window = try await storage.loadHotWindow(
                id: id,
                minTail: Self.defaultHotWindowMinTail,
                hardCap: Self.defaultHotWindowHardCap
            ) else { return nil }
            if currentConversation?.id == id { return currentMessages }
            recordWindow(window)
            return window.conversation.currentMessages as? [UIMessage]
        } catch {
            publishIOError(operation: "加载会话", detail: "\(id): \(error)")
            return nil
        }
    }

    /// A cold read can replace the last paged window with a shorter tail. Pair its
    /// bounds with the version from *before* the read so racing writes still lose CAS.
    func messagesForAppend(for id: KotlinUuid) async -> (messages: [UIMessage], baseline: IOSConversationWriteBaseline)? {
        let version = writeBaseline(for: id)
        guard let messages = await messages(for: id) else { return nil }
        return (messages, IOSConversationWriteBaseline(
            key: version.key, sequence: version.sequence, importEpoch: version.importEpoch,
            windowStartSeq: windowStartSeq(for: id), firstMessageID: messages.first?.id
        ))
    }

    func messagesForExport(for id: KotlinUuid) async throws -> [UIMessage]? {
        guard !isDeletedConversation(id) else { return nil }
        return try await storage.loadConversation(id: id)?.currentMessages
    }

    private static func isReusableEmptyConversation(_ conversation: Conversation) -> Bool {
        !searchableMessages(in: conversation).contains { $0.role == MessageRole.user }
    }

    private static func sameMessageIdentity(_ lhs: [UIMessage], _ rhs: [UIMessage]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        return zip(lhs, rhs).allSatisfy { left, right in
            String(describing: left.id) == String(describing: right.id)
        }
    }

    /// Recovery can advance the baseline past a pending card. Only finalize the same
    /// run's unchanged text part; retain current content and all unrelated metadata.
    private static func messageByApplyingIntelligentUITerminalMetadata(
        to current: UIMessage, checkpoint: UIMessage, terminal: UIMessage
    ) -> UIMessage {
        var changed = false
        let jsonBridge = IosToolOutputJsonBridge.shared
        let parts: [UIMessagePart] = current.parts.enumerated().map { index, part in
            guard index < checkpoint.parts.count, index < terminal.parts.count,
                  let currentText = part as? UIMessagePart.Text,
                  let checkpointText = checkpoint.parts[index] as? UIMessagePart.Text,
                  let terminalText = terminal.parts[index] as? UIMessagePart.Text,
                  let runID = jsonBridge.metadataString(part: checkpointText, key: IOSIntelligentUITerminal.runIDKey),
                  jsonBridge.metadataString(part: checkpointText, key: IOSIntelligentUITerminal.completedKey) == nil,
                  jsonBridge.metadataString(part: currentText, key: IOSIntelligentUITerminal.completedKey) == nil,
                  jsonBridge.metadataString(part: terminalText, key: IOSIntelligentUITerminal.completedKey) == "completed",
                  jsonBridge.metadataString(part: currentText, key: IOSIntelligentUITerminal.runIDKey) == runID,
                  jsonBridge.metadataString(part: terminalText, key: IOSIntelligentUITerminal.runIDKey) == runID,
                  jsonBridge.metadataString(part: checkpointText, key: MessageKt.LOCAL_GENERATION_ERROR_METADATA_KEY) == nil,
                  jsonBridge.metadataString(part: currentText, key: MessageKt.LOCAL_GENERATION_ERROR_METADATA_KEY) == nil,
                  jsonBridge.metadataString(part: terminalText, key: MessageKt.LOCAL_GENERATION_ERROR_METADATA_KEY) == nil,
                  checkpointText.text == terminalText.text, currentText.text == terminalText.text else { return part }
            changed = true
            // Keep nested JsonObject values in Kotlin; Swift collection bridges erase their type.
            return jsonBridge.mergeTextMetadata(part: currentText, updates: [
                IOSIntelligentUITerminal.completedKey: "completed",
                IOSIntelligentUITerminal.runIDKey: runID
            ])
        }
        guard changed else { return current }
        return UIMessage(
            id: current.id, role: current.role, parts: parts, annotations: current.annotations,
            createdAt: current.createdAt, finishedAt: current.finishedAt, modelId: current.modelId,
            usage: current.usage, translation: current.translation
        )
    }

    private static func completedToolOutputs(in messages: [UIMessage]) -> [String: UIMessagePart.Tool] {
        var outputs: [String: UIMessagePart.Tool] = [:]
        for message in messages where message.role == MessageRole.assistant {
            for case let tool as UIMessagePart.Tool in message.parts where !tool.output.isEmpty {
                outputs[chatToolCallKey(tool)] = tool
            }
        }
        return outputs
    }

    private static func messagesByApplyingToolOutputs(
        _ outputs: [String: UIMessagePart.Tool],
        to messages: [UIMessage]
    ) -> (messages: [UIMessage], didApply: Bool) {
        guard !outputs.isEmpty else { return (messages, false) }
        var didApply = false
        let updated = messages.map { message -> UIMessage in
            guard message.role == MessageRole.assistant else { return message }
            var changed = false
            let parts = message.parts.map { part -> UIMessagePart in
                guard let tool = part as? UIMessagePart.Tool,
                      tool.output.isEmpty,
                      let completed = outputs[chatToolCallKey(tool)] else {
                    return part
                }
                changed = true
                didApply = true
                return completed
            }
            guard changed else { return message }
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: parts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt,
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }
        return (updated, didApply)
    }

    private static func messagesContainingToolOutputs(
        _ outputs: [String: UIMessagePart.Tool],
        in messages: [UIMessage]
    ) -> [UIMessage] {
        guard !outputs.isEmpty else { return [] }
        let keys = Set(outputs.keys)
        return messages.filter { message in
            guard message.role == MessageRole.assistant else { return false }
            return message.parts.contains { part in
                guard let tool = part as? UIMessagePart.Tool else { return false }
                return keys.contains(chatToolCallKey(tool))
            }
        }
    }


    /// 替换 currentConversation 并 bump currentRevision（驱动需要感知内容变化的 UI）。
    /// 不 bump conversationSwitchedRevision——调用方若代表「切到了别的会话」，
    /// 应改用 setCurrentAsSwitch。
    func setCurrent(_ conversation: Conversation?) {
        currentConversation = conversation
        let nextTitle = conversation?.title
        if currentTitle != nextTitle {
            currentTitle = nextTitle
        }
        let nextID = conversation?.id
        if currentConversationID != nextID {
            currentConversationID = nextID
        }
        ChatEpisodeStore.shared.setActiveConversation(nextID?.toHexDashString())
        currentRevision &+= 1
    }

    /// 切换到另一个会话时调用：同时 bump currentRevision 与 conversationSwitchedRevision，
    /// 让 viewport 能区分「真切换」与「同会话落盘/编辑」。
    private func setCurrentAsSwitch(_ conversation: Conversation?) {
        currentConversation = conversation
        let nextTitle = conversation?.title
        if currentTitle != nextTitle {
            currentTitle = nextTitle
        }
        let nextID = conversation?.id
        if currentConversationID != nextID {
            currentConversationID = nextID
        }
        ChatEpisodeStore.shared.setActiveConversation(nextID?.toHexDashString())
        currentRevision &+= 1
        conversationSwitchedRevision &+= 1
    }

    @discardableResult
    func persist(
        _ conversation: Conversation,
        ifUnchangedSince baseline: IOSConversationWriteBaseline? = nil,
        expectedImportEpoch: UInt64,
        allowDuringImport: Bool = false,
        ownsBranchMutation: Bool = false,
        windowStartOverride: Int64? = nil,
        isFullReplace: Bool = false
    ) async -> Conversation? {
        guard beginConversationWrite(
            expectedImportEpoch: expectedImportEpoch,
            allowDuringImport: allowDuringImport
        ) else { return nil }
        defer { finishConversationWrite() }
        guard beginMessageSnapshotWrite(to: conversation.id, ownsBranchMutation: ownsBranchMutation) else { return nil }
        defer { finishMessageSnapshotWrite(to: conversation.id) }

        do {
            guard !isDeletedConversation(conversation.id) else { return nil }
            guard acceptsWrite(
                to: conversation.id,
                baseline: baseline,
                expectedImportEpoch: expectedImportEpoch,
                allowDuringImport: allowDuringImport
            ) else { return nil }
#if DEBUG
            if let beforePersistForTesting {
                await beforePersistForTesting(conversation)
            }
#endif
            guard !isDeletedConversation(conversation.id) else { return nil }
            guard acceptsWrite(
                to: conversation.id,
                baseline: baseline,
                expectedImportEpoch: expectedImportEpoch,
                allowDuringImport: allowDuringImport
            ) else { return nil }
            advanceWriteSequence(for: conversation.id)
            let key = sequenceKey(for: conversation.id)
            let reservedSequence = writeSequences[key, default: 0]
#if DEBUG
            await afterPersistReservationForTesting?(conversation)
#endif
            let persisted: Conversation
            if isFullReplace {
                let saved = try await storage.saveConversation(conversation: conversation)
                windowStartSeqByConversation[key] = saved.messageNodes.isEmpty ? Int64.min : 0
                hasOlderByConversation[key] = false
                totalNodeCountByConversation[key] = Int32(saved.messageNodes.count)
                persisted = saved
            } else {
                let startSeq = windowStartOverride ?? windowStartSeqByConversation[key] ?? Int64.min
                let savedWindow = try await storage.saveWindow(
                    conversation: conversation,
                    windowStartSeq: startSeq
                )
                recordWindow(savedWindow)
                persisted = savedWindow.conversation
            }
            if ownsBranchMutation {
                if let branchID = try? await storage.branchIdentifier(id: conversation.id) {
                    cachedBranchIdentifierByConversation[key] = branchID
                    if currentConversation?.id == conversation.id {
                        cachedRecapBranchIDEntry = (currentRevision, branchID)
                    }
                }
            }
            let changedDuringSave = writeSequences[key, default: 0] != reservedSequence
            // A concurrent metadata writer may finish before this continuation.
            // Preserve the existing read-back only when another local write ran.
            if changedDuringSave {
                let keepCount = Int32(max(Int(Self.defaultHotWindowMinTail), persisted.messageNodes.count))
                let keepCap = Int32(max(Int(Self.defaultHotWindowHardCap), persisted.messageNodes.count))
                if let reloaded = try await storage.loadHotWindow(
                    id: conversation.id,
                    minTail: keepCount,
                    hardCap: keepCap
                ) {
                    recordWindow(reloaded)
                    return reloaded.conversation
                }
            }
            return persisted
        } catch {
            // 写盘失败：不丢内存会话（currentConversation 仍由调用方更新），
            // 但上抛给用户，避免"以为保存了实际没保存"的静默丢数据。
            publishIOError(operation: "保存会话", detail: "\(error)")
            return nil
        }
    }

    private func acceptsWrite(
        to id: KotlinUuid,
        baseline: IOSConversationWriteBaseline?,
        expectedImportEpoch: UInt64,
        allowDuringImport: Bool = false
    ) -> Bool {
        guard acceptsImportEpoch(expectedImportEpoch, allowDuringImport: allowDuringImport) else {
            return false
        }
        guard let baseline else { return true }
        let key = sequenceKey(for: id)
        guard key == baseline.key else { return false }
        guard baseline.importEpoch == importEpoch else {
            print("[AA-STORE] skip pre-import snapshot write id=\(key) baselineEpoch=\(baseline.importEpoch) currentEpoch=\(importEpoch)")
            return false
        }
        guard writeSequences[key, default: 0] == baseline.sequence else {
            print("[AA-STORE] skip stale snapshot write id=\(key) baseline=\(baseline.sequence) current=\(writeSequences[key, default: 0])")
            return false
        }
        return true
    }

    func acceptsImportEpoch(
        _ expectedImportEpoch: UInt64,
        allowDuringImport: Bool = false
    ) -> Bool {
        guard expectedImportEpoch == importEpoch else {
            print("[AA-STORE] skip pre-import operation expectedEpoch=\(expectedImportEpoch) currentEpoch=\(importEpoch)")
            return false
        }
        guard allowDuringImport || !isImportingConversationDocuments else {
            print("[AA-STORE] skip conversation write while restore is applying")
            return false
        }
        return true
    }

    private func beginConversationWrite(
        expectedImportEpoch: UInt64,
        allowDuringImport: Bool
    ) -> Bool {
        guard acceptsImportEpoch(expectedImportEpoch, allowDuringImport: allowDuringImport) else {
            return false
        }
        inFlightConversationWrites &+= 1
        return true
    }

    private func finishConversationWrite() {
        inFlightConversationWrites = max(0, inFlightConversationWrites - 1)
        guard inFlightConversationWrites == 0 else { return }
        let continuations = conversationWriteDrainContinuations
        conversationWriteDrainContinuations.removeAll()
        continuations.forEach { $0.resume() }
    }

    private func waitForConversationWritesToDrain() async {
        guard inFlightConversationWrites > 0 else { return }
        await withCheckedContinuation { continuation in
            conversationWriteDrainContinuations.append(continuation)
        }
    }

    private func advanceWriteSequence(for id: KotlinUuid) {
        let key = sequenceKey(for: id)
        writeSequences[key, default: 0] &+= 1
    }

    private func sequenceKey(for id: KotlinUuid) -> String {
        String(describing: id)
    }

    private func ensureAuxiliaryMetadataHydrationStarted() {
        guard !deferredAuxiliaryHydrationStarted else { return }
        deferredAuxiliaryHydrationStarted = true
        startAuxiliaryMetadataHydration()
    }

    private func startAuxiliaryMetadataHydration() {
        let previewsURL = listPreviewsFileURL
        let iconsURL = listIconsFileURL
        let latestImageGenURL = latestImageGenerationFileURL
        metadataHydrationTask = Task.detached(priority: .utility) { [weak self] in
            let previews = Self.loadListPreviews(from: previewsURL)
            let icons = Self.loadListPreviews(from: iconsURL)
            let latestImageGen = Self.loadLatestImageGenerationStore(from: latestImageGenURL)
            await MainActor.run {
                self?.applyHydratedAuxiliaryMetadata(
                    previews: previews,
                    icons: icons,
                    latestImageGen: latestImageGen
                )
            }
        }
    }

    private func applyHydratedAuxiliaryMetadata(
        previews: [String: String],
        icons: [String: String],
        latestImageGen: IOSLatestImageGenerationStoreState
    ) {
        if !previews.isEmpty {
            var mergedPreviews = listPreviewsByConversationId
            var changed = false
            for (key, value) in previews where !deletedConversationIds.contains(key) && !dirtyListPreviewKeys.contains(key) {
                if mergedPreviews[key] == nil {
                    mergedPreviews[key] = value
                    changed = true
                }
            }
            if changed {
                listPreviewsByConversationId = mergedPreviews
            }
        }
        if !icons.isEmpty {
            var mergedIcons = listIconsByConversationId
            var changed = false
            for (key, value) in icons where !deletedConversationIds.contains(key) && !dirtyListIconKeys.contains(key) {
                if mergedIcons[key] == nil {
                    mergedIcons[key] = value
                    changed = true
                }
            }
            if changed {
                listIconsByConversationId = mergedIcons
            }
        }
        if !didMutateLatestImageGenerationStore {
            var sanitized = latestImageGen
            if !deletedConversationIds.isEmpty {
                for deletedKey in deletedConversationIds {
                    sanitized.scannedVersions.removeValue(forKey: deletedKey)
                    if sanitized.latest?.conversationID == deletedKey {
                        sanitized.latest = nil
                    }
                }
            }
            latestImageGenerationStore = sanitized
        }
        metadataHydrationTask = nil
        if !dirtyListPreviewKeys.isEmpty {
            dirtyListPreviewKeys.removeAll()
            persistListPreviews()
        }
        if !dirtyListIconKeys.isEmpty {
            dirtyListIconKeys.removeAll()
            persistListIcons()
        }
    }

    nonisolated private static func loadListPreviews(from url: URL) -> [String: String] {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return decoded.filter { !$0.key.isEmpty && !$0.value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    private func persistListPreviews() {
        guard metadataHydrationTask == nil else { return }
        if let snapshotFile = listPreviewsSnapshotFile {
            let snapshot = listPreviewsByConversationId
            hasPendingListPreviewsWrite = true
            snapshotFile.schedule(
                encode: { try JSONEncoder().encode(snapshot) },
                didWrite: { [weak self] _ in
                    self?.hasPendingListPreviewsWrite = false
                }
            )
            return
        }
        do {
            let directory = listPreviewsFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(listPreviewsByConversationId)
            try data.write(to: listPreviewsFileURL, options: .atomic)
        } catch {
            publishIOError(operation: "保存会话预览", detail: "\(error)")
        }
    }

    private func persistListIcons() {
        guard metadataHydrationTask == nil else { return }
        if let snapshotFile = listIconsSnapshotFile {
            let snapshot = listIconsByConversationId
            hasPendingListIconsWrite = true
            snapshotFile.schedule(
                encode: { try JSONEncoder().encode(snapshot) },
                didWrite: { [weak self] _ in
                    self?.hasPendingListIconsWrite = false
                }
            )
            return
        }
        do {
            let directory = listIconsFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(listIconsByConversationId)
            try data.write(to: listIconsFileURL, options: .atomic)
        } catch {
            publishIOError(operation: "保存会话图标", detail: "\(error)")
        }
    }

    func refreshSummaries() async {
        do {
            let loadedSummaries: [ConversationSummary]
            if !didLoadSummaries {
                let discoveredTask = Task { @MainActor in
                    try await self.subagentConversationIDsProvider()
                }
                defer { discoveredTask.cancel() }
                let summariesList = try await storage.listSummaries()
                let discovered = try await discoveredTask.value
                subagentConversationIDs.formUnion(discovered.map { $0.lowercased() })
                loadedSummaries = summariesList
            } else {
                loadedSummaries = try await storage.listSummaries()
            }
            allSummaries = loadedSummaries.filter { !isDeletedConversation($0.id) }
            didLoadSummaries = true
            applySummaryVisibility()
        } catch {
            publishIOError(operation: "读取会话列表及编排关系", detail: "\(error)")
        }
    }

    private func upsertSummaryOrRefresh(
        for conversation: Conversation,
        precomputedSummary: ConversationSummary? = nil
    ) async {
        guard !isExecutionLine(conversation.id) else { return }
        guard didLoadSummaries else {
            await refreshSummaries()
            return
        }
        guard !isDeletedConversation(conversation.id) else { return }
        let windowSummary = precomputedSummary ?? conversation.toSummary()
        let key = sequenceKey(for: conversation.id)
        let fullCount = totalNodeCountByConversation[key] ?? windowSummary.messageCount
        let existingHasImageGen = allSummaries.first(where: { $0.id == conversation.id })?.hasImageGenerationTool ?? false
        let summary = ConversationSummary(
            id: windowSummary.id,
            title: windowSummary.title,
            assistantId: windowSummary.assistantId,
            createAt: windowSummary.createAt,
            updateAt: windowSummary.updateAt,
            isPinned: windowSummary.isPinned,
            messageCount: fullCount,
            memoryMode: windowSummary.memoryMode,
            hasImageGenerationTool: windowSummary.hasImageGenerationTool || existingHasImageGen
        )
        applyIncrementalSummaryUpsert(summary)
    }

    private func patchSummaryOrRefresh(
        id: KotlinUuid,
        transform: (ConversationSummary) -> ConversationSummary
    ) async {
        guard !isExecutionLine(id) else { return }
        guard didLoadSummaries,
              let existing = allSummaries.first(where: { $0.id == id }) else {
            await refreshSummaries()
            return
        }
        applyIncrementalSummaryUpsert(transform(existing))
    }

    private func removeSummaryOrRefresh(id: KotlinUuid) async {
        guard didLoadSummaries else {
            await refreshSummaries()
            return
        }
        let originalCount = allSummaries.count
        allSummaries.removeAll { $0.id == id }
        if allSummaries.count != originalCount {
            applySummaryVisibility()
        }
    }

    private func applyIncrementalSummaryUpsert(_ summary: ConversationSummary) {
        var updated = allSummaries
        updated.removeAll { $0.id == summary.id }
        let insertionIndex = updated.firstIndex { Self.summarySortsBefore(summary, $0) } ?? updated.endIndex
        updated.insert(summary, at: insertionIndex)
        allSummaries = updated
        applySummaryVisibility()
    }

    private static func summarySortsBefore(_ lhs: ConversationSummary, _ rhs: ConversationSummary) -> Bool {
        if lhs.isPinned != rhs.isPinned { return lhs.isPinned }
        let lhsMs = lhs.updateAt.toEpochMilliseconds()
        let rhsMs = rhs.updateAt.toEpochMilliseconds()
        if lhsMs != rhsMs { return lhsMs > rhsMs }
        return lhs.updateAt.nanosecondsOfSecond > rhs.updateAt.nanosecondsOfSecond
    }

    private func loadSummaryProjectionIfNeeded() async -> [ConversationSummary] {
        if !didLoadSummaries { await refreshSummaries() }
        return summaries
    }

    func visibleSummariesForListing() async -> [ConversationSummary] {
        await awaitFullSummariesLoadedIfNeeded()
        return summaries
    }

    private func applySummaryVisibility() {
        summaries = allSummaries.filter { summary in
            !subagentConversationIDs.contains(subagentConversationKey(for: summary.id))
        }
        summariesRevision &+= 1
        syncColdStartCacheIfTopChanged()
    }

    // MARK: - Persisted Latest Image Generation Projection (O(1) Home Resume)

    func cachedLatestImageGenerationProjection() -> (
        latest: ChatImageGenerationResumeContext?,
        scannedVersions: [String: Int64]
    ) {
        ensureAuxiliaryMetadataHydrationStarted()
        return (latestImageGenerationStore.latest?.context, latestImageGenerationStore.scannedVersions)
    }

    func commitImageGenerationProjectionScan(
        latest: ChatImageGenerationResumeContext?,
        scannedVersions: [String: Int64]
    ) {
        didMutateLatestImageGenerationStore = true
        let next = IOSLatestImageGenerationStoreState(
            latest: latest.map(IOSLatestImageGenerationStoreState.Entry.init),
            scannedVersions: scannedVersions
        )
        guard next != latestImageGenerationStore else { return }
        latestImageGenerationStore = next
        persistLatestImageGenerationStore()
    }

    private func recordPersistedImageGenerationProjection(
        for conversation: Conversation,
        precomputedSummary: ConversationSummary? = nil
    ) {
        let convKey = conversation.id.toHexDashString()
        let summary = precomputedSummary ?? conversation.toSummary()
        let updatedAtMs = conversation.updateAt.toEpochMilliseconds()
        let ownsLatest = latestImageGenerationStore.latest?.conversationID == convKey
        guard summary.hasImageGenerationTool || ownsLatest else { return }

        didMutateLatestImageGenerationStore = true
        var next = latestImageGenerationStore
        if summary.hasImageGenerationTool {
            next.scannedVersions[convKey] = updatedAtMs
            let latestCompleted = ChatImageGenerationResumeProjection.latest(
                in: conversation.currentMessages,
                conversationID: convKey,
                isGenerationActive: false
            )
            if let latestCompleted {
                let candidateEntry = IOSLatestImageGenerationStoreState.Entry(latestCompleted)
                if let current = next.latest, current.conversationID != convKey {
                    let preferred = ChatImageGenerationResumeProjection.preferred(in: [current.context, latestCompleted])
                    next.latest = preferred.map(IOSLatestImageGenerationStoreState.Entry.init)
                } else {
                    next.latest = candidateEntry
                }
            } else if ownsLatest {
                // This conversation no longer holds a completed image; drop cached watermarks
                // so the next Home visit can promote any older surviving image conversation.
                next.latest = nil
                next.scannedVersions.removeAll()
                next.scannedVersions[convKey] = updatedAtMs
            }
        } else {
            next.scannedVersions.removeValue(forKey: convKey)
            if ownsLatest {
                next.latest = nil
                next.scannedVersions.removeAll()
            }
        }
        guard next != latestImageGenerationStore else { return }
        latestImageGenerationStore = next
        persistLatestImageGenerationStore()
    }

    private func recordDeletedConversationForImageGenerationProjection(id: KotlinUuid) {
        let convKey = id.toHexDashString()
        var next = latestImageGenerationStore
        next.scannedVersions.removeValue(forKey: convKey)
        if next.latest?.conversationID == convKey {
            next.latest = nil
            next.scannedVersions.removeAll()
        }
        guard next != latestImageGenerationStore else { return }
        didMutateLatestImageGenerationStore = true
        latestImageGenerationStore = next
        persistLatestImageGenerationStore()
    }

    private func resetLatestImageGenerationStore() {
        didMutateLatestImageGenerationStore = true
        latestImageGenerationStore = IOSLatestImageGenerationStoreState()
        latestImageGenerationSnapshotFile?.cancel()
        hasPendingLatestImageGenWrite = false
        try? FileManager.default.removeItem(at: latestImageGenerationFileURL)
    }

    nonisolated private static func loadLatestImageGenerationStore(from url: URL) -> IOSLatestImageGenerationStoreState {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(IOSLatestImageGenerationStoreState.self, from: data) else {
            return IOSLatestImageGenerationStoreState()
        }
        return decoded
    }

    private func persistLatestImageGenerationStore() {
        if let snapshotFile = latestImageGenerationSnapshotFile {
            let snapshot = latestImageGenerationStore
            hasPendingLatestImageGenWrite = true
            snapshotFile.schedule(
                encode: { try JSONEncoder().encode(snapshot) },
                didWrite: { [weak self] _ in
                    self?.hasPendingLatestImageGenWrite = false
                }
            )
            return
        }
        do {
            let directory = latestImageGenerationFileURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(latestImageGenerationStore)
            try data.write(to: latestImageGenerationFileURL, options: .atomic)
        } catch {
            // Derived projection cache must never fail a canonical save.
        }
    }

    private func subagentConversationKey(for id: KotlinUuid) -> String {
        id.toHexDashString().lowercased()
    }

    private func markDeletedConversation(_ id: KotlinUuid) {
        deletedConversationIds.insert(String(describing: id))
    }

    private func unmarkDeletedConversation(_ id: KotlinUuid) {
        deletedConversationIds.remove(String(describing: id))
    }

    func isDeletedConversation(_ id: KotlinUuid) -> Bool {
        deletedConversationIds.contains(String(describing: id))
    }
}

private struct IOSLatestImageGenerationStoreState: Codable, Equatable, Sendable {
    struct Entry: Codable, Equatable, Sendable {
        let id: String
        let conversationID: String
        let messageID: String
        let toolCallID: String
        let prompt: String
        let isCompleted: Bool
        let updatedAtEpochMs: Int64

        init(_ context: ChatImageGenerationResumeContext) {
            self.id = context.id
            self.conversationID = context.conversationID
            self.messageID = context.messageID
            self.toolCallID = context.toolCallID
            self.prompt = context.prompt
            self.isCompleted = context.state == .completed
            self.updatedAtEpochMs = Int64((context.updatedAt.timeIntervalSince1970 * 1_000).rounded())
        }

        var context: ChatImageGenerationResumeContext {
            ChatImageGenerationResumeContext(
                id: id,
                conversationID: conversationID,
                messageID: messageID,
                toolCallID: toolCallID,
                prompt: prompt,
                state: isCompleted ? .completed : .running,
                updatedAt: Date(timeIntervalSince1970: TimeInterval(updatedAtEpochMs) / 1_000)
            )
        }
    }

    var latest: Entry? = nil
    var scannedVersions: [String: Int64] = [:]
}

extension IOSConversationStore {
    /// Serialize with variant and snapshot writes. KMP mutates only the card and the
    /// final node inside its SQLite transaction. Publish that delta after commit.
    func projectDelivery(_ receipt: IOSCollabDelivery, key: String, text: String, label: String,
                         images: [String], files: [CrossDeviceCardAttachment], status: CrossDeviceCard.Status,
                         model: ChatViewModel, verifiedDevice: String, source: String,
                         conversation: String, realm: String) async throws -> IOSCollabProjection {
        guard let id = KotlinUuid.companion.parseOrNull(uuidString: conversation),
              receipt.committed, receipt.deliveryMode != "summary" || receipt.messageKind == "final",
              !model.isBusyForChatSync(id), !isMessageMutationInProgress(for: id),
              messageSnapshotWriteCounts[sequenceKey(for: id), default: 0] == 0,
              beginBranchMutation(for: id) else { throw MacGatewayError.invalidResponse }
        defer { finishBranchMutation(for: id) }
        let epoch = importEpoch
        guard beginConversationWrite(expectedImportEpoch: epoch, allowDuringImport: false) else { throw CancellationError() }
        defer { finishConversationWrite() }

        let mapped = try await projection(receipt)
        let prior = currentConversation?.id == id ? currentConversation : try await storage.loadHotWindow(
            id: id, minTail: Self.defaultHotWindowMinTail, hardCap: Self.defaultHotWindowHardCap)?.conversation
        let keys = Set([key, UnifiedDelegationResultKey.legacyKey(for: key)].compactMap { $0 })
        let existing = prior?.currentMessages.last { message in
            ChatCrossDeviceAttributionMetadata.dedupeKey(for: message).map(keys.contains) == true
        }
        var card = prior?.currentMessages.last { message in
            ChatCrossDeviceCardMetadata.card(for: message).map { keys.contains($0.cardId) } == true
        }
        if card == nil, let anchor = receipt.origin.anchorMessageId,
           let original = try await storage.fetchNodesByMessageId(id: id, messageIds: [anchor]).first?.second?.currentMessage,
           let info = ChatCrossDeviceCardMetadata.card(for: original), keys.contains(info.cardId) {
            card = original
        }
        var row = receipt
        let silent = row.deliveryMode == "silent"
        let stable = IOSChatSync.stableID("delivery:\(realm):\(row.deliveryId ?? "")")
        let visible = mapped?.visibleMessageId.flatMap { KotlinUuid.companion.parseOrNull(uuidString: $0) }
            ?? (row.resultVersion == 1 ? existing?.id : nil) ?? stable
        row.visibleMessageId = silent ? nil : visible.toHexDashString()
        row.cardMessageId = card?.id.toHexDashString()
        var replacement: UIMessage?
        if let card, var info = ChatCrossDeviceCardMetadata.card(for: card) {
            info.status = status
            info.payload.terminalPhase = row.phase
            // The body belongs only to the attributed answer.
            info.payload.summary = nil
            info.payload.detailText = nil
            replacement = ChatCrossDeviceCardMetadata.makeMessage(for: info, id: card.id)
        }
        let documents = files.compactMap { file -> UIMessagePart.Document? in
            guard let path = file.localPath else { return nil }
            return UIMessagePart.Document(url: URL(fileURLWithPath: path).absoluteString,
                fileName: file.name, mime: file.mimeType, metadata: nil)
        }
        guard silent || (!text.isEmpty || !images.isEmpty || !documents.isEmpty),
              documents.count == files.count, acceptsImportEpoch(epoch) else { throw MacGatewayError.invalidResponse }
        let final = silent ? nil : ChatCrossDeviceAttributionMetadata.makeMessage(
            dedupeKey: key, text: text, sourceLabel: label,
            images: images.map { UIMessagePart.Image(url: $0, metadata: nil) }, documents: documents, id: visible)
        func node(_ message: UIMessage) -> MessageNode {
            MessageNode(id: message.id, messages: [message], selectIndex: 0, isFavorite: false)
        }
        let json = try await storage.projectCollabDelivery(json: row.json(), verifiedRealm: realm,
            verifiedSource: source, localDevice: verifiedDevice, verifiedConversation: conversation,
            finalNode: final.map(node), cardNode: replacement.map(node))
        let result = try JSONDecoder().decode(IOSCollabProjection.self, from: Data(json.utf8))
        guard result.inserted == true || result.cardUpdated == true else { return result }
        advanceWriteSequence(for: id)
        guard acceptsImportEpoch(epoch), !isDeletedConversation(id) else { throw CancellationError() }
        if result.inserted == true {
            storage.recordCollabActivity(name: "delivery_commit")
            totalNodeCountByConversation[sequenceKey(for: id), default: 0] += 1
        }
        let ids = [row.visibleMessageId, row.cardMessageId].compactMap { $0 }
        let nodes = try await storage.fetchNodesByMessageId(id: id, messageIds: ids).compactMap(\.second)
        guard acceptsImportEpoch(epoch), !isDeletedConversation(id) else { throw CancellationError() }
        func merge(_ messages: [UIMessage]) -> [UIMessage] {
            var merged = messages
            for node in nodes {
                let message = node.currentMessage
                if let index = merged.firstIndex(where: { $0.id == message.id }) {
                    merged[index] = message
                } else if message.id == visible, result.inserted == true { merged.append(message) }
            }
            return merged
        }
        if let snapshot = currentConversation?.id == id ? currentConversation : prior {
            var updated = snapshot.messageNodes.map { old in nodes.first { $0.currentMessage.id == old.currentMessage.id } ?? old }
            if result.inserted == true, !updated.contains(where: { $0.currentMessage.id == visible }),
               let appended = nodes.first(where: { $0.currentMessage.id == visible }) { updated.append(appended) }
            let persisted = conversationWithNodes(snapshot, nodes: updated)
            if currentConversation?.id == id { setCurrent(persisted) }
            if let owner = model.runRegistry.run(for: id)?.state {
                owner.messages = merge(owner.messages)
                if model.currentConversationId == id { model.bumpMessageRevision(reason: .assistantStreamClosed) }
            }
            await upsertSummaryOrRefresh(for: persisted)
        }
        return result
    }
}
