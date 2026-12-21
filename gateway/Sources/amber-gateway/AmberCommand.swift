import AppKit
import Foundation
import GatewayCore
import GatewayTransport

struct CLIError: LocalizedError {
    let message: String
    let code: Int32
    init(_ message: String, code: Int32 = 1) {
        self.message = message
        self.code = code
    }
    var errorDescription: String? { message }
    static let usage = CLIError("参数有误，请查看 amber --help", code: 64)
    static let invalidReply = CLIError("Amber 返回的回执不完整，请核对任务状态。")
}

func diagnostic(_ text: String) {
    FileHandle.standardError.write(Data((text + "\n").utf8))
}

func jsonString(_ value: some Encodable) throws -> String {
    String(decoding: try GatewayJSON.encoder().encode(value), as: UTF8.self)
}

extension AmberControl.Response {
    func decodeBody<T: Decodable>(_ type: T.Type) throws -> T {
        guard let rawJSON else { throw CLIError.invalidReply }
        return try GatewayJSON.decoder().decode(type, from: Data(rawJSON.utf8))
    }
}

struct AmberClient {
    let paths: GatewayPaths

    func send(_ request: AmberControl.Request, timeout: TimeInterval = AmberControl.timeout) throws -> AmberControl.Response {
        let data = try GatewayJSON.encoder().encode(request)
        guard data.count <= UnixSocketServer.maxMessageSize else { throw CLIError("请求内容过长") }
        guard let reply = UnixSocketClient.request(data, to: paths.amberSocket.path, timeout: timeout,
            maxResponse: request.action == .dialogueEvents ? Int.max : UnixSocketServer.maxMessageSize) else {
            if FileManager.default.fileExists(atPath: paths.amberSocket.path) {
                throw CLIError("Amber 未响应，请用 amber doctor 检查状态，提交过的任务请先核对结果。")
            }
            throw CLIError("未连接 Amber.app，请先运行 amber start --headless")
        }
        return try GatewayJSON.decoder().decode(AmberControl.Response.self, from: reply)
    }

    func checked(_ request: AmberControl.Request, timeout: TimeInterval = AmberControl.timeout) throws -> AmberControl.Response {
        let reply = try send(request, timeout: timeout)
        if reply.requiresLocalApproval == true { throw CLIError("需在 Mac 窗口核对批准") }
        guard (200..<300).contains(reply.status) else {
            throw CLIError(reply.error ?? "Amber 请求失败（\(reply.status)）")
        }
        return reply
    }

    // An older app rejects runtimeStatus with 400. A decoded reply still proves the socket is live.
    func probe() -> AmberControl.Response? {
        try? send(.init(action: .runtimeStatus), timeout: 0.7)
    }

