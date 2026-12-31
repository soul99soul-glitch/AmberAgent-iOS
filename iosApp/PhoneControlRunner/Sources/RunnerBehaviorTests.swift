import CoreGraphics
import XCTest

// Keep regression assertions outside the long-running server's issue-suppression policy.
final class RunnerBehaviorTests: XCTestCase {
  func testFullMappedReadIsUnavailableInOrdinarySessions() {
    let request = HTTPRequest(method: "GET", path: "/source", query: ["attributes": "full"], headers: [:], body: Data())
    XCTAssertThrowsError(try RunnerTests().source(request)) { error in
      XCTAssertEqual((error as? RunnerError)?.status, 400)
    }
  }

  func testSourceMetricsKeepUnnamedParentsAndReportUnreadableChildren() throws {
    let root: NSDictionary = ["elementType": 2, "children": [
      ["elementType": 4, "children": [
        ["elementType": 1, "children": [["elementType": 9, "label": "Search", "children": []] as NSDictionary]]
      ]] as NSDictionary,
      ["elementType": 1, "children": "invalid"] as NSDictionary, NSObject()
    ] as [NSObject]]
    let tree = IPURBridge.wdaTree(forSnapshot: root, maxNodes: 50)
    let metrics = try XCTUnwrap(tree["metrics"] as? [String: Any])
    XCTAssertEqual(tree[IPURTreeNodeCountKey] as? Int, 6)
    XCTAssertEqual(metrics["Root-Children"] as? Int, 3)
    XCTAssertEqual(metrics["Windows"] as? Int, 1)
    XCTAssertEqual(metrics["Reached-Depth"] as? Int, 3)
    XCTAssertEqual(metrics["Nonarray-Children"] as? Int, 1)
    XCTAssertEqual(metrics["Child-Errors"] as? Int, 1)
    XCTAssertFalse(String(describing: metrics).contains("Search"))
  }

  func testTypingNeedsLiveFocusAndReadback() throws {
    func field(_ value: String?, focused: Bool = true) -> UINode {
      var raw: [String: Any] = ["type": "XCUIElementTypeTextField", "isFocused": focused ? "1" : "0",
                                IPURNodeAXElementKey: NSObject()]
      raw["value"] = value
      return UINode(raw: raw, parent: nil, pid: 42)
    }
    XCTAssertThrowsError(try RunnerTests.requireInputFocus(field("", focused: false), currentPID: 42)) {
      XCTAssertEqual(($0 as? RunnerError)?.code, "focus_unverified")
    }
    XCTAssertThrowsError(try RunnerTests.requireInputFocus(field(""), currentPID: 43))
    XCTAssertThrowsError(try RunnerTests.clearableCount(field(nil)))
    XCTAssertEqual(try RunnerTests.clearableCount(field("")), 0)
    XCTAssertThrowsError(try RunnerTests.checkTypedValue(before: field(""), after: nil, text: "三文鱼"))
    XCTAssertThrowsError(try RunnerTests.checkTypedValue(before: field(""), after: field("三文"), text: "三文鱼"))
    for text in ["新紮師兄", "三文鱼牛油果", "Wagas 色拉", "黑椒鸡排饭", "中文， 空格。"] {
      XCTAssertEqual(RunnerTests.mapWebDriverKeys(text), text)
      XCTAssertNoThrow(try RunnerTests.checkTypedValue(before: field("A"), after: field("A" + text), text: text))
    }
  }

  @MainActor func testAmberActAdvertisesWindowAndRefusesWrongProcessBeforeLookup() throws {
    let runner = RunnerTests()
    let headers = runner.treeHeaders([IPURTreeTruncatedKey: true], backend: "private-ax", pid: 42)
    XCTAssertEqual(headers["X-IPU-Amber-Act"], "1")
    XCTAssertEqual(headers["X-IPU-Visual-Guard"], "1")
    XCTAssertEqual(headers["X-IPU-Optional-Dismiss"], "1")
    XCTAssertEqual(headers["X-IPU-Truncated"], "1")
    let size = runner.windowSizePoints()
    XCTAssertEqual(headers["X-IPU-Window-Size"], "\(size.width)x\(size.height)")
    let request = HTTPRequest(method: "POST", path: "/amber/act", query: [:], headers: [:],
      body: HTTPResponse.encode(["action": "click", "pid": Int32.max, "bundleId": "invalid",
        "target": "type == 'XCUIElementTypeButton'", "x": 50, "y": 50, "max_nodes": 300, "budget_ms": 450]))
    let refusal = try runner.route(request)
    XCTAssertEqual(refusal.status, 404)
    XCTAssertEqual(refusal.headers["X-IPU-Dropped"], "1")
    XCTAssertNil(refusal.headers["X-IPU-Act-Completed"])
    XCTAssertNil(runner.requestTiming["Lookup"])
    XCTAssertNil(runner.requestTiming["Synthesize"])
  }

