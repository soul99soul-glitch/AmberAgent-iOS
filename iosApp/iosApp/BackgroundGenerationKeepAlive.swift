import BackgroundTasks
import Foundation
import UIKit

/// 流式生成期间的后台执行权，全 App 唯一所有者。
///
/// 与「后台重跑」是两回事：这里不搬运任何生成状态、不重新调模型，只负责在
/// 任务期间保住进程的后台执行权，让正在跑的那条流自己跑完。调用方只需在
/// 开始时 `begin`、终态时 `end`。覆盖面：
/// - 聊天 / 生图（`ChatKernelRunHost`）
/// - 聊天专用后台交接（`IOSChatBackgroundGenerationCoordinator`）
/// - 小说正文、Quick Start、剧情同步、连续性检查、代笔
/// - 模型议会讨论与材料解析
/// - 深度阅读整条 pipeline
/// - MiniApp AI
///
/// 默认先拿 UIKit 短窗，再叠加长执行腿：
/// - `beginBackgroundTask`：调用即生效，覆盖「提交」到「系统真正调度」之间的
///   空窗。没有它，App 可能在 BG 任务启动前就被挂起。上限约 30 秒。
/// - `BGContinuedProcessingTask`：只要调用方允许就提交，不因音频/定位腿让位。
///   2026-10-02 真机：音频会被其他 App 打断，定位腿撑不住进程；只靠它们时
///   进程挂起，生图 SSE 回前台报 -1005。系统任务是唯一不会被抢走的长腿。
/// - 音频偏好开启时，再叠加极轻音频循环。前台 mix，后台独占，生成结束立刻停；
///   系统任务被系统收走时，音频若还在就接着撑，不掐断这一轮。
///
/// 系统任务提交失败时，UIKit 短窗仍覆盖有限收尾；已排队但还没 adopt 时，
/// request 仍留给系统接管。调用方也可显式关闭系统任务，只保留短窗和音频语义。
/// Minimal seam over `BGContinuedProcessingTask` so unit tests can verify
/// adoption, progress/title writes, and expiration without instantiating
/// the system-owned ObjC class.
protocol BackgroundContinuedProcessingTasking: AnyObject {
    var progress: Progress { get }
    var expirationHandler: (() -> Void)? { get set }
    func updateTitle(_ title: String, subtitle: String)
    func setTaskCompleted(success: Bool)
}

extension BGContinuedProcessingTask: BackgroundContinuedProcessingTasking {}

@MainActor
final class BackgroundGenerationKeepAlive {
    enum ExecutionAssertion: Equatable {
        case none
        case uiOnly
        case submitted
        case adopted
        /// UIKit 短窗已还，系统任务也没接管，进程只靠音频后台模式撑着。
        case audio
        case location
    }

    typealias BeginBackgroundTask = (String, @escaping @MainActor @Sendable () -> Void) -> UIBackgroundTaskIdentifier
    typealias EndBackgroundTask = (UIBackgroundTaskIdentifier) -> Void
    typealias SubmitTaskRequest = (BGContinuedProcessingTaskRequest) throws -> Void
    typealias CancelTaskRequest = (String) -> Void
    typealias RegisterLaunchHandler = (String, @escaping (BGTask) -> Void) -> Bool

    static let shared = BackgroundGenerationKeepAlive()

    /// 一次生成占用的执行权。相关句柄都挂在这里，终态时一起释放。
    private struct Lease {
        var uiTaskId: UIBackgroundTaskIdentifier
        var systemTask: (any BackgroundContinuedProcessingTasking)?
        var systemTaskCompletion: SystemTaskCompletion
        var title: String
        var subtitle: String
        /// Title/subtitle last sent to the currently adopted `systemTask`.
        /// Cleared on task detachment or new adoption so every adopted task
        /// receives its initial `updateTitle` once.
        var lastSystemTaskTitle: String? = nil
        var lastSystemTaskSubtitle: String? = nil
        /// Whether a system continued-processing fallback is allowed.
        var submitSystemTask: Bool
        /// True after a system request was handed to BGTaskScheduler. This is diagnostic
        /// state only; execution is protected only after `systemTask` is adopted.
        var didSubmitSystemTask: Bool
        var systemSubmissionFailed = false
        var progressTotalUnitCount: Int64?
        var progressCompletedUnitCount: Int64
        /// BG handler 挂起在这里等 `end`；nil 表示系统还没调度到这一轮。
        var waiter: CheckedContinuation<Void, Never>?
        /// request 未成功提交时，UIKit 短窗到期通知上层收口。
        var onExpire: (() -> Void)?
        /// 系统 continued-processing 活动被用户取消或被系统终止时通知上层。
        var onSystemTaskExpiration: (() -> Void)?
        /// UIKit 短窗已到期，租约只剩音频腿。
        var heldByAudio: Bool
        /// 是否允许拉起静默音频/位置伴随保活腿（仅本地非远端恢复长任务及手机操控心跳）。
        var audioLegEligible: Bool
        /// 最近一次调用方报告真实工作（`updateProgress`/`advanceProgress`）的时间。
        var lastWorkAt: Date
        /// 是否打开了存活心跳；`transfer` 失败恢复租约时一并恢复。
        var livenessHeartbeat = false
        /// 心跳因空闲超限暂停中（只用于日志去重）。
        var livenessHeartbeatIdle = false
    }

    /// `expirationHandler` 与业务终态可能紧邻到达；系统 task 只允许报一次完成。
    private final class SystemTaskCompletion: @unchecked Sendable {
        private let lock = NSLock()
        private var didComplete = false

        func complete(_ task: any BackgroundContinuedProcessingTasking, success: Bool) {
            lock.lock()
            guard !didComplete else {
                lock.unlock()
                return
            }
            didComplete = true
            lock.unlock()
            task.setTaskCompleted(success: success)
        }
    }

    private var leases: [String: Lease] = [:]
    /// 系统只认 task identifier，回调里要靠它反查是哪一轮租约。
    private var leaseIdsByIdentifier: [String: String] = [:]
    /// Continued Processing 每轮使用具体 identifier 注册；同一 run 在本进程内
    /// 重投时复用既有 handler，避免系统判定为重复注册并终止 App。
    private var registeredIdentifiers: Set<String> = []
    /// One deferred resubmit per lease after a transient submit refusal (e.g. Code=1).
    private var systemSubmitRetryScheduled: Set<String> = []
    private nonisolated(unsafe) var systemSubmitRetryTasks: [String: Task<Void, Never>] = [:]
    private var didInstallForegroundObserver = false
    private nonisolated(unsafe) var notificationObservers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var idleReleaseTask: Task<Void, Never>?
    private nonisolated(unsafe) var livenessHeartbeatTasks: [String: Task<Void, Never>] = [:]

