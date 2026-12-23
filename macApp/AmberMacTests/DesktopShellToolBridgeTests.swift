import XCTest
@testable import AmberMac

@MainActor
final class DesktopShellToolBridgeTests: XCTestCase {
    private let directory = FileManager.default.temporaryDirectory

    private func gateway() throws -> URL {
        // Runtime-only SwiftPM checks have no host app. Use the explicitly built CLI there.
        let embedded = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/amber-gateway")
        if FileManager.default.isExecutableFile(atPath: embedded.path) { return embedded }
        if let path = ProcessInfo.processInfo.environment["AMBER_SHELL_TEST_GATEWAY"] {
            return URL(fileURLWithPath: path)
        }
        throw XCTSkip("Set AMBER_SHELL_TEST_GATEWAY to the built amber-gateway for standalone SwiftPM checks.")
    }

    func testActualCLIStdinArgumentsSocketModeAndRevocation() async throws {
        let command = #"""
        set -e
        stat -f '%Lp' "$AMBER_TOOL_SOCKET"
        print -r -- "$AMBER_TOOL_SOCKET" "$AMBER_TOOL_TOKEN"
        amber-tool call echo "$AMBER_INPUTS"
        print -r -- '{"a":2}' | amber-tool call echo
        amber-tool call list '{}'
        """#
        let result = try await DesktopCommandRunner.run(command, directory: directory,
            inputsJSON: #"{"a":1}"#, gateway: gateway()) { name, json in
            name == "list" ? #"[{"id":1}]"# : json
        }
        XCTAssertEqual(result.exitCode, 0)
        let lines = result.output.split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.first, "600")
        guard lines.count == 5 else { return XCTFail("Unexpected number of CLI responses") }
        let fields = lines[1].split(separator: " ")
        XCTAssertTrue(fields.last == "[REDACTED]")
        let path = String(try XCTUnwrap(fields.first))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
        XCTAssertEqual(Array(lines.dropFirst(2)), [#"{"a":1}"#, #"{"a":2}"#, #"[{"id":1}]"#])
    }

    func testBadTokenNeverDispatchesAndToolFailureIsNonzero() async throws {
        let command = #"""
        AMBER_TOOL_TOKEN=invalid amber-tool call forbidden '{}' && exit 20
        amber-tool call echo '[]' && exit 21
        amber-tool call fail '{}'
        """#
        let result = try await DesktopCommandRunner.run(command, directory: directory, gateway: gateway()) { name, _ in
            guard name == "fail" else { throw DesktopRuntimeError.message("unexpected dispatch") }
            return #"{"ok":false,"error":"ordinary"}"#
        }
        XCTAssertEqual(result.exitCode, 1)
        let lines = result.output.split(separator: "\n")
        XCTAssertEqual(lines.count, 3)
        for line in lines {
            let object = try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any]
            XCTAssertEqual(object?["ok"] as? Bool, false)
        }
        XCTAssertTrue(lines.last?.contains("ordinary") == true)
    }

    func testFatalHostErrorCannotBeHiddenBySuccessfulExit() async throws {
        enum Denied: Error { case rejected }
        do {
            _ = try await DesktopCommandRunner.run("amber-tool call write '{}' || true", directory: directory,
                                                    gateway: gateway()) { _, _ in throw Denied.rejected }
            XCTFail("Lost fatal tool error")
        } catch Denied.rejected {}
    }

    func testConcurrentCommandsUseSeparateEndpointsAndDispatchers() async throws {
        let binary = try gateway()
        let workspace = directory
        let command = #"echo "$AMBER_TOOL_SOCKET"; amber-tool call tag '{}'"#
        async let first = DesktopCommandRunner.run(command, directory: workspace, gateway: binary) { _, _ in "first" }
        async let second = DesktopCommandRunner.run(command, directory: workspace, gateway: binary) { _, _ in "second" }
        let (a, b) = try await (first, second)
        let left = a.output.split(separator: "\n")
        let right = b.output.split(separator: "\n")
        XCTAssertNotEqual(left.first, right.first)
        XCTAssertEqual(left.last, #""first""#)
        XCTAssertEqual(right.last, #""second""#)
    }

    func testCancellationRevokesSocketAndCancelsHostCall() async throws {
        let binary = try gateway()
        let (paths, sender) = AsyncStream.makeStream(of: String.self)
        let cancelled = expectation(description: "nested tool was cancelled")
        let task = Task {
            defer { sender.finish() }
            let command = #"amber-tool call wait "{\"endpoint\":\"$AMBER_TOOL_SOCKET\"}""#
            return try await DesktopCommandRunner.run(command, directory: directory, timeout: .seconds(5),
                                                      gateway: binary) { _, input in
                let request = try JSONDecoder().decode([String: String].self, from: Data(input.utf8))
                sender.yield(request["endpoint"] ?? "")
                do { try await Task.sleep(for: .seconds(30)) }
                catch is CancellationError { cancelled.fulfill(); throw CancellationError() }
                return "{}"
            }
        }
        var iterator = paths.makeAsyncIterator()
        let path = await iterator.next()
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(path)))
        task.cancel()
        let result = try await task.value
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(FileManager.default.fileExists(atPath: try XCTUnwrap(path)))
        await fulfillment(of: [cancelled], timeout: 2)
    }

    func testTimeoutRemovesEndpoint() async throws {
        let result = try await DesktopCommandRunner.run(#"echo "$AMBER_TOOL_SOCKET"; sleep 10"#,
            directory: directory, timeout: .milliseconds(500), gateway: gateway()) { _, _ in "{}" }
        XCTAssertTrue(result.timedOut)
        let path = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(path.hasSuffix("/tool.sock"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: path))
    }
}
