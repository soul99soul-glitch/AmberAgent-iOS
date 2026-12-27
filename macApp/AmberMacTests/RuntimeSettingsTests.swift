import AppKit
import SwiftUI
import XCTest
@testable import AmberMac

@MainActor final class RuntimeSettingsTests: XCTestCase {
    private final class FailingCredentials: DesktopCredentialStore {
        func load(id: UUID) throws -> String { "existing" }
        func save(_ value: String, id: UUID) throws { throw DesktopRuntimeError.message("测试写入失败") }
        func delete(id: UUID) throws { throw DesktopRuntimeError.message("测试删除失败") }
    }

    func testFailedCredentialWritePreservesConfig() throws {
        let defaults = UserDefaults(suiteName: "amber.settings.tests.\(UUID().uuidString)")!
        let settings = DesktopSettings(defaults: defaults, credentials: FailingCredentials())
        let initial = try XCTUnwrap(settings.selectedProvider)
        var changed = initial
        changed.baseURL = "https://example.com/v1"
        changed.modelID = "test-model"
        XCTAssertThrowsError(try settings.saveProvider(changed, apiKey: "secret"))
        XCTAssertEqual(settings.selectedProvider, initial)
        XCTAssertThrowsError(try settings.deleteProvider(initial.id))
        XCTAssertEqual(settings.selectedProvider, initial)
    }

