import AppKit
import CoreGraphics
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import AmberMac
@preconcurrency import Shared

@MainActor final class DesktopUserMultiImageBubbleTests: XCTestCase {
    private static let screenshotDirectory = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent() // AmberMacTests
        .deletingLastPathComponent() // macApp
        .appendingPathComponent("build/multi-image-bubble", isDirectory: true)

    private final class RecordingProvider: DesktopTextProvider {
        var requests: [[DesktopMessage]] = []
        var runs: [DesktopGeneration] = []

        func start(
            configuration: DesktopProviderConfiguration,
            apiKey: String,
            messages: [DesktopMessage],
            responseID: UUID
        ) throws -> DesktopGeneration {
            requests.append(messages)
            let run = DesktopGeneration()
            runs.append(run)
            return run
        }
    }

    private func makeSyntheticPNG(
        width: Int,
        height: Int,
        background: NSColor,
        accent: NSColor,
        title: String,
        leftBadge: String,
        rightBadge: String,
        drawWaveform: Bool
    ) throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: width,
            pixelsHigh: height,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ))
        rep.size = NSSize(width: width, height: height)

        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = try XCTUnwrap(NSGraphicsContext(bitmapImageRep: rep))

        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        background.setFill()
        bounds.fill()

        accent.setStroke()
        let borderWidth = max(4, min(CGFloat(width), CGFloat(height)) * 0.03)
        let borderPath = NSBezierPath(rect: bounds.insetBy(dx: borderWidth / 2, dy: borderWidth / 2))
        borderPath.lineWidth = borderWidth
        borderPath.stroke()

        let badgeFontSize = max(18, min(CGFloat(height) * 0.42, 42))
        let badgeAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedSystemFont(ofSize: badgeFontSize, weight: .bold),
            .foregroundColor: NSColor.white,
        ]
        let badgeW = max(badgeFontSize * 2.2, min(CGFloat(width) * 0.14, 150))
        let badgeH = min(CGFloat(height) - borderWidth * 2.5, max(badgeFontSize * 1.45, 44))
        let pad = borderWidth + 8

        let leftRect = NSRect(x: pad, y: (CGFloat(height) - badgeH) / 2, width: badgeW, height: badgeH)
        let rightRect = NSRect(x: CGFloat(width) - pad - badgeW, y: (CGFloat(height) - badgeH) / 2, width: badgeW, height: badgeH)

        if drawWaveform {
            let startX = leftRect.maxX + 24
            let endX = rightRect.minX - 24
            let barCount = 48
            let step = (endX - startX) / CGFloat(barCount)
            for idx in 0..<barCount {
                let frac = 0.22 + 0.65 * abs(sin(Double(idx) * 0.55))
                let barH = (CGFloat(height) - borderWidth * 4) * CGFloat(frac)
                let rect = NSRect(
                    x: startX + CGFloat(idx) * step,
                    y: (CGFloat(height) - barH) / 2,
                    width: max(6, step * 0.52),
                    height: barH
                )
                accent.withAlphaComponent(0.78).setFill()
                NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            }
        } else {
            let cardMargin = pad + 12
            let rowCount = 3
            let topBand = NSRect(x: cardMargin, y: CGFloat(height) - cardMargin - 64, width: CGFloat(width) - cardMargin * 2, height: 64)
            accent.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: topBand, xRadius: 14, yRadius: 14).fill()
            let topLabel = NSAttributedString(string: "TOP · \(title)", attributes: [
                .font: NSFont.systemFont(ofSize: 28, weight: .bold),
                .foregroundColor: NSColor.black,
            ])
            topLabel.draw(at: NSPoint(x: topBand.minX + 20, y: topBand.midY - topLabel.size().height / 2))

            let bottomBand = NSRect(x: cardMargin, y: cardMargin, width: CGFloat(width) - cardMargin * 2, height: 56)
            accent.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: bottomBand, xRadius: 12, yRadius: 12).fill()
            let bottomLabel = NSAttributedString(string: "BOTTOM · 完整边界可见", attributes: [
                .font: NSFont.systemFont(ofSize: 24, weight: .semibold),
                .foregroundColor: NSColor.darkGray,
            ])
            bottomLabel.draw(at: NSPoint(x: bottomBand.minX + 20, y: bottomBand.midY - bottomLabel.size().height / 2))

            let usableTop = topBand.minY - 24
            let usableBottom = bottomBand.maxY + 24
            let rowHeight = (usableTop - usableBottom - CGFloat(rowCount - 1) * 18) / CGFloat(rowCount)
            if rowHeight > 32 {
                for row in 0..<rowCount {
                    let y = usableTop - CGFloat(row + 1) * rowHeight - CGFloat(row) * 18
                    let rect = NSRect(x: cardMargin, y: y, width: CGFloat(width) - cardMargin * 2, height: rowHeight)
                    NSColor.white.withAlphaComponent(0.85).setFill()
                    NSBezierPath(roundedRect: rect, xRadius: 14, yRadius: 14).fill()
                }
            }
        }

        NSColor(calibratedRed: 0.14, green: 0.56, blue: 0.32, alpha: 1).setFill()
        NSBezierPath(roundedRect: leftRect, xRadius: 10, yRadius: 10).fill()
        let leftStr = NSAttributedString(string: leftBadge, attributes: badgeAttrs)
        let leftSize = leftStr.size()
        leftStr.draw(at: NSPoint(x: leftRect.midX - leftSize.width / 2, y: leftRect.midY - leftSize.height / 2))

        NSColor(calibratedRed: 0.85, green: 0.38, blue: 0.12, alpha: 1).setFill()
        NSBezierPath(roundedRect: rightRect, xRadius: 10, yRadius: 10).fill()
        let rightStr = NSAttributedString(string: rightBadge, attributes: badgeAttrs)
        let rightSize = rightStr.size()
        rightStr.draw(at: NSPoint(x: rightRect.midX - rightSize.width / 2, y: rightRect.midY - rightSize.height / 2))

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: max(20, min(CGFloat(height) * 0.34, 34)), weight: .bold),
            .foregroundColor: NSColor.black,
        ]
        let titleStr = NSAttributedString(string: title, attributes: titleAttrs)
        let titleSize = titleStr.size()
        let pillRect = NSRect(
            x: (CGFloat(width) - titleSize.width - 32) / 2,
            y: (CGFloat(height) - titleSize.height - 14) / 2,
            width: titleSize.width + 32,
            height: titleSize.height + 14
        )
        NSColor.white.withAlphaComponent(0.92).setFill()
        NSBezierPath(roundedRect: pillRect, xRadius: 10, yRadius: 10).fill()
        titleStr.draw(at: NSPoint(x: pillRect.midX - titleSize.width / 2, y: pillRect.midY - titleSize.height / 2))

        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    private func makeDataURL(_ pngData: Data) -> String {
        "data:image/png;base64," + pngData.base64EncodedString()
    }

    private func makeImportedImage(
        name: String = "剪贴板图片.png",
        width: Int,
        height: Int,
        background: NSColor,
        accent: NSColor,
        title: String,
        drawWaveform: Bool = false
    ) throws -> DesktopImportedDocument {
        let data = try makeSyntheticPNG(
            width: width,
            height: height,
            background: background,
            accent: accent,
            title: title,
            leftBadge: "L",
            rightBadge: "R",
            drawWaveform: drawWaveform
        )
        return DesktopImportedDocument(
            id: UUID(),
            name: name,
            sourceURL: nil,
            kind: .image,
            byteCount: data.count,
            text: "",
            image: .init(
                dataURL: makeDataURL(data),
                thumbnailData: data,
                pixelWidth: width,
                pixelHeight: height,
                mimeType: "image/png"
            ),
            pageCount: nil,
            note: nil
        )
    }

    private func makeReproSubmission() throws -> (text: String, attachments: [DesktopMessageAttachment], expectedConcatenated: String) {
        let doc1 = try makeImportedImage(
            width: 2400, height: 160,
            background: NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.99, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.78, alpha: 1),
            title: "语音条 2400x160",
            drawWaveform: true
        )
        let doc2 = try makeImportedImage(
            width: 900, height: 860,
            background: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.91, alpha: 1),
            accent: NSColor(calibratedRed: 0.74, green: 0.42, blue: 0.14, alpha: 1),
            title: "右侧栏 900x860",
            drawWaveform: false
        )
        let seg1 = "先看下这条超宽语音条的样式，"
        let seg2 = " 再对比一下右侧栏这张卡片，"
        let seg3 = "。\n帮我一起调一下排版，保留这里的换行和空格。"
        let draft = seg1 + seg2 + seg3
        let submission = DesktopMessageAttachment.composeSubmission(
            draft: draft,
            documents: [doc1, doc2],
            anchors: [doc1.id: seg1, doc2.id: seg1 + seg2]
        )
        return (submission.text, submission.attachments, draft)
    }

    private func makeThreeImageUserMessage(provider: DesktopTextProvider) throws -> DesktopMessage {
        let doc1 = try makeImportedImage(
            width: 2400, height: 160,
            background: NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.99, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.78, alpha: 1),
            title: "图1 2400x160",
            drawWaveform: true
        )
        let doc2 = try makeImportedImage(
            width: 900, height: 860,
            background: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.91, alpha: 1),
            accent: NSColor(calibratedRed: 0.74, green: 0.42, blue: 0.14, alpha: 1),
            title: "图2 900x860",
            drawWaveform: false
        )
        let doc3 = try makeImportedImage(
            width: 600, height: 960,
            background: NSColor(calibratedRed: 0.93, green: 0.97, blue: 0.94, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.52, blue: 0.36, alpha: 1),
            title: "图3 600x960",
            drawWaveform: false
        )
        let seg1 = "三张混合比例："
        let seg2 = "窄窗应自动换行，"
        let seg3 = "并保持完整显示。"
        let submission = DesktopMessageAttachment.composeSubmission(
            draft: seg1 + seg2 + seg3,
            documents: [doc1, doc2, doc3],
            anchors: [doc1.id: seg1, doc2.id: seg1 + seg2, doc3.id: seg1 + seg2]
        )
        return try provider.userMessage(id: UUID(), text: submission.text, attachments: submission.attachments)
    }

    private func makeImageOnlyUserMessage(provider: DesktopTextProvider) throws -> DesktopMessage {
        let doc1 = try makeImportedImage(
            width: 2400, height: 160,
            background: NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.99, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.78, alpha: 1),
            title: "纯图1 2400x160",
            drawWaveform: true
        )
        let doc2 = try makeImportedImage(
            width: 900, height: 860,
            background: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.91, alpha: 1),
            accent: NSColor(calibratedRed: 0.74, green: 0.42, blue: 0.14, alpha: 1),
            title: "纯图2 900x860",
            drawWaveform: false
        )
        let attachments = [DesktopMessageAttachment(doc1), DesktopMessageAttachment(doc2)]
        return try provider.userMessage(id: UUID(), text: "", attachments: attachments)
    }

    private func makeTempWorkspace(
        conversations: [DesktopConversation],
        storage: (any DesktopConversationStorage)? = nil,
        provider: DesktopTextProvider
    ) throws -> DesktopWorkspace {
        let suite = "amber.multiimage.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.removePersistentDomain(forName: suite)
        let settings = DesktopSettings(defaults: defaults, credentials: DesktopMemoryCredentials())
        settings.injectCurrentTimePerTurn = false
        settings.intelligentUIEnabled = false
        var config = try XCTUnwrap(settings.selectedProvider)
        config.name = "OpenAI"
        config.models = [
            DesktopModelConfiguration(modelID: "gpt-4o", name: "GPT-4o", supportsVision: true)
        ]
        config.selectedModelID = config.models.first?.id
        try settings.saveProvider(config, apiKey: "synthetic-test-key")
        let workspace = DesktopWorkspace(
            settings: settings,
            storage: storage ?? DesktopMemoryConversationStorage(conversations),
            provider: provider,
            initialConversations: conversations
        )
        if let first = conversations.first {
            workspace.select(first.id)
        }
        return workspace
    }

    private func captureView<V: View>(
        _ view: V,
        width: CGFloat,
        height: CGFloat,
        fileName: String,
        settleCycles: Int = 10,
        afterSettle: ((NSWindow, NSHostingView<AnyView>) async throws -> Void)? = nil
    ) async throws -> URL {
        try FileManager.default.createDirectory(at: Self.screenshotDirectory, withIntermediateDirectories: true)
        let wrapped = AnyView(
            view
                .frame(width: width, height: height)
                .background(DesktopTheme.paper)
                .environment(\.colorScheme, .light)
        )
        let host = NSHostingView(rootView: wrapped)
        let window = NSWindow(
            contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = host
        window.orderFront(nil)
        defer { window.orderOut(nil); window.contentView = nil }

        for _ in 0..<settleCycles {
            try await Task.sleep(for: .milliseconds(70))
            host.layoutSubtreeIfNeeded()
        }
        if let afterSettle {
            try await afterSettle(window, host)
            for _ in 0..<6 {
                try await Task.sleep(for: .milliseconds(60))
                host.layoutSubtreeIfNeeded()
            }
        }
        let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: rep)
        let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        let url = Self.screenshotDirectory.appendingPathComponent(fileName)
        try png.write(to: url, options: .atomic)
        return url
    }

    private func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    private func click(in window: NSWindow, at point: NSPoint) throws {
        for (idx, type) in [NSEvent.EventType.leftMouseDown, .leftMouseUp].enumerated() {
            let event = try XCTUnwrap(NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime + Double(idx) * 0.02,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: idx + 1,
                clickCount: 1,
                pressure: type == .leftMouseDown ? 1.0 : 0.0
            ))
            window.sendEvent(event)
        }
    }

    private func collectVisibleStrings(in host: NSView) -> [String] {
        var out: [String] = []
        for view in allViews(in: host) {
            if let field = view as? NSTextField, !field.stringValue.isEmpty {
                out.append(field.stringValue)
            }
            if let button = view as? NSButton, !button.title.isEmpty {
                out.append(button.title)
            }
            if let val = view.accessibilityValue() as? String, !val.isEmpty {
                out.append(val)
            }
            if let label = view.accessibilityLabel(), !label.isEmpty {
                out.append(label)
            }
        }
        func walkA11y(_ object: AnyObject) {
            if let a11y = object as? NSAccessibilityProtocol {
                if let val = a11y.accessibilityValue() as? String, !val.isEmpty { out.append(val) }
                if let title = a11y.accessibilityTitle(), !title.isEmpty { out.append(title) }
                if let label = a11y.accessibilityLabel(), !label.isEmpty { out.append(label) }
                if let children = a11y.accessibilityChildren() {
                    for child in children { walkA11y(child as AnyObject) }
                }
            }
        }
        walkA11y(host)
        return out
    }

    // MARK: - 1. Ultra-wide single image (zero cropping + filename hiding)

    func testUltraWideSingleImagePreservesAspectRatioWithoutCroppingAndHidesFilename() {
        let layout = DesktopUserImageLayout.compute(sizes: [CGSize(width: 2400, height: 160)], maxWidth: 460)
        XCTAssertEqual(layout.rows.count, 1)
        XCTAssertEqual(layout.rows[0].items.count, 1)
        let item = layout.rows[0].items[0]
        XCTAssertEqual(item.contentSize.width, 460, accuracy: 1)
        XCTAssertEqual(item.contentSize.height, 31, accuracy: 1)
        XCTAssertEqual(item.contentSize.width / item.contentSize.height, 2400.0 / 160.0, accuracy: 0.4)
        XCTAssertLessThanOrEqual(item.contentSize.width, item.slotSize.width)
        XCTAssertLessThanOrEqual(item.contentSize.height, item.slotSize.height)

        let ordinaryImg = DesktopMessageImage(url: "data:image/png;base64,AA==", name: "剪贴板图片.png")
        XCTAssertNil(DesktopMessageImageDisplayPolicy.visibleCaption(for: ordinaryImg, hidesOrdinaryImageFilename: true))
        XCTAssertEqual(DesktopMessageImageDisplayPolicy.visibleCaption(for: ordinaryImg, hidesOrdinaryImageFilename: false), "剪贴板图片.png")

        let docImg = DesktopMessageImage(url: "data:image/png;base64,AA==", name: "设计规范.pdf")
        XCTAssertEqual(DesktopMessageImageDisplayPolicy.visibleCaption(for: docImg, hidesOrdinaryImageFilename: true), "设计规范.pdf")
    }

    // MARK: - 2. Mixed aspect ratios (exact repro) + verbatim text merge + separate sends + assistant isolation

    func testMixedRatioReproGroupsImagesAboveSingleVerbatimTextAndDoesNotAffectAssistantOrSeparateSends() throws {
        let provider = RecordingProvider()
        let repro = try makeReproSubmission()
        let userMsg = try provider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)

        // Underlying stored/model parts MUST remain interleaved in exact original order.
        XCTAssertEqual(userMsg.orderedContentParts.map(\.kind), [.text, .image, .text, .image, .text])
        XCTAssertEqual(userMsg.images.count, 2)

        // Presentation layer groups images on top in original order and merges text verbatim below.
        let presentation = DesktopUserMessagePresentation.from(userMsg)
        XCTAssertEqual(presentation.images.count, 2)
        XCTAssertEqual(presentation.images.map(\.url), userMsg.images.map(\.url))
        XCTAssertEqual(presentation.text, repro.expectedConcatenated, "原文拼接不能增删字符，必须保留标点、空格和换行")

        // Equal-height horizontal row preserving full aspect ratios for 2400x160 + 900x860.
        for width in [CGFloat(500), CGFloat(280)] {
            let layout = DesktopUserImageLayout.compute(
                sizes: [CGSize(width: 2400, height: 160), CGSize(width: 900, height: 860)],
                maxWidth: width
            )
            XCTAssertEqual(layout.rows.count, 1, "width=\(width) 两图应横排一行")
            XCTAssertEqual(layout.rows[0].items.count, 2)
            let first = layout.rows[0].items[0]
            let second = layout.rows[0].items[1]
            XCTAssertEqual(first.slotSize.height, second.slotSize.height, accuracy: 0.5, "两图必须等高")
            XCTAssertEqual(first.contentSize.width / first.contentSize.height, 2400.0 / 160.0, accuracy: 0.6)
            XCTAssertEqual(second.contentSize.width / second.contentSize.height, 900.0 / 860.0, accuracy: 0.05)
            XCTAssertLessThanOrEqual(first.slotSize.width + second.slotSize.width + layout.spacing, width + 1)
        }

        // Separate sends must remain separate messages and are never merged.
        let send2 = try provider.userMessage(id: UUID(), text: "第二条独立发送", attachments: [])
        XCTAssertNotEqual(userMsg.id, send2.id)
        XCTAssertEqual(DesktopUserMessagePresentation.from(send2).text, "第二条独立发送")
        XCTAssertTrue(DesktopUserMessagePresentation.from(send2).images.isEmpty)

        // Assistant interleaved message still uses orderedDisplayBlocks untouched.
        let assistantMsg = DesktopMessage(
            role: .assistant,
            text: "前文后文",
            images: userMsg.images,
            parts: [.text("前文"), .image(userMsg.images[0]), .text("后文"), .image(userMsg.images[1])]
        )
        let assistantBlocks = assistantMsg.orderedDisplayBlocks(streaming: false)
        XCTAssertEqual(assistantBlocks.count, 4, "助手消息图文交错展示不得受用户消息分组影响")
    }

    // MARK: - 3. Multi-image (>=3) adaptive narrow-window wrapping

    func testMultiImageThreeAndFourWrapAdaptivelyInNarrowWindow() {
        let sizes3 = [
            CGSize(width: 2400, height: 160),
            CGSize(width: 900, height: 860),
            CGSize(width: 600, height: 960),
        ]
        let wide = DesktopUserImageLayout.compute(sizes: sizes3, maxWidth: 500)
        XCTAssertEqual(wide.rows.count, 1)
        XCTAssertEqual(wide.rows[0].items.map(\.index), [0, 1, 2])
        XCTAssertEqual(Set(wide.rows[0].items.map(\.slotSize.height)).count, 1)

        let narrow = DesktopUserImageLayout.compute(sizes: sizes3, maxWidth: 280)
        XCTAssertEqual(narrow.rows.count, 2, "窄窗下 3 张图应自适应换行")
        XCTAssertEqual(narrow.rows[0].items.map(\.index), [0, 1])
        XCTAssertEqual(narrow.rows[1].items.map(\.index), [2])
        XCTAssertEqual(narrow.rows[0].items[0].slotSize.height, narrow.rows[0].items[1].slotSize.height)

        let sizes4 = sizes3 + [CGSize(width: 1600, height: 900)]
        let fourLayout = DesktopUserImageLayout.compute(sizes: sizes4, maxWidth: 460)
        XCTAssertEqual(fourLayout.rows.count, 2)
        XCTAssertEqual(fourLayout.rows[0].items.map(\.index), [0, 1])
        XCTAssertEqual(fourLayout.rows[1].items.map(\.index), [2, 3])
    }

    // MARK: - 4. Image-only + Shared Menu (Copy, Quote, Edit/Resend)

    func testPureImagePresentationAndSharedActionMenu() throws {
        let provider = RecordingProvider()
        let pureImgMsg = try makeImageOnlyUserMessage(provider: provider)
        let presentation = DesktopUserMessagePresentation.from(pureImgMsg)
        XCTAssertEqual(presentation.images.count, 2)
        XCTAssertNil(presentation.text)

        let workspace = DesktopWorkspace.uiFixture()
        var copyCount = 0
        var replyCount = 0
        var editCount = 0
        let repro = try makeReproSubmission()
        let fullUserMsg = try provider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)
        let actions = DesktopMessageActionItems(
            message: fullUserMsg,
            speech: workspace.speech,
            mutationsDisabled: false,
            isPinned: false,
            onTogglePin: {},
            onCopy: { copyCount += 1 },
            onReply: { replyCount += 1 },
            onToggleReaction: { _ in },
            onExport: {},
            onShare: {},
            onEdit: { editCount += 1 },
            onRegenerate: {},
            onDelete: {},
            onSpeechError: { _ in }
        )
        XCTAssertNotNil(actions.onCopy)
        XCTAssertNotNil(actions.onReply)
        XCTAssertTrue(fullUserMsg.canEdit)
        actions.onCopy?()
        actions.onReply?()
        actions.onEdit()
        XCTAssertEqual(copyCount, 1)
        XCTAssertEqual(replyCount, 1)
        XCTAssertEqual(editCount, 1)
    }

    // MARK: - 5. History Reload (Real KMP SQLite storage in temp directory)

    func testHistoryReloadPreservesInterleavedStorageAndGroupedUserPresentation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-multi-img-reload-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kmpProvider = DesktopKMPProvider()
        let repro = try makeReproSubmission()
        let userMessage = try kmpProvider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)
        let reply = DesktopMessage(role: .assistant, text: "已收到两张截图和完整说明。")
        let conversation = DesktopConversation(title: "历史重载验证", messages: [userMessage, reply])

        let storage1 = DesktopKMPConversationStorage(directory: tempDir)
        _ = try await storage1.save(conversation)

        // Reopen with a fresh storage instance (simulating reopening conversation after restart).
        let storage2 = DesktopKMPConversationStorage(directory: tempDir)
        let loaded = try await storage2.load(conversation.id)
        let reloaded = try XCTUnwrap(loaded)
        let reloadedUser = try XCTUnwrap(reloaded.messages.first(where: { $0.role == .user }))

        XCTAssertEqual(reloadedUser.orderedContentParts.map(\.kind), [.text, .image, .text, .image, .text])
        let presentation = DesktopUserMessagePresentation.from(reloadedUser)
        XCTAssertEqual(presentation.images.count, 2)
        XCTAssertEqual(presentation.text, repro.expectedConcatenated)
        XCTAssertEqual(reloadedUser.images.map(\.name), ["剪贴板图片.png", "剪贴板图片.png"])
        for img in presentation.images {
            XCTAssertNil(DesktopMessageImageDisplayPolicy.visibleCaption(for: img, hidesOrdinaryImageFilename: true))
        }
    }

    // MARK: - 6. Edit & Resend preserves exact interleaved model part order

    func testEditAndResendPreservesModelImageTextOrderAndUpdatesGroupedPresentation() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("amber-multi-img-edit-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let kmpProvider = DesktopKMPProvider()
        let recordingProvider = RecordingProvider()
        let repro = try makeReproSubmission()
        let userMessage = try kmpProvider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)
        let reply = DesktopMessage(role: .assistant, text: "旧回复")
        let conversation = DesktopConversation(title: "编辑重发验证", messages: [userMessage, reply])

        let storage = DesktopKMPConversationStorage(directory: tempDir)
        let saved = try await storage.save(conversation)
        let workspace = try makeTempWorkspace(conversations: [saved], storage: storage, provider: recordingProvider)
        defer { workspace.stop() }

        let savedUser = try XCTUnwrap(saved.messages.first(where: { $0.role == .user }))
        XCTAssertTrue(savedUser.canEdit)
        XCTAssertEqual(savedUser.editableTextPartIndex, 0)
        XCTAssertEqual(savedUser.textForEditing, "先看下这条超宽语音条的样式，")

        var editSucceeded = false
        await workspace.editAndResend(savedUser.id, text: "修改后的开头：") { editSucceeded = $0 }?.value
        XCTAssertTrue(editSucceeded)

        let sentToModel = try XCTUnwrap(recordingProvider.requests.first)
        let resentUser = try XCTUnwrap(sentToModel.last(where: { $0.role == .user }))

        // Verify model payload via DesktopProviderBridge keeps exact interleaved sequence!
        let kmpMessages = try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([resentUser]))
        let kmpParts = try XCTUnwrap(kmpMessages.first?.parts)
        XCTAssertEqual(kmpParts.count, 5, "编辑重发后模型收到的图文分段数量和顺序不能变")
        XCTAssertEqual((kmpParts[0] as? UIMessagePart.Text)?.text, "修改后的开头：")
        XCTAssertTrue(kmpParts[1] is UIMessagePart.Image)
        XCTAssertEqual((kmpParts[2] as? UIMessagePart.Text)?.text, " 再对比一下右侧栏这张卡片，")
        XCTAssertTrue(kmpParts[3] is UIMessagePart.Image)
        XCTAssertEqual((kmpParts[4] as? UIMessagePart.Text)?.text, "。\n帮我一起调一下排版，保留这里的换行和空格。")

        // Verify updated UI presentation groups images above and shows updated merged text below.
        let updatedPresentation = DesktopUserMessagePresentation.from(resentUser)
        XCTAssertEqual(updatedPresentation.images.count, 2)
        XCTAssertEqual(
            updatedPresentation.text,
            "修改后的开头： 再对比一下右侧栏这张卡片，。\n帮我一起调一下排版，保留这里的换行和空格。"
        )
    }

    // MARK: - 7. Real UI Screenshots (After-Wide, After-Narrow, Pure-Image, Preview Group Switch)

    func testRenderAfterFixScreenshotsAndVerifyNoFilenameLeakOrPreviewSwitch() async throws {
        let provider = RecordingProvider()
        let repro = try makeReproSubmission()
        let reproUser = try provider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)
        let reply1 = DesktopMessage(role: .assistant, text: "收到，我来看一下这两张图和你的说明。")

        // 7a. After-fix (Wide window) — exact same repro conversation as before.png
        let wideConv = DesktopConversation(title: "多图修复宽窗", messages: [reproUser, reply1])
        let wideWorkspace = try makeTempWorkspace(conversations: [wideConv], provider: provider)
        let wideURL = try await captureView(
            DesktopSelectedTranscript(workspace: wideWorkspace, focusRequest: nil, findRequest: 0),
            width: 820,
            height: 680,
            fileName: "after-wide.png",
            afterSettle: { _, host in
                let strings = self.collectVisibleStrings(in: host)
                XCTAssertFalse(
                    strings.contains(where: { $0.contains("剪贴板图片.png") }),
                    "普通用户图片不应显示剪贴板图片.png，实际: \(strings)"
                )
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: wideURL.path))

        // 7b. After-fix (Narrow window) — includes both 2-image repro AND 3-image wrapping!
        let threeImgUser = try makeThreeImageUserMessage(provider: provider)
        let narrowConv = DesktopConversation(title: "多图修复窄窗", messages: [reproUser, threeImgUser])
        let narrowWorkspace = try makeTempWorkspace(conversations: [narrowConv], provider: provider)
        let narrowURL = try await captureView(
            DesktopSelectedTranscript(workspace: narrowWorkspace, focusRequest: nil, findRequest: 0),
            width: 420,
            height: 820,
            fileName: "after-narrow.png"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: narrowURL.path))

        // 7c. Pure image user message (no text bubble)
        let pureImgUser = try makeImageOnlyUserMessage(provider: provider)
        let pureConv = DesktopConversation(
            title: "纯图发送",
            messages: [pureImgUser, DesktopMessage(role: .assistant, text: "已收到两张纯图片。")]
        )
        let pureWorkspace = try makeTempWorkspace(conversations: [pureConv], provider: provider)
        let pureURL = try await captureView(
            DesktopSelectedTranscript(workspace: pureWorkspace, focusRequest: nil, findRequest: 0),
            width: 760,
            height: 460,
            fileName: "after-image-only.png"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: pureURL.path))

        // 7d. Original image preview + in-group switching (click Next from 1/2 -> 2/2)
        let previewImages = reproUser.images
        let preview1URL = try await captureView(
            DesktopMessageImagePreview(images: previewImages, initialIndex: 0, hidesOrdinaryImageFilename: true),
            width: 820,
            height: 600,
            fileName: "after-preview-image1.png"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: preview1URL.path))

        var switchedIndices: [Int] = []
        let previewSwitchURL = try await captureView(
            DesktopMessageImagePreview(
                images: previewImages,
                initialIndex: 0,
                hidesOrdinaryImageFilename: true,
                onSelectionChange: { switchedIndices.append($0) }
            ),
            width: 820,
            height: 600,
            fileName: "after-preview-switch.png",
            afterSettle: { window, host in
                // Click the second thumbnail in the bottom group strip (padding 18 + 2 + thumb1(64) + spacing(8) + half(32) = 124, y = 18 + 2 + 22 = 42).
                try self.click(in: window, at: NSPoint(x: 124, y: 42))
                try await Task.sleep(for: .milliseconds(250))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(switchedIndices, [1], "点击组内缩略图后应从第 1 张切换到第 2 张")

                let strings = self.collectVisibleStrings(in: host)
                XCTAssertFalse(
                    strings.contains(where: { $0.contains("剪贴板图片.png") }),
                    "原图预览标题也不应暴露剪贴板图片.png"
                )
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: previewSwitchURL.path))

        // Verify clicking back to image 1 via the top-bar previous button or thumbnail also works.
        var roundTripIndices: [Int] = []
        _ = try await captureView(
            DesktopMessageImagePreview(
                images: previewImages,
                initialIndex: 1,
                hidesOrdinaryImageFilename: true,
                onSelectionChange: { roundTripIndices.append($0) }
            ),
            width: 820,
            height: 600,
            fileName: "after-preview-image1.png",
            afterSettle: { window, host in
                // Click first thumbnail (padding 18 + 2 + 32 = 52, y = 42) to switch back from 2/2 -> 1/2.
                try self.click(in: window, at: NSPoint(x: 52, y: 42))
                try await Task.sleep(for: .milliseconds(250))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(roundTripIndices, [0], "从第 2 张应可切回第 1 张")
            }
        )
    }
}
