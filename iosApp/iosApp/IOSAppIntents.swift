import AppIntents
import Foundation
import UniformTypeIdentifiers

// MARK: - App Enums

enum IOSAmberAskTarget: String, AppEnum {
    case current
    case local
    case cloud

    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("发送去向", table: "AppIntents")
    )

    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .current: DisplayRepresentation(title: LocalizedStringResource("跟随当前", table: "AppIntents")),
        .local: DisplayRepresentation(title: LocalizedStringResource("本机", table: "AppIntents")),
        .cloud: DisplayRepresentation(title: LocalizedStringResource("云端", table: "AppIntents")),
    ]

    var shortcutTarget: IOSAmberShortcutTarget {
        switch self {
        case .current: .current
        case .local: .local
        case .cloud: .cloud
        }
    }
}

extension IOSAmberTabDestination: AppEnum {
    static let typeDisplayRepresentation = TypeDisplayRepresentation(
        name: LocalizedStringResource("Amber 页面", table: "AppIntents")
    )

    static let caseDisplayRepresentations: [Self: DisplayRepresentation] = [
        .chat: DisplayRepresentation(
            title: LocalizedStringResource("对话", table: "AppIntents"),
            image: .init(systemName: "bubble.left.and.bubble.right")
        ),
        .tasks: DisplayRepresentation(
            title: LocalizedStringResource("任务", table: "AppIntents"),
            image: .init(systemName: "checklist")
        ),
        .notes: DisplayRepresentation(
            title: LocalizedStringResource("动态", table: "AppIntents"),
            image: .init(systemName: "note.text")
        ),
    ]
}

// MARK: - Foreground Navigation Handoff Base

protocol IOSAmberNavigationIntent: AppIntent {}

extension IOSAmberNavigationIntent {
    @MainActor
    func submitDestination(_ destination: IOSAppDeepLink.Destination, inbox: IOSDeepLinkInbox = .shared) throws {
        guard let url = IOSAppDeepLink.url(for: destination) else {
            throw IOSAppIntentError.invalidDestination
        }
        inbox.submit(url)
    }

    @MainActor
    func submitPrompt(
        _ prompt: String,
        target: IOSAmberShortcutTarget = .current,
        imageFileURL: URL? = nil,
        inbox: IOSDeepLinkInbox = .shared
    ) throws {
        guard let destination = inbox.preparePromptHandoff(
            prompt,
            target: target,
            imageFileURL: imageFileURL
        ) else {
            throw IOSAppIntentError.invalidDestination
        }
        try submitDestination(destination, inbox: inbox)
    }
}

// MARK: - 1. Start Amber Voice Call (Hero Action)

struct IOSStartVoiceCallIntent: IOSAmberNavigationIntent {
    static let title = LocalizedStringResource("开启 Amber 语音对话", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "立即打开 Amber 并启动当前主化身的实时语音通话。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        try submitDestination(.voiceCall)
        return .result()
    }
}

// MARK: - 2. Ask Amber