    deinit {
        for observer in notificationObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        idleReleaseTask?.cancel()
        for task in systemSubmitRetryTasks.values { task.cancel() }
        for task in livenessHeartbeatTasks.values { task.cancel() }
    }

    private let beginBackgroundTask: BeginBackgroundTask
    private let endBackgroundTask: EndBackgroundTask
    private let submitTaskRequest: SubmitTaskRequest
    private let cancelTaskRequest: CancelTaskRequest
    private let registerLaunchHandler: RegisterLaunchHandler
    /// Delay before a single resubmit after BGTaskScheduler refuses the first submit.
    private let systemSubmitRetryDelayNanoseconds: UInt64
    /// Continued-processing requests may only originate while the App is foregrounded.
    private let isApplicationForeground: () -> Bool
    private let audioKeepAlive: BackgroundAudioKeepAliveControlling
    private let locationKeepAlive: BackgroundLocationKeepAliveControlling
    private let isAudioKeepAliveEnabled: () -> Bool
    private let idleReleaseGraceNanoseconds: UInt64
    private let now: () -> Date
    private let livenessHeartbeatIntervalNanoseconds: UInt64
    /// 心跳只替仍在报告真实工作的租约撑过两次报告之间的空档；超过这段时间
    /// 没有真实进展就停跳，让系统按 stalled 收走，不替卡死的任务续命。
    private let livenessHeartbeatMaxIdle: TimeInterval

