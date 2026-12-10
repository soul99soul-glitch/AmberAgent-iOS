import Foundation
import XCTest
@testable import AmberPhoneControl

final class PhoneControlSpeedupTests: XCTestCase {
    private let token = String(repeating: "a", count: 64)

    func testPerformancePolicyCoversAllTenHeavyListAppsAndTieredSettleBudgets() {
        let requiredHeavyBundles = [
            "com.tencent.xin",
            "com.xingin.discover",
            "com.taobao.taobao4iphone",
            "com.ss.iphone.ugc.Aweme",
            "com.xunmeng.pinduoduo",
            "com.360buy.jdmobile",
            "com.meituan.imeituan",
            "tv.danmaku.bilianime",
            "com.sina.weibo",
            "com.alipay.iphoneclient",
        ]
        for bundleID in requiredHeavyBundles {
            XCTAssertTrue(PhoneControlPerformancePolicy.isHeavyListApp(bundleID), "\(bundleID) should be heavy-list")
            XCTAssertEqual(
                PhoneControlPerformancePolicy.effectiveMaxNodes(requested: 1_000, bundleID: bundleID, isFirstReadAfterLaunch: false),
                300
            )
        }
        XCTAssertFalse(PhoneControlPerformancePolicy.isHeavyListApp("com.apple.Preferences"))
        XCTAssertEqual(
            PhoneControlPerformancePolicy.effectiveMaxNodes(requested: 1_000, bundleID: "com.apple.Preferences", isFirstReadAfterLaunch: true),
            300,
            "First read after launch should cap at 300 nodes"
        )
        XCTAssertEqual(
            PhoneControlPerformancePolicy.effectiveMaxNodes(requested: 1_000, bundleID: "com.apple.Preferences", isFirstReadAfterLaunch: false),
            1_000
        )

        // Action-tiered settle budgets
        XCTAssertEqual(PhoneControlPerformancePolicy.settleBudgetMs(for: .type(ref: "r1", text: "hi")), 250)
        XCTAssertEqual(PhoneControlPerformancePolicy.settleBudgetMs(for: .tap(ref: "r1")), 450)
        XCTAssertEqual(PhoneControlPerformancePolicy.settleBudgetMs(for: .swipe(ref: "r1", direction: .up)), 600)
        XCTAssertEqual(PhoneControlPerformancePolicy.settleBudgetMs(for: .launch(bundleID: "com.tencent.xin")), 900)

        // Adaptive settle skip threshold
        XCTAssertFalse(PhoneControlPerformancePolicy.shouldSkipSettle(lastTreeDurationMs: nil, settleBudgetMs: 450))
        XCTAssertFalse(PhoneControlPerformancePolicy.shouldSkipSettle(lastTreeDurationMs: 200, settleBudgetMs: 450))
        XCTAssertTrue(PhoneControlPerformancePolicy.shouldSkipSettle(lastTreeDurationMs: 360, settleBudgetMs: 450))
    }

