import SwiftUI
import Observation
import SwiftStreamingMarkdown
import UIKit

private struct ChatPacesStreamingTextBlocksKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ChatIsActivelyPacingRevealKey: EnvironmentKey {
    static let defaultValue = false
}

private struct ChatStreamingTailCoordinatorKey: EnvironmentKey {
    static let defaultValue: ChatStreamingTailCoordinator? = nil
}

private struct ChatStreamingGraphMessageIDKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

private struct ChatStreamingLiveTextRelayKey: EnvironmentKey {
    static let defaultValue: ChatStreamingLiveTextRelay? = nil
}

private struct ChatStreamingImperativeChannelKey: EnvironmentKey {
    static let defaultValue: ChatStreamingImperativeMarkdownChannel? = nil
}

extension EnvironmentValues {
    var chatPacesStreamingTextBlocks: Bool {
        get { self[ChatPacesStreamingTextBlocksKey.self] }
        set { self[ChatPacesStreamingTextBlocksKey.self] = newValue }
    }

    var chatIsActivelyPacingReveal: Bool {
        get { self[ChatIsActivelyPacingRevealKey.self] }
        set { self[ChatIsActivelyPacingRevealKey.self] = newValue }
    }

    var chatStreamingTailCoordinator: ChatStreamingTailCoordinator? {
        get { self[ChatStreamingTailCoordinatorKey.self] }
        set { self[ChatStreamingTailCoordinatorKey.self] = newValue }
    }

    var chatStreamingGraphMessageID: String? {
        get { self[ChatStreamingGraphMessageIDKey.self] }
        set { self[ChatStreamingGraphMessageIDKey.self] = newValue }
    }

    var chatStreamingLiveTextRelay: ChatStreamingLiveTextRelay? {
        get { self[ChatStreamingLiveTextRelayKey.self] }
        set { self[ChatStreamingLiveTextRelayKey.self] = newValue }
    }

    var chatStreamingImperativeChannel: ChatStreamingImperativeMarkdownChannel? {
        get { self[ChatStreamingImperativeChannelKey.self] }
        set { self[ChatStreamingImperativeChannelKey.self] = newValue }
    }
}

@MainActor
protocol ChatStreamingImperativeMarkdownTarget: AnyObject {
    var hasPendingInternalWork: Bool { get }
    var isOffscreenInScrollView: Bool { get }
    var onInternalWorkSettled: (() -> Void)? { get set }
    func applyImperativeStreamingText(
        _ text: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool
    )
    func applyImperativeTableDocument(
        fullText: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool
    )
    func handleDirectAppendHeightChanged(revealedUTF16Count: Int)
    func flushFinalText(_ text: String, reduceMotion: Bool)
}

/// Identity-stable imperative bridge from `ChatStreamingRevealPacer` to
/// `NativeStreamingMarkdownContainerView`, eliminating `@State revealedUTF16Count`
/// invalidations across the 6-layer SwiftUI Markdown tree during streaming.
@MainActor
final class ChatStreamingImperativeMarkdownChannel: Equatable {
    nonisolated static func == (
        lhs: ChatStreamingImperativeMarkdownChannel,
        rhs: ChatStreamingImperativeMarkdownChannel
    ) -> Bool {
        lhs === rhs
    }

    private weak var target: (any ChatStreamingImperativeMarkdownTarget)?

    nonisolated init() {}

    var isAttached: Bool {
        target != nil
    }

    var hasPendingInternalWork: Bool {
        target?.hasPendingInternalWork ?? false
    }

    var isOffscreenInScrollView: Bool {
        target?.isOffscreenInScrollView ?? false
    }

    func attach(target: any ChatStreamingImperativeMarkdownTarget) {
        self.target = target
    }

    func detach(target: any ChatStreamingImperativeMarkdownTarget) {
        guard self.target === target else { return }
        self.target = nil
    }

    func applyImperativeStreamingText(
        _ text: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool
    ) {
        target?.applyImperativeStreamingText(
            text,
            isStreaming: isStreaming,
            reduceMotion: reduceMotion,
            liveRenderingEnabled: liveRenderingEnabled
        )
    }

    func applyImperativeTableDocument(
        fullText: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool
    ) {
        target?.applyImperativeTableDocument(
            fullText: fullText,
            isStreaming: isStreaming,
            reduceMotion: reduceMotion,
            liveRenderingEnabled: liveRenderingEnabled
        )
    }

    func handleDirectAppendHeightChanged(revealedUTF16Count: Int) {
        target?.handleDirectAppendHeightChanged(revealedUTF16Count: revealedUTF16Count)
    }

    func flushFinalText(_ text: String, reduceMotion: Bool) {
        target?.flushFinalText(text, reduceMotion: reduceMotion)
    }
}

/// Relays append-only plain-text deltas from `ChatStreamingGraphHost` straight to
/// the active outer `ChatStreamingRevealPacer` so `host.rootView` is not replaced
/// every 48ms while `ParagraphUIView` direct-append is serving the stream.
@MainActor
final class ChatStreamingLiveTextRelay: Equatable {
    nonisolated static func == (lhs: ChatStreamingLiveTextRelay, rhs: ChatStreamingLiveTextRelay) -> Bool {
        lhs === rhs
    }

    private weak var pacerBox: ChatStreamingRevealPacerBox?
    private var wakeDrain: (() -> Void)?

    nonisolated init() {}

    func attach(pacerBox: ChatStreamingRevealPacerBox, wakeDrain: @escaping () -> Void) {
        self.pacerBox = pacerBox
        self.wakeDrain = wakeDrain
    }

    func detach(pacerBox: ChatStreamingRevealPacerBox) {
        guard self.pacerBox === pacerBox else { return }
        self.pacerBox = nil
        self.wakeDrain = nil
    }

    func clearRelayedText() {
        pacerBox?.liveRelayedText = nil
        pacerBox?.relayDrainTask?.cancel()
        pacerBox?.relayDrainTask = nil
    }

    func tryRelayStreamingUpdate(from previousText: String, to newText: String) -> Bool {
        guard let pacerBox, let wakeDrain else {
            return false
        }
        if pacerBox.imperativeChannel.isAttached {
            let oldUTF16 = previousText.utf16.count
            let newUTF16 = newText.utf16.count
            guard oldUTF16 > 0,
                  newUTF16 > oldUTF16,
                  ChatStreamingTailCoordinator.hasUTF16PrefixFast(newText, matching: previousText, length: oldUTF16),
                  !Self.requiresOuterSwiftUISync(in: newText, fromUTF16: oldUTF16, toUTF16: newUTF16, pacerBox: pacerBox) else {
                return false
            }
            pacerBox.liveRelayedText = newText
            wakeDrain()
            return true
        }
        return tryRelayPlainAppend(from: previousText, to: newText)
    }

    func tryRelayPlainAppend(from previousText: String, to newText: String) -> Bool {
        guard let pacerBox,
              let wakeDrain,
              !pacerBox.isTableBypassed,
              pacerBox.tailCoordinator.canDirectAppend() else {
            return false
        }
        let oldUTF16 = previousText.utf16.count
        let newUTF16 = newText.utf16.count
        guard oldUTF16 > 0,
              newUTF16 > oldUTF16,
              ChatStreamingTailCoordinator.hasUTF16PrefixFast(newText, matching: previousText, length: oldUTF16),
              ChatStreamingTailCoordinator.canDirectAppendSlice(in: newText, from: oldUTF16, to: newUTF16),
              !Self.containsRelayForbiddenSyntax(in: newText, fromUTF16: oldUTF16, toUTF16: newUTF16) else {
            return false
        }
        pacerBox.liveRelayedText = newText
        wakeDrain()
        return true
    }

    /// O(Δ) gate checking whether a newly appended Markdown slice contains outer-tree
    /// syntax (`<amber-split/>`, inline media `![` / video links, GenUI fences, task-ui cards,
    /// or Generative Widget payloads) that requires escalating back to `MessageBubbleView` /
    /// `ChatAssistantMarkdownView`. Pure Markdown (`\n`, `###`, `**`, `` ` ``, fences, lists,
    /// quotes, math, and tables) all stay inside `NativeStreamingMarkdownContainerView`.
    static func requiresOuterSwiftUISync(
        in text: String,
        fromUTF16 start: Int,
        toUTF16 end: Int,
        pacerBox: ChatStreamingRevealPacerBox
    ) -> Bool {
        let ns = text as NSString
        let total = ns.length
        guard total > 0 else { return false }
        let clampedEnd = min(max(0, end), total)
        let clampedStart = min(max(0, start), clampedEnd)

        // Root-level JSON widget payloads begin with '{' as their first non-whitespace char.
        var firstIdx = 0
        while firstIdx < total {
            let unit = ns.character(at: firstIdx)
            if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                firstIdx += 1
                continue
            }
            if unit == 0x7B { // '{'
                return true
            }
            break
        }

        // Incremental O(Δ) widget & task-ui detectors.
        let prefixForDetectors = clampedEnd == total
            ? text
            : ns.substring(with: NSRange(location: 0, length: clampedEnd))
        pacerBox.relayWidgetDetector.update(with: prefixForDetectors)
        if pacerBox.relayWidgetDetector.mayContainPayload {
            return true
        }
        pacerBox.relayTaskUIDetector.update(with: prefixForDetectors)
        if pacerBox.relayTaskUIDetector.mayContainPayload {
            return true
        }

        // Scan only overlap + newly appended slice for `<amber-split`, `genui`, and media syntax.
        let windowStart = max(0, clampedStart - 24)
        let windowLen = clampedEnd - windowStart
        if windowLen > 0 {
            // Check `<` for `<amber-split` or incomplete trailing tag within final 13 units.
            for idx in windowStart..<clampedEnd {
                if ns.character(at: idx) == 0x3C { // '<'
                    let remaining = clampedEnd - idx
                    if remaining <= 13 {
                        return true
                    }
                    if remaining >= 12 {
                        let c1 = ns.character(at: idx + 1) | 0x20
                        let c2 = ns.character(at: idx + 2) | 0x20
                        let c3 = ns.character(at: idx + 3) | 0x20
                        let c4 = ns.character(at: idx + 4) | 0x20
                        let c5 = ns.character(at: idx + 5) | 0x20
                        let c6 = ns.character(at: idx + 6)
                        if c1 == 0x61 && c2 == 0x6D && c3 == 0x62 && c4 == 0x65 && c5 == 0x72 && c6 == 0x2D {
                            return true
                        }
                    }
                }
            }
            let slice = ns.substring(with: NSRange(location: windowStart, length: windowLen))
            if slice.contains("genui") || ChatMarkdownMediaParser.mayContainMediaSyntax(slice) {
                return true
            }
        }
        return false
    }

    private static func containsRelayForbiddenSyntax(in text: String, fromUTF16 start: Int, toUTF16 end: Int) -> Bool {
        let ns = text as NSString
        let total = ns.length
        // Root-level JSON widget payloads always begin with '{' as their first non-whitespace char.
        var firstIdx = 0
        while firstIdx < total {
            let unit = ns.character(at: firstIdx)
            if unit == 0x20 || unit == 0x09 || unit == 0x0A || unit == 0x0D {
                firstIdx += 1
                continue
            }
            if unit == 0x7B { // '{'
                return true
            }
            break
        }
        // In non-JSON prose, contractions (`it's`, `don't`) and quoted phrases (`"hello"`) are safe
        // to direct-append. Only block quotes immediately following `=` (`class="slides"`, `id='deck'`),
        // since code fences (``` / ~~~) and HTML tags (`<`) are already rejected by `canDirectAppendSlice`.
        for idx in start..<end {
            let unit = ns.character(at: idx)
            if (unit == 0x22 || unit == 0x27), idx > 0, ns.character(at: idx - 1) == 0x3D {
                return true
            }
        }
        return false
    }
}