struct IOSAskAmberIntent: IOSAmberNavigationIntent {
    static let title = LocalizedStringResource("问 Amber", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "向 Amber 主对话提问，支持通过 Siri 口述或接收上一步快捷指令的文字输出。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(
        title: LocalizedStringResource("问题", table: "AppIntents"),
        requestValueDialog: IntentDialog(LocalizedStringResource("你想问 Amber 什么？", table: "AppIntents")),
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var question: String

    @Parameter(
        title: LocalizedStringResource("发送去向", table: "AppIntents"),
        default: .current
    )
    var target: IOSAmberAskTarget

    static var parameterSummary: some ParameterSummary {
        Summary("问 Amber \(\.$question)") {
            \.$target
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let prompt = try IOSAppIntentError.validatedPrompt(question)
        try submitPrompt(prompt, target: target.shortcutTarget)
        return .result(dialog: IntentDialog(LocalizedStringResource("正在 Amber 中处理。", table: "AppIntents")))
    }
}

// MARK: - 3. Send Image to Amber

struct IOSSendImageToAmberIntent: IOSAmberNavigationIntent {
    static let title = LocalizedStringResource("发图片给 Amber", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "把图片或截屏发给 Amber 主对话并立即提问，适合搭配“截屏”快捷指令一键看图。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(
        title: LocalizedStringResource("图片", table: "AppIntents"),
        supportedContentTypes: [.image],
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var image: IntentFile

    @Parameter(title: LocalizedStringResource("附言", table: "AppIntents"))
    var prompt: String?

    static var parameterSummary: some ParameterSummary {
        Summary("发图片 \(\.$image) 给 Amber") {
            \.$prompt
        }
    }

    static var defaultPrompt: String {
        String(localized: "帮我看看这张图", table: "AppIntents")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try Self.enqueue(image: image, prompt: prompt, inbox: .shared)
        return .result(dialog: IntentDialog(LocalizedStringResource("正在把图片发给 Amber。", table: "AppIntents")))
    }

    @MainActor
    static func enqueue(
        image: IntentFile,
        prompt: String?,
        inbox: IOSDeepLinkInbox
    ) throws {
        let resolvedPrompt = try IOSAppIntentError.validatedOptionalPrompt(prompt, fallback: defaultPrompt)
        let rawData = try readImageData(from: image)
        let ext = preferredExtension(for: image)
        let stagedURL = try inbox.stageShortcutImageData(rawData, fileExtension: ext)
        guard let destination = inbox.preparePromptHandoff(
            resolvedPrompt,
            target: .current,
            imageFileURL: stagedURL
        ),
        let url = IOSAppDeepLink.url(for: destination) else {
            try? FileManager.default.removeItem(at: stagedURL)
            throw IOSAppIntentError.invalidDestination
        }
        inbox.submit(url)
    }

    private static func readImageData(from file: IntentFile) throws -> Data {
        if !file.data.isEmpty {
            return file.data
        }
        if let fileURL = file.fileURL {
            let accessed = fileURL.startAccessingSecurityScopedResource()
            defer { if accessed { fileURL.stopAccessingSecurityScopedResource() } }
            if let loaded = try? Data(contentsOf: fileURL), !loaded.isEmpty {
                return loaded
            }
        }
        throw IOSAppIntentError.invalidImage
    }

    private static func preferredExtension(for file: IntentFile) -> String {
        let nameExt = (file.filename as NSString).pathExtension
        if !nameExt.isEmpty {
            return nameExt
        }
        if let typeExt = file.type?.preferredFilenameExtension, !typeExt.isEmpty {
            return typeExt
        }
        return "jpg"
    }
}

// MARK: - 4. Add Amber To-Do (Background Silent Execution)

struct IOSAddAmberTodoIntent: AppIntent {
    static let title = LocalizedStringResource("记一条待办给 Amber", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "在后台直接将待办记入 Amber“任务”清单，不打断当前使用的 App。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .background

    @Parameter(
        title: LocalizedStringResource("待办内容", table: "AppIntents"),
        requestValueDialog: IntentDialog(LocalizedStringResource("要记什么待办？", table: "AppIntents")),
        inputConnectionBehavior: .connectToPreviousIntentResult
    )
    var title: String

    @Parameter(title: LocalizedStringResource("截止时间", table: "AppIntents"))
    var dueDate: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("记待办 \(\.$title)") {
            \.$dueDate
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog & ReturnsValue<String> {
        let confirmation = try IOSAmberTodoIntentService.addTodo(
            title: title,
            dueDate: dueDate
        )
        return .result(value: confirmation, dialog: IntentDialog(stringLiteral: confirmation))
    }
}

@MainActor
enum IOSAmberTodoIntentService {
    static func addTodo(
        title: String,
        dueDate: Date?,
        store: PersonalTodoStore = .shared
    ) throws -> String {
        let validatedTitle = try IOSAppIntentError.validatedTodoTitle(title)
        let dueAtMs = dueDate.map { Int64(($0.timeIntervalSince1970 * 1_000).rounded()) }
        let sourceLabel = String(localized: "快捷指令", table: "AppIntents")
        let item: PersonalTodoItem
        do {
            item = try store.add(
                title: validatedTitle,
                kind: .todo,
                dueAtMs: dueAtMs,
                sourceLabel: sourceLabel
            )
        } catch let error as PersonalTodoStoreError {
            throw IOSAppIntentError.todoPersistenceFailed(error.localizedDescription)
        }
        if let dueDate {
            let formatted = dueDate.formatted(date: .abbreviated, time: .shortened)
            return String(
                localized: "已记入 Amber 待办：\(item.title)（截止 \(formatted)）",
                table: "AppIntents"
            )
        }
        return String(
            localized: "已记入 Amber 待办：\(item.title)",
            table: "AppIntents"
        )
    }
}

// MARK: - 5. Open Amber Page (Chat / Tasks / Notes)

struct IOSOpenAmberTabIntent: IOSAmberNavigationIntent {
    static let title = LocalizedStringResource("打开 Amber 页面", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "打开 Amber 并直达对话、任务或动态页面。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(
        title: LocalizedStringResource("页面", table: "AppIntents"),
        default: .tasks
    )
    var page: IOSAmberTabDestination

    static var parameterSummary: some ParameterSummary {
        Summary("打开 Amber \(\.$page)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try submitDestination(.tab(page))
        return .result()
    }
}

// MARK: - 6. Create Daily Brief

struct IOSDailyBriefIntent: IOSAmberNavigationIntent {
    static let title = LocalizedStringResource("生成今日简报", table: "AppIntents")
    static let description = IntentDescription(LocalizedStringResource(
        "让 Amber 汇总今天的重要安排与个人状态，适合搭配晨间定时自动化。",
        table: "AppIntents"
    ))
    static let supportedModes: IntentModes = .foreground(.immediate)

    static var prompt: String {
        String(
            localized: "生成我的今日简报。按需使用日历、提醒事项、天气和 HealthKit 工具；只读取完成简报所需的数据，涉及授权或敏感操作时先征得我的同意。输出今天最重要的事项、时间冲突、天气提示和一条可执行建议。",
            table: "AppIntents"
        )
    }

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        try submitPrompt(Self.prompt, target: .current)
        return .result(dialog: IntentDialog(LocalizedStringResource("正在 Amber 中生成今日简报。", table: "AppIntents")))
    }
}

// MARK: - App Shortcuts Provider

struct IOSAmberAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: IOSStartVoiceCallIntent(),
            phrases: [
                "用 \(.applicationName) 语音对话",
                "和 \(.applicationName) 打电话",
                "启动 \(.applicationName) 语音",
            ],
            shortTitle: LocalizedStringResource("语音对话", table: "AppIntents"),
            systemImageName: "waveform.circle.fill"
        )
        AppShortcut(
            intent: IOSAskAmberIntent(),
            phrases: [
                "问 \(.applicationName)",
                "让 \(.applicationName) 帮我",
            ],
            shortTitle: LocalizedStringResource("问 Amber", table: "AppIntents"),
            systemImageName: "sparkles"
        )
        AppShortcut(
            intent: IOSSendImageToAmberIntent(),
            phrases: [
                "发图片给 \(.applicationName)",
                "让 \(.applicationName) 看这张图",
            ],
            shortTitle: LocalizedStringResource("发图问 Amber", table: "AppIntents"),
            systemImageName: "photo.on.rectangle.angled"
        )
        AppShortcut(
            intent: IOSAddAmberTodoIntent(),
            phrases: [
                "用 \(.applicationName) 记待办",
                "让 \(.applicationName) 记一条待办",
            ],
            shortTitle: LocalizedStringResource("记待办", table: "AppIntents"),
            systemImageName: "checklist"
        )
        AppShortcut(
            intent: IOSOpenAmberTabIntent(),
            phrases: [
                "查看 \(.applicationName) \(\.$page)",
                "打开 \(.applicationName) \(\.$page)",
            ],
            shortTitle: LocalizedStringResource("打开页面", table: "AppIntents"),
            systemImageName: "rectangle.3.group"
        )
        AppShortcut(
            intent: IOSDailyBriefIntent(),
            phrases: [
                "用 \(.applicationName) 生成今日简报",
                "让 \(.applicationName) 总结今天",
            ],
            shortTitle: LocalizedStringResource("今日简报", table: "AppIntents"),
            systemImageName: "sun.max"
        )
    }

    static let shortcutTileColor: ShortcutTileColor = .orange
}

// MARK: - Errors & Validation

enum IOSAppIntentError: LocalizedError, Equatable {
    case invalidDestination
    case emptyPrompt
    case promptTooLong
    case emptyTodoTitle
    case todoTitleTooLong
    case invalidImage
    case todoPersistenceFailed(String)

    static func validatedPrompt(_ value: String) throws -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw IOSAppIntentError.emptyPrompt }
        guard trimmed.count <= IOSAppDeepLink.maximumPromptLength else {
            throw IOSAppIntentError.promptTooLong
        }
        return trimmed
    }

