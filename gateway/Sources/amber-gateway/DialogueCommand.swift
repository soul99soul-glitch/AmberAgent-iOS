import Darwin
import Foundation
import GatewayCore

/// Keep the signal handler free of I/O. Only the polling loop sends a stop, once it has a receipt.
private final class Interrupt {
    private let lock = NSLock()
    private var pressed = false
    private let source = DispatchSource.makeSignalSource(signal: SIGINT, queue: .global())
    init() {
        signal(SIGINT, SIG_IGN)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            lock.withLock { self.pressed = true }
        }
        source.resume()
    }
    deinit { source.cancel(); signal(SIGINT, SIG_DFL) }
    func take() -> Bool {
        lock.withLock {
            defer { pressed = false }
            return pressed
        }
    }
}

struct DialogueCommand {
    private struct Receipt: Decodable {
        let eventId, state: String
        let workItemIds: [String]
        let conversationId: String?
    }
    private struct Page: Decodable {
        struct Event: Decodable {
            let id, kind, text: String
            let workItemId, outcome, causedByInputId: String?
            let requiresLocalApproval: Bool?
            let external_agent: AmberControl.ExternalAgent?
        }
        let items: [Event]
        let nextCursor: Int64
        let preview: String?
    }
    let client: AmberClient
    let chat: Bool
    private var prompt: String?
    private var workItem: String?
    private var conversation: String?
    private var timeout: TimeInterval = 600
    private var stream = true
    private var json = false
    private var autoStart = false
    private var metadata = AmberControl.ExternalAgent()
    private var finished = false
    private var interactive: Bool { chat && isatty(STDIN_FILENO) != 0 }

