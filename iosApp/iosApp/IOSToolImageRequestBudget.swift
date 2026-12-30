import Foundation
import ImageIO
@preconcurrency import Shared

/// Request-only budget for images inside tool results (phone screenshots, page captures).
///
/// Every model step re-sends the whole history, so a 50-step phone run used to upload
/// every screenshot again on each step. Only the latest `keepRecentToolResults` tool
/// results that carry real images keep them; older ones get a deterministic text
/// placeholder. Only the latest phone UI tree keeps its controls. Separate receipts,
/// list data and OCR text stay intact. The persisted conversation is never touched.
///
/// Prefix stability: tool results are only ever appended, so the kept window only moves
/// forward. A result loses its image once and keeps the same placeholder in every later
/// round. Results that already carry a placeholder (e.g. a background continuation of an
/// edited view) or a missing blob still count toward the step ordinal, so numbering does
/// not shift.
///
/// Missing blobs: storage resolves a lost screenshot blob to a 1x1 PNG placeholder
/// (`isMissingBlobPlaceholder()`, marker metadata or placeholder url). At any depth inside
/// tool results it is always sent as `missingBlobText` and never occupies the kept window.
///
/// Images attached by the user (or generated into message parts) are top-level message
/// parts, not tool outputs, and are never changed.
enum IOSToolImageRequestBudget {
    /// Keep the latest 3 tool-result screenshots in multi-step visual & phone contexts
    /// (supporting before/after comparison plus the latest frame), while converting older
    /// frames into compact text summaries. Context compaction still protects overall budget.
    static let keepRecentToolResults = 3
    static let placeholderPrefix = "[较早的截图已省略"
    static var missingBlobMetadataKey: String { ConversationBlobsKt.MISSING_BLOB_METADATA_KEY }
    static let missingBlobText = "[截图文件缺失]"
    static let oldPhoneTree = "[较早的手机界面树已省略]"

    /// Match PhoneObservation.compactText, never general tool output or receipt JSON.
    private static func isPhoneTree(_ part: UIMessagePart) -> Bool {
        guard let text = (part as? UIMessagePart.Text)?.text, text.hasPrefix("app=") else { return false }
        let header = text.prefix { $0 != "\n" }
        return header.contains(" pid=") && header.contains(" observation=") && header.contains(" truncated=")
    }

    fileprivate struct Replacement: Equatable {
        var placeholder: String?
        var keepLatest = false
        var foldedTrees: [Int] = []
    }

    static func placeholderText(step: Int) -> String {
        "\(placeholderPrefix)：第 \(step) 步]"
    }

    /// Generates a deterministic compact text summary for an omitted historical frame,
    /// preserving app/action/outcome metadata when available.
    static func placeholderText(step: Int, summary: String?) -> String {
        guard let summary = summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else {
            return placeholderText(step: step)
        }
        return "\(placeholderPrefix)：第 \(step) 步 · \(summary)]"
    }

    fileprivate static func compactSummary(for tool: UIMessagePart.Tool) -> String? {
        var components: [String] = []
        var bundleLabel: String?
        var outcomeLabel: String?

        for part in tool.output {
            guard let text = (part as? UIMessagePart.Text)?.text else { continue }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{"),
               let data = trimmed.data(using: .utf8),
               let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if outcomeLabel == nil, let outcome = obj["outcome"] as? String, !outcome.isEmpty {
                    outcomeLabel = outcome
                }
                if bundleLabel == nil, let bundle = obj["bundle_id"] as? String, !bundle.isEmpty {
                    bundleLabel = bundle
                }
            } else if bundleLabel == nil {
                // Compact observation tree header starts with e.g. `app=com.tencent.xin ...` or `bundle=...`
                for line in trimmed.split(separator: "\n").prefix(2) {
                    let s = String(line)
                    if let range = s.range(of: #"app=([^\s,;]+)"#, options: .regularExpression) {
                        bundleLabel = String(s[range].dropFirst(4))
                        break
                    }
                    if let range = s.range(of: #"bundle=([^\s,;]+)"#, options: .regularExpression) {
                        bundleLabel = String(s[range].dropFirst(7))
                        break
                    }
                }
            }
        }

        if let bundleLabel { components.append(bundleLabel) }
        if let outcomeLabel { components.append(outcomeLabel) }
        guard !components.isEmpty else { return nil }
        return "\(tool.toolName)(\(components.joined(separator: ", ")))"
    }

