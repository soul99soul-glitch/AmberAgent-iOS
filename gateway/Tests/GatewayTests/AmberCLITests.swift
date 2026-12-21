import Foundation
import GatewayCore
import GatewayTransport
import Testing

@Suite("amber CLI binary and local control wire")
struct AmberCLITests {
    @Test func argumentsAndMissingSocket() throws {
        let dir = try TestSupport.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let bin = try TestSupport.binary().deletingLastPathComponent().appendingPathComponent("amber")
        for args in [["ask"], ["ask", "x", "--timeout", "nan"], ["ask", "--work-item"], ["approvals", "answer", "x"],
                     ["schedules", "disable"], ["board", "--bad"], ["stop", "extra"]] {
            let result = try TestSupport.run(bin, args, stateDir: dir)
            #expect(result.status == 64 && result.stdout.isEmpty)
        }
        let missing = try TestSupport.run(bin, ["ask", "hello"], stateDir: dir)
        #expect(missing.status == 1 && missing.stdout.isEmpty)
        #expect(String(decoding: missing.stderr, as: UTF8.self).contains("start --headless"))
    }

    @Test func realSocketRoutingAndPipeOutput() throws {
        let dir = try TestSupport.tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let paths = GatewayPaths(stateDir: dir)
        let bin = try TestSupport.binary().deletingLastPathComponent().appendingPathComponent("amber")
        let help = try TestSupport.run(bin, ["--help"], stateDir: dir)
        #expect(help.status == 0 && String(decoding: help.stdout, as: UTF8.self).contains("网关运维"))
        let queue = DispatchQueue(label: "test.amber.cli")
        var requests: [AmberControl.Request] = []
        let server = UnixSocketServer(path: paths.amberSocket.path, queue: queue, respond: { data in
            guard let req = try? GatewayJSON.decoder().decode(AmberControl.Request.self, from: data) else { return nil }
            requests.append(req)
            var reply = AmberControl.Response(status: 200)
            switch req.action {
            case .dialogueMessage, .dialogueFollowup:
                reply.status = 202
                reply.rawJSON = #"{"eventId":"in","state":"received","workItemIds":["w"],"conversationId":"c"}"#
            case .dialogueEvents:
                reply.rawJSON = req.after == 0
                    ? #"{"items":[{"id":"old","kind":"task_result","workItemId":"w","text":"old"},{"id":"in","kind":"user_message","text":"hello"},{"id":"p","kind":"process_event","workItemId":"w","text":"progress"}],"nextCursor":3}"#
                    : #"{"items":[{"id":"x","kind":"task_result","workItemId":"other","text":"wrong"},{"id":"r","kind":"task_result","workItemId":"w","text":"answer","outcome":"completed"}],"nextCursor":5}"#
            case .pendingApprovals: reply.rawJSON = #"{"items":[]}"#
            case .resolveApproval: reply = .failure(403, "forbidden", requiresLocalApproval: true)
            case .listSchedules: reply.schedules = []
            case .board: reply.board = []
            case .runtimeStatus:
                reply.runtimeStatus = .init(provider: "p", model: "m", magpie: "inactive", cloudSSE: "stopped",
                    activePlugins: 1, mcpServers: 2, enabledSchedules: 0, menuBarOnly: true)
            default: return nil
            }
            return try? GatewayJSON.encoder().encode(reply)
        })
        try server.start()
        defer { queue.sync { server.stop() } }
        let result = try TestSupport.run(bin, ["ask", "--work-item", "w", "--conversation", "c", "--timeout", "3"],
                                         stateDir: dir, stdin: Data("hello".utf8))
        #expect(result.status == 0 && result.stdout == Data("answer\n".utf8))
        #expect(String(decoding: result.stderr, as: UTF8.self).contains("progress"))
        let sent = queue.sync { requests }
        #expect(sent.map(\.action) == [.dialogueFollowup, .dialogueEvents, .dialogueEvents])
        let first = try #require(sent.first)
        #expect(first.workItemId == "w" && first.deviceId == "amber-cli")
        let body = try JSONDecoder().decode([String: String].self, from: Data((first.rawBody ?? "").utf8))
        #expect(body["text"] == "hello" && body["conversationId"] == "c")
        #expect(sent.last?.after == 3)

        let ask = try TestSupport.run(bin, ["ask", "hi", "--json", "--timeout", "3"], stateDir: dir)
        let answer = try JSONDecoder().decode([String: String].self, from: ask.stdout)
        #expect(answer["text"] == "answer" && answer["workItemId"] == "w" && ask.stderr.isEmpty)
        let chat = try TestSupport.run(bin, ["chat", "--no-stream", "--timeout", "3"], stateDir: dir,
                                       stdin: Data("first\nsecond\n/new\nthird\n/exit\n".utf8))
        #expect(chat.status == 0 && chat.stdout == Data("answer\nanswer\nanswer\n".utf8))
        let turns = queue.sync { requests.filter { $0.action == .dialogueMessage }.suffix(3) }
        let keys = try turns.map { request in
            try JSONDecoder().decode([String: String].self, from: Data((request.rawBody ?? "").utf8))["conversationId"]
        }
        try #require(keys.count == 3)
        #expect(keys[1] == "c" && keys[2] != keys[1])
        for name in ["approvals", "schedules", "board", "doctor"] {
            let response = try TestSupport.run(bin, [name, "--json"], stateDir: dir)
            #expect(response.status == 0)
            let data = try JSONSerialization.jsonObject(with: response.stdout)
            if name == "doctor" {
                let runtime = (data as? [String: Any])?["runtime"] as? [String: Any]
                #expect(runtime?["menuBarOnly"] as? Bool == true)
            }
        }
        let denied = try TestSupport.run(bin, ["approvals", "approve", "x"], stateDir: dir)
        #expect(denied.status == 1 && denied.stdout.isEmpty)
        #expect(String(decoding: denied.stderr, as: UTF8.self).contains("需在 Mac 窗口核对批准"))
        let actions = queue.sync { requests.suffix(5).map(\.action) }
        #expect(actions == [.pendingApprovals, .listSchedules, .board, .runtimeStatus, .resolveApproval])
    }
}