/// Coordinates direct plain-text character appends from `ChatStreamingRevealPacer`
/// into the active trailing `ParagraphUIView`, bypassing per-tick Markdown re-parsing
/// and SwiftUI subtree invalidation until a block or inline syntax boundary appears.
@MainActor
final class ChatStreamingTailCoordinator: Equatable {
    nonisolated static func == (lhs: ChatStreamingTailCoordinator, rhs: ChatStreamingTailCoordinator) -> Bool {
        lhs === rhs
    }

    private weak var sink: SwiftStreamingMarkdown.MarkdownStreamingTailSink?
    private var syncedBaseText: String?
    private var syncedBaseUTF16Offset = 0
    private var syncedUTF16Count = 0
    private var syncedEndsWithTrimmedWhitespace = false
    private var lastVerifiedSourceText: String?
    private var lastVerifiedSourceUTF16Count = 0

    nonisolated init() {}

    func bindSink(_ sink: SwiftStreamingMarkdown.MarkdownStreamingTailSink) {
        guard self.sink !== sink else { return }
        self.sink?.setGatesHeightByLineCount(false)
        self.sink = sink
        invalidateSync()
    }

    func invalidateSync() {
        syncedBaseText = nil
        syncedBaseUTF16Offset = 0
        syncedUTF16Count = 0
        syncedEndsWithTrimmedWhitespace = false
        lastVerifiedSourceText = nil
        lastVerifiedSourceUTF16Count = 0
    }

    func didSyncRenderedText(_ text: String, baseUTF16Offset: Int = 0) {
        let targetEndUTF16 = baseUTF16Offset + text.utf16.count
        if syncedBaseUTF16Offset == baseUTF16Offset,
           syncedBaseText == text,
           syncedUTF16Count >= targetEndUTF16 {
            return
        }
        syncedBaseText = text
        syncedBaseUTF16Offset = baseUTF16Offset
        syncedUTF16Count = targetEndUTF16
        if let lastUnit = text.utf16.last, lastUnit == 0x20 || lastUnit == 0x09 {
            syncedEndsWithTrimmedWhitespace = true
        } else {
            syncedEndsWithTrimmedWhitespace = false
        }
        if baseUTF16Offset == 0 {
            lastVerifiedSourceText = text
            lastVerifiedSourceUTF16Count = text.utf16.count
        } else {
            lastVerifiedSourceText = nil
            lastVerifiedSourceUTF16Count = 0
        }
    }

    func canDirectAppend() -> Bool {
        guard !syncedEndsWithTrimmedWhitespace,
              let syncedBaseText,
              !syncedBaseText.isEmpty,
              let sink else {
            return false
        }
        return sink.canDirectAppend()
    }

    func setGatesHeightByLineCount(_ enabled: Bool) {
        sink?.setGatesHeightByLineCount(enabled)
    }

    func tryDirectAppend(
        in fullText: String,
        from currentUTF16: Int,
        to nextUTF16: Int,
        suppressIntrinsicInvalidation: Bool = true
    ) -> SwiftStreamingMarkdown.MarkdownStreamingTailSink.PlainTailAppendResult {
        guard currentUTF16 > 0,
              nextUTF16 > currentUTF16,
              let sink,
              syncedUTF16Count == currentUTF16,
              !syncedEndsWithTrimmedWhitespace,
              let syncedBaseText,
              !syncedBaseText.isEmpty else {
            return .notAppended
        }
        let totalUTF16 = fullText.utf16.count
        guard nextUTF16 <= totalUTF16, currentUTF16 >= syncedBaseUTF16Offset else { return .notAppended }

        if totalUTF16 != lastVerifiedSourceUTF16Count {
            if let previousSource = lastVerifiedSourceText,
               Self.hasUTF16PrefixFast(fullText, matching: previousSource, length: currentUTF16) {
                lastVerifiedSourceText = fullText
                lastVerifiedSourceUTF16Count = totalUTF16
            } else if syncedBaseUTF16Offset == 0,
                      currentUTF16 == syncedBaseText.utf16.count,
                      Self.hasUTF16PrefixFast(fullText, matching: syncedBaseText, length: currentUTF16) {
                lastVerifiedSourceText = fullText
                lastVerifiedSourceUTF16Count = totalUTF16
            } else if syncedBaseUTF16Offset > 0,
                      currentUTF16 == syncedBaseUTF16Offset + syncedBaseText.utf16.count,
                      (fullText as NSString).compare(
                        syncedBaseText,
                        options: .literal,
                        range: NSRange(location: syncedBaseUTF16Offset, length: syncedBaseText.utf16.count)
                      ) == .orderedSame {
                lastVerifiedSourceText = fullText
                lastVerifiedSourceUTF16Count = totalUTF16
            } else {
                invalidateSync()
                return .notAppended
            }
        }

        guard sink.canDirectAppend(),
              Self.canDirectAppendSlice(in: fullText, from: currentUTF16, to: nextUTF16) else {
            return .notAppended
        }

        let nsText = fullText as NSString
        let suffix = nsText.substring(with: NSRange(location: currentUTF16, length: nextUTF16 - currentUTF16))
        // Suppress out-of-band UIKit intrinsic invalidation on line wraps: when
        // `.appendedHeightChanged` is returned, `ChatStreamingRevealPacer` advances
        // `revealedUTF16Count` so SwiftUI measures and pins `.sizeChanges` in one
        // atomic `UIUpdateCycle` layout pass.
        let result = sink.appendPlainTailWithResult(suffix, suppressIntrinsicInvalidation: suppressIntrinsicInvalidation)
        guard result != .notAppended else {
            return .notAppended
        }
        syncedUTF16Count = nextUTF16
        if lastVerifiedSourceUTF16Count != totalUTF16 {
            lastVerifiedSourceText = fullText
            lastVerifiedSourceUTF16Count = totalUTF16
        }
        ChatRenderProbe.record("pacer-direct-append")
        return result
    }

    static func hasUTF16PrefixFast(_ fullText: String, matching previous: String, length: Int) -> Bool {
        guard length > 0 else { return true }
        // Fast zero-allocation UTF-8 path when `previous` is entirely contained within `length`.
        if let utf8Result = fullText.utf8.withContiguousStorageIfAvailable({ fullBuf -> Bool? in
            previous.utf8.withContiguousStorageIfAvailable { prevBuf -> Bool? in
                guard prevBuf.count <= fullBuf.count else { return nil }
                // When previous.utf16.count == length, full prefix match in UTF-8 is exact.
                if previous.utf16.count == length {
                    guard prevBuf.count > 0 else { return true }
                    return memcmp(fullBuf.baseAddress!, prevBuf.baseAddress!, prevBuf.count) == 0
                }
                return nil
            } ?? nil
        }) ?? nil {
            return utf8Result
        }
        let nsFull = fullText as NSString
        let nsPrev = previous as NSString
        guard nsFull.length >= length, nsPrev.length >= length else { return false }
        if nsPrev.length == length {
            return nsFull.compare(
                previous,
                options: .literal,
                range: NSRange(location: 0, length: length)
            ) == .orderedSame
        }
        // Chunked stack-buffer comparison without allocating an intermediate substring copy.
        let chunkSize = 256
        var offset = 0
        var fullUnits = [UInt16](repeating: 0, count: chunkSize)
        var prevUnits = [UInt16](repeating: 0, count: chunkSize)
        while offset < length {
            let step = min(chunkSize, length - offset)
            let range = NSRange(location: offset, length: step)
            nsFull.getCharacters(&fullUnits, range: range)
            nsPrev.getCharacters(&prevUnits, range: range)
            if memcmp(&fullUnits, &prevUnits, step * MemoryLayout<UInt16>.size) != 0 {
                return false
            }
            offset += step
        }
        return true
    }

    static func canDirectAppendSlice(in fullText: String, from currentUTF16: Int, to nextUTF16: Int) -> Bool {
        let nsText = fullText as NSString
        let totalLength = nsText.length
        guard currentUTF16 > 0, nextUTF16 > currentUTF16, nextUTF16 <= totalLength else {
            return false
        }
        // Backslash before the slice means the next ASCII punctuation character can form an escape.
        if nsText.character(at: currentUTF16 - 1) == 0x5C {
            return false
        }

        for idx in currentUTF16..<nextUTF16 {
            let unit = nsText.character(at: idx)
            if unit < 0x20 || unit == 0x2028 || unit == 0x2029 {
                return false
            }
            switch unit {
            case 0x21, // !
                 0x23, // #
                 0x24, // $
                 0x26, // &
                 0x29, // )
                 0x2A, // *
                 0x2F, // /
                 0x3B, // ;
                 0x3C, // <
                 0x3E, // >
                 0x5B, // [
                 0x5C, // \
                 0x5D, // ]
                 0x5F, // _
                 0x60, // `
                 0x7C, // |
                 0x7E: // ~
                return false
            default:
                break
            }
        }

        var lineStart = currentUTF16
        while lineStart > 0 {
            let prev = nsText.character(at: lineStart - 1)
            if prev == 0x0A || prev == 0x0D || prev == 0x2028 || prev == 0x2029 {
                break
            }
            lineStart -= 1
        }
        guard currentUTF16 > lineStart else { return false }

        var leadingSpaces = 0
        var pos = lineStart
        while pos < currentUTF16 {
            let unit = nsText.character(at: pos)
            if unit == 0x20 {
                leadingSpaces += 1
                if leadingSpaces >= 4 {
                    return false
                }
                pos += 1
            } else if unit == 0x09 {
                return false
            } else {
                break
            }
        }
        guard pos < currentUTF16 else { return false }

        let first = nsText.character(at: pos)
        switch first {
        case 0x3E, 0x7C, 0x60, 0x7E, 0x3D:
            return false
        case 0x23:
            var hashEnd = pos
            while hashEnd < currentUTF16, hashEnd - pos < 6, nsText.character(at: hashEnd) == 0x23 {
                hashEnd += 1
            }
            guard hashEnd < currentUTF16 else { return false }
            let afterHash = nsText.character(at: hashEnd)
            guard afterHash == 0x20 || afterHash == 0x09 else {
                return true
            }
            var contentStart = hashEnd + 1
            while contentStart < currentUTF16 {
                let c = nsText.character(at: contentStart)
                if c != 0x20 && c != 0x09 {
                    return true
                }
                contentStart += 1
            }
            return false
        case 0x2D, 0x2A, 0x2B:
            var i = pos + 1
            while i < currentUTF16 {
                let c = nsText.character(at: i)
                if c != first && c != 0x20 && c != 0x09 {
                    return true
                }
                i += 1
            }
            return false
        case 0x30...0x39:
            var digitEnd = pos
            while digitEnd < currentUTF16, digitEnd - pos < 10 {
                let c = nsText.character(at: digitEnd)
                if c >= 0x30 && c <= 0x39 {
                    digitEnd += 1
                } else {
                    break
                }
            }
            if digitEnd == currentUTF16 {
                return (currentUTF16 - pos) > 9
            }
            let delim = nsText.character(at: digitEnd)
            if (delim == 0x2E || delim == 0x29), digitEnd - pos <= 9 {
                let afterDelimIndex = digitEnd + 1
                guard afterDelimIndex < currentUTF16 else { return false }
                let afterDelim = nsText.character(at: afterDelimIndex)
                if afterDelim != 0x20 && afterDelim != 0x09 {
                    return true
                }
                var contentPos = afterDelimIndex + 1
                while contentPos < currentUTF16 {
                    let c = nsText.character(at: contentPos)
                    if c != 0x20 && c != 0x09 {
                        return true
                    }
                    contentPos += 1
                }
                return false
            }
            return true
        default:
            return true
        }
    }
}