    /// Storage contract (ConversationBlobs.kt): marker metadata OR the placeholder url, so it
    /// still holds after an upper layer rebuilt the part with `metadata: nil`.
    static func isMissingBlobPlaceholder(_ image: UIMessagePart.Image) -> Bool {
        image.isMissingBlobPlaceholder()
    }

    fileprivate enum Kind { case image, dropped, missingOnly }

    static func apply(_ messages: [UIMessage], keepRecent: Int = keepRecentToolResults) -> [UIMessage] {
        Memo.shared.recordRun()
        // Every tool result that has (or had) a screenshot, in transcript order.
        // Per-message scans are cached weakly by immutable UIMessage identity so
        // 2,000+ historical messages do not re-bridge `message.parts` on every update.
        var located: [(message: Int, part: Int, kind: Kind, hasMissing: Bool, imageCount: Int)] = []
        var trees: [(message: Int, part: Int, output: Int)] = []
        for (messageIndex, message) in messages.enumerated() {
            let scan = Memo.shared.scanHits(for: message)
            for hit in scan.hits {
                located.append((messageIndex, hit.part, hit.kind, hit.hasMissing, hit.imageCount))
            }
            for tree in scan.trees {
                trees.append((messageIndex, tree.part, tree.output))
            }
        }
        // The kept window holds the latest results with real images only.
        let imageOrdinals = located.indices.filter { located[$0].kind == .image }
        let kept = Set(imageOrdinals.suffix(max(keepRecent, 0)))

        var replacements: [Int: [Int: Replacement]] = [:]
        for (ordinal, entry) in located.enumerated() {
            switch entry.kind {
            case .image where !kept.contains(ordinal):
                let tool = messages[entry.message].parts[entry.part] as? UIMessagePart.Tool
                let summary = tool.flatMap { compactSummary(for: $0) }
                replacements[entry.message, default: [:]][entry.part] = Replacement(placeholder: placeholderText(step: ordinal + 1, summary: summary))
            case .image where entry.imageCount > 1:
                replacements[entry.message, default: [:]][entry.part] = Replacement(placeholder: placeholderText(step: ordinal + 1), keepLatest: true)
            case .image where entry.hasMissing, .missingOnly:
                replacements[entry.message, default: [:]][entry.part] = Replacement()
            default:
                break
            }
        }
        for tree in trees.dropLast() {
            replacements[tree.message, default: [:]][tree.part, default: Replacement()].foldedTrees.append(tree.output)
        }
        guard !replacements.isEmpty else { return messages }

        return messages.enumerated().map { messageIndex, message in
            guard let parts = replacements[messageIndex] else { return message }
            let newParts: [UIMessagePart] = message.parts.enumerated().map { partIndex, part in
                guard let replacement = parts[partIndex], let tool = part as? UIMessagePart.Tool else { return part }
                return Memo.shared.transformed(tool, replacement: replacement)
            }
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: newParts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt,
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }
    }

    /// Same result as `apply`, reused while the transcript is unchanged (identical message
    /// objects). For hot read-only paths such as the context gauge, which renders on every
    /// stream delta and keystroke.
    static func memoizedApply(_ messages: [UIMessage]) -> [UIMessage] {
        Memo.shared.budgeted(messages)
    }

    static func containsImage(_ parts: [UIMessagePart]) -> Bool {
        scan(parts).imageCount > 0
    }