    init(client: AmberClient, args: [String], chat: Bool) throws {
        self.client = client
        self.chat = chat
        var words = args[...]
        var text: [String] = []
        while let word = words.popFirst() {
            switch word {
            case "--": text += words; words = []
            case "--json" where !chat: json = true
            case "--auto-start": autoStart = true
            case "--no-stream": stream = false
            case "--no-reply": metadata.expect_reply = false
            case "--sender-id", "--sender-name", "--intent", "--hop", "--max-hops", "--trace-id", "--reply-mode":
                guard let value = words.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { throw CLIError.usage }
                switch word {
                case "--sender-id": metadata.sender_id = value
                case "--sender-name": metadata.sender_name = value
                case "--trace-id": metadata.trace_id = value
                case "--reply-mode":
                    guard value == "inline_only" else { throw CLIError.usage }
                    metadata.reply_mode = value
                case "--intent":
                    guard let intent = AmberControl.ExternalAgent.Intent(rawValue: value) else { throw CLIError.usage }
                    metadata.intent = intent
                default:
                    guard let n = Int(value), (0...65535).contains(n), word == "--hop" || n > 0 else { throw CLIError.usage }
                    if word == "--hop" { metadata.hop = n } else { metadata.max_hops = n }
                }
            case "--work-item", "--conversation", "--timeout":
                guard let value = words.popFirst(), !value.isEmpty, !value.hasPrefix("--") else { throw CLIError.usage }
                if word == "--work-item" { workItem = value }
                else if word == "--conversation" { conversation = value }
                else {
                    guard let seconds = Double(value), seconds.isFinite, seconds > 0 else { throw CLIError.usage }
                    timeout = seconds
                }
            default:
                guard !word.hasPrefix("-") else { throw CLIError.usage }
                text.append(word)
            }
        }
        if chat {
            guard text.isEmpty else { throw CLIError.usage }
        } else {
            if !text.isEmpty { prompt = text.joined(separator: " ") }
            else if isatty(STDIN_FILENO) == 0 {
                prompt = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8)
            }
            guard prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { throw CLIError.usage }
        }
    }

    mutating func run() throws {
        if autoStart { try client.start(headless: true) }
        if let prompt { try ask(prompt); return }
        if interactive { diagnostic("输入消息，或使用 /new /stop /approvals /exit") }
        while !finished {
            if interactive { FileHandle.standardError.write(Data("amber> ".utf8)) }
            guard let line = readLine() else { break }
            do {
                if try handleCommand(line) { continue }
                try ask(line)
            } catch {
                if !interactive { throw error }
                diagnostic(error.localizedDescription)
            }
        }
    }

    private mutating func handleCommand(_ line: String) throws -> Bool {
        switch line.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "": break
        case "/approvals": try AmberCommand(client: client).approvals([], json: false)
        case "/stop":
            if let workItem { try stop(workItem) } else { diagnostic("没有正在运行的任务") }
        case "/new", "/exit":
            if let workItem { try stop(workItem) }
            conversation = nil
            finished = line.trimmingCharacters(in: .whitespacesAndNewlines) == "/exit"
        default: return false
        }
        return true
    }

    private func submit(_ text: String?, to id: String?, timeout: TimeInterval = AmberControl.timeout) throws -> Receipt {
        let action: AmberControl.Action = text == nil ? .dialogueStop : (id == nil ? .dialogueMessage : .dialogueFollowup)
        struct Body: Encodable {
            let requestId = UUID().uuidString.lowercased()
            let text: String?
            let conversationId: String?
            let external_agent: AmberControl.ExternalAgent?
        }
        let structured = text != nil && metadata != AmberControl.ExternalAgent()
        let body = Body(text: text, conversationId: conversation, external_agent: structured ? metadata : nil)
        let request = AmberControl.Request(action: action, deviceName: "amber CLI", deviceId: "amber-cli",
            dialogueVersion: "1", workItemId: id, rawBody: try jsonString(body))
        return try client.checked(request, timeout: timeout).decodeBody(Receipt.self)
    }

    private mutating func stop(_ id: String) throws {
        let receipt = try submit(nil, to: id)
        workItem = nil
        guard receipt.state != "cancelled" else { throw CLIError("任务已结束，停止请求到达过晚。") }
        diagnostic("已请求停止 \(id)")
    }

    private mutating func ask(_ text: String) throws {
        let interrupt = Interrupt()
        if workItem == nil && conversation == nil { conversation = UUID().uuidString.lowercased() }
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        let receipt = try submit(text, to: workItem, timeout: min(timeout, AmberControl.timeout))
        guard let id = receipt.workItemIds.first else { throw CLIError.invalidReply }
        conversation = receipt.conversationId ?? conversation
        guard receipt.state != "cancelled" else {
            workItem = nil
            throw CLIError("任务已结束，本次请求未执行。")
        }
        workItem = id
        var followups = Set<String>()
        if stream && !json { diagnostic("任务 \(id) · 会话 \(conversation ?? "-")") }
        let preview = stream && !json && isatty(STDERR_FILENO) != 0
        var cursor: Int64 = 0
        var reachedInput = false
        var lastPreview = ""
        func clearPreview() {
            if !lastPreview.isEmpty {
                FileHandle.standardError.write(Data("\r\u{1b}[K".utf8))
                lastPreview = ""
            }
        }
        defer { clearPreview() }
        while workItem == id {
            if interrupt.take() {
                clearPreview()
                try stop(id)
                throw CLIError("已中断", code: 130)
            }
            if interactive {
                var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
                if poll(&input, 1, 0) > 0, let line = readLine() {
                    clearPreview()
                    do {
                        if try !handleCommand(line) {
                            // The previous task_result may already be waiting on the next page.
                            let followup = try submit(line, to: id)
                            if followup.state == "cancelled" { diagnostic("任务已结束，本次补充未执行。") }
                            else { followups.insert(followup.eventId) }
                        }
                    } catch { diagnostic(error.localizedDescription) }
                    if workItem == nil { return }
                }
            }
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw CLIError("等待超时，任务可能仍在运行：\(id)", code: 124) }
            let request = AmberControl.Request(action: .dialogueEvents, deviceId: "amber-cli", dialogueVersion: "1",
                dialogueFeatures: preview ? "cli-preview" : nil, workItemId: id, after: cursor, limit: 100)
            let page = try client.checked(request, timeout: min(remaining, AmberControl.timeout)).decodeBody(Page.self)
            for event in page.items {
                if event.id == receipt.eventId { reachedInput = true }
                guard reachedInput, event.workItemId == id else { continue }
                switch event.kind {
                case "process_event", "run_started":
                    if stream && !json {
                        clearPreview()
                        diagnostic(event.text + (event.requiresLocalApproval == true ? "（需在 Mac 窗口核对批准）" : ""))
                    }
                case "input_cancelled" where event.causedByInputId == receipt.eventId:
                    workItem = nil
                    throw CLIError("本次补充未执行，请核对任务结果。")
                case "input_cancelled", "input_consumed":
                    if let input = event.causedByInputId, followups.remove(input) != nil, event.kind == "input_cancelled" {
                        clearPreview()
                        diagnostic("本次补充未执行。")
                    }
                case "task_result":
                    clearPreview()
                    workItem = nil
                    guard event.outcome == "completed" else { throw CLIError(event.text) }
                    if json {
                        struct Result: Encodable {
                            let workItemId, text: String
                            let outcome = "completed"
                            let conversationId: String?
                            let external_agent: AmberControl.ExternalAgent?
                        }
                        print(try jsonString(Result(workItemId: id, text: event.text,
                            conversationId: conversation, external_agent: event.external_agent)))
                    } else { print(event.text) }
                    fflush(stdout)
                    return
                default: break
                }
            }
            // Snapshots can be revised by tool calls. Keep previews transient and stdout exact.
            if preview, let value = page.preview, value != lastPreview {
                let tail = String(value.suffix(32)).components(separatedBy: .controlCharacters).joined(separator: " ")
                FileHandle.standardError.write(Data("\r\u{1b}[K\(tail)".utf8))
                lastPreview = value
            }
            if page.nextCursor == cursor { Thread.sleep(forTimeInterval: min(remaining, 0.2)) }
            cursor = page.nextCursor
        }
    }
}