  func testAmberActRejectsMalformedInputWithoutScreenAccess() throws {
    let runner = RunnerTests()
    let request = HTTPRequest(method: "POST", path: "/amber/act", query: [:], headers: [:],
                              body: HTTPResponse.encode(["action": "click"]))
    let response = try runner.route(request)
    XCTAssertEqual(response.status, 400)
    XCTAssertEqual(response.headers["X-IPU-Dropped"], "1")
    XCTAssertTrue(runner.requestTiming.isEmpty)
  }

  func testClickRefusesMissingElementBeforeSendingAnyGesture() throws {
    let runner = RunnerTests()
    let request = HTTPRequest(method: "POST", path: "/element/missing/click", query: [:], headers: [:], body: Data())
    let response: HTTPResponse
    do { response = try XCTUnwrap(runner.routeWDA(request)) }
    catch { response = .from(error) }
    XCTAssertEqual(response.status, 404)
    XCTAssertEqual(response.headers["X-IPU-Dropped"], "1")
    XCTAssertTrue(runner.requestTiming.isEmpty)
  }

  func testClickRefusesEmptyFrameBeforeSendingAnyGesture() throws {
    let runner = RunnerTests()
    let node = UINode(raw: ["type": "XCUIElementTypeStaticText", "label": "Contact",
                            "rect": ["x": 0, "y": 0, "width": 0, "height": 0]], parent: nil, pid: 42)
    let elementID = runner.elements.register(node)
    let request = HTTPRequest(method: "POST", path: "/element/\(elementID)/click", query: [:], headers: [:], body: Data())
    let response: HTTPResponse
    do { response = try XCTUnwrap(runner.routeWDA(request)) }
    catch { response = .from(error) }
    XCTAssertEqual(response.status, 500)
    XCTAssertEqual(response.headers["X-IPU-Dropped"], "1")
    XCTAssertTrue(runner.requestTiming.isEmpty)
  }

  func testLongPressCannotFallBackToSingleTap() throws {
    func path(_ duration: Int) throws -> [[[String: Any]]] {
      try W3CActions.pointerPaths([
        ["type": "pointerMove", "x": 120, "y": 180],
        ["type": "pointerDown"], ["type": "pause", "duration": duration], ["type": "pointerUp"],
      ]) { _ in .zero }
    }
    XCTAssertEqual(W3CActions.singleTapFallbackPoint(try path(0)), CGPoint(x: 120, y: 180))
    for duration in [300, 750, 3000] {
      XCTAssertNil(W3CActions.singleTapFallbackPoint(try path(duration)), "A synthesized hold failure must not become a tap")
    }
  }

  func testIslandSwipeThrottlesByForegroundAppAndDisarmsOnShutdown() throws {
    let runner = RunnerTests()
    XCTAssertTrue(runner.beginIslandSwipe(foregroundPID: 1, now: 10))
    XCTAssertFalse(runner.beginIslandSwipe(foregroundPID: 1, now: 11))
    XCTAssertTrue(runner.beginIslandSwipe(foregroundPID: 1, now: 11.51))
    XCTAssertTrue(runner.beginIslandSwipe(foregroundPID: 2, now: 12))

    let stopping = RunnerTests()
    let shutdown = HTTPRequest(method: "POST", path: "/shutdown", query: [:], headers: [:], body: Data())
    XCTAssertNil(stopping.inlineResponse(shutdown))
    XCTAssertFalse(stopping.beginIslandSwipe(foregroundPID: 1, now: 10))
    let missingTarget = HTTPRequest(method: "POST", path: "/amber/collapse-island", query: [:], headers: [:], body: Data())
    XCTAssertThrowsError(try stopping.route(missingTarget))
  }