    init(
        beginBackgroundTask: @escaping BeginBackgroundTask = { name, expiration in
            UIApplication.shared.beginBackgroundTask(withName: name, expirationHandler: expiration)
        },
        endBackgroundTask: @escaping EndBackgroundTask = { identifier in
            UIApplication.shared.endBackgroundTask(identifier)
        },
        submitTaskRequest: @escaping SubmitTaskRequest = { request in
            try BGTaskScheduler.shared.submit(request)
        },
        cancelTaskRequest: @escaping CancelTaskRequest = { identifier in
            BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
        },
        registerLaunchHandler: @escaping RegisterLaunchHandler = { identifier, handler in
            BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: nil, launchHandler: handler)
        },
        systemSubmitRetryDelayNanoseconds: UInt64 = 1_500_000_000,
        isApplicationForeground: @escaping () -> Bool = {
            UIApplication.shared.applicationState != .background
        },
        audioKeepAlive: BackgroundAudioKeepAliveControlling = BackgroundAudioKeepAlive.shared,
        locationKeepAlive: BackgroundLocationKeepAliveControlling = BackgroundLocationKeepAlive.shared,
        isAudioKeepAliveEnabled: @escaping () -> Bool = {
            BackgroundGenerationKeepAlive.isAudioKeepAlivePreferenceEnabled()
        },
        idleReleaseGraceNanoseconds: UInt64 = 3_000_000_000,
        now: @escaping () -> Date = Date.init,
        livenessHeartbeatIntervalNanoseconds: UInt64 = 10_000_000_000,
        livenessHeartbeatMaxIdle: TimeInterval = 180
    ) {
        self.beginBackgroundTask = beginBackgroundTask
        self.endBackgroundTask = endBackgroundTask
        self.submitTaskRequest = submitTaskRequest
        self.cancelTaskRequest = cancelTaskRequest
        self.registerLaunchHandler = registerLaunchHandler
        self.systemSubmitRetryDelayNanoseconds = systemSubmitRetryDelayNanoseconds
        self.isApplicationForeground = isApplicationForeground
        self.audioKeepAlive = audioKeepAlive
        self.locationKeepAlive = locationKeepAlive
        self.isAudioKeepAliveEnabled = isAudioKeepAliveEnabled
        self.idleReleaseGraceNanoseconds = idleReleaseGraceNanoseconds
        self.now = now
        self.livenessHeartbeatIntervalNanoseconds = livenessHeartbeatIntervalNanoseconds
        self.livenessHeartbeatMaxIdle = livenessHeartbeatMaxIdle
    }

    /// 近静音音频不是稳定版后台执行策略：缺省关闭，且只有声明了 audio
    /// background mode 的内部构建才允许显式开启。App Store 构建只走 UIKit
    /// 短窗和 BGContinuedProcessingTask。
    static func isAudioKeepAlivePreferenceEnabled(
        defaults: UserDefaults = .standard,
        backgroundModes: [String] = Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? [],
        experimentalBuild: Bool = defaultAudioKeepAliveEnabled
    ) -> Bool {
        guard experimentalBuild, backgroundModes.contains("audio") else { return false }
        if let stored = defaults.object(forKey: IOSExecutionPreferenceKeys.audioKeepAlive) as? Bool {
            return stored
        }
        return true
    }

    private static var defaultAudioKeepAliveEnabled: Bool {
#if ENABLE_EXPERIMENTAL_TERMINAL_RUNTIMES
        true
#else
        false
#endif
    }

    private var bundleIdentifier: String { Bundle.main.bundleIdentifier ?? "app.amber.ios" }

    private var identifierPrefix: String { "\(bundleIdentifier).keepalive." }

    /// 必须落在 Info.plist 的 BGTaskSchedulerPermittedIdentifiers 通配范围内。
    /// 只放行 ASCII 字母数字和连字符——非 ASCII 是否被 BGTaskScheduler 接受没有
    /// 明确契约，一路放过去等于把系统 key 的合法性赌在未文档化的行为上。
    func identifier(for leaseId: String) -> String {
        identifierPrefix + leaseId.map { character in
            character.isASCII && (character.isLetter || character.isNumber)
                ? character
                : "-"
        }.reduce(into: "") { $0.append($1) }
    }

    var activeLeaseIds: Set<String> { Set(leases.keys) }

    /// 是否至少存在一条持有真实有效执行断言的租约（已接管的系统任务、活跃音频/定位腿，
    /// 或仍存活的 UIKit 短窗）。仅排队未接管的 `.submitted` 或已失效的 `.none` 僵尸租约不计入。
    var hasValidExecutionAssertion: Bool {
        leases.keys.contains { hasValidExecutionAssertion(for: $0) }
    }

    func hasValidExecutionAssertion(for leaseId: String) -> Bool {
        switch executionAssertion(for: leaseId) {
        case .adopted, .audio, .location, .uiOnly:
            return true
        case .submitted:
            // 手机自动化在切换 App 前就排队。交接会撤掉请求，需先看原租约是否仍有执行权。
            guard let lease = leases[leaseId], lease.livenessHeartbeat else { return false }
            return lease.uiTaskId != .invalid
                || (lease.audioLegEligible && (audioKeepAlive.isActive || locationKeepAlive.isActive))
        case .none:
            return false
        }
    }

    /// 这一轮是否还有本层租约记录。这不代表系统已接管执行。
    /// 业务交接决策读 `hasValidExecutionAssertion(for:)`，不能把这个 Bool 当执行权。
    func holdsLease(_ leaseId: String) -> Bool {
        leases[leaseId] != nil
    }

    /// 把 UIKit 短窗、已提交 request 和系统已接管明确分开。
    func executionAssertion(for leaseId: String) -> ExecutionAssertion {
        guard let lease = leases[leaseId] else { return .none }
        if lease.systemTask != nil { return .adopted }
        if lease.didSubmitSystemTask { return .submitted }
        if lease.uiTaskId != .invalid { return .uiOnly }
        guard lease.heldByAudio else { return .none }
        if audioKeepAlive.isActive { return .audio }
        return locationKeepAlive.isActive ? .location : .none
    }

    /// 供生命周期日志读取：当前有几轮生成占着执行权、其中几轮已被系统接管。
    var snapshotDetail: String {
        let adopted = leases.values.filter { $0.systemTask != nil }.count
        let audio = audioKeepAlive.isActive ? 1 : 0
        return "keepAlive=\(leases.count) adopted=\(adopted) audio=\(audio) location=\(locationKeepAlive.isActive ? 1 : 0)"
    }

    // MARK: - 调用方接口

    /// 生成开始时调用。重复 begin 同一个 id 是幂等的。
    ///
    /// - Parameter onExpire: request 未成功提交、且音频腿也没撑住时，UIKit 短窗
    ///   到期的收口回调。已排队的 request 保留给系统 adopt；音频还在播时短窗到期
    ///   只还 UIKit 腿，不触发。正常跑完也不会触发。
    /// - Parameter onSystemTaskExpiration: 系统进度活动被取消或终止时回调。
    ///   未提供时沿用 `onExpire`，保持既有非 Chat 调用方语义。
    /// - Parameter submitSystemTask: 是否允许提交系统 continued-processing
    ///   task。关闭时仍持有 UIKit 短任务；短窗到期时若音频腿还在则继续跑，
    ///   否则执行 `onExpire`。
    func begin(
        _ leaseId: String,
        title: String,
        subtitle: String,
        onExpire: (() -> Void)? = nil,
        onSystemTaskExpiration: (() -> Void)? = nil,
        submitSystemTask: Bool = true,
        allowsAudioLeg: Bool = false
    ) {
        guard leases[leaseId] == nil else { return }
        installForegroundObserverIfNeeded()

        // 先拿第一条腿。它在 submit 之前就位，才能覆盖住提交到调度的空窗。
        let uiTaskId = beginBackgroundTask("AmberGeneration-\(leaseId)") { [weak self] in
            // 30 秒到了系统还没接管：这条腿必须还回去，否则会被强杀。
            self?.handleUITaskExpiration(leaseId)
        }
        leases[leaseId] = Lease(
            uiTaskId: uiTaskId,
            systemTask: nil,
            systemTaskCompletion: SystemTaskCompletion(),
            title: title,
            subtitle: subtitle,
            submitSystemTask: submitSystemTask,
            didSubmitSystemTask: false,
            progressTotalUnitCount: nil,
            progressCompletedUnitCount: 0,
            waiter: nil,
            onExpire: onExpire,
            onSystemTaskExpiration: onSystemTaskExpiration,
            heldByAudio: false,
            audioLegEligible: allowsAudioLeg,
            lastWorkAt: now()
        )

        syncAudioKeepAlive()
        if submitSystemTask {
            submitContinuedTask(leaseId, title: title, subtitle: subtitle)
        }
        IOSBackgroundLifecycleLog.record("keepAliveBegin(\(leaseId))", detail: snapshotDetail)
    }

    /// A detached response can become a local tool loop under the same run.
    /// Keep its existing UIKit window and any already adopted system task.
    func rebindForLocalExecution(_ leaseId: String, allowsAudioLeg: Bool, onExpire: @escaping () -> Void) {
        guard var lease = leases[leaseId] else { return }
        lease.onExpire = onExpire
        lease.audioLegEligible = allowsAudioLeg
        leases[leaseId] = lease
        syncAudioKeepAlive()
    }

    /// 生成走到任意终态时调用（完成 / 失败 / 取消都要）。幂等。
    func end(_ leaseId: String) {
        guard let lease = removeLease(leaseId) else { return }

        if lease.uiTaskId != .invalid {
            endBackgroundTask(lease.uiTaskId)
        }
        // 放行挂起的 handler。resume 只是把它排进队列，不会在这里同步跑起来，
        // 所以和下面报完成的先后其实不影响正确性——保持这个顺序只是读起来顺。
        lease.waiter?.resume()
        if let systemTask = lease.systemTask {
            lease.systemTaskCompletion.complete(systemTask, success: true)
        }
        syncAudioKeepAlive()
        IOSBackgroundLifecycleLog.record("keepAliveEnd(\(leaseId))", detail: snapshotDetail)
    }

    /// Drop system continued-processing (pending retry, queued request, or adopted
    /// task) while keeping the UIKit short window for durable persist.
    ///
    /// Used when business cancel ends the run asynchronously: without this, a
    /// deferred submit retry can re-post a progress card after the run is already dead.
    /// Durable callers preserve an adopted task until `end`, after their
    /// terminal write; pending requests and retries are still cancelled now.
    func abandonSystemAssertion(_ leaseId: String, preservingAdoptedTask: Bool = false) {
        guard var lease = leases[leaseId] else { return }
        cancelSystemSubmitRetry(for: leaseId)
        let taskIdentifier = identifier(for: leaseId)
        leaseIdsByIdentifier.removeValue(forKey: taskIdentifier)
        cancelTaskRequest(taskIdentifier)
        if !preservingAdoptedTask, let systemTask = lease.systemTask {
            lease.systemTaskCompletion.complete(systemTask, success: true)
            lease.systemTask = nil
            lease.lastSystemTaskTitle = nil
            lease.lastSystemTaskSubtitle = nil
            lease.waiter?.resume()
            lease.waiter = nil
        }
        lease.didSubmitSystemTask = false
        lease.submitSystemTask = false
        leases[leaseId] = lease
        IOSBackgroundLifecycleLog.record(
            "keepAliveAbandonSystem(\(leaseId))",
            detail: snapshotDetail
        )
    }

    /// 设置开关变化后立刻对齐音频腿：关掉就停，开着且还有租约就拉起来。
    /// 若关掉时某些租约只靠音频撑着，按短窗到期同样通知上层收口。
    func refreshAudioKeepAlive() {
        if !isAudioKeepAliveEnabled() {
            idleReleaseTask?.cancel()
            idleReleaseTask = nil
            audioKeepAlive.stop()
        }
        syncAudioKeepAlive()
        if !isAudioKeepAliveEnabled() { expireAudioOnlyLeases() }
    }

    /// 首 token 后允许升级系统 continued-processing 进度卡。
    ///
    /// 小说在「等待模型」阶段若提前挂系统卡，用户/系统关掉进度卡会立刻
    /// `onSystemTaskExpiration` → 空正文硬中断（「生成在输出内容前已中断」）。
    /// 准备阶段只靠 UIKit 短窗；有可见输出后再升级。
    func promoteSystemTaskIfNeeded(
        _ leaseId: String,
        title: String? = nil,
        subtitle: String? = nil
    ) {
        guard var lease = leases[leaseId],
              !lease.didSubmitSystemTask,
              lease.systemTask == nil else { return }
        if let title { lease.title = title }
        if let subtitle { lease.subtitle = subtitle }
        lease.submitSystemTask = true
        leases[leaseId] = lease
        submitContinuedTask(leaseId, title: lease.title, subtitle: lease.subtitle)
        IOSBackgroundLifecycleLog.record("keepAlivePromoteSystem(\(leaseId))", detail: snapshotDetail)
    }

    /// 更新这一轮系统继续处理任务的真实阶段进度。
    ///
    /// 进度可能在系统真正接管前就产生，所以先保存在租约里；接管时再一次性
    /// 写入 `BGContinuedProcessingTask.progress`。已报告的进度只会前进，不用
    /// 时间估算去伪造一个百分比。
    func updateProgress(
        _ leaseId: String,
        completed: Int64,
        total: Int64? = nil,
        subtitle: String? = nil
    ) {
        leases[leaseId]?.lastWorkAt = now()
        applyProgress(leaseId, completed: completed, total: total, subtitle: subtitle)
    }

    private func applyProgress(
        _ leaseId: String,
        completed: Int64,
        total: Int64?,
        subtitle: String?
    ) {
        guard var lease = leases[leaseId] else { return }
        if let total {
            // Foundation Progress 用负数 total 表示无法预知总量。长流和多阶段
            // pipeline 只报告真实事件数，不编一个时间百分比。
            lease.progressTotalUnitCount = total < 0 ? -1 : max(1, total)
            if total >= 0 {
                lease.progressCompletedUnitCount = min(
                    lease.progressCompletedUnitCount,
                    lease.progressTotalUnitCount ?? 1
                )
            }
        }
        if let subtitle {
            lease.subtitle = subtitle
        }
        let boundedCompleted: Int64
        if let total = lease.progressTotalUnitCount, total >= 0 {
            boundedCompleted = min(max(0, completed), total)
        } else {
            boundedCompleted = max(0, completed)
        }
        lease.progressCompletedUnitCount = max(
            lease.progressCompletedUnitCount,
            boundedCompleted
        )
        if let total = lease.progressTotalUnitCount, total >= 0 {
            lease.progressCompletedUnitCount = min(
                lease.progressCompletedUnitCount,
                total
            )
        }
        if let systemTask = lease.systemTask {
            if let total = Self.systemTotal(for: lease) {
                systemTask.progress.totalUnitCount = total
            }
            systemTask.progress.completedUnitCount = lease.progressCompletedUnitCount
            if lease.lastSystemTaskTitle != lease.title || lease.lastSystemTaskSubtitle != lease.subtitle {
                systemTask.updateTitle(lease.title, subtitle: lease.subtitle)
                lease.lastSystemTaskTitle = lease.title
                lease.lastSystemTaskSubtitle = lease.subtitle
            }
        }
        leases[leaseId] = lease
    }

    /// 为总量不可预知的长任务记录一个真实工作增量。调用方只在收到模型 chunk、
    /// 落下 durable 分段或跨过业务阶段时调用；这里不生成定时心跳。
    func advanceProgress(
        _ leaseId: String,
        by units: Int64 = 1,
        subtitle: String? = nil
    ) {
        guard let lease = leases[leaseId], units >= 0 else { return }
        updateProgress(
            leaseId,
            completed: lease.progressCompletedUnitCount + units,
            subtitle: subtitle
        )
    }

    /// 为总量不可预知、两次真实报告之间可能隔很久的租约（手机自动化：截图、
    /// 动作、模型思考都可能单步超过 30 秒）打开存活心跳。
    ///
    /// 系统约 30 秒收不到 progress 更新就把 continued-processing task 判为
    /// stalled 并收走（Apple DTS，developer forums 805554）；进度在前台就已停滞
    /// 时，一进后台会被立刻收走。心跳每个间隔推进一个单位，但只在
    /// `livenessHeartbeatMaxIdle` 内仍有真实报告时才推进；空闲超限只暂停推进，
    /// 有新的真实报告就恢复。租约结束时自动停。幂等。
    func enableLivenessHeartbeat(_ leaseId: String) {
        guard leases[leaseId] != nil else { return }
        leases[leaseId]?.livenessHeartbeat = true
        if leases[leaseId]?.audioLegEligible == false {
            leases[leaseId]?.audioLegEligible = true
            syncAudioKeepAlive()
        }
        guard livenessHeartbeatTasks[leaseId] == nil else { return }
        let interval = livenessHeartbeatIntervalNanoseconds
        livenessHeartbeatTasks[leaseId] = Task { @MainActor [weak self] in
            while true {
                do { try await Task.sleep(nanoseconds: interval) } catch { return }
                // 同 id 结束后又重新 begin 时，旧任务已被取消，不能去推进新租约。
                guard !Task.isCancelled, let self, self.livenessHeartbeatTick(leaseId) else { return }
            }
        }
    }

    /// 写给系统任务的总量。心跳租约的总量不可预知时改报「已完成 + 100」：真机上（2026-10-16，
    /// Experimental 版）indeterminate 进度每 10 秒推进一格，系统仍在进后台 16 秒时把任务判为
    /// stalled 收走，说明 totalUnitCount = -1 时 completedUnitCount 的变化不被当作进度。
    /// 确定总量下 fractionCompleted 随每拍真实变化。其他租约保持原样。
    static func systemTotal(total: Int64?, completed: Int64, heartbeat: Bool) -> Int64? {
        guard let total else { return nil }
        guard total < 0, heartbeat else { return total }
        return completed + 100
    }

    private static func systemTotal(for lease: Lease) -> Int64? {
        systemTotal(total: lease.progressTotalUnitCount, completed: lease.progressCompletedUnitCount,
                    heartbeat: lease.livenessHeartbeat)
    }

    /// 这一轮是否有在跑的存活心跳任务。
    func hasLivenessHeartbeat(_ leaseId: String) -> Bool {
        livenessHeartbeatTasks[leaseId] != nil
    }

    /// 这一轮已报告给系统（或等接管时写入）的完成单位数；无租约时为 nil。
    func reportedProgress(for leaseId: String) -> Int64? {
        leases[leaseId]?.progressCompletedUnitCount
    }

    /// 心跳的一拍。返回 false 表示租约已结束、心跳应停止。
    @discardableResult
    func livenessHeartbeatTick(_ leaseId: String) -> Bool {
        guard let lease = leases[leaseId] else { return false }
        guard now().timeIntervalSince(lease.lastWorkAt) <= livenessHeartbeatMaxIdle else {
            if !lease.livenessHeartbeatIdle {
                leases[leaseId]?.livenessHeartbeatIdle = true
                IOSBackgroundLifecycleLog.record("keepAliveHeartbeatIdle(\(leaseId))", detail: snapshotDetail)
            }
            return true
        }
        leases[leaseId]?.livenessHeartbeatIdle = false
        applyProgress(
            leaseId,
            completed: lease.progressCompletedUnitCount + 1,
            total: nil,
            subtitle: nil
        )
        return true
    }

    /// 将前台流的通用租约显式交给专用后台协调器。
    ///
    /// 专用 request 提交前先结束旧租约，避免同一 run 同时挂着 `.keepalive.*`
    /// 与 `.chat.*` 两张系统卡。音频腿不能一起停：`start()` 里还有 persist /
    /// submit，这段空窗若已经在后台，没有 UIKit、没有音频、系统卡也还没交出去，
    /// 进程会被立刻挂起。所以这里先挂一条 `submitSystemTask: false` 的桥接租约
    /// 把音频撑过交接；`start()` 成功后再拆桥。专用提交失败时按原参数恢复旧租约。
    @discardableResult
    func transfer(_ leaseId: String, to start: () -> Bool) -> Bool {
        guard let previousLease = leases[leaseId] else {
            return start()
        }

        let bridgeLeaseId = handoffBridgeLeaseId(for: leaseId)
        begin(
            bridgeLeaseId,
            title: previousLease.title,
            subtitle: previousLease.subtitle,
            submitSystemTask: false,
            allowsAudioLeg: previousLease.audioLegEligible
        )
        end(leaseId)
        let didStart = start()
        if didStart {
            end(bridgeLeaseId)
            return true
        }

        begin(
            leaseId,
            title: previousLease.title,
            subtitle: previousLease.subtitle,
            onExpire: previousLease.onExpire,
            onSystemTaskExpiration: previousLease.onSystemTaskExpiration,
            submitSystemTask: previousLease.submitSystemTask,
            allowsAudioLeg: previousLease.audioLegEligible
        )
        if previousLease.progressTotalUnitCount != nil || previousLease.progressCompletedUnitCount > 0 {
            updateProgress(
                leaseId,
                completed: previousLease.progressCompletedUnitCount,
                total: previousLease.progressTotalUnitCount,
                subtitle: previousLease.subtitle
            )
        }
        if previousLease.livenessHeartbeat { enableLivenessHeartbeat(leaseId) }
        end(bridgeLeaseId)
        return false
    }

    func handoffBridgeLeaseId(for leaseId: String) -> String {
        "\(leaseId).handoff-bridge"
    }

    // MARK: - 内部

    /// A durable caller registers its persisted leases at launch. A live lease
    /// adopts the assertion without restarting work; after process loss the
    /// caller restores its own payload and tool ledger before running again.
    @discardableResult
    func registerRestorationHandler(
        for leaseId: String,
        restore: @escaping @MainActor (BGContinuedProcessingTask) -> Void
    ) -> Bool {
        let taskIdentifier = identifier(for: leaseId)
        guard !registeredIdentifiers.contains(taskIdentifier) else { return true }
        let registered = registerLaunchHandler(taskIdentifier) { [weak self] task in
            guard let task = task as? BGContinuedProcessingTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                guard let self else { task.setTaskCompleted(success: false); return }
                if let lease = self.leases[leaseId] {
                    guard lease.submitSystemTask else {
                        task.setTaskCompleted(success: false)
                        return
                    }
                    await self.adopt(task, leaseId: leaseId)
                } else {
                    restore(task)
                }
            }
        }
        if registered { registeredIdentifiers.insert(taskIdentifier) }
        return registered
    }

    private func submitContinuedTask(_ leaseId: String, title: String, subtitle: String) {
        guard isApplicationForeground() else {
            // The scheduler cannot accept a new request in the background.
            markSubmissionUnavailable(leaseId)
            IOSBackgroundLifecycleLog.record(
                "keepAliveSubmitSkippedBackground(\(leaseId))",
                detail: snapshotDetail
            )
            return
        }
        let taskIdentifier = identifier(for: leaseId)
        leaseIdsByIdentifier[taskIdentifier] = leaseId

        if !registeredIdentifiers.contains(taskIdentifier) {
            let registered = registerLaunchHandler(taskIdentifier) { [weak self] task in
                guard let task = task as? BGContinuedProcessingTask else {
                    task.setTaskCompleted(success: false)
                    return
                }
                Task { @MainActor in
                    guard let self,
                          let leaseId = self.leaseIdsByIdentifier[task.identifier] else {
                        // 没人认领：这一轮早结束了，直接收口，别留孤儿任务。
                        task.setTaskCompleted(success: true)
                        return
                    }
                    await self.adopt(task, leaseId: leaseId)
                }
            }
            guard registered else {
                // 未注册的 request 在真机会触发 Objective-C assertion；不能交给
                // Swift do/catch。短窗口已经在 begin 中拿到，保留它即可。
                markSubmissionUnavailable(leaseId)
                NSLog("[AmberKeepAlive] registration refused for \(taskIdentifier)")
                return
            }
            registeredIdentifiers.insert(taskIdentifier)
        }

        let request = BGContinuedProcessingTaskRequest(
            identifier: taskIdentifier,
            title: title,
            subtitle: subtitle
        )
        // 这是用户在前台明确启动的长任务。系统暂时没有资源时继续排队，
        // 不能把“尚未接管”当成业务失败。
        request.strategy = .queue

        do {
            try submitTaskRequest(request)
            leases[leaseId]?.didSubmitSystemTask = true
            leases[leaseId]?.systemSubmissionFailed = false
            cancelSystemSubmitRetry(for: leaseId)
            IOSBackgroundLifecycleLog.record("keepAliveSubmitted(\(leaseId))", detail: snapshotDetail)
        } catch {
            markSubmissionUnavailable(leaseId)
            NSLog("[AmberKeepAlive] submit failed for \(taskIdentifier): \(error)")
            IOSBackgroundLifecycleLog.record("keepAliveSubmitFailed(\(leaseId))", detail: snapshotDetail)
            // One resubmit while the UIKit short window is still alive — Code=1 is
            // often transient under load; a second try can still win multi-minute
            // adoption instead of falling through to a pure 30s lease.
            scheduleSystemSubmitRetryIfNeeded(leaseId: leaseId, title: title, subtitle: subtitle)
        }
    }

    private func scheduleSystemSubmitRetryIfNeeded(
        leaseId: String,
        title: String,
        subtitle: String
    ) {
        guard systemSubmitRetryScheduled.insert(leaseId).inserted else { return }
        systemSubmitRetryTasks[leaseId]?.cancel()
        let delay = systemSubmitRetryDelayNanoseconds
        systemSubmitRetryTasks[leaseId] = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard let self, !Task.isCancelled else { return }
            guard let lease = self.leases[leaseId],
                  lease.systemTask == nil,
                  !lease.didSubmitSystemTask else { return }
            guard self.isApplicationForeground() else {
                self.cancelSystemSubmitRetry(for: leaseId)
                IOSBackgroundLifecycleLog.record(
                    "keepAliveSubmitRetrySkippedBackground(\(leaseId))",
                    detail: self.snapshotDetail
                )
                return
            }
            IOSBackgroundLifecycleLog.record(
                "keepAliveSubmitRetry(\(leaseId))",
                detail: self.snapshotDetail
            )
            self.submitContinuedTask(leaseId, title: title, subtitle: subtitle)
        }
    }

    private func cancelSystemSubmitRetry(for leaseId: String) {
        systemSubmitRetryTasks[leaseId]?.cancel()
        systemSubmitRetryTasks.removeValue(forKey: leaseId)
        systemSubmitRetryScheduled.remove(leaseId)
    }

    /// 系统调度到这一轮：接管执行权，然后挂起等 `end`。
    /// 这里不重跑、不碰生成状态——正在跑的那条流本来就没停。
    func adopt(_ task: BGContinuedProcessingTask, leaseId: String) async {
        await adoptTask(task, leaseId: leaseId)
    }

    func adoptTask(_ task: any BackgroundContinuedProcessingTasking, leaseId: String) async {
        guard leases[leaseId] != nil else {
            // 生成已经结束了，系统才调度过来。直接收口，别留个孤儿任务。
            task.setTaskCompleted(success: true)
            return
        }

        // 系统要求在到期回调里当场报完成，跳一次 actor 再报就晚了，会被判超时。
        // 所以先同步收口，清理再回主 actor 做。
        let systemTaskCompletion = SystemTaskCompletion()
        leases[leaseId]?.systemTaskCompletion = systemTaskCompletion
        nonisolated(unsafe) let expiredTask = task
        task.expirationHandler = { [weak self, systemTaskCompletion] in
            systemTaskCompletion.complete(expiredTask, success: false)
            Task { @MainActor in self?.handleSystemExpiration(leaseId, task: expiredTask) }
        }
        leases[leaseId]?.systemTask = task
        let phone = IOSPhoneControlController.shared
        if self === Self.shared, let run = phone.ownerRunID, IOSPhoneControlController.ownsLease(leaseId, runID: run,
            map: IOSChatBackgroundGenerationCoordinator.shared.taskMap()) {
            phone.requestIslandCollapseIfEligible(runID: run, trigger: "adopted")
        }
        leases[leaseId]?.lastSystemTaskTitle = nil
        leases[leaseId]?.lastSystemTaskSubtitle = nil
        if var lease = leases[leaseId] {
            if let total = Self.systemTotal(for: lease) {
                task.progress.totalUnitCount = total
            }
            task.progress.completedUnitCount = lease.progressCompletedUnitCount
            task.updateTitle(lease.title, subtitle: lease.subtitle)
            lease.lastSystemTaskTitle = lease.title
            lease.lastSystemTaskSubtitle = lease.subtitle
            leases[leaseId] = lease
        }
        // 系统接管了，第一条腿就该还回去，不白占 30 秒配额；同时停掉不再需要的音频保活。
        releaseUITask(leaseId)
        syncAudioKeepAlive()
        IOSBackgroundLifecycleLog.record("keepAliveAdopted(\(leaseId))", detail: snapshotDetail)

        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            guard leases[leaseId] != nil else {
                // 真正挡住「end 抢在挂起之前」的是函数开头那道 guard——从那里到
                // 这里全程同步，租约不可能中途消失。这道只是廉价的自证，别当成
                // 关掉了某个竞态。
                continuation.resume()
                return
            }
            leases[leaseId]?.waiter = continuation
        }
    }

    /// UIKit 短窗到期：已 adopt 或已排队都只还短腿；
    /// 音频腿还在时同样留租约，不再把生成掐死；
    /// request 从未成功提交且音频也没拉起来时才通知上层耐久收口。
    private func handleUITaskExpiration(_ leaseId: String) {
        guard var lease = leases[leaseId] else { return }
        guard lease.systemTask == nil else {
            releaseUITask(leaseId)
            return
        }
        if lease.didSubmitSystemTask {
            releaseUITask(leaseId)
            IOSBackgroundLifecycleLog.record(
                "keepAliveWaitingForAdoption(\(leaseId))",
                detail: snapshotDetail
            )
            return
        }
        if !isApplicationForeground(), lease.audioLegEligible,
           isAudioKeepAliveEnabled(), !audioKeepAlive.isStartingOrActive {
            audioKeepAlive.start()
        }
        // `start()` no longer blocks until the engine is confirmed running, so
        // right after calling it the attempt is typically still in flight.
        // Treat "starting" the same as "active" here: killing the lease now
        // would race a start that is likely to succeed a moment later. If it
        // ultimately fails, BackgroundAudioKeepAlive's definitive-failure
        // notification drives `resubmitSystemTasksAfterForeground()` to submit
        // the system task this lease still owes (see the notification observer
        // below).
        if lease.audioLegEligible, audioKeepAlive.isStartingOrActive || locationKeepAlive.isActive {
            if lease.uiTaskId != .invalid {
                endBackgroundTask(lease.uiTaskId)
                lease.uiTaskId = .invalid
            }
            lease.heldByAudio = true
            leases[leaseId] = lease
            IOSBackgroundLifecycleLog.record(
                "keepAliveHeldByAudio(\(leaseId))",
                detail: snapshotDetail
            )
            return
        }
        removeLease(leaseId)
        if lease.uiTaskId != .invalid {
            endBackgroundTask(lease.uiTaskId)
        }
        lease.waiter?.resume()
        syncAudioKeepAlive()
        IOSBackgroundLifecycleLog.record("keepAliveLapsedBeforeAdoption(\(leaseId))", detail: snapshotDetail)
        // 先摘 lease 再回调：上层此刻查 holdsLease 必须是 false，
        // 否则它的交接逻辑会被自己短路掉，两边都不干活。
        lease.onExpire?()
    }

    /// 系统把长窗口也收走了。执行权到此为止，但生成状态不归这一层管——
    /// 上层各自的中断/恢复逻辑负责收口。
    ///
    /// 只由 `expirationHandler` 调用，`setTaskCompleted` 已经在那里同步报过了。
    private func handleSystemExpiration(_ leaseId: String, task: any BackgroundContinuedProcessingTasking) {
        guard leases[leaseId]?.systemTask === task else { return }
        if var lease = leases[leaseId], lease.audioLegEligible, audioKeepAlive.isActive {
            // 音频腿还在：只摘系统任务，这一轮继续跑。不再重投系统卡——
            // 它刚被用户或系统收走。
            lease.waiter?.resume()
            lease.waiter = nil
            lease.systemTask = nil
            lease.lastSystemTaskTitle = nil
            lease.lastSystemTaskSubtitle = nil
            lease.didSubmitSystemTask = false
            lease.submitSystemTask = false
            lease.heldByAudio = true
            leases[leaseId] = lease
            IOSBackgroundLifecycleLog.record("keepAliveSystemExpiredHeldByAudio(\(leaseId))", detail: snapshotDetail)
            return
        }
        guard let lease = removeLease(leaseId) else { return }
        if lease.uiTaskId != .invalid {
            endBackgroundTask(lease.uiTaskId)
        }
        lease.waiter?.resume()
        syncAudioKeepAlive()
        IOSBackgroundLifecycleLog.record("keepAliveExpired(\(leaseId))", detail: snapshotDetail)
        (lease.onSystemTaskExpiration ?? lease.onExpire)?()
    }

    /// 摘租约必须连 identifier 反查表和已提交的请求一起摘。
    ///
    /// 撤请求是必须的：业务已结束后不能再让系统调度到一张失去 owner 的进度卡。
    /// 已经被调度走的那些 cancel 是 no-op。
    @discardableResult
    private func removeLease(_ leaseId: String) -> Lease? {
        cancelSystemSubmitRetry(for: leaseId)
        livenessHeartbeatTasks.removeValue(forKey: leaseId)?.cancel()
        let taskIdentifier = identifier(for: leaseId)
        leaseIdsByIdentifier.removeValue(forKey: taskIdentifier)
        cancelTaskRequest(taskIdentifier)
        return leases.removeValue(forKey: leaseId)
    }

    /// 只还第一条腿，租约本身留着（系统任务可能还撑着）。
    private func releaseUITask(_ leaseId: String) {
        guard let lease = leases[leaseId], lease.uiTaskId != .invalid else { return }
        endBackgroundTask(lease.uiTaskId)
        leases[leaseId]?.uiTaskId = .invalid
    }

    private var hasEligibleAudioLease: Bool {
        leases.values.contains { $0.audioLegEligible }
    }

    /// 仅当存在允许音频腿、且尚未被系统 `BGContinuedProcessingTask` 接管的租约时才需要后台音频保活。
    private var hasUnadoptedEligibleAudioLease: Bool {
        leases.values.contains { $0.audioLegEligible && $0.systemTask == nil }
    }

    private func syncAudioKeepAlive(enteringForeground: Bool = false) {
        // Start while the app can activate a mixable session. The audio owner
        // handles transitions and yields to foreground speech and media.
        if hasUnadoptedEligibleAudioLease {
            idleReleaseTask?.cancel()
            idleReleaseTask = nil
            locationKeepAlive.setNeeded(true)
            if isAudioKeepAliveEnabled() {
                if !audioKeepAlive.hasPlaybackIntent || !audioKeepAlive.isStartingOrActive { audioKeepAlive.start() }
            } else if audioKeepAlive.hasPlaybackIntent {
                audioKeepAlive.stop()
            }
            markAudioHeldLeases()
            return
        }
        // No idle grace in the foreground or after system adoption.
        if enteringForeground || isApplicationForeground() || hasEligibleAudioLease {
            idleReleaseTask?.cancel()
            idleReleaseTask = nil
            if audioKeepAlive.hasPlaybackIntent {
                audioKeepAlive.stop()
            }
            locationKeepAlive.setNeeded(false)
            return
        }
        guard audioKeepAlive.isActive || locationKeepAlive.isActive else {
            idleReleaseTask?.cancel()
            idleReleaseTask = nil
            if audioKeepAlive.hasPlaybackIntent {
                audioKeepAlive.stop()
            }
            locationKeepAlive.setNeeded(false)
            return
        }
        // A follow-up may become ready just after its parent/last sibling
        // finished. Keep one bounded gap instead of cycling the audio session
        // while already backgrounded. Repeated empty updates do not reset it.
        guard idleReleaseTask == nil else { return }
        let graceNanoseconds = idleReleaseGraceNanoseconds
        idleReleaseTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: graceNanoseconds) } catch { return }
            guard let self, !self.hasUnadoptedEligibleAudioLease else { return }
            self.idleReleaseTask = nil
            self.audioKeepAlive.stop()
            self.locationKeepAlive.setNeeded(false)
            IOSBackgroundLifecycleLog.record("keepAliveIdleGraceEnded")
        }
    }

    private func expireAudioOnlyLeases() {
        guard !locationKeepAlive.isActive else { return }
        let audioOnlyIds = leases.compactMap { leaseId, lease -> String? in
            lease.audioLegEligible && lease.heldByAudio && lease.systemTask == nil && !lease.didSubmitSystemTask
                ? leaseId
                : nil
        }
        for leaseId in audioOnlyIds {
            guard let lease = removeLease(leaseId) else { continue }
            lease.waiter?.resume()
            IOSBackgroundLifecycleLog.record(
                "keepAliveAudioDisabled(\(leaseId))",
                detail: snapshotDetail
            )
            lease.onExpire?()
        }
        syncAudioKeepAlive()
    }

    /// 音频腿起来后，已还掉 UIKit 短窗的租约记为音频持有。系统任务不因此
    /// 撤掉：音频会被其他 App 打断，两条腿并存才不会在后台断档。
    private func markAudioHeldLeases() {
        guard audioKeepAlive.isActive else { return }
        for leaseId in Array(leases.keys)
        where leases[leaseId]?.audioLegEligible == true && leases[leaseId]?.uiTaskId == .invalid {
            leases[leaseId]?.heldByAudio = true
        }
    }

    private func markSubmissionUnavailable(_ leaseId: String) {
        leases[leaseId]?.systemSubmissionFailed = true
        guard !isApplicationForeground() else { return }
        // Do not re-enter an owner while it is still installing its lease.
        Task { @MainActor [weak self] in self?.expireUncoveredFailedSubmissions() }
    }

    func hasUncoveredFailedSubmission(_ id: String) -> Bool {
        guard let lease = leases[id], lease.systemSubmissionFailed,
              !lease.didSubmitSystemTask, lease.systemTask == nil, lease.uiTaskId == .invalid else { return false }
        return !lease.audioLegEligible || (!audioKeepAlive.isStartingOrActive && !locationKeepAlive.isActive)
    }

    /// When UIKit refused the short window as well there will be no expiration
    /// callback. Notify the owner on background entry, after checking all legs.
    func expireUncoveredFailedSubmissions() {
        guard !isApplicationForeground() else { return }
        for id in Array(leases.keys) where hasUncoveredFailedSubmission(id) {
            guard let lease = removeLease(id) else { continue }
            syncAudioKeepAlive()
            lease.onExpire?()
        }
    }

    private func installForegroundObserverIfNeeded() {
        guard !didInstallForegroundObserver else { return }
        didInstallForegroundObserver = true
        for fgName in [UIApplication.willEnterForegroundNotification, UIApplication.didBecomeActiveNotification] {
            let foregroundToken = NotificationCenter.default.addObserver(
                forName: fgName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    if self === BackgroundGenerationKeepAlive.shared {
                        IOSPhoneControlController.shared.resetIslandCycle()
                    }
                    self?.syncAudioKeepAlive(enteringForeground: true)
                    self?.resubmitSystemTasksAfterForeground()
                }
            }
            notificationObservers.append(foregroundToken)
        }
        let bgToken = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncAudioKeepAlive()
                self?.expireUncoveredFailedSubmissions()
                let phone = IOSPhoneControlController.shared
                if self === BackgroundGenerationKeepAlive.shared, let run = phone.ownerRunID {
                    phone.requestIslandCollapseIfEligible(runID: run, trigger: "background")
                }
            }
        }
        notificationObservers.append(bgToken)
        for name in [Notification.Name.amberBackgroundAudioKeepAliveChanged,
                     .amberBackgroundLocationKeepAliveChanged] {
            let token = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    // Audio just became active marks UIKit-released leases as
                    // audio-held; a lease that still owes a system task (e.g. a
                    // foreground submit refused earlier) gets it submitted.
                    self?.markAudioHeldLeases()
                    self?.expireUncoveredFailedSubmissions()
                    self?.resubmitSystemTasksAfterForeground()
                }
            }
            notificationObservers.append(token)
        }
    }

    /// 为仍欠系统任务的租约补交（例如 begin 时已在后台、提交被跳过）。触发方
    /// 在前台变化和音频/位置状态变化通知两处；与音频/位置腿是否在跑无关，
    /// 系统任务与它们并存。不必按 `heldByAudio` 区分，因为一个仍在 UIKit 短窗
    /// 内、从未被 `handleUITaskExpiration` 标记过的租约同样可能欠着系统任务。
    /// `submitContinuedTask` 内部的 `isApplicationForeground` 守卫负责真正的
    /// 前台约束。
    ///
    /// 已经挂着一次性重试（`systemSubmitRetryScheduled`）的租约必须排除：那条
    /// 路径自己会在到期时重投，这里再直接调一次 `submitContinuedTask` 会绕过
    /// 它的去重（`scheduleSystemSubmitRetryIfNeeded` 只在集合里没有这个
    /// leaseId 时才会重新排队），造成一次多余、不受管理的提交。
    private func resubmitSystemTasksAfterForeground() {
        let pending = leases.compactMap { leaseId, lease -> (String, String, String)? in
            guard lease.submitSystemTask,
                  lease.systemTask == nil,
                  !lease.didSubmitSystemTask,
                  !systemSubmitRetryScheduled.contains(leaseId) else { return nil }
            return (leaseId, lease.title, lease.subtitle)
        }
        for (leaseId, title, subtitle) in pending {
            submitContinuedTask(leaseId, title: title, subtitle: subtitle)
        }
    }
}
