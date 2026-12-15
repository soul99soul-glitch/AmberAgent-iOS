import XCTest
import UIKit
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class ColdStartAndLargeSessionScalePerfTests: XCTestCase {

    // MARK: - P0-1 / C-1: 50 Large Image Blobs Lazy Hydration & Media Pipeline

    func testLarge50BlobSessionColdOpenAndOnDemandMediaAndUploadHydration() async throws {
        let root = try makeTempDirectory(prefix: "W5-LazyBlobs")
        defer {
            IOSConversationBlobResolver.unregisterBaseDirectory(root)
            try? FileManager.default.removeItem(at: root)
        }

        // Generate 50 distinct realistic PNG images (~230 KB each = ~11.5 MB raw / ~15.4 MB Base64).
        let imageCount = 50
        let dataURLs: [String] = (0..<imageCount).map { index in
            let png = Self.makeNonTrivialPNGData(width: 320, height: 240, seed: index)
            return "data:image/png;base64,\(png.base64EncodedString())"
        }

        let seedStore = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await seedStore.bootstrap()
        let conversationID = try XCTUnwrap(seedStore.currentConversation?.id)

        let parts: [UIMessagePart] = dataURLs.enumerated().map { idx, url in
            if idx % 10 == 0 {
                return UIMessagePart.Image(url: url, metadata: nil)
            }
            return UIMessagePart.Tool(
                toolCallId: "shot-\(idx)",
                toolName: "phone_screenshot",
                input: "{}",
                output: [
                    UIMessagePart.Text(text: "step \(idx)", metadata: nil),
                    UIMessagePart.Image(url: url, metadata: nil),
                ],
                approvalState: ToolApprovalState.Auto.shared,
                streamIndex: nil,
                metadata: nil
            )
        }
        let assistant = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .assistant,
            parts: parts,
            annotations: [],
            createdAt: Kotlinx_datetimeLocalDateTime(
                year: 2026, month: 12, day: 7, hour: 21, minute: 0, second: 0, nanosecond: 0
            ),
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        await seedStore.saveCurrent(messages: [UIMessage.companion.user(prompt: "run 50 steps"), assistant])

        let blobDir = root.appendingPathComponent("\(conversationID.toHexDashString()).blobs")
        let blobFiles = try FileManager.default.contentsOfDirectory(atPath: blobDir.path)
        XCTAssertEqual(blobFiles.count, imageCount)

        // 1) Measure cold open with lazyBlobHydration = true vs eager baseline.
        let lazyStore = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await lazyStore.bootstrap()
        await lazyStore.clearMemoryCache()
        let lazyStart = CFAbsoluteTimeGetCurrent()
        let lazySelected = await lazyStore.selectConversationIfAvailable(id: conversationID)
        let lazyOpenMs = (CFAbsoluteTimeGetCurrent() - lazyStart) * 1_000
        XCTAssertTrue(lazySelected)

        let eagerStore = IOSConversationStore(baseDirectory: root, lazyBlobHydration: false)
        await eagerStore.bootstrap()
        await eagerStore.clearMemoryCache()
        let eagerStart = CFAbsoluteTimeGetCurrent()
        let eagerSelected = await eagerStore.selectConversationIfAvailable(id: conversationID)
        let eagerOpenMs = (CFAbsoluteTimeGetCurrent() - eagerStart) * 1_000
        XCTAssertTrue(eagerSelected)

        let lazyURLs = Self.collectImageURLs(in: lazyStore.currentMessages)
        let eagerURLs = Self.collectImageURLs(in: eagerStore.currentMessages)
        XCTAssertEqual(lazyURLs.count, imageCount)
        XCTAssertTrue(lazyURLs.allSatisfy { $0.hasPrefix("amber-blob://\(conversationID.toHexDashString())/") })
        XCTAssertEqual(eagerURLs, dataURLs)

        let lazyURLChars = lazyURLs.reduce(0) { $0 + $1.count }
        let eagerURLChars = eagerURLs.reduce(0) { $0 + $1.count }
        XCTAssertLessThan(lazyURLChars * 50, eagerURLChars, "Lazy refs must cut in-memory image URL footprint by >50x")

        print(String(
            format: "W5_IOS_BENCH 50_blobs_open lazy_ms=%.2f eager_ms=%.2f speedup=%.1fx url_chars_lazy=%d url_chars_eager=%d",
            lazyOpenMs, eagerOpenMs, eagerOpenMs / max(lazyOpenMs, 0.01), lazyURLChars, eagerURLChars
        ))

        // 2) On-demand display decoding directly via CGImageSourceCreateWithURL (zero Base64 round-trip).
        let sampleBlobURL = try XCTUnwrap(lazyURLs.first)
        let thumb = try await ChatMediaImageLoader.shared.image(urlString: sampleBlobURL, pixelLimit: 240)
        XCTAssertEqual(thumb.cgImage?.width, 240)
        XCTAssertEqual(thumb.cgImage?.height, 180)

        guard case .success(let dataLoaded) = await ChatDataImageLoadState.resolve(
            urlString: sampleBlobURL,
            maxPixelSize: 320
        ) else {
            return XCTFail("ChatDataImageLoadState must decode amber-blob:// on demand")
        }
        XCTAssertEqual(dataLoaded.cgImage?.width, 320)
        XCTAssertEqual(dataLoaded.cgImage?.height, 240)

        // 3) Share item resolves directly to the lossless on-disk file URL.
        guard case .url(let sharedFileURL) = ChatGeneratedImagePreview.shareItem(for: sampleBlobURL) else {
            return XCTFail("ChatGeneratedImagePreview.shareItem must resolve amber-blob:// to local file URL")
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: sharedFileURL.path))

        // 4) Upload preparation hydrates only surviving images (after IOSToolImageRequestBudget drops old 48).
        let budgeted = IOSToolImageRequestBudget.apply(lazyStore.currentMessages)
        let hydratedForUpload = IOSConversationBlobResolver.hydrateMessagesForUpload(budgeted)
        XCTAssertFalse(IOSConversationBlobResolver.containsBlobURL(in: hydratedForUpload))
        let hydratedURLs = Self.collectImageURLs(in: hydratedForUpload)
        // 5 top-level images (indices 0, 10, 20, 30, 40) + 3 kept recent tool screenshots = 8 surviving images.
        XCTAssertEqual(hydratedURLs.count, 5 + IOSToolImageRequestBudget.keepRecentToolResults)
        XCTAssertTrue(hydratedURLs.allSatisfy { $0.hasPrefix("data:image/png;base64,") })

        // 5) Missing blob degrades gracefully during upload hydration without crashing.
        let missingBlobURL = "amber-blob://\(conversationID.toHexDashString())/" + String(repeating: "0", count: 64) + ".png"
        let missingMsg = UIMessage(
            id: KotlinUuid.companion.random(),
            role: .assistant,
            parts: [
                UIMessagePart.Image(url: missingBlobURL, metadata: nil),
                UIMessagePart.Tool(
                    toolCallId: "missing-1",
                    toolName: "phone_screenshot",
                    input: "{}",
                    output: [UIMessagePart.Image(url: missingBlobURL, metadata: nil)],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                ),
            ],
            annotations: [],
            createdAt: assistant.createdAt,
            finishedAt: nil,
            modelId: nil,
            usage: nil,
            translation: nil
        )
        let hydratedMissing = IOSConversationBlobResolver.hydrateMessagesForUpload([missingMsg])
        let topImage = hydratedMissing[0].parts[0] as? UIMessagePart.Image
        XCTAssertEqual(topImage?.url, ConversationBlobsKt.MISSING_BLOB_PLACEHOLDER_URL)
        let toolPart = hydratedMissing[0].parts[1] as? UIMessagePart.Tool
        let toolFallbackText = toolPart?.output.first as? UIMessagePart.Text
        XCTAssertEqual(toolFallbackText?.text, IOSToolImageRequestBudget.missingBlobText)

        // 6) Backup export still inlines all 50 blobs into a self-contained archive.
        let exportedZip = try await IOSSyncBackup.conversationsZip(fromStorage: lazyStore.storage, baseDirectory: root)
        let zip = try XCTUnwrap(exportedZip)
        let exportedDocs = try IOSSyncBackup.conversationDocuments(zipData: zip)
        XCTAssertEqual(exportedDocs.count, 1)
        XCTAssertFalse(exportedDocs[0].contains("amber-blob://"))
        XCTAssertTrue(exportedDocs[0].contains(dataURLs[0]))
    }

    // MARK: - P0-2 / P1-2: 261 Sessions Incremental Summaries & O(1) Home Image Projection

    func test261SessionsIncrementalSummaryUpdatesAndO1HomeImageProjection() async throws {
        let root = try makeTempDirectory(prefix: "W5-Scale261")
        defer { try? FileManager.default.removeItem(at: root) }

        let store = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await store.bootstrap()

        // Seed 260 additional conversations (total 261), including 12 with generate_image tools.
        let initialSeeded = try XCTUnwrap(store.currentConversation?.id)
        var lastImageConvID: KotlinUuid?
        for index in 0..<260 {
            let convID = KotlinUuid.companion.random()
            let hasImage = index % 22 == 0
            let message: UIMessage
            if hasImage {
                let imageTool = UIMessagePart.Tool(
                    toolCallId: "img-\(index)",
                    toolName: "generate_image",
                    input: #"{"prompt":"sunset \#(index)"}"#,
                    output: [UIMessagePart.Image(url: "https://example.com/\(index).png", metadata: nil)],
                    approvalState: ToolApprovalState.Auto.shared,
                    streamIndex: nil,
                    metadata: nil
                )
                let dayValue = Int32(1 + (index % 20))
                let minuteValue = Int32(index % 60)
                message = UIMessage(
                    id: KotlinUuid.companion.random(),
                    role: .assistant,
                    parts: [imageTool],
                    annotations: [],
                    createdAt: Kotlinx_datetimeLocalDateTime(
                        year: 2026, month: 12, day: dayValue, hour: 10, minute: minuteValue, second: 0, nanosecond: 0
                    ),
                    finishedAt: Kotlinx_datetimeLocalDateTime(
                        year: 2026, month: 12, day: dayValue, hour: 10, minute: minuteValue, second: 5, nanosecond: 0
                    ),
                    modelId: nil,
                    usage: nil,
                    translation: nil
                )
                lastImageConvID = convID
            } else {
                message = UIMessage.companion.user(prompt: "history message \(index)")
            }
            let conversation = Conversation.companion.ofId(
                id: convID,
                assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
                messages: [MessageNode.companion.of(message: message)],
                newConversation: false
            )
            _ = try await store.storage.saveConversation(conversation: conversation)
        }
        try await store.storage.flushSummaryCache()

        // Cold restart: verify 0-decode reconcile + incremental summary updates + O(1) home image projection.
        let restarted = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await restarted.bootstrap()
        XCTAssertEqual(restarted.summaries.count, 261)

        // First home scan migrates/populates latest-image-gen-v1.json once.
        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = restarted
        let firstProjection = await viewModel.latestImageGenerationResumeContext()
        XCTAssertNotNil(firstProjection)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.appendingPathComponent("latest-image-gen-v1.json").path))

        // Backup must exclude latest-image-gen-v1.json sidecar.
        let exportedZip = try await IOSSyncBackup.conversationsZip(fromStorage: restarted.storage, baseDirectory: root)
        let zip = try XCTUnwrap(exportedZip)
        let docs = try IOSSyncBackup.conversationDocuments(zipData: zip)
        XCTAssertEqual(docs.count, 261)

        // Second cold launch: home image projection must do ZERO conversation disk loads (O(1)!).
        let coldSecond = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await coldSecond.bootstrap()
        var diskLoadsOnSecondLaunch: [String] = []
        coldSecond.beforeMessageLoadForTesting = { diskLoadsOnSecondLaunch.append($0.toHexDashString()) }

        let secondVM = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        secondVM.conversationStore = coldSecond
        let o1Start = CFAbsoluteTimeGetCurrent()
        let secondProjection = await secondVM.latestImageGenerationResumeContext()
        let o1Ms = (CFAbsoluteTimeGetCurrent() - o1Start) * 1_000

        XCTAssertEqual(secondProjection?.id, firstProjection?.id)
        XCTAssertTrue(diskLoadsOnSecondLaunch.isEmpty, "Cold Home visit with persisted projection must load 0 historical conversations")
        print(String(format: "W5_IOS_BENCH 261_sessions_home_image_projection_ms=%.3f disk_loads=%d", o1Ms, diskLoadsOnSecondLaunch.count))

        // Incremental summary updates: save / rename / pin / delete bump summariesRevision and keep exact ordering.
        let revBefore = coldSecond.summariesRevision
        await coldSecond.renameConversation(id: initialSeeded, title: "Incrementally Renamed")
        XCTAssertGreaterThan(coldSecond.summariesRevision, revBefore)
        XCTAssertEqual(coldSecond.summaries.first(where: { $0.id == initialSeeded })?.title, "Incrementally Renamed")

        let revBeforePin = coldSecond.summariesRevision
        await coldSecond.togglePin(id: initialSeeded)
        XCTAssertGreaterThan(coldSecond.summariesRevision, revBeforePin)
        XCTAssertEqual(coldSecond.summaries.first?.id, initialSeeded, "Pinned conversation must sort to front incrementally")
        XCTAssertTrue(coldSecond.summaries.first?.isPinned == true)

        // Deleting a non-owner conversation keeps count accurate incrementally.
        let deleted = await coldSecond.deleteConversation(id: initialSeeded)
        XCTAssertTrue(deleted)
        XCTAssertEqual(coldSecond.summaries.count, 260)
        XCTAssertNotNil(lastImageConvID)
    }

    // MARK: - P1-1: SQLite Singleton for Default Production Path

    func testIosDatabaseFactorySingletonizesDefaultPathAndAllowsIsolatedReopen() async throws {
        let firstDefault = IosDatabaseFactory.shared.createDatabase()
        let secondDefault = IosDatabaseFactory.shared.createDatabase()
        XCTAssertTrue(firstDefault === secondDefault, "Production createDatabase() must reuse a single Room connection pool")

        let tempDB = FileManager.default.temporaryDirectory
            .appendingPathComponent("W5-Isolated-\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let isolated1 = IosDatabaseFactory.shared.createDatabase(atFilePath: tempDB.path)
        isolated1.close()
        let isolated2 = IosDatabaseFactory.shared.createDatabase(atFilePath: tempDB.path)
        defer { isolated2.close() }
        XCTAssertFalse(isolated1 === isolated2, "Isolated test path must reopen cleanly after close()")
    }

    // MARK: - C-6: Default Max Pixel Cap Prevents Unbounded Huge Image Decodes

    func testChatDataImageLoaderCapsOversizedImageDecodeByDefault() async throws {
        let hugePNG = Self.makeSolidPNGData(width: 3000, height: 2000)
        let dataURL = "data:image/png;base64,\(hugePNG.base64EncodedString())"
        let loader = ChatDataImageLoader()
        guard case .success(let decoded) = await loader.resolve(urlString: dataURL) else {
            return XCTFail("Expected oversized data URL to decode")
        }
        XCTAssertEqual(decoded.cgImage?.width, ChatDataImageLoader.defaultMaxPixelSize)
        XCTAssertEqual(decoded.cgImage?.height, 1600)
    }

    // MARK: - Stage 1 Wave B1: 3,000-Node Session Cold Switch Bounded Hot Window

    func testThreeThousandNodeSessionColdSwitchLoadsBoundedHotWindow() async throws {
        let root = try makeTempDirectory(prefix: "B1-Scale3000")
        defer { try? FileManager.default.removeItem(at: root) }

        let seedStore = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await seedStore.bootstrap()
        let smallConvID = try XCTUnwrap(seedStore.currentConversation?.id)
        await seedStore.saveCurrent(messages: [
            UIMessage.companion.user(prompt: "small session hello"),
            UIMessage.companion.assistant(prompt: "small session reply"),
        ])

        let largeConvID = KotlinUuid.companion.random()
        let totalNodes = 3_000
        let nodes: [MessageNode] = (0..<totalNodes).map { index in
            let message = index % 2 == 0
                ? UIMessage.companion.user(prompt: "第 \(index) 条长会话用户消息：用于验证 3,000 节点冷切换只加载热窗口。")
                : UIMessage.companion.assistant(prompt: "第 \(index) 条长会话助手回复：SQLite 游标分页按需加载更早历史。")
            return MessageNode.companion.of(message: message)
        }
        let largeConversation = Conversation.companion.ofId(
            id: largeConvID,
            assistantId: AssistantKt.DEFAULT_ASSISTANT_ID,
            messages: nodes,
            newConversation: false
        )
        _ = try await seedStore.storage.saveConversation(conversation: largeConversation)

        // Cold open into a fresh store, start on the small conversation, then cold-switch to the 3,000-node session.
        let coldStore = IOSConversationStore(baseDirectory: root, lazyBlobHydration: true)
        await coldStore.bootstrap()
        let selectedSmall = await coldStore.selectConversationIfAvailable(id: smallConvID)
        XCTAssertTrue(selectedSmall)
        await coldStore.clearMemoryCache()

        let switchStart = CFAbsoluteTimeGetCurrent()
        let switched = await coldStore.selectConversationIfAvailable(id: largeConvID)
        let switchMs = (CFAbsoluteTimeGetCurrent() - switchStart) * 1_000
        XCTAssertTrue(switched)

        let loadedNodeCount = coldStore.currentConversation?.messageNodes.count ?? 0
        XCTAssertGreaterThanOrEqual(loadedNodeCount, 80, "Hot window must keep at least minTail (80) nodes")
        XCTAssertLessThanOrEqual(
            loadedNodeCount,
            400,
            "3,000-node cold switch must bound in-memory nodes to ≤ 400 (got \(loadedNodeCount))"
        )
        XCTAssertTrue(coldStore.hasOlder(for: largeConvID))
        XCTAssertEqual(
            coldStore.summaries.first(where: { $0.id == largeConvID })?.messageCount,
            Int32(totalNodes),
            "Summary messageCount must preserve full 3,000-node count"
        )

        let viewModel = ChatViewModel(settingsStore: SettingsStore(), autoGenerateResponses: false)
        viewModel.conversationStore = coldStore
        viewModel.reloadFromStore(reason: .conversationSwitch)
        XCTAssertEqual(viewModel.messages.count, loadedNodeCount)
        XCTAssertLessThanOrEqual(viewModel.messages.count, 400)

        let prepended = await viewModel.loadOlderPage()
        XCTAssertEqual(prepended, 60)
        XCTAssertEqual(viewModel.messages.count, loadedNodeCount + 60)
        XCTAssertEqual(viewModel.messageUpdateSignal.reason, .historyPrepended)
        XCTAssertEqual(viewModel.messageUpdateSignal.prependedCount, 60)
        XCTAssertTrue(coldStore.hasOlder(for: largeConvID))

        print(String(
            format: "B1_IOS_BENCH 3000_node_cold_switch_ms=%.2f loaded_nodes=%d total_nodes=%d",
            switchMs, loadedNodeCount, totalNodes
        ))
    }

    // MARK: - Helpers

    private static func makeSolidPNGData(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format)
        let image = renderer.image { ctx in
            ctx.cgContext.setFillColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1)
            ctx.cgContext.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return image.pngData() ?? Data()
    }

    private func makeTempDirectory(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func collectImageURLs(in messages: [UIMessage]) -> [String] {
        func walk(_ part: UIMessagePart) -> [String] {
            if let img = part as? UIMessagePart.Image { return [img.url] }
            if let tool = part as? UIMessagePart.Tool { return tool.output.flatMap(walk) }
            return []
        }
        return messages.flatMap { $0.parts.flatMap(walk) }
    }

    private static func makeNonTrivialPNGData(width: Int, height: Int, seed: Int) -> Data {
        let bytesPerPixel = 4
        let bytesPerRow = width * bytesPerPixel
        var pixels = [UInt8](repeating: 255, count: height * bytesPerRow)
        var state = UInt64(bitPattern: Int64(seed &* 0x9E37_79B9 &+ 1))
        for offset in stride(from: 0, to: pixels.count, by: 4) {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            pixels[offset] = UInt8((state >> 24) & 0xFF)
            pixels[offset + 1] = UInt8((state >> 32) & 0xFF)
            pixels[offset + 2] = UInt8((state >> 40) & 0xFF)
            pixels[offset + 3] = 255
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        guard let provider = CGDataProvider(data: Data(pixels) as CFData),
              let cgImage = CGImage(
                  width: width,
                  height: height,
                  bitsPerComponent: 8,
                  bitsPerPixel: 32,
                  bytesPerRow: bytesPerRow,
                  space: colorSpace,
                  bitmapInfo: bitmapInfo,
                  provider: provider,
                  decode: nil,
                  shouldInterpolate: false,
                  intent: .defaultIntent
              ) else {
            return Data()
        }
        return UIImage(cgImage: cgImage).pngData() ?? Data()
    }
}