/// A subtree publishes only pending/settled transitions, never per-frame text or offsets.
struct ChatStreamingRevealProgress: Equatable {
    var isMounted = false
    var hasPendingReveal = false
}

struct ChatStreamingRevealProgressKey: PreferenceKey {
    static let defaultValue = ChatStreamingRevealProgress()

    static func reduce(value: inout ChatStreamingRevealProgress, nextValue: () -> ChatStreamingRevealProgress) {
        let next = nextValue()
        value.isMounted = value.isMounted || next.isMounted
        value.hasPendingReveal = value.hasPendingReveal || next.hasPendingReveal
    }
}

/// A value writer keeps an unchanged pending flag stable through token updates.
/// A background sibling merges with descendant writers via the key's OR reduce.
struct ChatStreamingRevealProgressModifier: ViewModifier {
    let progress: ChatStreamingRevealProgress

    func body(content: Content) -> some View {
        content.background {
            Color.clear.frame(width: 0, height: 0)
                .preference(key: ChatStreamingRevealProgressKey.self, value: progress)
                .accessibilityHidden(true)
        }
    }
}

private struct ChatStreamingRevealCompletionObserver: ViewModifier {
    let enabled: Bool
    let onProgress: (ChatStreamingRevealProgress) -> Void

    func body(content: Content) -> some View {
        if enabled {
            content.onPreferenceChange(ChatStreamingRevealProgressKey.self, perform: onProgress)
        } else {
            content
        }
    }
}

/// 流式正文的平滑吐字器 + 平滑高度。
///
/// 三个问题一起解决：
///
/// 1. **文字逐字连续吐出**：上游 delta 成块到达，直接整块上屏会一次撑高多行。
///    这里按帧小步推进已显示字数，文字以正常字色连续出现。
///
/// 2. **流式结束时绝不一次性刷出剩余文字**：网络流关闭后仍按节奏吐到追平全文
///    再落到静态终态，避免尾部突然冒出一大段。
///
/// 3. **消除折行时的高度阶梯跳变**：文本换行会让布局高度单帧 +一整行（约 22pt），
///    这是排版固有属性、无法靠逐字插值消除。所以给气泡占位高度加一层平滑：
///    内容仍按自然高度排版（`fixedSize` 垂直方向不管提议），外层只显示
///    `displayedHeight` 这么高（`alignment: .top` + `clipped`），并在内容长高时
///    用短促线性动画把 `displayedHeight` 推上去。
///
///    每帧只长高一点点，配合底部锚点（`.sizeChanges` 或原生贴底）同帧上移同样的量：
///    底边不动，已有文字与上方历史平滑上浮，新增的一行从底边缓缓露出，
///    而不是整屏 0ms 瞬移一行。
// Native timeline supplies a growth owner: the layout remains natural-sized and
// the content layer performs the same 0.14s movement. Other hosts keep the
// existing local-height transition until they opt into that owner.
struct ChatStreamingRevealPacer<Content: View>: View {
    /// 上游已到达的全部文本。
    let text: String
    /// 是否仍在流式接收。
    let isStreaming: Bool
    /// 无障碍「减弱动态效果」：不做逐字推进，也不做高度过渡。
    let reduceMotion: Bool
    /// 远滚冻结时暂停离屏逐字推进并对齐当前可见前缀，保持冻结快照与高度稳定。
    let liveRenderingEnabled: Bool
    /// 分块前已显示的正文保持原样；新尾块即使随最终快照到达也需排空。
    private let initiallyRevealedUTF16Count: Int?
    private let completionFeedback: ChatCompletionFeedback?
    private let completionRunID: String?
    private let messageID: String?
    private let textPartIndex: Int
    @ViewBuilder let content: (String, Bool) -> Content

    @Environment(\.chatTimelineGrowth) private var timelineGrowth
    @Environment(\.chatStreamingLiveTextRelay) private var liveTextRelay
    @State private var revealedUTF16Count = 0
    /// 是否处于需要逐字推进或收尾排空的会话期。
    /// 历史非流式行在 `init` 时直接为 `false`，首帧即直接渲染完整 `text`，
    /// 绝不经过「先挂空串 `""` 再在 `onAppear` 二次刷全文」的双渲染路径。
    @State private var isActivelyPacing: Bool
    /// 锁定本 pacer 所属的 runID，防止同会话并发新任务覆盖当前回复的完成反馈归属。
    @State private var latchedCompletionRunID: String?
    /// 内容自然高度（不含裁剪）。
    @State private var contentHeight: CGFloat = 0
    /// 当前实际占位高度：朝 `contentHeight` 平滑逼近。
    @State private var displayedHeight: CGFloat = 0
    /// 增量维护的表格检测器：避免在 `body` 中产生状态写回或全量扫描。
    @State private var pacerBox = ChatStreamingRevealPacerBox()

    init(
        text: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool = true,
        initiallyRevealedUTF16Count: Int? = nil,
        pacePendingText: Bool = false,
        completionFeedback: ChatCompletionFeedback? = nil,
        messageID: String? = nil,
        textPartIndex: Int = 0,
        @ViewBuilder content: @escaping (String) -> Content
    ) {
        self.init(
            text: text,
            isStreaming: isStreaming,
            reduceMotion: reduceMotion,
            liveRenderingEnabled: liveRenderingEnabled,
            initiallyRevealedUTF16Count: initiallyRevealedUTF16Count,
            pacePendingText: pacePendingText,
            completionFeedback: completionFeedback,
            messageID: messageID,
            textPartIndex: textPartIndex,
            content: { revealedText, _ in content(revealedText) }
        )
    }

    init(
        text: String,
        isStreaming: Bool,
        reduceMotion: Bool,
        liveRenderingEnabled: Bool = true,
        initiallyRevealedUTF16Count: Int? = nil,
        pacePendingText: Bool = false,
        completionFeedback: ChatCompletionFeedback? = nil,
        messageID: String? = nil,
        textPartIndex: Int = 0,
        @ViewBuilder content: @escaping (String, Bool) -> Content
    ) {
        self.text = text
        self.isStreaming = isStreaming
        self.reduceMotion = reduceMotion
        self.liveRenderingEnabled = liveRenderingEnabled
        self.initiallyRevealedUTF16Count = initiallyRevealedUTF16Count
        self.completionFeedback = completionFeedback
        let resolvedRunID = completionFeedback?.runID(forMessageID: messageID) ?? completionFeedback?.untrackedCurrentRunID()
        self.completionRunID = resolvedRunID
        self.messageID = messageID
        self.textPartIndex = textPartIndex
        self.content = content
        let initialUTF16 = initiallyRevealedUTF16Count ?? 0
        self._revealedUTF16Count = State(initialValue: initialUTF16)
        let segmentedMode = IOSChatRenderPreferences.shared.isSegmentedReplyDelivery
        let initialPacing = (isStreaming || pacePendingText) && (!reduceMotion || segmentedMode)
        self._isActivelyPacing = State(initialValue: initialPacing)
        self._latchedCompletionRunID = State(initialValue: resolvedRunID)
        self._pacerBox = State(initialValue: ChatStreamingRevealPacerBox(initialUTF16Count: initialUTF16))
    }

    /// 是否仍按帧吐字。流式结束后若还有尾巴没吐完，继续按同一节奏吐。
    private var isPacing: Bool {
        isStreaming && (!reduceMotion || IOSChatRenderPreferences.shared.isSegmentedReplyDelivery)
    }

    /// Returns the live relayed plain-text delta when `ChatStreamingGraphHost`
    /// bypassed a `rootView` replacement, otherwise the authoritative `text`.
    private var activeTargetText: String {
        if initiallyRevealedUTF16Count == nil,
           isStreaming,
           liveRenderingEnabled,
           !IOSChatRenderPreferences.shared.isSegmentedReplyDelivery,
           let relayed = pacerBox.liveRelayedText,
           relayed.utf16.count > text.utf16.count {
            return relayed
        }
        return text
    }

    var body: some View {
        let isSegmentedMode = IOSChatRenderPreferences.shared.isSegmentedReplyDelivery
        let targetText = activeTargetText
        // A completed bubble outside the live tail has no more ticks to reveal its suffix.
        let pending = isStreaming || (liveRenderingEnabled && isActivelyPacing)
        let activeSegmented = isSegmentedMode && pending
        let activePacing = !isSegmentedMode && !reduceMotion && pending
        // Markdown 表格在 `ChatStreamingBlockMarkdownView` 内部已有稳定前缀 + 尾部节流分块策略；
        // 若外层再按 60fps 逐字切片并对整张 `TableView` 施加 `.frame(height: displayedHeight)` 动画，
        // 会导致数百个单元格每 16ms 触发多遍 `TableLayout` 与滚动几何反馈环（单帧卡死 200-330ms）。
        let bypassPacingForTable = activePacing && pacerBox.containsTable(in: targetText)
        let effectiveRevealedUTF16 = liveRenderingEnabled
            ? revealedUTF16Count
            : max(revealedUTF16Count, pacerBox.currentUTF16Count)
        let displayedText: String
        let heightTransitionActive: Bool
        let localPendingReveal: Bool
        if activeSegmented {
            let committedUTF16 = (!isStreaming || liveRenderingEnabled)
                ? pacerBox.committedSegmentedUTF16Count(for: targetText, isStreaming: isStreaming)
                : min(pacerBox.currentUTF16Count, targetText.utf16.count)
            displayedText = ChatStreamingRevealTiming.slicedPrefix(of: targetText, utf16Count: committedUTF16)
            heightTransitionActive = false
            localPendingReveal = committedUTF16 < targetText.utf16.count || isActivelyPacing
        } else if activePacing && !bypassPacingForTable {
            let totalUTF16 = targetText.utf16.count
            let clampedUTF16 = min(max(0, effectiveRevealedUTF16), totalUTF16)
            if clampedUTF16 < totalUTF16 {
                displayedText = ChatStreamingRevealTiming.slicedPrefix(of: targetText, utf16Count: clampedUTF16)
            } else {
                displayedText = targetText
            }
            heightTransitionActive = liveRenderingEnabled && (clampedUTF16 < totalUTF16 || isStreaming || isActivelyPacing)
            localPendingReveal = effectiveRevealedUTF16 < totalUTF16 || isActivelyPacing
        } else {
            displayedText = targetText
            heightTransitionActive = false
            localPendingReveal = false
        }
        let hasPendingReveal = isStreaming || localPendingReveal
        let isActivelyRevealing = isStreaming || localPendingReveal
        let observesTimelineTableGrowth = timelineGrowth != nil && initiallyRevealedUTF16Count == nil && bypassPacingForTable
        let observesGeometry = (activePacing && !bypassPacingForTable) || observesTimelineTableGrowth

        let frameHeight: CGFloat? = (timelineGrowth == nil
            && heightTransitionActive
            && (initiallyRevealedUTF16Count == nil || contentHeight > 0 || revealedUTF16Count < text.utf16.count))
            ? displayedHeight : nil

        let measured = content(displayedText, isActivelyRevealing)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                observesGeometry ? proxy.size.height : 0
            } action: { height in
                guard observesGeometry else { return }
                if let timelineGrowth {
                    // 当外层 pacer 已接管含表格整块的 timelineGrowth 观测时，内层分块 pacer 不重复累加。
                    guard initiallyRevealedUTF16Count == nil else { return }
                    #if DEBUG
                    ChatRenderProbe.record("pacer-native-height")
                    #endif
                    let previous = pacerBox.naturalHeight
                    pacerBox.naturalHeight = height
                    // A remounted live row already contains visible text. Its first
                    // measurement establishes the baseline, not new content growth.
                    let shouldGrowTimeline = heightTransitionActive || observesTimelineTableGrowth
                    if shouldGrowTimeline && previous > 0 && height > previous {
                        pacerBox.lastGrowthUptime = ProcessInfo.processInfo.systemUptime
                        timelineGrowth.contentGrew(by: height - previous)
                    }
                    return
                }
                let isFirstMeasurement = contentHeight == 0
                if !isFirstMeasurement && abs(height - contentHeight) <= 0.5 {
                    return
                }
                if !isFirstMeasurement && height > contentHeight {
                    pacerBox.lastGrowthUptime = ProcessInfo.processInfo.systemUptime
                }
                contentHeight = height
                if isFirstMeasurement,
                   initiallyRevealedUTF16Count != nil,
                   revealedUTF16Count >= text.utf16.count {
                    displayedHeight = height
                } else {
                    syncDisplayedHeight(heightTransitionActive: heightTransitionActive)
                }
            }