    private static func scan(_ parts: [UIMessagePart]) -> (imageCount: Int, missing: Bool, placeholder: Bool) {
        var result = (imageCount: 0, missing: false, placeholder: false)
        for part in parts {
            if let image = part as? UIMessagePart.Image {
                if isMissingBlobPlaceholder(image) { result.missing = true } else { result.imageCount += 1 }
            } else if let text = part as? UIMessagePart.Text {
                if text.text.hasPrefix(placeholderPrefix) || text.text == missingBlobText { result.placeholder = true }
            } else if let tool = part as? UIMessagePart.Tool {
                let nested = scan(tool.output)
                result.imageCount += nested.imageCount
                result.missing = result.missing || nested.missing
                result.placeholder = result.placeholder || nested.placeholder
            }
        }
        return result
    }

    /// Missing blobs always become `missingBlobText`; real images become `placeholder` when given.
    fileprivate static func replacingFrames(
        in tool: UIMessagePart.Tool, replacement: Replacement
    ) -> UIMessagePart.Tool {
        var keep = replacement.keepLatest
        let placeholder = replacement.placeholder
        func replace(in tool: UIMessagePart.Tool, foldedTrees: [Int] = []) -> UIMessagePart.Tool {
            let output = tool.output.enumerated().reversed().map { index, part -> UIMessagePart in
                if foldedTrees.contains(index) { return UIMessagePart.Text(text: oldPhoneTree, metadata: nil) }
                if let image = part as? UIMessagePart.Image {
                    if isMissingBlobPlaceholder(image) { return UIMessagePart.Text(text: missingBlobText, metadata: nil) }
                    if keep {
                        keep = false
                        return part
                    }
                    if let placeholder { return UIMessagePart.Text(text: placeholder, metadata: nil) }
                }
                if let nested = part as? UIMessagePart.Tool {
                    let scan = scan(nested.output)
                    if scan.missing || (scan.imageCount > 0 && placeholder != nil) { return replace(in: nested) }
                }
                return part
            }
            return PromptTranscript.shared.doCopyTool(tool: tool, input: tool.input, output: Array(output.reversed()))
        }
        return replace(in: tool, foldedTrees: replacement.foldedTrees)
    }