    func testCredentialsStayOutOfPersistedJSONAndModelSelectionRestores() throws {
        let defaults = UserDefaults(suiteName: "amber.settings.tests.\(UUID().uuidString)")!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        let config = DesktopProviderConfiguration(name: "私有模型", kind: .claude, baseURL: "https://example.com/v1", modelID: "model-id")
        try settings.saveProvider(config, apiKey: "secret-not-for-json")
        settings.selectedProviderID = config.id
        settings.systemPrompt = "系统提示"
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedProvider, config)
        XCTAssertEqual(try restored.apiKey(for: config.id), "secret-not-for-json")
        XCTAssertEqual(restored.systemPrompt, "系统提示")
        XCTAssertFalse(String(decoding: defaults.data(forKey: "desktop.settings.v1")!, as: UTF8.self).contains("secret-not-for-json"))
    }

    func testEditedProviderAndCredentialReplacePersistedValuesTogether() throws {
        let defaults = UserDefaults(suiteName: "amber.settings.tests.\(UUID().uuidString)")!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "first-model"
        try settings.saveProvider(config, apiKey: "first-secret")
        config.name = "  私有服务商  "
        config.baseURL = " https://example.com/v1/// "
        config.modelID = " second-model "
        try settings.saveProvider(config, apiKey: " second-secret ")
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedProvider?.name, "私有服务商")
        XCTAssertEqual(restored.selectedProvider?.baseURL, "https://example.com/v1")
        XCTAssertEqual(restored.selectedProvider?.modelID, "second-model")
        XCTAssertEqual(try restored.apiKey(for: config.id), "second-secret")
        let json = String(decoding: try XCTUnwrap(defaults.data(forKey: "desktop.settings.v1")), as: UTF8.self)
        XCTAssertFalse(json.contains("first-secret"))
        XCTAssertFalse(json.contains("second-secret"))
    }

    func testInvalidModelDoesNotReplaceExistingConfigOrCredential() throws {
        let defaults = UserDefaults(suiteName: "amber.settings.tests.\(UUID().uuidString)")!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var config = try XCTUnwrap(settings.selectedProvider)
        config.modelID = "working-model"
        try settings.saveProvider(config, apiKey: "working-secret")
        var invalid = config
        invalid.modelID = " \n "
        XCTAssertThrowsError(try settings.saveProvider(invalid, apiKey: "replacement-secret"))
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedProvider, config)
        XCTAssertEqual(try restored.apiKey(for: config.id), "working-secret")
    }

    func testUnreadableSettingsKeepOriginalBytesForRecovery() throws {
        let defaults = UserDefaults(suiteName: "amber.settings.tests.\(UUID().uuidString)")!
        let providerID = UUID()
        let raw = try JSONSerialization.data(withJSONObject: [
            "appearance": "dark",
            "providers": [[
                "authMode": "future_oauth",
                "baseURL": "https://example.com/v1",
                "id": providerID.uuidString,
                "kind": "openai",
                "models": [],
                "name": "Future provider"
            ]],
            "selectedProviderID": providerID.uuidString,
            "systemPrompt": "keep this"
        ], options: [.sortedKeys])
        defaults.set(raw, forKey: "desktop.settings.v1")

        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())

        XCTAssertEqual(defaults.data(forKey: "desktop.settings.v1"), raw)
        XCTAssertEqual(defaults.data(forKey: "desktop.settings.recovery.v1"), raw)
        XCTAssertNotNil(settings.settingsRecoveryMessage)

        var recovered = try XCTUnwrap(settings.selectedProvider)
        recovered.modelID = "recovered-model"
        try settings.saveProvider(recovered, apiKey: "recovered-secret")
        XCTAssertNil(settings.settingsRecoveryMessage)
        let restored = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(restored.selectedProvider?.modelID, "recovered-model")
        XCTAssertEqual(defaults.data(forKey: "desktop.settings.recovery.v1"), raw)
        XCTAssertNil(restored.settingsRecoveryMessage)
        XCTAssertTrue(restored.hasSettingsRecoveryCopy)
        XCTAssertEqual(restored.unreadableSettingsRecoveryData(), raw)
    }

    func testDeletingSelectedProviderRestoresRemainingSelectionAndRemovesCredential() throws {
        let defaults = UserDefaults(suiteName: "amber.settings.tests.\(UUID().uuidString)")!
        let credentials = DesktopMemoryCredentials()
        let settings = DesktopSettings(defaults: defaults, credentials: credentials)
        var first = try XCTUnwrap(settings.selectedProvider)
        first.modelID = "first-model"
        try settings.saveProvider(first, apiKey: "first-secret")
        let second = DesktopProviderConfiguration(name: "第二个", kind: .claude,
            baseURL: "https://example.com/v1", modelID: "second-model")
        try settings.saveProvider(second, apiKey: "second-secret")
        settings.selectedProviderID = second.id
        try settings.deleteProvider(second.id)
        let restored = DesktopSettings(defaults: defaults, credentials: credentials)
        XCTAssertEqual(restored.selectedProvider, first)
        XCTAssertEqual(try restored.apiKey(for: second.id), "")
        XCTAssertEqual(try restored.apiKey(for: first.id), "first-secret")
    }

    func testEndpointValidationAllowsLocalModelsAndRejectsCredentialURLs() {
        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("http://localhost:8080/v1"))
        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("http://127.0.0.1:8080/v1"))
        XCTAssertNoThrow(try DesktopSettings.validateEndpoint("https://example.com/v1"))
        XCTAssertThrowsError(try DesktopSettings.validateEndpoint("http://example.com/v1"))
        XCTAssertThrowsError(try DesktopSettings.validateEndpoint("https://key@example.com/v1"))
        XCTAssertThrowsError(try DesktopSettings.validateEndpoint("https://example.com/v1?key=secret"))
    }
}

