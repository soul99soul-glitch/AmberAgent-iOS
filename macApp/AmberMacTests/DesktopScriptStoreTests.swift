import Foundation
import XCTest
@testable import AmberMac

@MainActor final class DesktopScriptStoreTests: XCTestCase {
    private let initial = #"{"name":"select_mac","runtime":"js","code":"return inputs.devices[0];"}"#
    private let toolID = "script__select_mac"

    private func temporaryDirectory() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("amber-scripts-" + UUID().uuidString)
    }

    private func call(_ store: DesktopScriptStore, _ name: String, _ arguments: String) throws -> [String: Any] {
        let json = try store.executeManagement(name: name, argumentsJSON: arguments)
        let output = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        XCTAssertEqual(output["ok"] as? Bool, true)
        return output
    }

    func testCRUDUpdatesDeclarationsAndPersistsLocalAndRemoteFlags() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DesktopScriptStore(directory: root)
        let management = Set(store.declarations.map(\.name))
        XCTAssertEqual(management, ["scripts_list", "script_read", "script_write", "script_delete"])
        let created = try call(store, "script_write", initial)
        let hash = try XCTUnwrap(created["hash"] as? String)
        XCTAssertEqual(hash.count, 64)
        XCTAssertFalse(try store.script(named: "select_mac").allowRemote)
        XCTAssertEqual(store.declarations.first(where: { $0.name == toolID })?.needsApproval, false)
        let list = try call(store, "scripts_list", "{}")
        XCTAssertEqual(list["runtimes"] as? [String], ["js", "shell"])
        let listed = try XCTUnwrap((list["scripts"] as? [[String: Any]])?.first)
        XCTAssertEqual(listed["tool_id"] as? String, toolID)
        XCTAssertNil(listed["code"])
        let read = try call(store, "script_read", #"{"name":"select_mac"}"#)
        XCTAssertEqual(read["code"] as? String, "return inputs.devices[0];")
        XCTAssertEqual(read["hash"] as? String, hash)

        let updated = try call(store, "script_write",
            #"{"name":"select_mac","runtime":"shell","code":"echo 42","allowRemote":true,"expected_hash":"\#(hash)"}"#)
        let newHash = try XCTUnwrap(updated["hash"] as? String)
        XCTAssertNotEqual(hash, newHash)
        XCTAssertEqual(store.declarations.filter { $0.name == toolID }.map(\.needsApproval), [true])
        let restarted = DesktopScriptStore(directory: root)
        XCTAssertTrue(try restarted.script(named: "select_mac").allowRemote)
        XCTAssertEqual(try restarted.script(named: "select_mac").code, "echo 42")
        let disabled = try call(restarted, "script_write",
            #"{"name":"select_mac","runtime":"shell","code":"echo 42","enabled":false,"expected_hash":"\#(newHash)"}"#)
        XCTAssertThrowsError(try restarted.script(named: "select_mac")) { XCTAssertTrue($0 is DesktopBlockFailure) }
        XCTAssertEqual(Set(restarted.declarations.map(\.name)), management)
        let disabledHash = try XCTUnwrap(disabled["hash"] as? String)
        XCTAssertNotEqual(newHash, disabledHash)
        _ = try call(restarted, "script_delete", #"{"name":"select_mac","expected_hash":"\#(disabledHash)"}"#)
        XCTAssertTrue(restarted.scripts.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("scripts/select_mac/script.json").path))
        XCTAssertThrowsError(try call(restarted, "script_read", #"{"name":"select_mac"}"#))
    }

    func testStaleApprovalAndConcurrentChangesCannotOverwriteOrDeleteAnotherVersion() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DesktopScriptStore(directory: root)
        let first = try call(store, "script_write", initial)
        let oldHash = try XCTUnwrap(first["hash"] as? String)
        XCTAssertThrowsError(try call(store, "script_write", initial))
        XCTAssertThrowsError(try call(store, "script_delete", #"{"name":"select_mac"}"#))
        let other = DesktopScriptStore(directory: root)
        let update = #"{"name":"select_mac","runtime":"shell","code":"echo 42","expected_hash":"\#(oldHash)"}"#
        _ = try call(other, "script_write", update)
        XCTAssertThrowsError(try store.script(named: "select_mac")) { XCTAssertTrue($0 is DesktopBlockFailure) }
        XCTAssertThrowsError(try call(store, "script_write", update))
        XCTAssertThrowsError(try call(store, "script_delete", #"{"name":"select_mac","expected_hash":"\#(oldHash)"}"#))
        _ = try call(store, "scripts_list", "{}")
        XCTAssertEqual(try store.script(named: "select_mac").code, "echo 42")
    }

    func testRejectsUnsupportedRuntimeUnsafeNamesAndSymlinksWithoutTouchingTarget() throws {
        let root = temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = DesktopScriptStore(directory: root)
        for invalid in [
            initial.replacingOccurrences(of: "select_mac", with: "../escape"),
            initial.replacingOccurrences(of: "select_mac", with: #"mac\n"#),
            initial.replacingOccurrences(of: #""js""#, with: #""ish""#),
            #"{"name":"bad","runtime":"js","schema":"amber.script.v2","code":"return 1;"}"#
        ] {
            XCTAssertThrowsError(try call(store, "script_write", invalid))
        }
        let manager = FileManager.default
        let scripts = root.appendingPathComponent("scripts")
        let outside = root.appendingPathComponent("outside")
        try manager.createDirectory(at: scripts, withIntermediateDirectories: true)
        try manager.createDirectory(at: outside, withIntermediateDirectories: true)
        try manager.createSymbolicLink(at: scripts.appendingPathComponent("select_mac"), withDestinationURL: outside)
        XCTAssertThrowsError(try call(store, "script_write", initial))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: outside.path), [])
        let errors = try call(store, "scripts_list", "{}")["errors"] as? [String: String]
        XCTAssertNotNil(errors?["select_mac"])
        XCTAssertTrue(store.scripts.isEmpty)
    }
}