    private static let bundleID = "app.amber.macos"
    static var apps: [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).filter { !$0.isTerminated }
    }

    func start(headless: Bool, show: Bool = false) throws {
        if !show, probe() != nil { return }
        if show || Self.apps.isEmpty {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            var args = headless ? ["-g"] : []
            args += ["-b", Self.bundleID]
            if headless { args += ["--args", "--headless"] }
            if show && Self.apps.isEmpty { args += ["--args", "--show-window"] }
            process.arguments = args
            try process.run()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { throw CLIError("无法打开 Amber.app") }
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 20
        repeat {
            if probe() != nil { return }
            Thread.sleep(forTimeInterval: 0.2)
        } while ProcessInfo.processInfo.systemUptime < deadline
        throw CLIError("等待 amber-app.sock 就绪超时，请运行 amber doctor")
    }

    func stop() throws {
        let apps = Self.apps
        guard let app = apps.first else {
            if probe() != nil { throw CLIError("无法确定 Amber.app 进程，未退出。") }
            return
        }
        guard apps.count == 1, app.terminate() else { throw CLIError("无法请求 Amber.app 退出，请在 Mac 窗口核对。") }
        let deadline = Date().addingTimeInterval(20)
        while !app.isTerminated {
            // AppKit may cache isTerminated while the CLI's main run loop is idle.
            if kill(app.processIdentifier, 0) == -1 && errno == ESRCH { return }
            guard deadline.timeIntervalSinceNow > 0 else { throw CLIError("Amber 尚未退出，请检查窗口中的保存提示。") }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }
}

struct AmberDiagnostics: Encodable {
    let appRunning: Bool
    let socketConnected: Bool
    let daemonRunning: Bool
    let configuredPort: UInt16?
    let portReachable: Bool?
    let pairedDevices: Int
    let runtime: AmberControl.RuntimeStatus?
    let runtimeError: String?

    init(paths: GatewayPaths, checkPort: Bool = false) {
        let response = AmberClient(paths: paths).probe()
        socketConnected = response != nil
        appRunning = socketConnected || !AmberClient.apps.isEmpty
        runtime = response?.runtimeStatus
        runtimeError = response?.status == 400 ? "当前 Amber.app 版本不支持 runtimeStatus" : response?.error
        daemonRunning = paths.daemonRunning
        let config = GatewayConfig.load(from: paths.config)
        configuredPort = config.controlPlaneEnabled ? config.port : nil
        portReachable = checkPort && daemonRunning ? configuredPort.map(Self.acceptsLocalConnection) : nil
        pairedDevices = DeviceStore(url: paths.devices).load().count
    }

    private static func acceptsLocalConnection(_ port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in(sin_len: UInt8(MemoryLayout<sockaddr_in>.size), sin_family: sa_family_t(AF_INET),
            sin_port: port.bigEndian, sin_addr: in_addr(s_addr: INADDR_LOOPBACK.bigEndian), sin_zero: (0,0,0,0,0,0,0,0))
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { return false }
        let connected = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if connected == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
        var error: Int32 = 0
        var size = socklen_t(MemoryLayout<Int32>.size)
        return poll(&p, 1, 300) > 0 && getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && error == 0
    }

    func display() {
        print("Amber.app \(appRunning ? "运行中" : "未运行") · amber-app.sock \(socketConnected ? "已连接" : "未连接")")
        print("网关 \(daemonRunning ? "运行中" : "未运行") · HTTPS 配置端口 \(configuredPort.map(String.init) ?? "已关闭") · 已配对 \(pairedDevices) 台")
        if let portReachable { print(portReachable ? "网关端口可连接" : "网关端口无法连接") }
        if let r = runtime {
            print("\(r.menuBarOnly ? "静默后台" : "桌面模式") · \(r.provider ?? "未选择服务商") / \(r.model ?? "未选择模型")")
            print("Magpie \(r.magpie) · 云端 SSE \(r.cloudSSE) · 活跃插件 \(r.activePlugins) · MCP 服务 \(r.mcpServers) · 已启用定时任务 \(r.enabledSchedules)")
        } else if let runtimeError { print(runtimeError) }
    }
}

struct AmberCommand {
    let client: AmberClient

    init(client: AmberClient = AmberClient(paths: .resolve())) {
        self.client = client
    }

    func run(_ command: String, _ args: [String]) -> Int32 {
        do {
            if command == "ask" || command == "chat" {
                var dialogue = try DialogueCommand(client: client, args: args, chat: command == "chat")
                try dialogue.run()
                return 0
            }
            let json = args.contains("--json")
            let words = args.filter { $0 != "--json" }
            switch command {
            case "start":
                guard args.isEmpty || args == ["--headless"] else { throw CLIError.usage }
                try client.start(headless: !args.isEmpty)
            case "open", "stop":
                guard args.isEmpty else { throw CLIError.usage }
                if command == "open" { try client.start(headless: false, show: true) }
                else { try client.stop() }
            case "doctor":
                guard words.isEmpty else { throw CLIError.usage }
                let report = AmberDiagnostics(paths: client.paths, checkPort: true)
                if json { print(try jsonString(report)) } else { report.display() }
            case "approvals": try approvals(words, json: json)
            case "schedules": try schedules(words, json: json)
            case "board":
                guard words.isEmpty else { throw CLIError.usage }
                guard let items = try client.checked(.init(action: .board)).board else { throw CLIError.invalidReply }
                if json { print(try jsonString(items)) }
                else {
                    for column in AmberControl.BoardItem.Column.allCases {
                        print("[\(column.rawValue)]")
                        for item in items where item.column == column { print("  \(item.title)  \(item.detail)  \(item.id)") }
                    }
                }
            default: throw CLIError.usage
            }
            return 0
        } catch {
            diagnostic(error.localizedDescription)
            return (error as? CLIError)?.code ?? 1
        }
    }

    func approvals(_ words: [String], json: Bool) throws {
        struct List: Decodable {
            struct Item: Decodable {
                let id, toolName, detail: String
                let options: [String]?
                let requiresLocalApproval: Bool
            }
            let items: [Item]
        }
        struct Resolution: Decodable { let status: String }
        let reply: AmberControl.Response
        if words.isEmpty || words == ["list"] {
            reply = try client.checked(.init(action: .pendingApprovals))
            let list = try reply.decodeBody(List.self)
            if !json {
                if list.items.isEmpty { print("没有待审批项") }
                for item in list.items {
                    print("\(item.id)  \(item.toolName)  \(item.detail)" + (item.requiresLocalApproval ? "（需在 Mac 窗口核对批准）" : ""))
                    if let options = item.options, !options.isEmpty { print("  " + options.joined(separator: " / ")) }
                }
            }
        } else {
            let action = words[0]
            guard (["approve", "deny"].contains(action) && words.count == 2) || (action == "answer" && words.count >= 3),
                  !words[1].isEmpty else { throw CLIError.usage }
            var body = ["decision": action]
            if action == "answer" { body["answer"] = words.dropFirst(2).joined(separator: " ") }
            reply = try client.checked(.init(action: .resolveApproval, deviceName: "amber CLI",
                rawBody: try jsonString(body), approvalId: words[1]))
            let result = try reply.decodeBody(Resolution.self)
            if !json { print(result.status) }
        }
        if json, let body = reply.rawJSON { print(body) }
    }

    func schedules(_ words: [String], json: Bool) throws {
        let items: [AmberControl.ScheduleSummary]
        if words.isEmpty || words == ["list"] {
            guard let list = try client.checked(.init(action: .listSchedules)).schedules else { throw CLIError.invalidReply }
            items = list
            if json { print(try jsonString(list)); return }
        } else {
            guard words.count == 2, ["run", "enable", "disable"].contains(words[0]) else { throw CLIError.usage }
            let run = words[0] == "run"
            let reply = try client.checked(.init(action: run ? .runSchedule : .setScheduleEnabled,
                scheduleId: words[1], enabled: run ? nil : words[0] == "enable"))
            guard let item = reply.schedule else { throw CLIError.invalidReply }
            items = [item]
            if json { print(try jsonString(item)); return }
        }
        if items.isEmpty { print("没有定时任务") }
        for item in items {
            print("\(item.id)  \(item.name)  \(item.rule)  \(item.enabled ? "已启用" : "已停用")" +
                (item.running ? " · 运行中" : "") + (item.paused ? " · 全局暂停" : ""))
        }
    }
}