@MainActor final class DesktopSendShortcutTests: XCTestCase {
    func testSendShortcutDefaultsToReturnAndPersists() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "amber.send.\(UUID().uuidString)"))
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        XCTAssertEqual(settings.sendShortcut, .returnKey)
        XCTAssertEqual(settings.sendShortcut.choices, [.returnKey, .commandReturn])
        for shortcut in [DesktopSendShortcut.commandReturn, .returnKey, .shiftReturn] {
            settings.sendShortcut = shortcut
            let restored = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
            XCTAssertEqual(restored.sendShortcut, shortcut)
            XCTAssertTrue(restored.sendShortcut.choices.contains(shortcut))
        }
        XCTAssertEqual(DesktopSendShortcut.returnKey.newlineLabel, "⇧Return")
        XCTAssertEqual(DesktopSendShortcut.commandReturn.newlineLabel, "Return")
        XCTAssertEqual(DesktopSendShortcut.shiftReturn.newlineLabel, "Return")
    }

    func testReturnAndNewlineRespectShortcutAndSelection() {
        for shortcut in DesktopSendShortcut.allCases {
            for flags: EventModifiers in [[], .shift, .option, .command] {
                let editor = NSTextView(frame: .zero)
                editor.string = "甲乙丙"
                editor.setSelectedRange(NSRange(location: 1, length: 1))
                var sent = 0
                let result = shortcut.handleReturn(in: editor, modifiers: flags) { sent += 1 }
                let sends = flags == .command || (shortcut == .returnKey && flags.isEmpty)
                    || (shortcut == .shiftReturn && flags == .shift)
                XCTAssertEqual(result, .handled)
                XCTAssertEqual(sent, sends ? 1 : 0)
                XCTAssertEqual(editor.string, sends ? "甲乙丙" : "甲\n丙")
            }
        }
    }

    func testMarkedTextLeavesReturnToInputMethod() {
        let editor = NSTextView(frame: .zero)
        editor.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0))
        XCTAssertTrue(editor.hasMarkedText())
        for shortcut in DesktopSendShortcut.allCases {
            for flags: EventModifiers in [[], .command, .shift, .option] {
                let result = shortcut.handleReturn(in: editor, modifiers: flags) { XCTFail("选词时不应发送") }
                XCTAssertEqual(result, .ignored)
                XCTAssertTrue(editor.hasMarkedText())
                XCTAssertEqual(editor.string, "zhong")
            }
        }
    }

    func testComposerReceivesReturnAndKeypadEnter() async throws {
        let workspace = DesktopWorkspace.uiFixture()
        let host = NSHostingView(rootView: DesktopComposer(workspace: workspace).frame(width: 710, height: 200))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 710, height: 200),
            styleMask: .titled, backing: .buffered, defer: false)
        window.contentView = host
        window.center()
        window.alphaValue = 0.01
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(350))
        func input(in view: NSView) -> NSTextField? {
            if let field = view as? NSTextField, field.isEditable { return field }
            for child in view.subviews {
                if let field = input(in: child) { return field }
            }
            return nil
        }
        window.makeKeyAndOrderFront(nil)
        let field = try XCTUnwrap(input(in: host))
        field.selectText(nil)
        try await Task.sleep(for: .milliseconds(180))
        let editor = try XCTUnwrap(field.currentEditor() as? NSTextView)
        func press(_ flags: NSEvent.ModifierFlags, keypad: Bool = false) async throws {
            editor.setSelectedRange(NSRange(location: editor.string.utf16.count, length: 0))
            let key = keypad ? "\u{3}" : "\r"
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keypad ? 76 : 36))
            NSApp.postEvent(event, atStart: true)
            try await Task.sleep(for: .milliseconds(150))
        }
        func type(_ text: String) async throws {
            editor.insertText(text, replacementRange: editor.selectedRange())
            try await Task.sleep(for: .milliseconds(100))
            XCTAssertEqual(workspace.draft, text)
        }
        try await type("聊天")
        try await press(.shift)
        XCTAssertEqual(workspace.draft, "聊天\n")
        try await press(.option)
        XCTAssertEqual(workspace.draft, "聊天\n\n")
        try await press([])
        XCTAssertTrue(workspace.draft.isEmpty)
        workspace.settings.sendShortcut = .commandReturn
        try await type("文字")
        try await press([])
        XCTAssertEqual(workspace.draft, "文字\n")
        try await press(.command)
        XCTAssertTrue(workspace.draft.isEmpty)
        workspace.settings.sendShortcut = .returnKey
        try await type("数字")
        try await press(.numericPad, keypad: true)
        XCTAssertTrue(workspace.draft.isEmpty)
    }
}