    /// Identity caches so repeated budgeting hands back the same Kotlin objects: the
    /// identity-keyed token estimate memo keeps hitting, and an unchanged transcript is
    /// not re-scanned at all. KMP parts and messages are immutable, so identity is content.
    fileprivate final class Memo: @unchecked Sendable {
        static let shared = Memo()

        private final class ToolEntry: NSObject {
            let replacement: Replacement
            let result: UIMessagePart.Tool
            init(replacement: Replacement, result: UIMessagePart.Tool) {
                self.replacement = replacement
                self.result = result
            }
        }

        final class MessageScanEntry: NSObject {
            var hits: [(part: Int, kind: Kind, hasMissing: Bool, imageCount: Int)] = []
            var trees: [(part: Int, output: Int)] = []
        }

        private let lock = NSLock()
        private var runs = 0
        private var lastInput: [UIMessage] = []
        private var lastOutput: [UIMessage] = []
        private let tools = NSMapTable<UIMessagePart.Tool, ToolEntry>(
            keyOptions: [.weakMemory, .objectPointerPersonality],
            valueOptions: .strongMemory
        )
        private let messageScans = NSMapTable<UIMessage, MessageScanEntry>(
            keyOptions: [.weakMemory, .objectPointerPersonality],
            valueOptions: .strongMemory
        )

        var runCount: Int { lock.withLock { runs } }

        func recordRun() { lock.withLock { runs += 1 } }

        func scanHits(for message: UIMessage) -> MessageScanEntry {
            if let entry = lock.withLock({ messageScans.object(forKey: message) }) { return entry }
            let entry = MessageScanEntry()
            for (partIndex, part) in message.parts.enumerated() {
                guard let tool = part as? UIMessagePart.Tool else { continue }
                // Generated files have their own request-only preview window at provider dispatch.
                if tool.toolName == "generate_image" { continue }
                let output = tool.output
                if IOSPhoneControlToolCatalog.isPhoneTool(name: tool.toolName) {
                    for index in output.indices where IOSToolImageRequestBudget.isPhoneTree(output[index]) {
                        entry.trees.append((partIndex, index))
                    }
                }
                let scan = IOSToolImageRequestBudget.scan(output)
                if scan.imageCount > 0 {
                    entry.hits.append((partIndex, .image, scan.missing, scan.imageCount))
                } else if scan.missing {
                    entry.hits.append((partIndex, .missingOnly, true, 0))
                } else if scan.placeholder {
                    entry.hits.append((partIndex, .dropped, false, 0))
                }
            }
            lock.withLock { messageScans.setObject(entry, forKey: message) }
            return entry
        }

        func transformed(_ tool: UIMessagePart.Tool, replacement: Replacement) -> UIMessagePart.Tool {
            if let entry = lock.withLock({ tools.object(forKey: tool) }), entry.replacement == replacement {
                return entry.result
            }
            let result = IOSToolImageRequestBudget.replacingFrames(in: tool, replacement: replacement)
            lock.withLock { tools.setObject(ToolEntry(replacement: replacement, result: result), forKey: tool) }
            return result
        }

        func budgeted(_ messages: [UIMessage]) -> [UIMessage] {
            let cached: [UIMessage]? = lock.withLock {
                guard lastInput.count == messages.count,
                      zip(lastInput, messages).allSatisfy({ $0 === $1 }) else { return nil }
                return lastOutput
            }
            if let cached { return cached }
            let output = IOSToolImageRequestBudget.apply(messages)
            lock.withLock {
                lastInput = messages
                lastOutput = output
            }
            return output
        }

        func clearMemoryCache() {
            lock.withLock {
                lastInput.removeAll(keepingCapacity: false)
                lastOutput.removeAll(keepingCapacity: false)
                tools.removeAllObjects()
                messageScans.removeAllObjects()
            }
        }
    }

    static func clearMemoryCache() {
        Memo.shared.clearMemoryCache()
    }

#if DEBUG
    /// Number of full `apply` passes so far (spy for the gauge memo test).
    static var applyRunCountForTesting: Int { Memo.shared.runCount }
#endif
}

/// Token estimate for one image, consistent with how providers bill images.
///
/// A flat guess hid the real cost of full-resolution screenshots. Pixel size is read from
/// the image header (only a base64 prefix is decoded) and priced as the most expensive of:
/// - Anthropic: resized to <= 1568 px long edge and <= 1.15 MP, tokens = w * h / 750
/// - OpenAI high detail: fit 2048 square, short side <= 768, 85 + 170 per 512 px tile
/// - Gemini: 258 per 768 px tile (258 total when both sides <= 384)
/// The payload term keeps oversized encodings visible to the budget even when their
/// pixel cost is capped by provider resizing.
enum IOSImageTokenEstimate {
    static let unknownImageTokens = 1_600
    /// Decoded bytes per estimated token for the payload floor.
    static let payloadBytesPerToken = 400
    private static let headerPrefixBase64Chars = 87_380 // ~64 KB decoded; multiple of 4

    static func estimatedTokens(url: String) -> Int {
        guard url.hasPrefix("data:"), let marker = url.range(of: ";base64,") else { return unknownImageTokens }
        let payload = url[marker.upperBound...]
        let payloadBytes = payload.utf8.count * 3 / 4
        let payloadTokens = payloadBytes / payloadBytesPerToken
        guard let size = pixelSize(base64: payload) else { return max(unknownImageTokens, payloadTokens) }
        return max(providerTokens(width: size.width, height: size.height), payloadTokens)
    }