  func testExpandedIslandCollapseMatchesOnlyTheFullWidthTopPill() throws {
    func node(_ type: String, _ label: String?, x: Int, y: Int, width: Int, height: Int,
              _ children: [[String: Any]] = []) -> [String: Any] {
      var raw: [String: Any] = ["type": type, "rect": ["x": x, "y": y, "width": width, "height": height],
                                "children": children]
      if let label { raw["label"] = label }
      return raw
    }
    func springBoard(_ children: [[String: Any]]) -> UINode {
      UINode(raw: node("XCUIElementTypeApplication", nil, x: 0, y: 0, width: 402, height: 874, children),
             parent: nil, pid: 1)
    }
    func title(y: Int) -> [String: Any] { node("XCUIElementTypeStaticText", "Amber", x: 78, y: y, width: 90, height: 24) }
    let screen = CGSize(width: 402, height: 874)

    // Hardware screenshot: the expanded island spans x 12...390, y 12...103.
    let expanded = springBoard([node("XCUIElementTypeOther", nil, x: 12, y: 12, width: 378, height: 91, [title(y: 30)])])
    let swipe = try XCTUnwrap(ExpandedIsland.collapseSwipe(springBoard: expanded, title: "Amber", screen: screen))
    XCTAssertEqual(swipe.from.x, 201)
    XCTAssertEqual(swipe.from.y, 75.7, accuracy: 0.01)
    XCTAssertEqual(swipe.to, CGPoint(x: 201, y: 4))

    for label in ["Amber 正在接收回复", "Amber 正在执行工具", "Amber 正在操作手机",
                  "Amber Receiving response", "Amber Running tool"] {
      let pill = springBoard([node("XCUIElementTypeButton", label, x: 12, y: 12, width: 378, height: 91, [
        node("XCUIElementTypeButton", "停止", x: 310, y: 30, width: 50, height: 50),
      ])])
      XCTAssertNotNil(ExpandedIsland.collapseSwipe(springBoard: pill, title: "Amber", screen: screen, over: CGPoint(x: 90, y: 65)))
      XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: pill, title: "Amber", screen: screen, over: CGPoint(x: 90, y: 110)))
    }

    let compact = springBoard([node("XCUIElementTypeOther", "Amber", x: 140, y: 11, width: 122, height: 37)])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: compact, title: "Amber", screen: screen))
    let banner = springBoard([node("XCUIElementTypeOther", "Amber, 新消息", x: 8, y: 58, width: 386, height: 80)])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: banner, title: "Amber", screen: screen))
    let iconLabel = springBoard([node("XCUIElementTypeOther", nil, x: 12, y: 12, width: 378, height: 91, [
      node("XCUIElementTypeIcon", "Amber", x: 20, y: 20, width: 64, height: 64, [title(y: 70)]),
    ])])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: iconLabel, title: "Amber", screen: screen))
    let otherApp = springBoard([node("XCUIElementTypeOther", "音乐", x: 12, y: 12, width: 378, height: 91)])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: otherApp, title: "Amber", screen: screen))
    for label in ["Amber Music", "Amberly"] {
      let similar = springBoard([node("XCUIElementTypeOther", label, x: 12, y: 12, width: 378, height: 91)])
      XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: similar, title: "Amber", screen: screen))
    }
    let coveredCenter = springBoard([node("XCUIElementTypeOther", "Amber", x: 12, y: 12, width: 378, height: 91, [
      node("XCUIElementTypeButton", "取消", x: 178, y: 35, width: 46, height: 46),
    ])])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: coveredCenter, title: "Amber", screen: screen))
    let fallback = try XCTUnwrap(ExpandedIsland.collapseSwipe(springBoard: coveredCenter, title: "Amber", screen: screen, allowFallback: true))
    XCTAssertFalse(CGRect(x: 178, y: 35, width: 46, height: 46).contains(fallback.from))
    XCTAssertFalse(ExpandedIsland.summary(coveredCenter).contains("取消"))
    XCTAssertNotNil(ExpandedIsland.ownedPill(springBoard: coveredCenter, title: "Amber", screen: screen))
    XCTAssertNil(ExpandedIsland.ownedPill(springBoard: compact, title: "Amber", screen: screen))
    let blocked = springBoard([node("XCUIElementTypeOther", "Amber", x: 12, y: 12, width: 378, height: 91, [
      node("XCUIElementTypeButton", "secret", x: 12, y: 12, width: 378, height: 91)
    ])])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: blocked, title: "Amber", screen: screen, allowFallback: true))
    for reason in ["still_expanded", "not_owned", "unsafe_target", "probe_unavailable", "snapshot_failed", "gesture_failed", "throttled"] {
      XCTAssertFalse(ExpandedIsland.allowsTap(after: reason))
    }
    XCTAssertTrue(ExpandedIsland.allowsTap(after: "collapsed"))
    XCTAssertTrue(ExpandedIsland.allowsTap(after: "not_present"))
    let offscreen = springBoard([node("XCUIElementTypeOther", "Amber", x: 12, y: -45, width: 378, height: 91)])
    XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: offscreen, title: "Amber", screen: screen))
  }

  private func axNode(_ type: String, _ label: String?, _ rect: [Int], _ children: [[String: Any]] = []) -> [String: Any] {
    var raw: [String: Any] = ["type": "XCUIElementType" + type, "children": children,
                              "rect": ["x": rect[0], "y": rect[1], "width": rect[2], "height": rect[3]]]
    if let label { raw["label"] = label }
    return raw
  }

  @MainActor func testIslandPointHitWorksOnIOS() throws {
    let center = RunnerTests().screenCenter()
    let hit = try XCTUnwrap(IPURBridge.accessibilityElement(at: center))
    let pid = IPURBridge.pid(forAXElement: hit)
    XCTAssertGreaterThan(pid, 0)
    XCTAssertEqual(pid, IPURBridge.islandHitPID(at: center))
  }

  func testVisualGestureRejectsUnsafeOrUnverifiableTargetsBeforeDispatch() throws {
    let point = CGPoint(x: 160.8, y: 109.25)
    let end = CGPoint(x: 180, y: 300)
    func node(_ type: String, _ rect: [Int] = [0, 0, 402, 874]) -> UINode {
      UINode(raw: axNode(type, nil, rect), parent: nil, pid: 42)
    }
    var pid: Int32 = 42
    var finalPID: Int32 = 42
    var alerts: String? = "0"
    var hit: (Int32, UINode?)? = (42, node("Other"))
    var tree: UINode? = node("Application")
    var points = [point]
    func check(_ code: String? = nil, line: UInt = #line) throws {
      do {
        try RunnerTests.validateVisualGesture(expected: 42, pid: pid, points: points,
          alerts: { alerts }, hitAt: { _ in hit }, root: { tree }, currentPID: { finalPID })
        XCTAssertNil(code, "Expected refusal", line: line)
      } catch let error as RunnerError {
        let response = HTTPResponse.from(error)
        XCTAssertEqual(response.status, 409, line: line)
        XCTAssertEqual(response.headers["X-IPU-Dropped"], "1", line: line)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: response.body) as? [String: [String: String]])
        XCTAssertEqual(body["value"]?["error"], code, line: line)
        XCTAssertFalse(error.message.isEmpty, line: line)
        if code == "hit_test_unavailable" { XCTAssertFalse(error.message.contains("弹窗"), line: line) }
      }
    }
    try check()
    pid = 7
    try check("foreground_app_changed")
    pid = 42
    finalPID = 7
    try check("foreground_app_changed")
    finalPID = 42
    alerts = nil
    try check("alert_state_unverifiable")
    alerts = "1"
    try check("system_alert_present")
    alerts = "0"
    points = []
    try check("hit_test_unavailable")
    points = [point]
    hit = nil
    try check("hit_test_unavailable")
    hit = (0, nil)
    try check("hit_test_unavailable")
    hit = (7, nil)
    try check("target_obscured_by_other_app")
    hit = (42, nil)
    try check("hit_test_unavailable")
    hit = (42, node("Other", [0, 0, 20, 20]))
    try check("hit_test_unavailable")
    hit = (42, node("Alert"))
    try check("system_alert_present")
    hit = (42, node("SecureTextField"))
    try check("secure_input_detected")
    hit = (42, node("Other"))
    tree = nil
    try check("accessibility_tree_unavailable")
    tree = node("Alert")
    try check("system_alert_present")
    tree = UINode(raw: axNode("Application", nil, [0, 0, 402, 874], [
      axNode("SecureTextField", nil, [160, 290, 100, 40])
    ]), parent: nil, pid: 42)
    try check()
    points.append(end)
    try check("secure_input_detected")
  }

  func testAlertScanRequiresSpringBoardAndChecksOtherAppsEvenAfterFailedRead() {
    let alert = RunnerTests.FoundAlert(node: [:], pid: 9, text: "Test", buttons: [])
    func scan(board: Int32? = 1, unreadable: Set<Int32>, background: Set<Int32> = [],
              present: Int32? = nil) -> RunnerTests.FoundAlert?? {
      RunnerTests.scanOtherAlerts(target: 42, springBoard: board, active: [42, 7, 9], scan: true,
        read: { pid in
          XCTAssertNotEqual(pid, 42)
          if unreadable.contains(pid) { return nil }
          return .some(pid == present ? alert : nil)
        }, isBackground: { background.contains($0) })
    }
    guard case .some(.none) = scan(unreadable: [7], background: [7]) else {
      return XCTFail("An unreadable background process must not block a safe tap")
    }
    XCTAssertTrue(scan(board: nil, unreadable: []) == nil)
    XCTAssertTrue(scan(unreadable: [1], background: [1]) == nil)
    XCTAssertTrue(scan(unreadable: [7]) == nil)
    guard case .some(.some(_)) = scan(unreadable: [7], present: 9) else {
      return XCTFail("A real alert must take precedence over an unknown scan")
    }
  }

  func testIslandRequiresAmberTaskTitleEvenWhenAnotherBannerHasButtons() {
    let screen = CGSize(width: 402, height: 874)
    func board(_ label: String, controls: Bool = false) -> UINode {
      let buttons = controls ? [axNode("Button", "Cancel", [306, 36, 44, 44])] : []
      let banner = axNode("Other", label, [12, 12, 378, 91], buttons)
      return UINode(raw: axNode("Application", nil, [0, 0, 402, 874], [banner]), parent: nil, pid: 39)
    }
    for label in ["Amber 后台生成", "Amber 后台生成，正在接收回复", "Amber background generation",
                  "Amber, 正在操作手机", "Amber 正在操作手机"] {
      XCTAssertNotNil(ExpandedIsland.collapseSwipe(springBoard: board(label), title: "Amber", screen: screen), label)
    }
    for label in ["Amber Music", "Amber, 新消息", "Amberly", "Music"] {
      XCTAssertNil(ExpandedIsland.collapseSwipe(springBoard: board(label, controls: true),
                                               title: "Amber", screen: screen), label)
    }
  }

  func testIslandIgnoresStatusBarReturnLabelAndUsesVisiblePillBounds() {
    let screen = CGSize(width: 402, height: 874)
    let back = axNode("StatusBar", nil, [0, 0, 402, 62], [axNode("Button", "Amber", [8, 28, 80, 28])])
    let island = axNode("Other", "Amber 正在操作手机", [12, 12, 378, 91])
    func board(_ child: [String: Any]) -> UINode {
      let wrapper = axNode("Other", nil, [0, 0, 374, 160], [child])
      return UINode(raw: axNode("Application", nil, [0, 0, 402, 874], [wrapper]), parent: nil, pid: 39)
    }
    XCTAssertNil(ExpandedIsland.ownedPill(springBoard: board(back), title: "Amber", screen: screen))
    XCTAssertEqual(ExpandedIsland.ownedPill(springBoard: board(island), title: "Amber", screen: screen)?.rect.maxY, 103)
  }

  func testIslandAcceptsOnlyTheProgressHostOfTheAmberLiveActivity() {
    // iPhone 18 Pro: the SpringBoard wrapper and the touch receiver have different PIDs.
    let bundle = "com.apple.ActivityProgress.ActivityProgressUI"
    let identifier = "jindo-container-view:1,client-identifier:\(bundle),element-identifier:systemApertureElementIdentifierLiveActivity"
    let label = "Amber, 正在操作手机, 取消"
    func plan(_ hitBundle: String, _ container: String, _ text: String) -> ExpandedIsland.Plan {
      let frame = [14, 14, 374, 90]
      let pill = axNode("Other", text, frame)
      var wrapper = axNode("Other", nil, frame, [pill])
      wrapper["rawIdentifier"] = container
      let raw = axNode("Application", nil, [0, 0, 402, 874], [wrapper])
      return ExpandedIsland.plan(probePID: 55, probeBundle: hitBundle, foregroundPID: 42, boardPID: 39,
                                 screen: CGSize(width: 402, height: 874), over: nil) {
        UINode(raw: raw, parent: nil, pid: 39)
      }
    }
    XCTAssertEqual(plan(bundle, identifier, label),
                   .swipe(from: CGPoint(x: 201, y: 77), to: CGPoint(x: 201, y: 4), hostPID: 55))
    XCTAssertEqual(plan("app.other", identifier, label), .stop("unsafe_target"))
    XCTAssertEqual(plan(bundle, "client-identifier:\(bundle)", label), .stop("unsafe_target"))
    XCTAssertEqual(plan(bundle, identifier.replacingOccurrences(of: bundle, with: "app.other"), label),
                   .stop("unsafe_target"))
    XCTAssertEqual(plan(bundle, identifier, "Music, 正在操作手机, 取消"), .stop("not_owned"))
  }

  func testIslandDoesNotSwipeThroughAnotherSpringBoardBanner() {
    let screen = CGSize(width: 402, height: 874)
    let island = axNode("Other", "Amber 正在操作手机", [12, 12, 378, 91])
    let notification = axNode("Other", "Messages", [8, 58, 386, 80])
    let tree = UINode(raw: axNode("Application", nil, [0, 0, 402, 874], [island, notification]),
                      parent: nil, pid: 39)
    XCTAssertEqual(ExpandedIsland.plan(probePID: 39, foregroundPID: 42, boardPID: 39,
                                       screen: screen, over: nil) { tree }, .stop("unsafe_target"))
  }

  func testIslandMissingPointHitNeedsOwnedTreeAndTopTapNeedsPositiveEvidence() {
    let screen = CGSize(width: 402, height: 874)
    let point = CGPoint(x: 120, y: 86)
    func plan(_ hit: Int32, _ label: String?, over target: CGPoint? = nil) -> ExpandedIsland.Plan {
      ExpandedIsland.plan(probePID: hit, foregroundPID: 42, boardPID: 39, screen: screen, over: target) {
        guard let label else { return nil }
        let banner = axNode("Other", label, [12, 12, 378, 91])
        return UINode(raw: axNode("Application", nil, [0, 0, 402, 874], [banner]), parent: nil, pid: 39)
      }
    }
    let owned = plan(39, "Amber", over: point)
    guard case .swipe = owned else { return XCTFail("Expected a safe swipe candidate") }
    XCTAssertEqual(plan(0, "Amber 后台生成", over: point), owned)
    XCTAssertEqual(plan(0, "Music", over: point), .stop("probe_unavailable"))
    XCTAssertEqual(plan(0, nil), .stop("snapshot_failed"))
    XCTAssertEqual(plan(39, "Music"), .stop("not_owned"))
    XCTAssertEqual(plan(39, "Amber", over: CGPoint(x: 120, y: 125)), .stop("not_owned"))
    XCTAssertEqual(plan(43, "Amber", over: point), .stop("unsafe_target"))
    XCTAssertEqual(plan(42, nil, over: point), .stop("not_present"))
  }

  func testOcclusionRefusesOnlyOnPositiveEvidence() throws {
    let screen = CGSize(width: 402, height: 874)
    // Hardware, 小米办公: the chat's "发送" under the group settings page.
    let send = UINode(raw: axNode("Other", "发送", [317, 229, 80, 46], [axNode("StaticText", "发送", [317, 242, 80, 19])]),
                      parent: nil, pid: 7)
    let settingsRow = UINode(raw: axNode("Cell", "群成员", [16, 200, 370, 98]), parent: nil, pid: 7)
    XCTAssertNotNil(Occlusion.blocker(target: send, hit: settingsRow, hitIsOtherApp: false, screen: screen))

    let ownLabel = UINode(raw: axNode("StaticText", "发送", [317, 242, 80, 19]), parent: nil, pid: 7)
    XCTAssertNil(Occlusion.blocker(target: send, hit: ownLabel, hitIsOtherApp: false, screen: screen),
                 "a hit inside the target reaches it")
    // The hit test answers the accessible cell around a label: an ancestor, however large.
    let row = UINode(raw: axNode("Cell", "张三", [16, 300, 370, 60], [axNode("StaticText", "张三", [72, 310, 80, 19])]),
                     parent: nil, pid: 7)
    let name = try XCTUnwrap(row.children.first)
    let rowHit = UINode(raw: axNode("Cell", "张三", [16, 300, 370, 60]), parent: nil, pid: 7)
    XCTAssertNil(Occlusion.blocker(target: name, ancestors: [row], hit: rowHit, hitIsOtherApp: false, screen: screen))
    XCTAssertNotNil(Occlusion.blocker(target: name, hit: rowHit, hitIsOtherApp: false, screen: screen),
                    "without the ancestor chain the large row is not evidence of reaching the label")
    // Web content answers from WebContent: not another app, judged by geometry.
    XCTAssertNil(Occlusion.blocker(target: send, hit: ownLabel, hitIsOtherApp: false, screen: screen))
    XCTAssertNotNil(Occlusion.blocker(target: send, hit: settingsRow, hitIsOtherApp: true, screen: screen),
                    "SpringBoard or another app on top")
    let canvas = UINode(raw: axNode("Other", nil, [0, 0, 402, 874]), parent: nil, pid: 7)
    XCTAssertNil(Occlusion.blocker(target: send, hit: canvas, hitIsOtherApp: false, screen: screen),
                 "unlabeled container: no evidence")
    let watermark = UINode(raw: axNode("Other", "李晨 3791", [0, 0, 402, 874]), parent: nil, pid: 7)
    XCTAssertNil(Occlusion.blocker(target: send, hit: watermark, hitIsOtherApp: false, screen: screen),
                 "a labeled full-screen layer is everywhere: no evidence")
    let empty = UINode(raw: axNode("Other", "x", [0, 0, 0, 0]), parent: nil, pid: 7)
    XCTAssertNil(Occlusion.blocker(target: send, hit: empty, hitIsOtherApp: false, screen: screen),
                 "an unreadable hit lets the tap through")
  }

  func testOcclusionRecognizesTheRegisteredAncestorAfterScrolling() throws {
    var registeredRow = axNode("Cell", "张三", [16, 1100, 370, 60], [
      axNode("StaticText", "张三", [72, 1110, 80, 19]),
    ])
    registeredRow[IPURNodeAXElementKey] = NSString(string: "row-identity")
    let root = UINode(raw: registeredRow, parent: nil, pid: 7)
    let registry = ElementRegistry()
    let id = registry.register(try XCTUnwrap(root.children.first))
    let ancestors = RunnerTests.ancestors(of: try XCTUnwrap(registry.node(id)))
    let target = UINode(raw: axNode("StaticText", "张三", [72, 310, 80, 19]), parent: nil, pid: 7)
    var currentRow = axNode("Cell", "张三", [16, 300, 370, 60])
    currentRow[IPURNodeAXElementKey] = NSString(string: "row-identity")
    let hit = UINode(raw: currentRow, parent: nil, pid: 7)
    let screen = CGSize(width: 402, height: 874)

    XCTAssertNil(Occlusion.blocker(target: target, ancestors: ancestors, hit: hit,
                                  hitIsOtherApp: false, screen: screen),
                 "the same AX ancestor remains reachable after its frame changes")

    currentRow[IPURNodeAXElementKey] = NSString(string: "covering-row-identity")
    let coveringRow = UINode(raw: currentRow, parent: nil, pid: 7)
    XCTAssertNotNil(Occlusion.blocker(target: target, ancestors: ancestors, hit: coveringRow,
                                     hitIsOtherApp: false, screen: screen),
                    "a different row still blocks the label despite matching text and frame")
  }

  func testCoveredPagesMarksThePageUnderThePushedOne() throws {
    // The hidden chat page: its scroll view is the near-full-screen node; the input bar with
    // "发送" is a sibling, so the whole branch below the navigation container must be marked.
    let chat = axNode("Other", nil, [0, 0, 402, 874], [
      axNode("Table", nil, [0, 100, 402, 640], [axNode("Cell", "李晨: 你好", [0, 120, 402, 60])]),
      axNode("Other", nil, [0, 740, 402, 134], [
        axNode("TextView", nil, [16, 758, 337, 22]), axNode("Button", "发送", [350, 752, 44, 34]),
      ]),
    ])
    let settings = axNode("Other", nil, [0, 0, 402, 874], [
      axNode("Table", nil, [0, 100, 402, 774], [axNode("Cell", "群成员", [16, 200, 370, 98])]),
    ])
    let raw = axNode("Application", "小米办公Pro", [0, 0, 402, 874], [axNode("Window", nil, [0, 0, 402, 874], [chat, settings])])
    let root = UINode(raw: raw, parent: nil, pid: 7)
    let screen = CGSize(width: 402, height: 874)
    let pages = CoveredPages.pages(root, screen: screen)
    XCTAssertEqual(pages, [[0, 0, 0], [0, 1, 0]])

    let hit = UINode(raw: axNode("Cell", "群成员", [16, 200, 370, 98]), parent: nil, pid: 7)
    let covered = try XCTUnwrap(CoveredPages.covered(root, pages: pages, hits: [hit, hit]))
    XCTAssertEqual(covered.branches, [[0, 0]], "the branch splitting off below the shared container")
    let marked = UINode(raw: CoveredPages.marking(raw, covered: covered.branches), parent: nil, pid: 7)
    let coveredLabels = marked.descendants().filter { $0.attributes["isCovered"] as? String == "1" }.compactMap(\.label)
    XCTAssertEqual(coveredLabels, ["李晨: 你好", "发送"], "the hidden page's input bar is covered too")
    XCTAssertFalse(marked.descendants().contains { $0.label == "群成员" && $0.attributes["isCovered"] != nil })

    let chatPage = try XCTUnwrap(CoveredPages.node(root, at: [0, 0]))
    XCTAssertEqual(CoveredPages.samples(chatPage, within: covered.top, screen: screen).compactMap(\.label),
                   ["李晨: 你好", "发送"])
    XCTAssertTrue(CoveredPages.samples(chatPage, within: CGRect(x: 0, y: 500, width: 402, height: 200), screen: screen).isEmpty,
                  "samples come from under the top page only")

    XCTAssertNil(CoveredPages.covered(root, pages: pages, hits: []), "no probe evidence, nothing marked")
    let chatHit = UINode(raw: axNode("Cell", "李晨: 你好", [0, 120, 402, 60]), parent: nil, pid: 7)
    XCTAssertNil(CoveredPages.covered(root, pages: pages, hits: [hit, chatHit]), "a tie marks nothing")
  }

  func testGuardedAlertRequiresSameDialogAndOneExactButton() {
    let body: [String: Any] = ["expected_text": "允许访问？", "expected_pid": 42,
                               "expected_buttons": ["不允许", "允许"], "name": "允许"]
    XCTAssertEqual(AlertMatch.guardedButtonIndex(body: body, text: "允许访问？", pid: 42,
                                                buttons: ["不允许", "允许"]), 1)
    XCTAssertNil(AlertMatch.guardedButtonIndex(body: body, text: "允许通知？", pid: 42, buttons: ["不允许", "允许"]))
    XCTAssertNil(AlertMatch.guardedButtonIndex(body: body, text: "允许访问？", pid: 43, buttons: ["不允许", "允许"]))
    XCTAssertNil(AlertMatch.guardedButtonIndex(body: body, text: "允许访问？", pid: 42, buttons: ["允许", "不允许"]))
    let duplicate: [String: Any] = ["expected_text": "选择", "expected_pid": 42,
                                   "expected_buttons": ["允许", "允许"], "name": "允许"]
    XCTAssertNil(AlertMatch.guardedButtonIndex(body: duplicate, text: "选择", pid: 42, buttons: ["允许", "允许"]))
  }

}
