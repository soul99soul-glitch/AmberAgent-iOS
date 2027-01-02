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
        drawWaveform: Bool,
        dpi: Double? = nil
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
                .font: NSFont.systemFont(ofSize: 26, weight: .bold),
                .foregroundColor: NSColor.black,
            ])
            topLabel.draw(at: NSPoint(x: topBand.minX + 18, y: topBand.midY - topLabel.size().height / 2))

            let bottomBand = NSRect(x: cardMargin, y: cardMargin, width: CGFloat(width) - cardMargin * 2, height: 56)
            accent.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: bottomBand, xRadius: 12, yRadius: 12).fill()
            let bottomLabel = NSAttributedString(string: "BOTTOM · 完整边界可见", attributes: [
                .font: NSFont.systemFont(ofSize: 22, weight: .semibold),
                .foregroundColor: NSColor.darkGray,
            ])
            bottomLabel.draw(at: NSPoint(x: bottomBand.minX + 18, y: bottomBand.midY - bottomLabel.size().height / 2))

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

        guard let dpi else {
            return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        }
        let cgImage = try XCTUnwrap(rep.cgImage)
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyDPIWidth: dpi,
            kCGImagePropertyDPIHeight: dpi,
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeExifRotatedJPEG(rawWidth: Int, rawHeight: Int, orientation: Int) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: rawWidth, height: rawHeight, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        context.setFillColor(CGColor(red: 0.25, green: 0.55, blue: 0.85, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: rawWidth, height: rawHeight))
        let cgImage = try XCTUnwrap(context.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.jpeg.identifier as CFString, 1, nil))
        let props: [CFString: Any] = [
            kCGImagePropertyOrientation: orientation,
            kCGImagePropertyDPIWidth: 72.0,
            kCGImagePropertyDPIHeight: 72.0,
        ]
        CGImageDestinationAddImage(dest, cgImage, props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return out as Data
    }

    private func makeDataURL(_ pngData: Data, mime: String = "image/png") -> String {
        "data:\(mime);base64," + pngData.base64EncodedString()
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

    private func makeThreeCompatibleImageUserMessage(provider: DesktopTextProvider) throws -> DesktopMessage {
        let doc1 = try makeImportedImage(
            width: 1600, height: 900,
            background: NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.99, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.78, alpha: 1),
            title: "横图 1600x900",
            drawWaveform: false
        )
        let doc2 = try makeImportedImage(
            width: 900, height: 860,
            background: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.91, alpha: 1),
            accent: NSColor(calibratedRed: 0.74, green: 0.42, blue: 0.14, alpha: 1),
            title: "方图 900x860",
            drawWaveform: false
        )
        let doc3 = try makeImportedImage(
            width: 600, height: 960,
            background: NSColor(calibratedRed: 0.93, green: 0.97, blue: 0.94, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.52, blue: 0.36, alpha: 1),
            title: "竖图 600x960",
            drawWaveform: false
        )
        let seg1 = "三张混合比例："
        let seg2 = "窄窗自动换行，"
        let seg3 = "并保持贴边等高。"
        let submission = DesktopMessageAttachment.composeSubmission(
            draft: seg1 + seg2 + seg3,
            documents: [doc1, doc2, doc3],
            anchors: [doc1.id: seg1, doc2.id: seg1 + seg2, doc3.id: seg1 + seg2]
        )
        return try provider.userMessage(id: UUID(), text: submission.text, attachments: submission.attachments)
    }

    private func makeEqualHeightPureImageUserMessage(provider: DesktopTextProvider) throws -> DesktopMessage {
        let doc1 = try makeImportedImage(
            width: 1600, height: 900,
            background: NSColor(calibratedRed: 0.94, green: 0.96, blue: 0.99, alpha: 1),
            accent: NSColor(calibratedRed: 0.16, green: 0.42, blue: 0.78, alpha: 1),
            title: "纯图1 1600x900",
            drawWaveform: false
        )
        let doc2 = try makeImportedImage(
            width: 900, height: 1200,
            background: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.91, alpha: 1),
            accent: NSColor(calibratedRed: 0.74, green: 0.42, blue: 0.14, alpha: 1),
            title: "纯图2 900x1200",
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
        fileName: String?,
        settleCycles: Int = 10,
        afterSettle: ((NSWindow, NSHostingView<AnyView>) async throws -> Void)? = nil
    ) async throws -> URL? {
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
        guard let fileName else { return nil }
        try FileManager.default.createDirectory(at: Self.screenshotDirectory, withIntermediateDirectories: true)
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

    // MARK: - P1-1: Short user bubble hover controls stay right beside the bubble (regression fix)

    func testShortUserBubbleKeepsActionBarAdjacentInRealTranscript() async throws {
        let provider = RecordingProvider()
        let shortMsg = DesktopMessage(role: .user, text: "可以了？")
        let conv = DesktopConversation(title: "短气泡间距", messages: [shortMsg])
        let workspace = try makeTempWorkspace(conversations: [conv], provider: provider)

        var bubbleFrame = CGRect.zero
        var actionsFrame = CGRect.zero
        let probeRow = VStack(alignment: .trailing, spacing: 10) {
            DesktopUserBubbleRow {
                Color.clear
                    .frame(width: 50, height: 24)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { actionsFrame = $0 }
            } bubble: {
                let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
                Text("可以了？")
                    .font(.system(size: 15.5))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 11)
                    .background(shape.fill(DesktopTheme.paperDeep))
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { bubbleFrame = $0 }
            }
        }
        .frame(maxWidth: 500 + 58, alignment: .trailing)
        .frame(width: 680, alignment: .trailing)

        _ = try await captureView(probeRow, width: 720, height: 120, fileName: nil, settleCycles: 4)
        XCTAssertLessThan(bubbleFrame.width, 160, "短用户气泡不应被撑宽至 500pt")
        let gap = bubbleFrame.minX - actionsFrame.maxX
        XCTAssertEqual(gap, 8.0, accuracy: 2.0, "短用户气泡左侧操作条必须紧贴气泡 8pt，而不是被推离 425pt")

        // Also mount real DesktopSelectedTranscript and verify rendered short text view stays compact (< 180pt wide).
        _ = try await captureView(
            DesktopSelectedTranscript(workspace: workspace, focusRequest: nil, findRequest: 0),
            width: 820,
            height: 260,
            fileName: nil,
            settleCycles: 6,
            afterSettle: { _, host in
                let textViews = self.allViews(in: host).filter {
                    ($0.accessibilityValue() as? String) == "可以了？" && $0.bounds.width > 0
                }
                let target = try XCTUnwrap(textViews.first, "应在真实 transcript 中找到短用户气泡文本")
                XCTAssertLessThan(target.bounds.width, 160, "真实 DesktopTranscript 中短气泡宽度不应被撑大")
            }
        )
    }

    // MARK: - P1-2: True equal-height tight borders, zero white boxes, extreme-ratio wrapping, zero overflow

    func testTrueEqualHeightTightBordersExtremeWrappingAndNoOverflow() {
        // 1. Single ultra-wide image: border hugs exact aspect ratio, zero cropping, zero white box.
        let singleWide = DesktopUserImageLayout.compute(sizes: [CGSize(width: 2400, height: 160)], maxWidth: 460)
        XCTAssertEqual(singleWide.rows.count, 1)
        let solo = singleWide.rows[0].items[0]
        XCTAssertEqual(solo.slotSize, solo.contentSize, "单图外框必须紧贴画面，不能出现大白框")
        XCTAssertEqual(solo.contentSize.width, 460, accuracy: 1)
        XCTAssertEqual(solo.contentSize.height, 30, accuracy: 1)

        // 2. Repro (2400x160 + 900x860): extreme ultra-wide banner wraps cleanly onto row 1, near-square on row 2, zero white box!
        for width in [CGFloat(500), CGFloat(280)] {
            let reproLayout = DesktopUserImageLayout.compute(
                sizes: [CGSize(width: 2400, height: 160), CGSize(width: 900, height: 860)],
                maxWidth: width
            )
            XCTAssertEqual(reproLayout.rows.count, 2, "width=\(width) 超宽图与方图混排时应按原序分行，避免大白框或缩成邮票")
            XCTAssertEqual(reproLayout.rows[0].items.map(\.index), [0])
            XCTAssertEqual(reproLayout.rows[1].items.map(\.index), [1])
            for row in reproLayout.rows {
                for item in row.items {
                    XCTAssertEqual(item.slotSize, item.contentSize, "每张图边框必须紧贴真实画面（0% 白框留白）")
                }
                let rowWidth = row.items.reduce(0) { $0 + $1.slotSize.width }
                    + CGFloat(max(0, row.items.count - 1)) * reproLayout.spacing
                XCTAssertLessThanOrEqual(rowWidth, width + 0.01)
            }
        }

        // 3. Compatible two images (16:9 + 3:4, and iPhone 1179x2556 + Mac 1600x1000): TRUE equal content height, zero white box!
        let compatiblePairs: [(CGSize, CGSize)] = [
            (CGSize(width: 1600, height: 900), CGSize(width: 900, height: 1200)),
            (CGSize(width: 1179, height: 2556), CGSize(width: 1600, height: 1000)),
        ]
        for (a, b) in compatiblePairs {
            let layout = DesktopUserImageLayout.compute(sizes: [a, b], maxWidth: 500)
            XCTAssertEqual(layout.rows.count, 1)
            XCTAssertEqual(layout.rows[0].items.count, 2)
            let left = layout.rows[0].items[0]
            let right = layout.rows[0].items[1]
            XCTAssertEqual(left.slotSize, left.contentSize)
            XCTAssertEqual(right.slotSize, right.contentSize)
            XCTAssertEqual(left.contentSize.height, right.contentSize.height, accuracy: 0.5, "两张兼容图实际画面必须真正等高")
            XCTAssertGreaterThanOrEqual(left.contentSize.width, 72)
            XCTAssertGreaterThanOrEqual(right.contentSize.width, 72)
            XCTAssertLessThanOrEqual(left.slotSize.width + right.slotSize.width + layout.spacing, 500.01)
        }

        // 4. Pass 1 width-overflow case: (3:1, 3:1, 1:2) at 352pt must NEVER exceed 352pt!
        let tricky = DesktopUserImageLayout.compute(
            sizes: [CGSize(width: 900, height: 300), CGSize(width: 900, height: 300), CGSize(width: 300, height: 600)],
            maxWidth: 352
        )
        for row in tricky.rows {
            let totalWidth = row.items.reduce(0) { $0 + $1.slotSize.width }
                + CGFloat(max(0, row.items.count - 1)) * tricky.spacing
            XCTAssertLessThanOrEqual(totalWidth, 352.01, "行总宽不得超过可用宽度 352pt")
            for item in row.items {
                XCTAssertEqual(item.slotSize, item.contentSize)
            }
        }

        // 5. Three compatible images: wide 1 row of 3 equal height; narrow wraps to 2+1; 4 images -> 2+2.
        let sizes3 = [CGSize(width: 1600, height: 900), CGSize(width: 900, height: 860), CGSize(width: 600, height: 960)]
        let wide3 = DesktopUserImageLayout.compute(sizes: sizes3, maxWidth: 500)
        XCTAssertEqual(wide3.rows.count, 1)
        XCTAssertEqual(wide3.rows[0].items.map(\.index), [0, 1, 2])
        XCTAssertEqual(Set(wide3.rows[0].items.map(\.contentSize.height)).count, 1)

        let narrow3 = DesktopUserImageLayout.compute(sizes: sizes3, maxWidth: 280)
        XCTAssertEqual(narrow3.rows.count, 2, "窄窗下 3 张图应自适应换行")
        XCTAssertEqual(narrow3.rows[0].items.map(\.index), [0, 1])
        XCTAssertEqual(narrow3.rows[1].items.map(\.index), [2])
        XCTAssertEqual(narrow3.rows[0].items[0].contentSize.height, narrow3.rows[0].items[1].contentSize.height)

        let sizes4 = sizes3 + [CGSize(width: 1200, height: 900)]
        let fourLayout = DesktopUserImageLayout.compute(sizes: sizes4, maxWidth: 460)
        XCTAssertEqual(fourLayout.rows.count, 2)
        XCTAssertEqual(fourLayout.rows[0].items.map(\.index), [0, 1])
        XCTAssertEqual(fourLayout.rows[1].items.map(\.index), [2, 3])

        // 6. maxSingleHeight parameter also constrains multi-image row height.
        let capped = DesktopUserImageLayout.compute(
            sizes: [CGSize(width: 900, height: 900), CGSize(width: 900, height: 900)],
            maxWidth: 500,
            maxSingleHeight: 140
        )
        XCTAssertLessThanOrEqual(capped.rows[0].height, 140)
    }

    // MARK: - P1-3: Unknown placeholder is not 48x28 mini-box, failed state readable, negative cache works

    func testPlaceholderIsReadableAndFailedLocalProbeIsNegativeCached() async throws {
        let placeholderLayout = DesktopUserImageLayout.compute(sizes: [nil], maxWidth: 460)
        XCTAssertEqual(placeholderLayout.rows.count, 1)
        let placeholder = placeholderLayout.rows[0].items[0]
        XCTAssertTrue(placeholder.isPlaceholder)
        XCTAssertEqual(placeholder.slotSize.width, 240, accuracy: 1, "未知尺寸单图占位不能退化成 48x28 迷你框")
        XCTAssertEqual(placeholder.slotSize.height, 180, accuracy: 1)

        // Missing local file fails cleanly and renders readable error without clipping.
        let missingPath = "/tmp/amber-nonexistent-\(UUID().uuidString).png"
        let missingProbe1 = await DesktopRemoteImageCache.shared.probeSizeAsync(for: missingPath)
        let missingProbe2 = await DesktopRemoteImageCache.shared.probeSizeAsync(for: missingPath)
        XCTAssertNil(missingProbe1)
        XCTAssertNil(missingProbe2)

        var measuredFailedCardSize = CGSize.zero
        let brokenGroup = DesktopUserImageGroupView(
            images: [DesktopMessageImage(url: missingPath, name: "剪贴板图片.png")],
            maxWidth: 460
        )
        .onGeometryChange(for: CGSize.self) { $0.size } action: { measuredFailedCardSize = $0 }

        _ = try await captureView(
            brokenGroup,
            width: 500,
            height: 240,
            fileName: nil,
            settleCycles: 8
        )
        XCTAssertGreaterThanOrEqual(measuredFailedCardSize.width, 126, "加载失败容器宽度应足以完整展示失败文案，实际 \(measuredFailedCardSize)")
        XCTAssertGreaterThanOrEqual(measuredFailedCardSize.height, 40, "加载失败容器高度不得缩成 28pt 裁切文案，实际 \(measuredFailedCardSize)")
    }

    // MARK: - P1-4: Retina 144 DPI screenshot & EXIF-rotated JPEG have identical probe & decode logical sizes

    func testRetina144DPIAndExifRotatedImageSizesAreConsistentAcrossProbeAndDecode() async throws {
        DesktopRemoteImageCache.shared.clear()

        // 1. 144 DPI Retina screenshot (600x400 px -> 300x200 pt)
        let retinaData = try makeSyntheticPNG(
            width: 600, height: 400,
            background: .white, accent: .systemBlue,
            title: "Retina 2x", leftBadge: "L", rightBadge: "R",
            drawWaveform: false, dpi: 144.0
        )
        let retinaURL = makeDataURL(retinaData)
        let probedRetina = await DesktopRemoteImageCache.shared.probeSizeAsync(for: retinaURL)
        XCTAssertEqual(probedRetina, CGSize(width: 300, height: 200))

        let decodedRetinaThumb = await DesktopRemoteImageCache.shared.loadImage(
            from: retinaURL,
            request: .init(width: 560, height: 560, scale: 2.0, tile: true)
        )
        let decodedRetinaFull = await DesktopRemoteImageCache.shared.loadImage(from: retinaURL, request: nil)
        XCTAssertEqual(try XCTUnwrap(decodedRetinaThumb).size, CGSize(width: 300, height: 200))
        XCTAssertEqual(try XCTUnwrap(decodedRetinaFull).size, CGSize(width: 300, height: 200))

        // 2. EXIF Orientation 6 (raw 800x400 rotated 90° CW -> portrait 400x800)
        let exifData = try makeExifRotatedJPEG(rawWidth: 800, rawHeight: 400, orientation: 6)
        let exifURL = makeDataURL(exifData, mime: "image/jpeg")
        let probedExif = await DesktopRemoteImageCache.shared.probeSizeAsync(for: exifURL)
        XCTAssertEqual(probedExif, CGSize(width: 400, height: 800))

        let decodedExifThumb = await DesktopRemoteImageCache.shared.loadImage(
            from: exifURL,
            request: .init(width: 200, height: 200, scale: 1.0, tile: true)
        )
        let decodedExifFull = await DesktopRemoteImageCache.shared.loadImage(from: exifURL, request: nil)
        XCTAssertEqual(try XCTUnwrap(decodedExifThumb).size, CGSize(width: 400, height: 800))
        XCTAssertEqual(try XCTUnwrap(decodedExifFull).size, CGSize(width: 400, height: 800))
    }

    // MARK: - P1-5: Verbatim inline Markdown media extraction + skip documents & fenced code blocks

    func testInlineMarkdownMediaPreservesSpacesNewlinesAndSkipsDocumentsAndCodeBlocks() {
        // 1. Pass 1 exact case: leading/trailing spaces and newline around Markdown image
        let msg1 = DesktopMessage(
            role: .user,
            text: "  A \n![图](https://example.invalid/a.png) B  \n",
            parts: [.text("  A \n![图](https://example.invalid/a.png) B  \n")]
        )
        let pres1 = DesktopUserMessagePresentation.from(msg1)
        XCTAssertEqual(pres1.images.count, 1)
        XCTAssertEqual(pres1.images[0].url, "https://example.invalid/a.png")
        XCTAssertEqual(pres1.text, "  A \n B  \n")

        // 2. Pass 2 exact case: spaces around inline image never collapsed into "helloworld"
        let msg2 = DesktopMessage(
            role: .user,
            text: "hello ![a](https://example.com/a.png) world",
            parts: [.text("hello ![a](https://example.com/a.png) world")]
        )
        let pres2 = DesktopUserMessagePresentation.from(msg2)
        XCTAssertEqual(pres2.images.count, 1)
        XCTAssertEqual(pres2.text, "hello  world")

        // 3. Consecutive images with space between them preserve exact whitespace
        let msg3 = DesktopMessage(
            role: .user,
            text: "A ![1](https://example.invalid/1.png) ![2](https://example.invalid/2.png) B",
            parts: [.text("A ![1](https://example.invalid/1.png) ![2](https://example.invalid/2.png) B")]
        )
        let pres3 = DesktopUserMessagePresentation.from(msg3)
        XCTAssertEqual(pres3.images.count, 2)
        XCTAssertEqual(pres3.text, "A   B")

        // 4. Document attachment containing Markdown media must NOT be extracted
        let docBody = "\n\n--- spec.md ---\n# 设计\n![diagram](https://example.com/d.png)\n[demo](https://example.com/v.mp4)\n---\n"
        let msg4 = DesktopMessage(
            role: .user,
            text: "看下文档" + docBody,
            parts: [.text("看下文档"), .text(docBody)]
        )
        let pres4 = DesktopUserMessagePresentation.from(msg4)
        XCTAssertTrue(pres4.images.isEmpty, "文档附件正文内的 Markdown 图片不得被抽到用户图片组")
        XCTAssertTrue(pres4.videos.isEmpty, "文档附件正文内的视频链接不得被抽到用户媒体组")
        XCTAssertEqual(pres4.text, "看下文档" + docBody)

        // 5. Fenced code block containing Markdown image must NOT be extracted
        let fenced = "示例：\n```md\n![code](https://example.com/code.png)\n```\n结尾"
        let msg5 = DesktopMessage(role: .user, text: fenced, parts: [.text(fenced)])
        let pres5 = DesktopUserMessagePresentation.from(msg5)
        XCTAssertTrue(pres5.images.isEmpty, "围栏代码块内的 Markdown 图片不得被抽取")
        XCTAssertEqual(pres5.text, fenced)
    }

    // MARK: - P1-6: Whole-group copy writes ALL images + verbatim text in order and fails on broken image

    func testGroupCopyWritesAllImagesAndTextInDisplayOrderAndRejectsBrokenImage() async throws {
        let provider = RecordingProvider()
        let repro = try makeReproSubmission()
        let userMsg = try provider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)
        let group = DesktopUserMessagePresentation.from(userMsg)
        XCTAssertEqual(group.images.count, 2)

        // 1. Mixed 2-image + text group copy into isolated pasteboard
        let pb1 = NSPasteboard(name: NSPasteboard.Name("amber.test.groupcopy.\(UUID().uuidString)"))
        pb1.clearContents()
        let ok = await DesktopRemoteImageCache.shared.copyMessageGroupToPasteboard(
            imageSources: group.images.map(\.url),
            text: group.text,
            pasteboard: pb1
        )
        XCTAssertTrue(ok)
        XCTAssertEqual(pb1.pasteboardItems?.count, 3, "应一次写入 2 张图 + 1 段正文")
        let copiedImages = try XCTUnwrap(pb1.readObjects(forClasses: [NSImage.self]) as? [NSImage])
        XCTAssertEqual(copiedImages.count, 2)
        XCTAssertEqual(copiedImages[0].size, CGSize(width: 2400, height: 160))
        XCTAssertEqual(copiedImages[1].size, CGSize(width: 900, height: 860))
        XCTAssertEqual(pb1.string(forType: .string), repro.expectedConcatenated)

        // 2. Pure 2-image copy writes BOTH images (not just the first!)
        let pb2 = NSPasteboard(name: NSPasteboard.Name("amber.test.purecopy.\(UUID().uuidString)"))
        pb2.clearContents()
        let okPure = await DesktopRemoteImageCache.shared.copyMessageGroupToPasteboard(
            imageSources: group.images.map(\.url),
            text: nil,
            pasteboard: pb2
        )
        XCTAssertTrue(okPure)
        let pureImages = try XCTUnwrap(pb2.readObjects(forClasses: [NSImage.self]) as? [NSImage])
        XCTAssertEqual(pureImages.count, 2)

        // 3. Partial image load failure must NOT falsely report success
        let pb3 = NSPasteboard(name: NSPasteboard.Name("amber.test.failcopy.\(UUID().uuidString)"))
        pb3.clearContents()
        let okFail = await DesktopRemoteImageCache.shared.copyMessageGroupToPasteboard(
            imageSources: [group.images[0].url, "/tmp/amber-missing-\(UUID().uuidString).png"],
            text: group.text,
            pasteboard: pb3
        )
        XCTAssertFalse(okFail, "组内有图片加载失败时不得静默回报整组复制成功")
    }

    // MARK: - P2 Fixes: Pure-image quote fallback, assistant/shared-preview isolation, document filename policy

    func testPureImageQuoteFallbackAssistantIsolationAndDocumentPolicy() throws {
        let provider = RecordingProvider()
        let pureImgMsg = try makeEqualHeightPureImageUserMessage(provider: provider)

        // Pure-image quote fallback shows "图片 × 2" without mutating replyTo.preview (model payload untouched!)
        let fallback2 = DesktopReplyPreview.fallbackPreview(for: pureImgMsg)
        XCTAssertEqual(fallback2, "图片 × 2")
        let emptyPreviewReply = DesktopReplyTo(conversationId: "c", originLedgerId: "local:c", eventId: "e", role: "user", preview: "")
        let resolvedAvailable = DesktopReplyPreview.resolvedDisplay(replyTo: emptyPreviewReply, fallbackPreview: fallback2)
        XCTAssertEqual(resolvedAvailable.text, "图片 × 2")
        XCTAssertFalse(resolvedAvailable.isUnavailable)
        let deletedReply = DesktopReplyTo(conversationId: "c", originLedgerId: "local:c", eventId: "e", role: "user", preview: "", unavailable: true)
        let resolvedDeleted = DesktopReplyPreview.resolvedDisplay(replyTo: deletedReply, fallbackPreview: fallback2)
        XCTAssertEqual(resolvedDeleted.text, "原消息不可用")
        XCTAssertTrue(resolvedDeleted.isUnavailable, "已删除消息即使存在 fallbackPreview 也必须尊重 unavailable 标记")
        let singleImgMsg = DesktopMessage(role: .user, text: "", images: [pureImgMsg.images[0]], parts: [.image(pureImgMsg.images[0])])
        XCTAssertEqual(DesktopReplyPreview.fallbackPreview(for: singleImgMsg), "图片")

        // Composer pending reply bar also resolves pure-image quote fallback instead of showing "原消息不可用".
        let convForComposer = DesktopConversation(title: "纯图引用草稿", messages: [pureImgMsg, singleImgMsg])
        let pureRef = pureImgMsg.resolvedOrigin(in: convForComposer.id)
        let pendingPureReply = DesktopReplyTo(
            conversationId: pureRef.conversationId,
            originLedgerId: pureRef.originLedgerId,
            eventId: pureRef.eventId,
            role: "user",
            preview: ""
        )
        let composerPure = DesktopComposer.resolvedPendingReplyDisplay(pendingPureReply, in: convForComposer)
        XCTAssertEqual(composerPure.text, "图片 × 2")
        XCTAssertFalse(composerPure.isUnavailable)
        let singleRef = singleImgMsg.resolvedOrigin(in: convForComposer.id)
        let pendingSingleReply = DesktopReplyTo(
            conversationId: singleRef.conversationId,
            originLedgerId: singleRef.originLedgerId,
            eventId: singleRef.eventId,
            role: "user",
            preview: ""
        )
        let composerSingle = DesktopComposer.resolvedPendingReplyDisplay(pendingSingleReply, in: convForComposer)
        XCTAssertEqual(composerSingle.text, "图片")
        XCTAssertFalse(composerSingle.isUnavailable)
        let pendingDeletedReply = DesktopReplyTo(
            conversationId: pureRef.conversationId,
            originLedgerId: pureRef.originLedgerId,
            eventId: pureRef.eventId,
            role: "user",
            preview: "",
            unavailable: true
        )
        let composerDeleted = DesktopComposer.resolvedPendingReplyDisplay(pendingDeletedReply, in: convForComposer)
        XCTAssertEqual(composerDeleted.text, "原消息不可用")
        XCTAssertTrue(composerDeleted.isUnavailable)

        // Assistant shared preview defaults to NO thumbnail strip and NO forced user copy ripple.
        let defaultPreview = DesktopMessageImagePreview(images: pureImgMsg.images, initialIndex: 0)
        XCTAssertFalse(defaultPreview.showsThumbnailStrip, "共享预览默认不启用缩略图条，避免影响助手和搜索图片预览")
        XCTAssertFalse(defaultPreview.hidesOrdinaryImageFilename)
        // Empty images guard does not crash.
        let emptyPreview = DesktopMessageImagePreview(images: [], initialIndex: 0)
        XCTAssertTrue(emptyPreview.images.isEmpty)

        // Document filename policy hides ordinary images and keeps documents (including code & paged PDFs).
        XCTAssertNil(DesktopMessageImageDisplayPolicy.visibleCaption(
            for: DesktopMessageImage(url: "data:image/png;base64,AA==", name: "剪贴板图片.png"),
            hidesOrdinaryImageFilename: true
        ))
        XCTAssertNil(DesktopMessageImageDisplayPolicy.visibleCaption(
            for: DesktopMessageImage(url: "data:image/png;base64,AA==", name: "IMG_9910.HEIC"),
            hidesOrdinaryImageFilename: true
        ))
        XCTAssertEqual(DesktopMessageImageDisplayPolicy.visibleCaption(
            for: DesktopMessageImage(url: "data:image/png;base64,AA==", name: "设计规范.pdf (第 1 页)"),
            hidesOrdinaryImageFilename: true
        ), "设计规范.pdf (第 1 页)")
        XCTAssertEqual(DesktopMessageImageDisplayPolicy.visibleCaption(
            for: DesktopMessageImage(url: "data:image/png;base64,AA==", name: "DesktopTranscript.swift"),
            hidesOrdinaryImageFilename: true
        ), "DesktopTranscript.swift")

        // Assistant interleaved message remains unaffected.
        let assistantMsg = DesktopMessage(
            role: .assistant,
            text: "前文后文",
            images: pureImgMsg.images,
            parts: [.text("前文"), .image(pureImgMsg.images[0]), .text("后文"), .image(pureImgMsg.images[1])]
        )
        XCTAssertEqual(assistantMsg.orderedDisplayBlocks(streaming: false).count, 4)
    }

    // MARK: - History Reload (Real KMP SQLite storage in temp directory)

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

        let storage2 = DesktopKMPConversationStorage(directory: tempDir)
        let loaded = try await storage2.load(conversation.id)
        let reloaded = try XCTUnwrap(loaded)
        let reloadedUser = try XCTUnwrap(reloaded.messages.first(where: { $0.role == .user }))

        XCTAssertEqual(reloadedUser.orderedContentParts.map(\.kind), [.text, .image, .text, .image, .text])
        let presentation = DesktopUserMessagePresentation.from(reloadedUser)
        XCTAssertEqual(presentation.images.count, 2)
        XCTAssertEqual(presentation.text, repro.expectedConcatenated)
        for img in presentation.images {
            XCTAssertNil(DesktopMessageImageDisplayPolicy.visibleCaption(for: img, hidesOrdinaryImageFilename: true))
        }
    }

    // MARK: - Edit & Resend preserves exact interleaved model part order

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

        let kmpMessages = try DesktopProviderBridge.shared.messages(json: DesktopJSON.encode([resentUser]))
        let kmpParts = try XCTUnwrap(kmpMessages.first?.parts)
        XCTAssertEqual(kmpParts.count, 5, "编辑重发后模型收到的图文分段数量和顺序不能变")
        XCTAssertEqual((kmpParts[0] as? UIMessagePart.Text)?.text, "修改后的开头：")
        XCTAssertTrue(kmpParts[1] is UIMessagePart.Image)
        XCTAssertEqual((kmpParts[2] as? UIMessagePart.Text)?.text, " 再对比一下右侧栏这张卡片，")
        XCTAssertTrue(kmpParts[3] is UIMessagePart.Image)
        XCTAssertEqual((kmpParts[4] as? UIMessagePart.Text)?.text, "。\n帮我一起调一下排版，保留这里的换行和空格。")

        let updatedPresentation = DesktopUserMessagePresentation.from(resentUser)
        XCTAssertEqual(updatedPresentation.images.count, 2)
        XCTAssertEqual(
            updatedPresentation.text,
            "修改后的开头： 再对比一下右侧栏这张卡片，。\n帮我一起调一下排版，保留这里的换行和空格。"
        )
    }

    // MARK: - Real UI Screenshots (Wide, Narrow, Pure-Image, Preview Switch)

    func testRenderAfterFixScreenshotsAndVerifyPreviewSwitch() async throws {
        let provider = RecordingProvider()
        let repro = try makeReproSubmission()
        let reproUser = try provider.userMessage(id: UUID(), text: repro.text, attachments: repro.attachments)
        let reply1 = DesktopMessage(role: .assistant, text: "收到，我来看一下这两张图和你的说明。")

        // 1. Wide window: exact repro conversation (ultra-wide full-width row 1 + near-square tight row 2, 0% white box)
        let wideConv = DesktopConversation(title: "多图修复宽窗", messages: [reproUser, reply1])
        let wideWorkspace = try makeTempWorkspace(conversations: [wideConv], provider: provider)
        let wideURL = try await captureView(
            DesktopSelectedTranscript(workspace: wideWorkspace, focusRequest: nil, findRequest: 0),
            width: 820,
            height: 680,
            fileName: "after-wide.png",
            afterSettle: { _, host in
                let strings = self.collectVisibleStrings(in: host)
                XCTAssertFalse(strings.contains(where: { $0.contains("剪贴板图片.png") }))
                XCTAssertTrue(strings.contains(where: { $0.contains("先看下这条超宽语音条的样式， 再对比一下右侧栏这张卡片，。") }))
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(wideURL).path))

        // 2. Narrow window: repro (2 images) + 3 compatible images wrapping into [2 equal-height] + [1] (separate sends never merged)
        let threeImgUser = try makeThreeCompatibleImageUserMessage(provider: provider)
        let narrowConv = DesktopConversation(title: "多图修复窄窗", messages: [reproUser, threeImgUser])
        let narrowWorkspace = try makeTempWorkspace(conversations: [narrowConv], provider: provider)
        let narrowURL = try await captureView(
            DesktopSelectedTranscript(workspace: narrowWorkspace, focusRequest: nil, findRequest: 0),
            width: 420,
            height: 920,
            fileName: "after-narrow.png"
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(narrowURL).path))

        // 3. Pure image send: two mixed-ratio images (16:9 + 3:4) truly equal-height side-by-side, tight borders, no text bubble
        let pureImgUser = try makeEqualHeightPureImageUserMessage(provider: provider)
        let quotedReply = DesktopMessage(
            role: .assistant,
            text: "已收到两张纯图片。",
            replyTo: DesktopReplyTo(
                conversationId: UUID().uuidString.lowercased(),
                originLedgerId: "local:test",
                eventId: pureImgMsgOriginEventID(for: pureImgUser),
                role: "user",
                preview: ""
            )
        )
        var pureConv = DesktopConversation(title: "纯图发送", messages: [pureImgUser, quotedReply])
        let convKey = pureConv.id.uuidString.lowercased()
        pureConv.messages[0].originRef = DesktopMessageOriginRef(
            conversationId: convKey,
            originLedgerId: "local:\(convKey)",
            eventId: pureImgUser.id.uuidString.lowercased()
        )
        pureConv.messages[1].replyTo = DesktopReplyTo(
            conversationId: convKey,
            originLedgerId: "local:\(convKey)",
            eventId: pureImgUser.id.uuidString.lowercased(),
            role: "user",
            preview: ""
        )
        let pureWorkspace = try makeTempWorkspace(conversations: [pureConv], provider: provider)
        let pureURL = try await captureView(
            DesktopSelectedTranscript(workspace: pureWorkspace, focusRequest: nil, findRequest: 0),
            width: 760,
            height: 460,
            fileName: "after-image-only.png",
            afterSettle: { _, host in
                let strings = self.collectVisibleStrings(in: host)
                XCTAssertFalse(strings.contains("原消息不可用"), "纯图消息引用不应误显原消息不可用")
                XCTAssertFalse(strings.contains(where: { $0.contains("剪贴板图片.png") }))
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(pureURL).path))

        // 4. Original image preview + in-group switching (1/2 -> 2/2 and back 2/2 -> 1/2)
        let previewImages = reproUser.images
        var switchedIndices: [Int] = []
        let previewSwitchURL = try await captureView(
            DesktopMessageImagePreview(
                images: previewImages,
                initialIndex: 0,
                hidesOrdinaryImageFilename: true,
                showsThumbnailStrip: true,
                onSelectionChange: { switchedIndices.append($0) }
            ),
            width: 820,
            height: 600,
            fileName: "after-preview-switch.png",
            afterSettle: { window, host in
                try self.click(in: window, at: NSPoint(x: 124, y: 42))
                try await Task.sleep(for: .milliseconds(250))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(switchedIndices, [1], "点击组内缩略图应从第 1 张切换到第 2 张")
                let strings = self.collectVisibleStrings(in: host)
                XCTAssertFalse(strings.contains(where: { $0.contains("剪贴板图片.png") }))
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(previewSwitchURL).path))

        var roundTripIndices: [Int] = []
        let preview1URL = try await captureView(
            DesktopMessageImagePreview(
                images: previewImages,
                initialIndex: 1,
                hidesOrdinaryImageFilename: true,
                showsThumbnailStrip: true,
                onSelectionChange: { roundTripIndices.append($0) }
            ),
            width: 820,
            height: 600,
            fileName: "after-preview-image1.png",
            afterSettle: { window, host in
                try self.click(in: window, at: NSPoint(x: 52, y: 42))
                try await Task.sleep(for: .milliseconds(250))
                host.layoutSubtreeIfNeeded()
                XCTAssertEqual(roundTripIndices, [0], "从第 2 张应可切回第 1 张")
            }
        )
        XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(preview1URL).path))
    }

    private func pureImgMsgOriginEventID(for msg: DesktopMessage) -> String {
        msg.id.uuidString.lowercased()
    }
}