        return Group {
            if timelineGrowth != nil {
                measured
            } else {
                measured
                    .frame(height: frameHeight, alignment: .top)
                    // Only clip to bounds while actively clamping height; keep structural
                    // identity intact so `content`'s `@StateObject` never resets on settle.
                    .clipShape(Rectangle().inset(by: frameHeight != nil ? 0 : -24))
            }
        }
            .environment(\.chatPacesStreamingTextBlocks, bypassPacingForTable)
            .environment(\.chatIsActivelyPacingReveal, isActivelyRevealing)
            .environment(\.markdownSegmentedBlockEntrance, activeSegmented)
            .environment(\.chatStreamingTailCoordinator, activePacing && liveRenderingEnabled && !bypassPacingForTable ? pacerBox.tailCoordinator : nil)
            .environment(\.chatStreamingImperativeChannel, initiallyRevealedUTF16Count == nil && !isSegmentedMode ? pacerBox.imperativeChannel : nil)
            .modifier(ChatStreamingRevealProgressModifier(progress: .init(
                isMounted: true, hasPendingReveal: hasPendingReveal)))
            .modifier(ChatStreamingRevealCompletionObserver(
                enabled: messageID != nil,
                onProgress: { progress in
                    guard progress.isMounted, !progress.hasPendingReveal,
                          let messageID else { return }
                    let resolvedRunID = completionFeedback?.runID(forMessageID: messageID)
                        ?? latchedCompletionRunID
                        ?? completionRunID
                        ?? completionFeedback?.untrackedCurrentRunID()
                    guard let resolvedRunID else { return }
                    completionFeedback?.didDrain(
                        runID: resolvedRunID, messageID: messageID, partIndex: textPartIndex, text: text
                    )
                }
            ))
            .onAppear {
                if initiallyRevealedUTF16Count == nil {
                    attachLiveTextRelay()
                }
                if latchedCompletionRunID == nil {
                    latchedCompletionRunID = completionFeedback?.runID(forMessageID: messageID) ?? completionRunID ?? completionFeedback?.untrackedCurrentRunID()
                }
                if activeSegmented {
                    setSegmentedPacingActive(true)
                }
                guard isPacing, revealedUTF16Count == 0 else { return }
                guard initiallyRevealedUTF16Count == nil else { return }
                if isSegmentedMode {
                    let committed = pacerBox.committedSegmentedUTF16Count(for: text, isStreaming: isStreaming)
                    revealedUTF16Count = committed
                    isActivelyPacing = true
                    return
                }
                if pacerBox.containsTable(in: text) {
                    pacerBox.isTableBypassed = true
                    let fullCount = text.utf16.count
                    pacerBox.currentUTF16Count = fullCount
                    revealedUTF16Count = fullCount
                    return
                }
                // 流式中途重进入：只补尾部，不要把已有正文整段重打。
                let startOffset = ChatStreamingRevealTiming.reentryStartUTF16Offset(
                    in: text,
                    tailCharacterBudget: ChatStreamingRevealTiming.reentryTailBudget
                )
                pacerBox.currentUTF16Count = startOffset
                revealedUTF16Count = startOffset
                displayedHeight = contentHeight
                isActivelyPacing = true
            }
            .onDisappear {
                pacerBox.relayDrainTask?.cancel()
                pacerBox.relayDrainTask = nil
                if initiallyRevealedUTF16Count == nil {
                    liveTextRelay?.detach(pacerBox: pacerBox)
                }
                setSegmentedPacingActive(false)
            }
            .onChange(of: completionRunID) { _, newValue in
                if let newValue, isStreaming || latchedCompletionRunID == nil {
                    latchedCompletionRunID = newValue
                }
            }
            .onChange(of: liveRenderingEnabled) { _, enabled in
                guard enabled else { return }
                if isSegmentedMode {
                    let committed = pacerBox.committedSegmentedUTF16Count(for: text, isStreaming: isStreaming)
                    if revealedUTF16Count != committed {
                        revealedUTF16Count = committed
                    }
                } else if isPacing, !pacerBox.containsTable(in: text) {
                    let floorOffset = ChatStreamingRevealTiming.reentryStartUTF16Offset(
                        in: text,
                        tailCharacterBudget: ChatStreamingRevealTiming.reentryTailBudget
                    )
                    if pacerBox.currentUTF16Count < floorOffset {
                        pacerBox.currentUTF16Count = floorOffset
                        pacerBox.tailCoordinator.invalidateSync()
                        revealedUTF16Count = floorOffset
                    }
                }
            }
            .task(
                id: PacingKey(
                    targetUTF16Count: (activeSegmented || (activePacing && !bypassPacingForTable)) ? text.utf16.count : 0,
                    isStreaming: isStreaming,
                    reduceMotion: reduceMotion,
                    liveRenderingEnabled: liveRenderingEnabled,
                    isSegmentedMode: isSegmentedMode
                )
            ) {
                await drain()
            }
    }

    /// 内容长高时把占位高度平滑推上去；缩短（收口）直接跟上，避免留白。
    private func syncDisplayedHeight(heightTransitionActive: Bool) {
        guard heightTransitionActive else {
            if displayedHeight != contentHeight {
                displayedHeight = contentHeight
            }
            return
        }
        guard contentHeight > displayedHeight else {
            if displayedHeight != contentHeight {
                displayedHeight = contentHeight
            }
            return
        }
        withAnimation(.linear(duration: ChatStreamingRevealTiming.heightSettleSeconds)) {
            displayedHeight = contentHeight
        }
    }

    private func attachLiveTextRelay() {
        liveTextRelay?.attach(pacerBox: pacerBox) { [pacerBox] in
            guard !pacerBox.isDrainLoopActive else { return }
            pacerBox.relayDrainTask?.cancel()
            pacerBox.relayDrainTask = Task { @MainActor in
                await self.drain()
                pacerBox.relayDrainTask = nil
            }
        }
    }

    /// 实时尾行按原节奏排空。离开尾行后，仍在生成的暂停，已完成的直接显示全文。
    private func drain() async {
        guard !Task.isCancelled else { return }
        if initiallyRevealedUTF16Count == nil {
            attachLiveTextRelay()
        }
        if !liveRenderingEnabled && !isStreaming && isActivelyPacing {
            pacerBox.lastTickUptime = nil
            pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            pacerBox.currentUTF16Count = text.utf16.count
            revealedUTF16Count = pacerBox.currentUTF16Count
            isActivelyPacing = false
            setSegmentedPacingActive(false)
            return
        }
        if IOSChatRenderPreferences.shared.isSegmentedReplyDelivery {
            pacerBox.lastTickUptime = nil
            pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            guard isStreaming || isActivelyPacing else {
                setSegmentedPacingActive(false)
                return
            }
            setSegmentedPacingActive(true)
            let committed = (!isStreaming || liveRenderingEnabled)
                ? pacerBox.committedSegmentedUTF16Count(for: text, isStreaming: isStreaming)
                : min(pacerBox.currentUTF16Count, text.utf16.count)
            if revealedUTF16Count != committed {
                revealedUTF16Count = committed
            }
            if isStreaming {
                if !isActivelyPacing { isActivelyPacing = true }
            } else if isActivelyPacing {
                let settleSeconds = reduceMotion
                    ? ChatStreamingRevealTiming.segmentedTailSettleReduceMotionSeconds
                    : ChatStreamingRevealTiming.segmentedTailSettleSeconds
                try? await Task.sleep(nanoseconds: UInt64(settleSeconds * 1_000_000_000))
                if !Task.isCancelled && !isStreaming {
                    isActivelyPacing = false
                    setSegmentedPacingActive(false)
                }
            }
            return
        }
        setSegmentedPacingActive(false)
        guard !reduceMotion else {
            pacerBox.lastTickUptime = nil
            pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            if pacerBox.imperativeChannel.isAttached {
                pacerBox.imperativeChannel.flushFinalText(activeTargetText, reduceMotion: true)
            }
            if isActivelyPacing { isActivelyPacing = false }
            return
        }
        guard isStreaming || isActivelyPacing else {
            pacerBox.lastTickUptime = nil
            pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            return
        }
        guard liveRenderingEnabled else {
            pacerBox.lastTickUptime = nil
            pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            let synced = min(pacerBox.currentUTF16Count, activeTargetText.utf16.count)
            if revealedUTF16Count != synced {
                revealedUTF16Count = synced
            }
            return
        }
        if pacerBox.containsTable(in: activeTargetText) {
            if pacerBox.imperativeChannel.isAttached {
                pacerBox.isTableBypassed = false
                pacerBox.lastTickUptime = nil
                pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
                pacerBox.tailCoordinator.invalidateSync()
                let targetText = activeTargetText
                pacerBox.currentUTF16Count = targetText.utf16.count
                pacerBox.imperativeChannel.applyImperativeTableDocument(
                    fullText: targetText,
                    isStreaming: isStreaming,
                    reduceMotion: reduceMotion,
                    liveRenderingEnabled: liveRenderingEnabled
                )
                return
            }
            pacerBox.isTableBypassed = true
            pacerBox.lastTickUptime = nil
            pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            pacerBox.tailCoordinator.invalidateSync()
            let fullCount = activeTargetText.utf16.count
            pacerBox.currentUTF16Count = fullCount
            revealedUTF16Count = fullCount
            // 分块子树持有各正文尾块的排空状态。完成事件后仍保留委托，
            // 包括只随最终快照新增的正文，不能拆掉其 pacer 后一次性露出全文。
            return
        }
        pacerBox.isTableBypassed = false
        if isStreaming && !isActivelyPacing {
            isActivelyPacing = true
        }
        var currentTargetText = activeTargetText
        var totalUTF16 = currentTargetText.utf16.count
        if pacerBox.currentUTF16Count > totalUTF16 {
            pacerBox.currentUTF16Count = min(revealedUTF16Count, totalUTF16)
            pacerBox.tailCoordinator.invalidateSync()
        } else if pacerBox.currentUTF16Count < revealedUTF16Count {
            pacerBox.currentUTF16Count = min(revealedUTF16Count, totalUTF16)
        }
        guard pacerBox.currentUTF16Count < totalUTF16 else {
            pacerBox.lastTickUptime = nil
            if !isStreaming {
                pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
                if pacerBox.imperativeChannel.isAttached {
                    pacerBox.imperativeChannel.flushFinalText(currentTargetText, reduceMotion: reduceMotion)
                }
                if revealedUTF16Count != totalUTF16 {
                    revealedUTF16Count = totalUTF16
                }
            }
            await settleTailGrowthIfNeeded(totalUTF16: totalUTF16)
            return
        }
        pacerBox.isDrainLoopActive = true
        defer { pacerBox.isDrainLoopActive = false }
        let tickSeconds = Double(ChatStreamingRevealTiming.tickNanos) / 1_000_000_000
        let maxCatchUpTicks = ChatStreamingRevealTiming.maxCatchUpTicksPerWake
        let maxCreditWindow = Double(maxCatchUpTicks) * tickSeconds
        while !Task.isCancelled {
            currentTargetText = activeTargetText
            if isStreaming && pacerBox.imperativeChannel.isAttached && pacerBox.imperativeChannel.isOffscreenInScrollView {
                // While the live tail is scrolled completely offscreen below the viewport,
                // sleep quietly instead of burning 60fps ticks, Markdown parses, and display-link
                // fade frames on invisible text. When the user scrolls back onscreen, fast-forward
                // to the reentry tail budget so visible pacing resumes smoothly with zero lag.
                pacerBox.lastTickUptime = nil
                pacerBox.didSleepOffscreen = true
                try? await Task.sleep(nanoseconds: 120_000_000)
                continue
            }
            if pacerBox.didSleepOffscreen {
                pacerBox.didSleepOffscreen = false
                if isStreaming && !pacerBox.containsTable(in: currentTargetText) {
                    let floorOffset = ChatStreamingRevealTiming.reentryStartUTF16Offset(
                        in: currentTargetText,
                        tailCharacterBudget: ChatStreamingRevealTiming.reentryTailBudget
                    )
                    if pacerBox.currentUTF16Count < floorOffset {
                        pacerBox.currentUTF16Count = floorOffset
                        pacerBox.tailCoordinator.invalidateSync()
                    }
                }
            }
            if pacerBox.imperativeChannel.isAttached && pacerBox.containsTable(in: currentTargetText) {
                pacerBox.lastTickUptime = nil
                pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
                pacerBox.tailCoordinator.invalidateSync()
                pacerBox.currentUTF16Count = currentTargetText.utf16.count
                pacerBox.imperativeChannel.applyImperativeTableDocument(
                    fullText: currentTargetText,
                    isStreaming: isStreaming,
                    reduceMotion: reduceMotion,
                    liveRenderingEnabled: liveRenderingEnabled
                )
                return
            }
            totalUTF16 = currentTargetText.utf16.count
            guard pacerBox.currentUTF16Count < totalUTF16 else {
                pacerBox.lastTickUptime = nil
                break
            }
            let now = ProcessInfo.processInfo.systemUptime
            let stepsToAdvance: Int
            if let lastTick = pacerBox.lastTickUptime {
                let elapsed = now - lastTick
                if elapsed < tickSeconds {
                    let remainingNanos = UInt64(max(1, (tickSeconds - elapsed) * 1_000_000_000))
                    try? await Task.sleep(nanoseconds: remainingNanos)
                    guard !Task.isCancelled else { return }
                    currentTargetText = activeTargetText
                    totalUTF16 = currentTargetText.utf16.count
                    guard pacerBox.currentUTF16Count < totalUTF16 else {
                        pacerBox.lastTickUptime = nil
                        break
                    }
                }
                let wakeUptime = ProcessInfo.processInfo.systemUptime
                let totalElapsed = max(0, wakeUptime - lastTick)
                let dueTicks = max(1, Int(totalElapsed / tickSeconds))
                stepsToAdvance = min(maxCatchUpTicks, dueTicks)
                let advancedSeconds = Double(stepsToAdvance) * tickSeconds
                pacerBox.lastTickUptime = max(lastTick + advancedSeconds, wakeUptime - maxCreditWindow)
            } else {
                stepsToAdvance = 1
                pacerBox.lastTickUptime = now
            }

            let currentUTF16 = pacerBox.currentUTF16Count
            var nextUTF16 = currentUTF16
            for _ in 0..<stepsToAdvance {
                guard nextUTF16 < totalUTF16 else { break }
                let candidate = ChatStreamingRevealTiming.nextStepUTF16Offset(
                    in: currentTargetText,
                    fromUTF16Offset: nextUTF16
                )
                if candidate <= nextUTF16 {
                    nextUTF16 = totalUTF16
                    break
                }
                nextUTF16 = min(candidate, totalUTF16)
            }
            let caughtUpToCurrentTarget = nextUTF16 >= totalUTF16
            let reachedTerminalEnd = !isStreaming && caughtUpToCurrentTarget
            let appendResult = pacerBox.tailCoordinator.tryDirectAppend(
                in: currentTargetText,
                from: currentUTF16,
                to: nextUTF16,
                suppressIntrinsicInvalidation: !pacerBox.imperativeChannel.isAttached
            )
            pacerBox.currentUTF16Count = nextUTF16
            if reachedTerminalEnd {
                pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
            }
            if pacerBox.imperativeChannel.isAttached {
                if reachedTerminalEnd {
                    pacerBox.imperativeChannel.flushFinalText(currentTargetText, reduceMotion: reduceMotion)
                    if revealedUTF16Count != nextUTF16 {
                        revealedUTF16Count = nextUTF16
                    }
                } else if appendResult == .appendedSameLine {
                    // Direct-append stayed on the same line: zero SwiftUI or UIKit layout work.
                } else if appendResult == .appendedHeightChanged {
                    // Line wrapped in ParagraphUIView: re-measure only the active tail slot in UIKit,
                    // without mutating `@State revealedUTF16Count` or rebuilding SwiftUI Markdown views.
                    pacerBox.imperativeChannel.handleDirectAppendHeightChanged(revealedUTF16Count: nextUTF16)
                } else if !ChatStreamingLiveTextRelay.requiresOuterSwiftUISync(
                    in: currentTargetText,
                    fromUTF16: pacerBox.lastEscalationCheckedUTF16,
                    toUTF16: nextUTF16,
                    pacerBox: pacerBox
                ) {
                    pacerBox.lastEscalationCheckedUTF16 = nextUTF16
                    let revealedPrefix = ChatStreamingRevealTiming.slicedPrefix(
                        of: currentTargetText,
                        utf16Count: nextUTF16
                    )
                    pacerBox.imperativeChannel.applyImperativeStreamingText(
                        revealedPrefix,
                        isStreaming: isStreaming,
                        reduceMotion: reduceMotion,
                        liveRenderingEnabled: liveRenderingEnabled
                    )
                } else {
                    if revealedUTF16Count != nextUTF16 {
                        revealedUTF16Count = nextUTF16
                    }
                }
            } else if reachedTerminalEnd || appendResult != .appendedSameLine {
                if revealedUTF16Count != nextUTF16 {
                    revealedUTF16Count = nextUTF16
                }
            }
            ChatRenderProbe.record("pacer-tick")
            if pacerBox.currentUTF16Count >= activeTargetText.utf16.count {
                pacerBox.lastTickUptime = nil
                break
            }
            try? await Task.sleep(nanoseconds: ChatStreamingRevealTiming.tickNanos)
        }
        await settleTailGrowthIfNeeded(totalUTF16: activeTargetText.utf16.count)
    }

    private func setSegmentedPacingActive(_ active: Bool) {
        ChatSegmentedBubbleReadiness.shared.setSegmentedPacingActive(
            active,
            messageID: messageID,
            owner: ObjectIdentifier(pacerBox)
        )
    }

    private func settleTailGrowthIfNeeded(totalUTF16: Int) async {
        guard !Task.isCancelled, !isStreaming, pacerBox.currentUTF16Count >= totalUTF16, isActivelyPacing else {
            return
        }
        pacerBox.lastTickUptime = nil
        pacerBox.tailCoordinator.setGatesHeightByLineCount(false)
        if revealedUTF16Count != totalUTF16 {
            revealedUTF16Count = totalUTF16
        }
        if let lastGrowth = pacerBox.lastGrowthUptime {
            let remaining = ChatStreamingRevealTiming.heightSettleSeconds - (ProcessInfo.processInfo.systemUptime - lastGrowth)
            if remaining > 0 {
                try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
            }
        }
        guard !Task.isCancelled, !isStreaming, pacerBox.currentUTF16Count >= text.utf16.count else { return }
        isActivelyPacing = false
    }

    private struct PacingKey: Equatable {
        let targetUTF16Count: Int
        let isStreaming: Bool
        let reduceMotion: Bool
        let liveRenderingEnabled: Bool
        let isSegmentedMode: Bool
    }
}

