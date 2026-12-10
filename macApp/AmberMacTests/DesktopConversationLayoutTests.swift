import AppKit
import SwiftUI
import XCTest
@testable import AmberMac

/// Window-level layout checks: they need the SwiftUI view tree and AppKit hosting, so they run in the
/// Xcode test target instead of the platform-independent runtime harness.
final class DesktopConversationLayoutTests: XCTestCase {
    @MainActor func testTranscriptContentWidthClampsRailAndInspectorAndPreservesOffWindowRowHeights() {
        // The fixed rail and optional 324pt inspector leave room for the 680pt transcript at the default window size.
        let detailWidth = 1180 - DesktopWorkspaceView.railWidth
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: detailWidth), 680)
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: detailWidth - 324), 680)
        // Narrow container subtracts horizontal padding (48pt) and clamps at 0.
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: 572), 524)
        XCTAssertEqual(DesktopLiveRows.contentWidth(forContainerWidth: 24), 0)

        let rowHeights = DesktopRowHeights()
        let ids = (0..<10).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            let message = DesktopMessage(id: id, role: .assistant, text: "Row \(index)")
            let layout = DesktopRowHeights.Layout(
                message: message, width: 680, fontFamily: .system, fontSize: 15,
                reasoningExpanded: nil, autoExpandThinking: false, reasoningExpandedByDefault: false,
                hidesToolCalls: false, expandedTools: []
            )
            let y = CGFloat(index) * 300
            XCTAssertTrue(rowHeights.record(id, .init(layout: layout, frame: CGRect(x: 0, y: y, width: 680, height: 280))))
            XCTAssertEqual(rowHeights.height(id, layout: layout), 280)

            let resizedLayout = DesktopRowHeights.Layout(
                message: message, width: 524, fontFamily: .system, fontSize: 15,
                reasoningExpanded: nil, autoExpandThinking: false, reasoningExpandedByDefault: false,
                hidesToolCalls: false, expandedTools: []
            )
            XCTAssertNil(rowHeights.height(id, layout: resizedLayout))
            XCTAssertEqual(rowHeights.anyHeight(id), 280)
        }

        let bottomViewport = CGRect(x: 0, y: 2400, width: 680, height: 600)
        let liveRows = DesktopLiveRows(visible: bottomViewport, rowIDs: ids, heights: rowHeights)
        // Rows near the bottom viewport (y >= 1500) are live; earlier history rows stay virtualized placeholders.
        XCTAssertFalse(liveRows.contains(0))
        XCTAssertFalse(liveRows.contains(3))
        XCTAssertTrue(liveRows.contains(8))
        XCTAssertTrue(liveRows.contains(9))
    }

    @MainActor func testRightInspectorToolbarToggleRemainsStationaryAcrossExpandAndCollapse() throws {
        let defaults = UserDefaults.standard
        let previousInspectorVisible = defaults.object(forKey: "desktop.inspector.visible")
        defer {
            if let previousInspectorVisible {
                defaults.set(previousInspectorVisible, forKey: "desktop.inspector.visible")
            } else {
                defaults.removeObject(forKey: "desktop.inspector.visible")
            }
        }
        defaults.set(true, forKey: "desktop.inspector.visible")

        let workspace = DesktopWorkspace.uiFixture()
        let root = DesktopWorkspaceView(workspace: workspace, searchRequest: 0)
            .frame(width: 1440, height: 860)
            .environment(\.colorScheme, .light)
            .tint(DesktopTheme.accent)
        let controller = NSHostingController(rootView: root)
        controller.sceneBridgingOptions = [.toolbars, .title]
        let window = NSWindow(contentViewController: controller)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.toolbarStyle = .unified
        window.setContentSize(NSSize(width: 1440, height: 860))
        window.setFrameOrigin(NSPoint(x: -20_000, y: -20_000))
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.45))

        func findSubprobe(_ id: String) throws -> (view: NSView, frameInWindow: NSRect) {
            window.contentView?.superview?.layoutSubtreeIfNeeded()
            let toolbar = try XCTUnwrap(window.toolbar)
            func search(_ root: NSView) -> NSView? {
                if root.identifier?.rawValue == id { return root }
                for child in root.subviews {
                    if let found = search(child) { return found }
                }
                return nil
            }
            for item in toolbar.items {
                guard let itemView = item.view else { continue }
                itemView.layoutSubtreeIfNeeded()
                if let probe = search(itemView) {
                    return (probe, probe.convert(probe.bounds, to: nil))
                }
            }
            XCTFail("Toolbar probe \(id) not found")
            throw CancellationError()
        }

        func findInspectorItem() throws -> (view: NSView, frameInWindow: NSRect) {
            try findSubprobe("amber.toolbar.inspectorToggle")
        }

        func findToolbarActions() throws -> (view: NSView, frameInWindow: NSRect) {
            try findSubprobe("amber.toolbar.actions")
        }

        func clickWindow(at point: NSPoint) {
            if let down = NSEvent.mouseEvent(
                with: .leftMouseDown, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0
            ), let up = NSEvent.mouseEvent(
                with: .leftMouseUp, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + 0.02, windowNumber: window.windowNumber,
                context: nil, eventNumber: 2, clickCount: 1, pressure: 0.0
            ) {
                window.sendEvent(down)
                window.sendEvent(up)
            }
        }

        // The inspector starts docked. The two toolbar actions stay in place while the panel animates.
        let initial = try findInspectorItem()
        let initialActions = try findToolbarActions()
        XCTAssertEqual(initial.view.toolTip, "隐藏右侧面板")
        XCTAssertEqual(initialActions.frameInWindow.width, 67, accuracy: 1)
        let anchorPoint = NSPoint(x: initial.frameInWindow.midX, y: initial.frameInWindow.midY)

        // Collapse using the original hit point.
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        let collapsed = try findInspectorItem()
        let collapsedActions = try findToolbarActions()
        XCTAssertEqual(collapsed.view.toolTip, "显示右侧面板")
        XCTAssertTrue(collapsed.frameInWindow.contains(anchorPoint),
                      "Expected collapsed item frame \(collapsed.frameInWindow) to contain fixed cursor point \(anchorPoint)")
        XCTAssertEqual(collapsed.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(collapsedActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
        XCTAssertEqual(collapsedActions.frameInWindow.maxX, initialActions.frameInWindow.maxX, accuracy: 1.0)

        // Open again from the same point.
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        let reexpanded = try findInspectorItem()
        let reexpandedActions = try findToolbarActions()
        XCTAssertEqual(reexpanded.view.toolTip, "隐藏右侧面板")
        XCTAssertTrue(reexpanded.frameInWindow.contains(anchorPoint))
        XCTAssertEqual(reexpanded.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(reexpandedActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
        XCTAssertEqual(reexpandedActions.frameInWindow.maxX, initialActions.frameInWindow.maxX, accuracy: 1.0)

        // Rapid mid-animation reversal (click to collapse, then reverse 90ms into the spring at the same anchorPoint).
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.09))
        let midTransition = try findInspectorItem()
        let midActions = try findToolbarActions()
        XCTAssertTrue(midTransition.frameInWindow.contains(anchorPoint))
        XCTAssertEqual(midTransition.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(midActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
        clickWindow(at: anchorPoint)
        RunLoop.main.run(until: Date().addingTimeInterval(0.85))
        let reversed = try findInspectorItem()
        let reversedActions = try findToolbarActions()
        XCTAssertEqual(reversed.view.toolTip, "隐藏右侧面板")
        XCTAssertTrue(reversed.frameInWindow.contains(anchorPoint))
        XCTAssertEqual(reversed.frameInWindow.midX, initial.frameInWindow.midX, accuracy: 1.0)
        XCTAssertEqual(reversedActions.frameInWindow.width, initialActions.frameInWindow.width, accuracy: 1)
    }

}