    static func validatedOptionalPrompt(_ value: String?, fallback: String) throws -> String {
        guard let value else { return fallback }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return fallback }
        guard trimmed.count <= IOSAppDeepLink.maximumPromptLength else {
            throw IOSAppIntentError.promptTooLong
        }
        return trimmed
    }

    static func validatedTodoTitle(_ value: String) throws -> String {
        let collapsed = value
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        guard !collapsed.isEmpty else { throw IOSAppIntentError.emptyTodoTitle }
        guard collapsed.count <= PersonalTodoStore.maxTitleLength else {
            throw IOSAppIntentError.todoTitleTooLong
        }
        return collapsed
    }

    var errorDescription: String? {
        switch self {
        case .invalidDestination:
            String(localized: "无法生成 Amber 导航地址。", table: "AppIntents")
        case .emptyPrompt:
            String(localized: "问题不能为空。", table: "AppIntents")
        case .promptTooLong:
            String(
                localized: "问题不能超过 \(IOSAppDeepLink.maximumPromptLength) 个字符。",
                table: "AppIntents"
            )
        case .emptyTodoTitle:
            String(localized: "待办内容不能为空。", table: "AppIntents")
        case .todoTitleTooLong:
            String(
                localized: "待办内容不能超过 \(PersonalTodoStore.maxTitleLength) 个字符。",
                table: "AppIntents"
            )
        case .invalidImage:
            String(localized: "无法读取这张图片，请重新选择或截取后再试。", table: "AppIntents")
        case .todoPersistenceFailed(let detail):
            detail
        }
    }
}

struct IOSSignalWakeEventIntent: AppIntent {
    static let title = LocalizedStringResource("向 Amber 报告事件", table: "AppIntents")
    static let description = IntentDescription("触发等待同名事件的 Amber 任务，可附带事件资料。")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "事件名") var event: String
    @Parameter(title: "事件资料") var content: String?

    static var parameterSummary: some ParameterSummary {
        Summary("向 Amber 报告事件 \(\.$event)") { \.$content }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        .result(value: await report(to: .shared).summary)
    }

    @MainActor
    func report(to scheduler: IOSWakeScheduler) async -> IOSWakeExecutionReport {
        await scheduler.runEventForIntent(event: event, content: content)
    }
}