@MainActor
final class ChatStreamingRevealPacerBox {
    var naturalHeight: CGFloat = 0
    var currentUTF16Count: Int
    var lastTickUptime: TimeInterval?
    var lastGrowthUptime: TimeInterval?
    var liveRelayedText: String?
    var relayDrainTask: Task<Void, Never>?
    var isDrainLoopActive = false
    var isTableBypassed = false
    var didSleepOffscreen = false
    var lastEscalationCheckedUTF16 = 0
    let tailCoordinator = ChatStreamingTailCoordinator()
    let imperativeChannel = ChatStreamingImperativeMarkdownChannel()
    var relayWidgetDetector = IOSGenerativeWidgetPayloadDetector()
    var relayTaskUIDetector = IOSIntelligentUIPayloadDetector()
    private var tableDetector = ChatStreamingTableDetectionState()
    private var segmentedScanner = ChatSegmentedMarkdownCommitScanner()
    private var lastSegmentedText: String?
    private var lastSegmentedIsStreaming: Bool?
    private var lastSegmentedBaseUTF16Count: Int = 0
    private var lastCommittedSegmentedUTF16Count: Int = 0

    init(initialUTF16Count: Int = 0) {
        self.currentUTF16Count = initialUTF16Count
    }

    func containsTable(in text: String) -> Bool {
        tableDetector.update(with: text)
        return tableDetector.containsTable
    }

    func committedSegmentedUTF16Count(for text: String, isStreaming: Bool) -> Int {
        if lastSegmentedText == text,
           lastSegmentedIsStreaming == isStreaming,
           lastSegmentedBaseUTF16Count == currentUTF16Count {
            return lastCommittedSegmentedUTF16Count
        }
        let baseUTF16Count = currentUTF16Count
        let next = segmentedScanner.committedUTF16Count(
            in: text,
            isStreaming: isStreaming,
            previouslyCommittedUTF16Count: baseUTF16Count
        )
        lastSegmentedText = text
        lastSegmentedIsStreaming = isStreaming
        lastSegmentedBaseUTF16Count = baseUTF16Count
        lastCommittedSegmentedUTF16Count = next
        currentUTF16Count = next
        return next
    }
}

enum ChatStreamingSourcePrefix {
    static func matches(_ prefix: String, in source: String, count: Int) -> Bool {
        var source = source
        return source.withUTF8 { matches(prefix, in: $0, count: count) }
    }

    static func matches(_ prefix: String, in source: UnsafeBufferPointer<UInt8>, count: Int) -> Bool {
        guard count > 0 else { return true }
        guard source.count >= count else { return false }
        var prefix = prefix
        return prefix.withUTF8 { previous in
            previous.count >= count && memcmp(source.baseAddress!, previous.baseAddress!, count) == 0
        }
    }
}

/// Both line walkers use the same rules. Only completed lines can advance a streaming prefix,
/// except inside an active whitelisted GenUI fence that supports live inline preview.
private struct ChatSegmentedCommitState: Sendable {
    private struct OpenFence: Sendable {
        let marker: Character
        let runLength: Int
        let genUIFence: GenUISegmentedFenceFilter.ActiveGenUIFence?
    }

    private(set) var committedUTF16Count = 0
    private var lastContentEndUTF16 = 0
    private var openFence: OpenFence?
    private var insideMath = false
    private var blockContext = GenUISegmentedFenceFilter.BlockContext()

    var isInsideCodeFence: Bool { openFence != nil }
    var activeGenUIFence: GenUISegmentedFenceFilter.ActiveGenUIFence? { openFence?.genUIFence }
    var hasIsolatedGenUIFence: Bool { activeGenUIFence?.tag == .genui }