    func testClientUsesHTTPKeepAliveAndCapsHeavyListAppTreeTo300Nodes() async throws {
        let mock = PathRoutedFixture { request in
            switch request.url?.path {
            case "/wda/activeAppInfo":
                return .json(#"{"value":{"bundleId":"com.tencent.xin","pid":99}}"#)
            case "/source":
                return .json(Fixture.tree, headers: ["X-IPU-Pid": "99", "X-IPU-Backend": "private-ax", "X-IPU-Truncated": "0"])
            default:
                return .failure(.badServerResponse)
            }
        }
        let client = try PhoneRunnerClient(
            token: token,
            allowedBundleIDs: ["com.tencent.xin"],
            port: mock.port,
            sessionConfiguration: mock.configuration
        )

        _ = try await client.observe(maxNodes: 1_000)

        let sourceReq = try XCTUnwrap(mock.recorded.first { $0.url.path == "/source" })
        XCTAssertEqual(sourceReq.url.query, "format=json&max_nodes=300")
        XCTAssertEqual(sourceReq.connectionHeader?.lowercased(), "keep-alive")
    }

    func testFirstReadAfterLaunchUsesLightweight300TreeAndFullTreeTimeoutFallsBackTo300() async throws {
        let sourceCall = LockedCounter()
        let mock = PathRoutedFixture { request in
            switch request.url?.path {
            case "/wda/apps/activate":
                return .json(#"{"value":{}}"#)
            case "/wda/activeAppInfo":
                return .json(#"{"value":{"bundleId":"com.example.normal","pid":55}}"#)
            case "/source":
                let call = sourceCall.increment()
                if call == 2 {
                    // Simulate 2.0s hard timeout on full-tree request -> client must retry with max_nodes=300.
                    return .failure(.timedOut)
                }
                return .json(Fixture.tree, headers: ["X-IPU-Pid": "55", "X-IPU-Backend": "private-ax", "X-IPU-Truncated": "0"])
            default:
                return .failure(.badServerResponse)
            }
        }
        let client = try PhoneRunnerClient(
            token: token,
            allowedBundleIDs: ["com.example.normal"],
            port: mock.port,
            sessionConfiguration: mock.configuration
        )

        let launchResult = await client.act(.launch(bundleID: "com.example.normal"))
        XCTAssertEqual(launchResult, .completed)

        // 1st read after launch -> 300 nodes automatically
        _ = try await client.observe(maxNodes: 1_000)
        // 2nd read -> tries 1000 with 2.0s hard timeout, times out, falls back to 300 nodes automatically!
        _ = try await client.observe(maxNodes: 1_000)

        let sourceRequests = mock.recorded.filter { $0.url.path == "/source" }
        XCTAssertEqual(sourceRequests.count, 3)
        XCTAssertEqual(sourceRequests[0].url.query, "format=json&max_nodes=300")
        XCTAssertEqual(sourceRequests[1].url.query, "format=json&max_nodes=1000")
        XCTAssertEqual(sourceRequests[1].timeoutInterval, 2.0, accuracy: 0.01)
        XCTAssertEqual(sourceRequests[2].url.query, "format=json&max_nodes=300")
    }

    func testAdaptiveSettleSkipWhenPreviousTreeDurationApproachesSettleWindow() async throws {
        let mock = PathRoutedFixture { request in
            switch request.url?.path {
            case "/wda/activeAppInfo":
                return .json(#"{"value":{"bundleId":"com.example.slow","pid":77}}"#)
            case "/source":
                return .json(
                    Fixture.tree,
                    headers: [
                        "X-IPU-Pid": "77",
                        "X-IPU-Backend": "private-ax",
                        "X-IPU-Truncated": "0",
                        "X-IPU-Ms": "420.0",
                    ]
                )
            case "/wda/settle":
                XCTFail("Adaptive settle skip should have skipped /wda/settle when last tree took 420ms for 450ms budget")
                return .failure(.timedOut)
            default:
                return .failure(.badServerResponse)
            }
        }
        let client = try PhoneRunnerClient(
            token: token,
            allowedBundleIDs: ["com.example.slow"],
            port: mock.port,
            sessionConfiguration: mock.configuration
        )

        // First observe records X-IPU-Ms = 420ms
        _ = try await client.observe(maxNodes: 300)
        let recordedDuration = await client.lastTreeDurationMs(for: "com.example.slow")
        XCTAssertGreaterThanOrEqual(recordedDuration ?? 0, 420)

        // Second observe with settleBudgetMs = 450ms should skip /wda/settle (420 >= 450 * 0.75)
        let second = try await client.observe(maxNodes: 300, settleBudgetMs: 450)
        XCTAssertNil(second.screenStability)
        XCTAssertEqual(mock.recorded.filter { $0.url.path == "/wda/settle" }.count, 0)
    }

    func testObserveWithScreenshotFetchesTreeAndScreenshotConcurrentlyAndReusesChangedSettleTree() async throws {
        let sourceCount = LockedCounter()
        let mock = PathRoutedFixture { request in
            switch request.url?.path {
            case "/wda/activeAppInfo":
                return .json(#"{"value":{"bundleId":"app.test","pid":42}}"#)
            case "/wda/settle":
                return .json(#"{"value":{"stable":true,"blank":false,"waited_ms":80,"frames":3,"changed_px":240,"capture_ms":4,"budget_ms":450}}"#)
            case "/source":
                _ = sourceCount.increment()
                return .json(Fixture.tree, headers: ["X-IPU-Pid": "42", "X-IPU-Backend": "private-ax", "X-IPU-Truncated": "0"])
            case "/window/size":
                return .json(#"{"value":{"width":402,"height":874}}"#)
            case "/screenshot":
                return .json("{\"value\":\"\(Fixture.png.base64EncodedString())\"}")
            default:
                return .failure(.badServerResponse)
            }
        }
        let client = try PhoneRunnerClient(
            token: token,
            allowedBundleIDs: ["app.test"],
            port: mock.port,
            sessionConfiguration: mock.configuration
        )

        // 1. Concurrent tree + screenshot in a single operation
        let pair = try await client.observeWithScreenshot(maxNodes: 500)
        XCTAssertEqual(pair.observation.observationID, pair.screenshot.observationID)
        XCTAssertEqual(pair.screenshot.width, 402)
        XCTAssertEqual(pair.screenshot.height, 874)
        XCTAssertEqual(pair.screenshot.data, Fixture.png)
        XCTAssertEqual(sourceCount.value, 1)

        // 2. Post-settle changed observation reuse avoids duplicate /source read
        let settled = try await client.observe(maxNodes: 500, includeScreenSize: true, settleBudgetMs: 450)
        XCTAssertEqual(sourceCount.value, 2)
        let reused = try await client.observe(maxNodes: 500, includeScreenSize: true)
        XCTAssertEqual(reused.observationID, settled.observationID)
        XCTAssertEqual(sourceCount.value, 2, "Immediate back-to-back observe after changed settle should reuse tree")
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}

// MARK: - Path-Routed Thread-Safe Test Fixture

private final class PathRoutedFixture: @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let url: URL
        let method: String
        let connectionHeader: String?
        let timeoutInterval: TimeInterval
    }

    struct StubReply: Sendable {
        let data: Data
        let status: Int
        let headers: [String: String]
        let error: URLError.Code?

        static func json(_ text: String, status: Int = 200, headers: [String: String] = [:]) -> StubReply {
            StubReply(data: Data(text.utf8), status: status, headers: headers, error: nil)
        }

        static func failure(_ error: URLError.Code) -> StubReply {
            StubReply(data: Data(), status: 0, headers: [:], error: error)
        }
    }

    let port: UInt16
    private let lock = NSLock()
    private let handler: @Sendable (URLRequest) -> StubReply
    private var _recorded: [RecordedRequest] = []
    var recorded: [RecordedRequest] { lock.withLock { _recorded } }

    var configuration: URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [PathRoutedProtocol.self]
        return config
    }

    init(handler: @escaping @Sendable (URLRequest) -> StubReply) {
        self.handler = handler
        self.port = PathRoutedProtocol.nextPort()
        PathRoutedProtocol.register(self)
    }

    func respond(to request: URLRequest) -> StubReply {
        lock.withLock {
            _recorded.append(RecordedRequest(
                url: request.url!,
                method: request.httpMethod ?? "GET",
                connectionHeader: request.value(forHTTPHeaderField: "Connection"),
                timeoutInterval: request.timeoutInterval
            ))
        }
        return handler(request)
    }
}

private final class PathRoutedProtocol: URLProtocol, @unchecked Sendable {
    private final class State: @unchecked Sendable {
        let lock = NSLock()
        var nextPortNumber: UInt16 = 31_000
        var registry: [UInt16: PathRoutedFixture] = [:]
    }
    private static let state = State()

    static func nextPort() -> UInt16 {
        state.lock.withLock {
            state.nextPortNumber += 1
            return state.nextPortNumber
        }
    }

    static func register(_ fixture: PathRoutedFixture) {
        state.lock.withLock { state.registry[fixture.port] = fixture }
    }

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "127.0.0.1"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let fixture = Self.state.lock.withLock {
            request.url?.port.flatMap { Self.state.registry[UInt16($0)] }
        }
        guard let fixture else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
            return
        }
        let reply = fixture.respond(to: request)
        if let error = reply.error {
            client?.urlProtocol(self, didFailWithError: URLError(error))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: reply.status,
            httpVersion: "HTTP/1.1",
            headerFields: reply.headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: reply.data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