    static func pixelSize(base64 payload: Substring) -> (width: Int, height: Int)? {
        let prefixLength = min(payload.utf8.count, headerPrefixBase64Chars) / 4 * 4
        guard prefixLength > 0,
              let data = Data(base64Encoded: String(payload.utf8.prefix(prefixLength)) ?? "",
                              options: .ignoreUnknownCharacters),
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
              let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    static func providerTokens(width: Int, height: Int) -> Int {
        let w = Double(width), h = Double(height)
        let claudeScale = min(1, 1_568 / max(w, h), (1_150_000 / (w * h)).squareRoot())
        let claude = Int((w * claudeScale * h * claudeScale / 750).rounded(.up))

        let fit = min(1, 2_048 / max(w, h))
        let shortScale = min(1, 768 / (min(w, h) * fit))
        let ow = w * fit * shortScale, oh = h * fit * shortScale
        let openAI = 85 + 170 * Int((ow / 512).rounded(.up)) * Int((oh / 512).rounded(.up))

        let gemini = (width <= 384 && height <= 384)
            ? 258
            : 258 * Int((w / 768).rounded(.up)) * Int((h / 768).rounded(.up))

        return max(claude, openAI, gemini)
    }
}

/// Request-only cross-turn budget for user Video/Audio attachments (Contract §3.3 & §5.1).
/// Keeps raw Video/Audio payloads only on the latest user turn and the previous 1 user turn;
/// older turns and missing local files/blobs degrade to lightweight text placeholders in the
/// outbound request copy without mutating persisted history.
enum IOSMediaAttachmentRequestBudget {
    static let keepRecentUserTurns = 2

    static func apply(_ messages: [UIMessage], keepRecentTurns: Int = keepRecentUserTurns) -> [UIMessage] {
        let userIndices = messages.enumerated().compactMap { $0.element.role == MessageRole.user ? $0.offset : nil }
        let keptIndices = Set(userIndices.suffix(max(keepRecentTurns, 1)))
        var anyChanged = false
        let mapped = messages.enumerated().map { index, message -> UIMessage in
            let hasMedia = message.parts.contains { $0 is UIMessagePart.Video || $0 is UIMessagePart.Audio }
            guard hasMedia else { return message }
            let isKeptTurn = keptIndices.contains(index)
            var partsChanged = false
            let newParts: [UIMessagePart] = message.parts.map { part in
                if let video = part as? UIMessagePart.Video {
                    if video.isMissingBlobPlaceholder() || isMissingLocalFile(video.url) {
                        partsChanged = true
                        return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: false), metadata: nil)
                    }
                    if !isKeptTurn {
                        partsChanged = true
                        return UIMessagePart.Text(text: video.historicalPlaceholderText(earlier: true), metadata: nil)
                    }
                } else if let audio = part as? UIMessagePart.Audio {
                    if message.role == .assistant, let clip = VoiceClip(audio) {
                        partsChanged = true
                        return clip.historyPart
                    }
                    if audio.isMissingBlobPlaceholder() || isMissingLocalFile(audio.url) {
                        partsChanged = true
                        return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: false), metadata: nil)
                    }
                    if !isKeptTurn {
                        partsChanged = true
                        return UIMessagePart.Text(text: audio.historicalPlaceholderText(earlier: true), metadata: nil)
                    }
                }
                return part
            }
            guard partsChanged else { return message }
            anyChanged = true
            return UIMessage(
                id: message.id,
                role: message.role,
                parts: newParts,
                annotations: message.annotations,
                createdAt: message.createdAt,
                finishedAt: message.finishedAt,
                modelId: message.modelId,
                usage: message.usage,
                translation: message.translation
            )
        }
        return anyChanged ? mapped : messages
    }

    static func isMissingLocalFile(_ rawURL: String) -> Bool {
        guard let url = URL(string: rawURL), url.isFileURL else { return false }
        return !FileManager.default.fileExists(atPath: url.path)
    }
}