    mutating func consume(_ line: Substring, startUTF16: Int, endUTF16: Int, nextLineStartUTF16: Int) {
        if var current = openFence {
            if GenUISegmentedFenceFilter.isClosingFence(line, marker: current.marker, minLength: current.runLength) {
                openFence = nil
                if let genUI = current.genUIFence {
                    committedUTF16Count = genUI.tag == .genui ? nextLineStartUTF16 : endUTF16
                }
                lastContentEndUTF16 = endUTF16
                return
            }
            if var genUI = current.genUIFence {
                genUI.lastCompleteLineEndUTF16 = endUTF16
                current = OpenFence(marker: current.marker, runLength: current.runLength, genUIFence: genUI)
                openFence = current
                // The open header alone has no drawable nodes. Publish complete patch lines.
                if genUI.streamsInlinePreview && (genUI.tag != .genui || startUTF16 > genUI.bodyStartUTF16) {
                    committedUTF16Count = nextLineStartUTF16
                }
            }
            lastContentEndUTF16 = endUTF16
            return
        }

        var trimmed = line.drop(while: { $0.isWhitespace })
        while trimmed.last?.isWhitespace == true { trimmed.removeLast() }
        let isTopLevel = blockContext.isTopLevel(line)
        guard !trimmed.isEmpty else { return }

        if !insideMath, let opening = GenUISegmentedFenceFilter.parseOpeningFence(line) {
            if isTopLevel, let tag = opening.genUITag {
                let active = GenUISegmentedFenceFilter.ActiveGenUIFence(
                    tag: tag,
                    marker: opening.marker,
                    runLength: opening.runLength,
                    fenceStartUTF16: startUTF16,
                    bodyStartUTF16: nextLineStartUTF16,
                    lastCompleteLineEndUTF16: nextLineStartUTF16
                )
                openFence = OpenFence(marker: opening.marker, runLength: opening.runLength, genUIFence: active)
                committedUTF16Count = active.streamsInlinePreview && tag != .genui ? nextLineStartUTF16 : lastContentEndUTF16
            } else {
                openFence = OpenFence(marker: opening.marker, runLength: opening.runLength, genUIFence: nil)
            }
            lastContentEndUTF16 = endUTF16
            return
        }

        if trimmed.hasPrefix("$$") {
            if trimmed.utf16.count < 4 || !trimmed.hasSuffix("$$") { insideMath.toggle() }
        } else if !insideMath, trimmed.first == "<", isStandaloneAssistantBubbleSplitLine(String(trimmed)) {
            committedUTF16Count = lastContentEndUTF16
            return
        }
        lastContentEndUTF16 = endUTF16
    }

    func effectiveCommittedUTF16Count(
        in source: String,
        processedUTF8Offset: Int,
        processedUTF16Offset: Int,
        effectiveScannedUTF8Offset: Int,
        effectiveScannedUTF16Count: Int
    ) -> Int {
        guard let genUI = openFence?.genUIFence,
              genUI.streamsInlinePreview, genUI.tag != .genui,
              effectiveScannedUTF8Offset > processedUTF8Offset else {
            return committedUTF16Count
        }
        let lower = source.utf8.index(source.utf8.startIndex, offsetBy: processedUTF8Offset)
        let upper = source.utf8.index(source.utf8.startIndex, offsetBy: effectiveScannedUTF8Offset)
        let trailing = source[lower..<upper]
        if GenUISegmentedFenceFilter.trailingLineMayBecomeClosingFence(trailing, marker: genUI.marker) {
            return max(committedUTF16Count, processedUTF16Offset)
        }
        return max(committedUTF16Count, effectiveScannedUTF16Count)
    }
}

/// Tracks completed lines, fences and UTF-16 offsets so appends scan only new Markdown.
struct ChatSegmentedMarkdownCommitScanner: Sendable {
    private(set) var processedUTF8Offset: Int = 0
    private(set) var processedUTF16Offset: Int = 0
    private(set) var scannedUTF8Offset: Int = 0
    private(set) var scannedUTF16Count: Int = 0
    private(set) var totalScannedUTF8Count: Int = 0
    private(set) var didReset: Bool = false

    private var state = ChatSegmentedCommitState()
    private var lastEffectiveCommittedUTF16Count: Int = 0
    var committedUTF16Count: Int { lastEffectiveCommittedUTF16Count }
    private var lastSource: String?

    var isInsideCodeFence: Bool { state.isInsideCodeFence }
    var activeGenUIFence: GenUISegmentedFenceFilter.ActiveGenUIFence? { state.activeGenUIFence }
    var hasIsolatedGenUIFence: Bool { state.hasIsolatedGenUIFence }

    mutating func reset() {
        processedUTF8Offset = 0
        processedUTF16Offset = 0
        scannedUTF8Offset = 0
        scannedUTF16Count = 0
        state = ChatSegmentedCommitState()
        lastEffectiveCommittedUTF16Count = 0
        lastSource = nil
    }

    mutating func committedUTF16Count(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int = 0
    ) -> Int {
        guard isStreaming else {
            return text.utf16.count
        }
        guard !text.isEmpty else {
            reset()
            didReset = false
            return 0
        }
        if let lastSource,
           lastSource.utf8.count == text.utf8.count,
           lastSource == text {
            didReset = false
            let safePrevious = min(max(0, previouslyCommittedUTF16Count), scannedUTF16Count)
            return max(safePrevious, committedUTF16Count)
        }
        if let result = text.utf8.withContiguousStorageIfAvailable({ buffer in
            self.scan(buffer: buffer, source: text, previouslyCommittedUTF16Count: previouslyCommittedUTF16Count)
        }) {
            return result
        }
        var copy = text
        copy.makeContiguousUTF8()
        return copy.utf8.withContiguousStorageIfAvailable { buffer in
            self.scan(buffer: buffer, source: copy, previouslyCommittedUTF16Count: previouslyCommittedUTF16Count)
        } ?? 0
    }

    fileprivate func canReuse(for buffer: UnsafeBufferPointer<UInt8>, source: String) -> Bool {
        if let lastSource,
           lastSource.utf8.count == buffer.count,
           lastSource == source {
            return true
        }
        return scannedUTF8Offset > 0 && canAppend(to: buffer)
    }

    private mutating func scan(
        buffer: UnsafeBufferPointer<UInt8>,
        source: String,
        previouslyCommittedUTF16Count: Int
    ) -> Int {
        let byteCount = buffer.count
        let isAppend = canAppend(to: buffer)
        didReset = !isAppend
        if !isAppend {
            reset()
        }

        let scanStart = scannedUTF8Offset
        if byteCount > scanStart {
            // Scan only newly appended bytes to update UTF-16 count and detect any newline.
            var hasNewlineInDelta = false
            var deltaUTF16 = 0
            var idx = scanStart
            while idx < byteCount {
                let b = buffer[idx]
                if (b & 0xC0) != 0x80 {
                    deltaUTF16 += (b >= 0xF0 ? 2 : 1)
                }
                if !hasNewlineInDelta {
                    if b == 0x0A || b == 0x0D || b == 0x0B || b == 0x0C {
                        hasNewlineInDelta = true
                    } else if b == 0xC2, idx + 1 < byteCount, buffer[idx + 1] == 0x85 {
                        hasNewlineInDelta = true
                    } else if b == 0xE2, idx + 2 < byteCount, buffer[idx + 1] == 0x80,
                              (buffer[idx + 2] == 0xA8 || buffer[idx + 2] == 0xA9) {
                        hasNewlineInDelta = true
                    }
                }
                idx += 1
            }
            totalScannedUTF8Count += (byteCount - scanStart)
            scannedUTF16Count += deltaUTF16

            if hasNewlineInDelta {
                processCompletedLines(in: buffer, source: source)
            }

            // If the very last byte is a bare CR (0x0D), hold scannedUTF8Offset one byte
            // earlier so a CRLF split across two deltas is treated as a single newline.
            if buffer[byteCount - 1] == 0x0D {
                scannedUTF8Offset = byteCount - 1
                scannedUTF16Count -= 1
            } else {
                scannedUTF8Offset = byteCount
            }
        }
        lastSource = source

        let effectiveCommitted = state.effectiveCommittedUTF16Count(
            in: source,
            processedUTF8Offset: processedUTF8Offset,
            processedUTF16Offset: processedUTF16Offset,
            effectiveScannedUTF8Offset: scannedUTF8Offset,
            effectiveScannedUTF16Count: scannedUTF16Count
        )
        lastEffectiveCommittedUTF16Count = effectiveCommitted

        let safePrevious = min(max(0, previouslyCommittedUTF16Count), scannedUTF16Count)
        return max(safePrevious, effectiveCommitted)
    }

    private mutating func processCompletedLines(
        in buffer: UnsafeBufferPointer<UInt8>,
        source: String
    ) {
        let byteCount = buffer.count
        var lineStart = processedUTF8Offset
        var lineStartUTF16 = processedUTF16Offset
        var i = lineStart
        var runningUTF16 = lineStartUTF16

        while i < byteCount {
            let b = buffer[i]
            var isNewline = false
            var newlineBytes = 0
            var newlineUTF16 = 0

            if b == 0x0A { // \n
                isNewline = true
                newlineBytes = 1
                newlineUTF16 = 1
            } else if b == 0x0D { // \r or \r\n
                if i + 1 == byteCount {
                    // Trailing CR might be followed by LF in the next delta; wait.
                    break
                }
                isNewline = true
                if buffer[i + 1] == 0x0A {
                    newlineBytes = 2
                    newlineUTF16 = 2
                } else {
                    newlineBytes = 1
                    newlineUTF16 = 1
                }
            } else if b == 0x0B || b == 0x0C {
                isNewline = true
                newlineBytes = 1
                newlineUTF16 = 1
            } else if b == 0xC2, i + 1 < byteCount, buffer[i + 1] == 0x85 {
                isNewline = true
                newlineBytes = 2
                newlineUTF16 = 1
            } else if b == 0xE2, i + 2 < byteCount, buffer[i + 1] == 0x80,
                      (buffer[i + 2] == 0xA8 || buffer[i + 2] == 0xA9) {
                isNewline = true
                newlineBytes = 3
                newlineUTF16 = 1
            }

            if isNewline {
                let lineContentEnd = i
                let lineContentEndUTF16 = runningUTF16
                let nextLineStart = i + newlineBytes
                let nextLineStartUTF16 = runningUTF16 + newlineUTF16
                let lower = source.utf8.index(source.utf8.startIndex, offsetBy: lineStart)
                let upper = source.utf8.index(source.utf8.startIndex, offsetBy: lineContentEnd)
                state.consume(
                    source[lower..<upper],
                    startUTF16: lineStartUTF16,
                    endUTF16: lineContentEndUTF16,
                    nextLineStartUTF16: nextLineStartUTF16
                )
                processedUTF8Offset = nextLineStart
                processedUTF16Offset = nextLineStartUTF16
                lineStart = nextLineStart
                lineStartUTF16 = nextLineStartUTF16
                i = nextLineStart
                runningUTF16 = nextLineStartUTF16
                continue
            }

            if (b & 0xC0) != 0x80 {
                runningUTF16 += (b >= 0xF0 ? 2 : 1)
            }
            i += 1
        }
    }

    private func canAppend(to buffer: UnsafeBufferPointer<UInt8>) -> Bool {
        guard scannedUTF8Offset > 0 else { return true }
        guard let lastSource else { return false }
        return ChatStreamingSourcePrefix.matches(lastSource, in: buffer, count: scannedUTF8Offset)
    }
}

private final class ChatSegmentedCommitScannerPool: @unchecked Sendable {
    static let shared = ChatSegmentedCommitScannerPool()
    private static let capacity = 4
    private let lock = NSLock()
    private var scanners: [ChatSegmentedMarkdownCommitScanner] = []

    func committedUTF16Count(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int
    ) -> Int {
        guard isStreaming else { return text.utf16.count }
        guard !text.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }

        var contiguous = text
        contiguous.makeContiguousUTF8()
        let matchedIndex: Int? = contiguous.utf8.withContiguousStorageIfAvailable { buffer in
            for idx in stride(from: scanners.count - 1, through: 0, by: -1) {
                if scanners[idx].canReuse(for: buffer, source: contiguous) {
                    return idx
                }
            }
            return nil
        } ?? nil

        if let idx = matchedIndex {
            var scanner = scanners.remove(at: idx)
            let result = scanner.committedUTF16Count(
                in: contiguous,
                isStreaming: true,
                previouslyCommittedUTF16Count: previouslyCommittedUTF16Count
            )
            scanners.append(scanner)
            return result
        }

        var scanner = ChatSegmentedMarkdownCommitScanner()
        let result = scanner.committedUTF16Count(
            in: contiguous,
            isStreaming: true,
            previouslyCommittedUTF16Count: previouslyCommittedUTF16Count
        )
        if scanners.count >= Self.capacity {
            scanners.removeFirst()
        }
        scanners.append(scanner)
        return result
    }

    func resetForTesting() {
        lock.lock()
        scanners.removeAll()
        lock.unlock()
    }
}

/// 分段呈现（`IOSChatReplyDeliveryMode.segmentedBlocks`）的自然结构边界提交策略。
///
/// 仅在显式分气泡行出现时显示前一个完整气泡，流式结束时立即显示全部余文。
enum ChatSegmentedMarkdownCommitPolicy {
    static func committedUTF16Count(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int = 0
    ) -> Int {
        return ChatSegmentedCommitScannerPool.shared.committedUTF16Count(
            in: text,
            isStreaming: isStreaming,
            previouslyCommittedUTF16Count: previouslyCommittedUTF16Count
        )
    }

    static func committedPrefix(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int = 0
    ) -> String {
        let count = committedUTF16Count(
            in: text,
            isStreaming: isStreaming,
            previouslyCommittedUTF16Count: previouslyCommittedUTF16Count
        )
        return ChatStreamingRevealTiming.slicedPrefix(of: text, utf16Count: count)
    }

    #if DEBUG
    /// Full-scan reference implementation kept for regression and benchmark comparisons.
    static func legacyFullScanCommittedUTF16CountForTesting(
        in text: String,
        isStreaming: Bool,
        previouslyCommittedUTF16Count: Int = 0
    ) -> Int {
        let totalUTF16 = text.utf16.count
        guard isStreaming else { return totalUTF16 }
        guard totalUTF16 > 0 else { return 0 }

        var state = ChatSegmentedCommitState()
        var lineStart = text.startIndex
        var processedUTF8 = 0
        var processedUTF16 = 0
        for index in text.indices where text[index].isNewline {
            // Hold a trailing CR until we know whether LF follows in the next delta.
            let next = text.index(after: index)
            if next == text.endIndex && text[index] == "\r" { break }
            let startUTF16 = lineStart.utf16Offset(in: text)
            let endUTF16 = index.utf16Offset(in: text)
            let nextUTF16 = next.utf16Offset(in: text)
            state.consume(text[lineStart..<index], startUTF16: startUTF16, endUTF16: endUTF16, nextLineStartUTF16: nextUTF16)
            lineStart = next
            processedUTF8 = text.utf8.distance(from: text.utf8.startIndex, to: next.samePosition(in: text.utf8) ?? text.utf8.endIndex)
            processedUTF16 = nextUTF16
        }
        let trailingCR = text.utf8.last == 0x0D
        let effectiveScannedUTF8 = text.utf8.count - (trailingCR ? 1 : 0)
        let scanned = totalUTF16 - (trailingCR ? 1 : 0)
        let effectiveCommitted = state.effectiveCommittedUTF16Count(
            in: text,
            processedUTF8Offset: processedUTF8,
            processedUTF16Offset: processedUTF16,
            effectiveScannedUTF8Offset: effectiveScannedUTF8,
            effectiveScannedUTF16Count: scanned
        )
        return max(min(previouslyCommittedUTF16Count, scanned), effectiveCommitted)
    }

    static func resetScannerPoolForTesting() {
        ChatSegmentedCommitScannerPool.shared.resetForTesting()
    }
    #endif
}

/// pacer 的调节参数。放在非泛型类型里：Swift 不允许泛型类型持有静态存储属性。
enum ChatStreamingRevealTiming {
    /// 约 60fps 一拍。
    static let tickNanos: UInt64 = 16_000_000
    /// 主线程掉帧导致单次唤醒跨多拍时，单次唤醒最多补拍的逻辑拍数上限。
    static let maxCatchUpTicksPerWake = 4
    /// 高度增长的过渡时长：短到不拖沓，长到足以盖住单帧一整行的台阶。
    static let heightSettleSeconds: Double = 0.14
    /// 分段模式下尾段 flush 后保留分段入场通道的收敛时长，确保短回复与最后一块
    /// 有充足窗口完成异步 Markdown 解析并起播完整淡入。
    static let segmentedTailSettleSeconds: Double = 0.36
    static let segmentedTailSettleReduceMotionSeconds: Double = 0.18
    /// 中途重进入时只补齐尾部这么多个字，避免把已有正文整段重打。
    static let reentryTailBudget = 40
    /// 每拍推进上限。固定值：流式期与收尾期一致，不做收尾提速。
    static let maxStepPerTick = 4

    /// 单拍推进字数：积压越多步长越大，但上限恒为 `maxStepPerTick`。
    /// 供单测锁住「收尾不提速」这条契约。
    static func step(remaining: Int, maxStep: Int = maxStepPerTick) -> Int {
        guard remaining > 0 else { return 0 }
        return min(max(remaining / 6, 1), maxStep)
    }

    /// O(1) UTF-16 索引切片并对齐到完整字素簇边界，避免每帧 `text.prefix(count)` 从头 O(n) 扫描全文。
    static func slicedPrefix(of text: String, utf16Count: Int) -> String {
        let totalUTF16 = text.utf16.count
        guard utf16Count > 0 else { return "" }
        guard utf16Count < totalUTF16 else { return text }
        let rawIndex = String.Index(utf16Offset: utf16Count, in: text)
        let alignedIndex = rawIndex < text.endIndex
            ? text.rangeOfComposedCharacterSequence(at: rawIndex).lowerBound
            : text.endIndex
        return String(text[..<alignedIndex])
    }

    /// 中途重进入时从尾部往回数 `tailCharacterBudget` 个字，时间复杂度 O(tailCharacterBudget) 常数级。
    static func reentryStartUTF16Offset(in text: String, tailCharacterBudget: Int) -> Int {
        guard tailCharacterBudget > 0, !text.isEmpty else { return text.utf16.count }
        var index = text.endIndex
        var remaining = tailCharacterBudget
        while remaining > 0, index > text.startIndex {
            index = text.index(before: index)
            remaining -= 1
        }
        return index.utf16Offset(in: text)
    }

    /// 基于当前 UTF-16 偏移向前最多探查 `maxStepPerTick * 6`（24）个字素簇，
    /// 既保持与 `step(remaining:)` 完全一致的吐字步长，又将每帧推进从 O(n) 降为 O(1)。
    static func nextStepUTF16Offset(
        in text: String,
        fromUTF16Offset currentUTF16: Int,
        maxStep: Int = maxStepPerTick
    ) -> Int {
        let totalUTF16 = text.utf16.count
        let clamped = min(max(0, currentUTF16), totalUTF16)
        guard clamped < totalUTF16 else { return totalUTF16 }
        let rawStart = String.Index(utf16Offset: clamped, in: text)
        let startIndex = rawStart < text.endIndex
            ? text.rangeOfComposedCharacterSequence(at: rawStart).lowerBound
            : text.endIndex
        guard startIndex < text.endIndex else { return totalUTF16 }

        let lookaheadCap = max(maxStep * 6, 1)
        var probe = startIndex
        var lookaheadCount = 0
        var stepIndices: [String.Index] = []
        stepIndices.reserveCapacity(maxStep)

        while probe < text.endIndex, lookaheadCount < lookaheadCap {
            probe = text.index(after: probe)
            lookaheadCount += 1
            if lookaheadCount <= maxStep {
                stepIndices.append(probe)
            }
        }

        let chosenStep = step(remaining: lookaheadCount, maxStep: maxStep)
        guard chosenStep > 0, !stepIndices.isEmpty else { return totalUTF16 }
        let targetIndex = stepIndices[min(chosenStep, stepIndices.count) - 1]
        return targetIndex.utf16Offset(in: text)
    }
}

/// 流式边界值等价签名：把标量开关排在前面优先短路，字符串字段依赖 Swift `String == String`
/// 的 `_StringGuts` 缓冲区身份/长度 O(1) 短路，彻底避免每次网络 delta 与外层刷新在主线程上
/// 对正文和快照执行 `Hasher.combine(String)` 全文 SipHash 扫描。
struct ChatStreamingGraphContentSignature: Equatable {
    enum TextToken: Equatable {
        case full(String)
        case segmentedCommittedUTF16(Int)
    }

    let partIndex: Int
    let isSegmented: Bool
    let isLiveStreaming: Bool
    let reduceMotion: Bool
    let liveMarkdownRenderingEnabled: Bool
    let hasEverStreamed: Bool
    let isSourceMessageComplete: Bool
    let displaySignature: Int
    let generativeSignature: Int
    let textToken: TextToken
    let frozenMarkdownSnapshot: String?

    func matchesIgnoringTextToken(_ other: Self) -> Bool {
        partIndex == other.partIndex
            && isSegmented == other.isSegmented
            && isLiveStreaming == other.isLiveStreaming
            && reduceMotion == other.reduceMotion
            && liveMarkdownRenderingEnabled == other.liveMarkdownRenderingEnabled
            && hasEverStreamed == other.hasEverStreamed
            && isSourceMessageComplete == other.isSourceMessageComplete
            && displaySignature == other.displaySignature
            && generativeSignature == other.generativeSignature
            && frozenMarkdownSnapshot == other.frozenMarkdownSnapshot
    }
}

/// Keeps the streaming subtree's graph updates local; the surrounding timeline
/// receives only a changed natural height. Non-native and settled history keep
/// their existing hosting path.
struct ChatStreamingGraphBoundary<Content: View>: View {
    let isStreaming: Bool
    var messageID: String = ""
    var contentSignature: ChatStreamingGraphContentSignature? = nil
    let content: Content
    @State private var didStream: Bool
    @Environment(\.chatTimelineGrowth) private var growth

    init(
        isStreaming: Bool,
        messageID: String = "",
        contentSignature: ChatStreamingGraphContentSignature? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.isStreaming = isStreaming
        self.messageID = messageID
        self.contentSignature = contentSignature
        self.content = content()
        _didStream = State(initialValue: isStreaming)
    }

    var body: some View {
        Group {
            if growth != nil && didStream {
                ChatStreamingGraphHost(
                    isStreaming: isStreaming,
                    messageID: messageID,
                    contentSignature: contentSignature,
                    content: content
                )
            } else {
                content
            }
        }
        .onChange(of: isStreaming) { _, active in
            if active && !didStream { didStream = true }
        }
    }
}

private struct ChatStreamingGraphHost<Content: View>: UIViewControllerRepresentable {
    let isStreaming: Bool
    let messageID: String
    let contentSignature: ChatStreamingGraphContentSignature?
    let content: Content

    struct HostEnvironmentKey: Equatable {
        let reduceMotion: Bool
        let scenePhase: ScenePhase
        let locale: Locale
        let artifactMessageID: String?
        let artifactPinAction: ChatArtifactPinHandler?
        let codeCopyHitOutset: CGFloat?
        let layoutInvalidationID: String?
        let fontScale: Double
        let chatFont: String
        let agentName: Bool
        let appLanguage: String
        let replyDeliveryMode: String

        @MainActor
        init(_ env: EnvironmentValues) {
            let prefs = IOSChatRenderPreferences.shared
            reduceMotion = env.accessibilityReduceMotion
            scenePhase = env.scenePhase
            locale = env.locale
            artifactMessageID = env.chatArtifactMessageID
            artifactPinAction = env.chatArtifactPinAction
            codeCopyHitOutset = env.swiftStreamingMarkdownCodeCopyHitOutset
            layoutInvalidationID = env.markdownLayoutInvalidationID
            fontScale = prefs.fontScale
            chatFont = prefs.chatFont
            agentName = prefs.agentName
            appLanguage = prefs.appLanguage
            replyDeliveryMode = prefs.replyDeliveryMode
        }
    }

    @MainActor
    @Observable
    final class RootBox {
        var content: Content
        var environment: EnvironmentValues

        init(content: Content, environment: EnvironmentValues) {
            self.content = content
            self.environment = environment
        }
    }

    struct Root: View {
        let box: RootBox
        let heightChanged: (CGFloat) -> Void

        var body: some View {
            let _ = ChatRenderProbe.record("graph-host-root")
            box.content
                .environment(\.self, box.environment)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { heightChanged($0) }
        }
    }

    final class SizedView: UIView {
        var height: CGFloat = 0
        var onMovedToWindowWithPendingHeight: (() -> Void)?
        override var intrinsicContentSize: CGSize {
            CGSize(width: UIView.noIntrinsicMetric, height: height)
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil, height > 0, abs(bounds.height - height) > 0.5 {
                onMovedToWindowWithPendingHeight?()
            }
        }
    }

    final class Controller: UIViewController {
        var host: UIHostingController<Root>!
        private var rootBox: RootBox!
        var messageID: String
        let liveTextRelay = ChatStreamingLiveTextRelay()
        private var lastIsStreaming: Bool
        private var lastContentSignature: ChatStreamingGraphContentSignature?
        private var lastEnvKey: HostEnvironmentKey
        private var measuredWidth: CGFloat?
        private var hasMeasured = false
        private var pendingHeightVerificationScheduled = false
        private var pendingOffscreenInvalidationWorkItem: DispatchWorkItem?
        private var lastOuterInvalidationUptime: TimeInterval = 0
        private var sizedView: SizedView { view as! SizedView }

        init(
            content: Content,
            environment: EnvironmentValues,
            isStreaming: Bool,
            messageID: String,
            contentSignature: ChatStreamingGraphContentSignature?,
            envKey: HostEnvironmentKey
        ) {
            self.messageID = messageID
            self.lastIsStreaming = isStreaming
            self.lastContentSignature = contentSignature
            self.lastEnvKey = envKey
            super.init(nibName: nil, bundle: nil)
            ChatRenderProbe.record("graph-host-created")
            let hostedEnv = makeHostedEnvironment(from: environment, messageID: messageID)
            let box = RootBox(content: content, environment: hostedEnv)
            self.rootBox = box
            host = UIHostingController(rootView: Root(box: box, heightChanged: { [weak self] height in
                guard let self, height.isFinite, height >= 0,
                      abs(sizedView.height - height) > 0.5 else { return }
                let previousHeight = sizedView.height
                sizedView.height = height
                if lastIsStreaming && previousHeight > 0 && height > previousHeight && isOffscreenBelowEnclosingScrollView() {
                    scheduleOffscreenOuterInvalidation()
                } else {
                    notifyOuterHeightInvalidation()
                    scheduleHeightSyncVerificationIfNeeded()
                }
            }))
            host.safeAreaRegions = []
            host.view.backgroundColor = .clear
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        deinit {
            ChatRenderProbe.record("graph-host-released")
        }
        func cancelPendingOffscreenInvalidation() {
            pendingOffscreenInvalidationWorkItem?.cancel()
            pendingOffscreenInvalidationWorkItem = nil
        }
        override func loadView() {
            let sized = SizedView()
            sized.onMovedToWindowWithPendingHeight = { [weak self] in
                self?.notifyOuterHeightInvalidation()
            }
            view = sized
        }
        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .clear
            addChild(host)
            view.addSubview(host.view)
            host.didMove(toParent: self)
        }
        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            host.view.frame = view.bounds
        }
        private func isOffscreenBelowEnclosingScrollView() -> Bool {
            guard sizedView.window != nil else { return false }
            var cursor = sizedView.superview
            while let current = cursor {
                if let scrollView = current as? UIScrollView {
                    let rectInScroll = sizedView.convert(sizedView.bounds, to: scrollView)
                    let visibleBottom = scrollView.bounds.maxY + 120
                    return rectInScroll.minY > visibleBottom
                }
                cursor = current.superview
            }
            return false
        }
        private func notifyOuterHeightInvalidation() {
            pendingOffscreenInvalidationWorkItem?.cancel()
            pendingOffscreenInvalidationWorkItem = nil
            lastOuterInvalidationUptime = ProcessInfo.processInfo.systemUptime
            if !messageID.isEmpty {
                ChatTimelineRowLayoutInvalidation.markRowDirty(messageID)
            }
            if let width = measuredWidth, width > 0 {
                let targetPreferred = CGSize(width: width, height: sizedView.height)
                if abs(preferredContentSize.height - targetPreferred.height) > 0.5 ||
                    abs(preferredContentSize.width - targetPreferred.width) > 0.5 {
                    preferredContentSize = targetPreferred
                }
            }
            sizedView.invalidateIntrinsicContentSize()
            sizedView.setNeedsLayout()
            sizedView.superview?.setNeedsLayout()
        }
        private func scheduleOffscreenOuterInvalidation() {
            let now = ProcessInfo.processInfo.systemUptime
            let coalesceInterval: TimeInterval = 0.40
            if now - lastOuterInvalidationUptime >= coalesceInterval {
                notifyOuterHeightInvalidation()
                return
            }
            guard pendingOffscreenInvalidationWorkItem == nil else { return }
            let remaining = max(0.02, coalesceInterval - (now - lastOuterInvalidationUptime))
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.pendingOffscreenInvalidationWorkItem = nil
                guard abs(self.sizedView.bounds.height - self.sizedView.height) > 0.5 else { return }
                self.notifyOuterHeightInvalidation()
            }
            pendingOffscreenInvalidationWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
        }
        private func scheduleHeightSyncVerificationIfNeeded() {
            guard !pendingHeightVerificationScheduled else { return }
            pendingHeightVerificationScheduled = true
            // Wait until after the upcoming CA layout commit (50ms) so normal layout passes
            // settle without firing a redundant second `markRowDirty` on the same height growth.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self else { return }
                self.pendingHeightVerificationScheduled = false
                guard self.sizedView.window != nil,
                      self.pendingOffscreenInvalidationWorkItem == nil,
                      abs(self.sizedView.bounds.height - self.sizedView.height) > 0.5 else { return }
                self.notifyOuterHeightInvalidation()
            }
        }
        private func makeHostedEnvironment(
            from environment: EnvironmentValues,
            messageID: String
        ) -> EnvironmentValues {
            var hostedEnvironment = environment
            hostedEnvironment.markdownLayoutInvalidationID = ChatTimelineRowLayoutInvalidation.graphHostContainedID
            hostedEnvironment.chatStreamingGraphMessageID = messageID
            hostedEnvironment.chatStreamingLiveTextRelay = liveTextRelay
            return hostedEnvironment
        }
        func tryRelayPlainAppendIfEligible(
            isStreaming: Bool,
            contentSignature: ChatStreamingGraphContentSignature?,
            envKey: HostEnvironmentKey
        ) -> Bool {
            guard isStreaming,
                  lastIsStreaming,
                  envKey == lastEnvKey,
                  let next = contentSignature,
                  let prev = lastContentSignature,
                  !next.isSegmented,
                  next.isLiveStreaming,
                  next.liveMarkdownRenderingEnabled,
                  next.matchesIgnoringTextToken(prev),
                  case .full(let prevText) = prev.textToken,
                  case .full(let nextText) = next.textToken else {
                return false
            }
            guard liveTextRelay.tryRelayStreamingUpdate(from: prevText, to: nextText) else {
                return false
            }
            self.lastContentSignature = next
            return true
        }
        func shouldUpdate(
            isStreaming: Bool,
            contentSignature: ChatStreamingGraphContentSignature?,
            envKey: HostEnvironmentKey
        ) -> Bool {
            if let contentSignature, let lastContentSignature {
                return isStreaming != lastIsStreaming ||
                    contentSignature != lastContentSignature ||
                    envKey != lastEnvKey
            }
            if !isStreaming && !lastIsStreaming && envKey == lastEnvKey {
                return false
            }
            return true
        }
        func update(
            _ content: Content,
            environment: EnvironmentValues,
            isStreaming: Bool,
            messageID: String,
            contentSignature: ChatStreamingGraphContentSignature?,
            envKey: HostEnvironmentKey
        ) {
            let envOrMessageChanged = envKey != lastEnvKey || self.messageID != messageID
            liveTextRelay.clearRelayedText()
            self.messageID = messageID
            self.lastIsStreaming = isStreaming
            self.lastContentSignature = contentSignature
            self.lastEnvKey = envKey
            if !isStreaming, pendingOffscreenInvalidationWorkItem != nil {
                notifyOuterHeightInvalidation()
            }
            // Never replace `host.rootView`: push updates through the `@Observable`
            // `RootBox` so the `UIHostingController` keeps a single root graph for its lifetime.
            if envOrMessageChanged {
                rootBox.environment = makeHostedEnvironment(from: environment, messageID: messageID)
            }
            rootBox.content = content
        }
        func size(width: CGFloat) -> CGSize {
            if !hasMeasured || measuredWidth.map({ abs($0 - width) > 0.5 }) == true {
                measuredWidth = width
                let size = ChatRenderProbe.measureUsIfSlow("us:host-size", thresholdUs: 500) {
                    host.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
                }
                sizedView.height = size.height
                hasMeasured = true
            }
            return CGSize(width: width, height: sizedView.height)
        }
    }

    func makeUIViewController(context: Context) -> Controller {
        let envKey = HostEnvironmentKey(context.environment)
        return Controller(
            content: content,
            environment: context.environment,
            isStreaming: isStreaming,
            messageID: messageID,
            contentSignature: contentSignature,
            envKey: envKey
        )
    }
    func updateUIViewController(_ controller: Controller, context: Context) {
        let envKey = HostEnvironmentKey(context.environment)
        guard controller.shouldUpdate(
            isStreaming: isStreaming,
            contentSignature: contentSignature,
            envKey: envKey
        ) else {
            return
        }
        if controller.tryRelayPlainAppendIfEligible(
            isStreaming: isStreaming,
            contentSignature: contentSignature,
            envKey: envKey
        ) {
            ChatRenderProbe.record("graph-host-relay-skip")
            return
        }
        ChatRenderProbe.record("graph-host-update")
        ChatRenderProbe.measureUsIfSlow("us:host-update", thresholdUs: 500) {
            controller.update(
                content,
                environment: context.environment,
                isStreaming: isStreaming,
                messageID: messageID,
                contentSignature: contentSignature,
                envKey: envKey
            )
        }
    }
    static func dismantleUIViewController(_ uiViewController: Controller, coordinator: ()) {
        uiViewController.cancelPendingOffscreenInvalidation()
    }
    func sizeThatFits(_ proposal: ProposedViewSize, uiViewController: Controller, context: Context) -> CGSize? {
        guard let width = proposal.width, width > 0, width.isFinite else { return nil }
        return uiViewController.size(width: width)
    }
}
