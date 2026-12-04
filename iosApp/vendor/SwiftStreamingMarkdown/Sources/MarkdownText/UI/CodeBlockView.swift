//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

import Foundation
import HighlightSwift
import JavaScriptCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

internal final class CodeBlockHighlightCache: @unchecked Sendable {
  static let shared = CodeBlockHighlightCache()

  static let defaultCountLimit = 256
  static let defaultTotalCostLimit = 8 * 1024 * 1024

  private final class CacheKey: NSObject {
    let css: String
    let appearance: String
    let language: String
    let code: String
    private let cachedHash: Int

    init(css: String, appearance: String, language: String, code: String) {
      self.css = css
      self.appearance = appearance
      self.language = language
      self.code = code
      var hasher = Hasher()
      hasher.combine(css)
      hasher.combine(appearance)
      hasher.combine(language)
      hasher.combine(code)
      self.cachedHash = hasher.finalize()
      super.init()
    }

    override var hash: Int { cachedHash }

    override func isEqual(_ object: Any?) -> Bool {
      guard let other = object as? CacheKey else { return false }
      if self === other { return true }
      return cachedHash == other.cachedHash
        && appearance == other.appearance
        && language == other.language
        && css == other.css
        && code == other.code
    }
  }

  private final class CacheEntry {
    let attributedString: AttributedString

    init(attributedString: AttributedString) {
      self.attributedString = attributedString
    }
  }

  private let storage: NSCache<CacheKey, CacheEntry>

  init(countLimit: Int = defaultCountLimit, totalCostLimit: Int = defaultTotalCostLimit) {
    let cache = NSCache<CacheKey, CacheEntry>()
    cache.countLimit = countLimit
    cache.totalCostLimit = totalCostLimit
    self.storage = cache
  }

  var countLimit: Int { storage.countLimit }
  var totalCostLimit: Int { storage.totalCostLimit }

  func attributedString(
    for code: String,
    language: String,
    css: String,
    appearance: String
  ) -> AttributedString? {
    let key = CacheKey(css: css, appearance: appearance, language: language, code: code)
    return storage.object(forKey: key)?.attributedString
  }

  func store(
    _ attributedString: AttributedString,
    for code: String,
    language: String,
    css: String,
    appearance: String
  ) {
    let key = CacheKey(css: css, appearance: appearance, language: language, code: code)
    let cost = Self.estimatedCost(for: code)
    storage.setObject(CacheEntry(attributedString: attributedString), forKey: key, cost: cost)
  }

  func removeAll() {
    storage.removeAllObjects()
  }

  static func estimatedCost(for code: String) -> Int {
    // AttributedString stores UTF-8 characters plus attribute runs (~4x source byte size).
    max(1, code.utf8.count * 4)
  }
}

private actor HighlightTaskManager: ObservableObject {
  /// Shared Highlight instance to avoid creating multiple JSContext/HLJS instances.
  /// Each Highlight() creates its own JSContext and evaluates highlight.min.js (~600KB).
  /// When multiple CodeBlockViews render concurrently, N separate JSContexts cause
  /// JavaScriptCore OOM crashes (COPILOT-IOS-3F9C, 3F7Z, 3FSQ).
  private static let sharedHighlight = Highlight()
  private static let offMainHighlighter = OffMainHLJSHighlighter()
  private static let minimumHighlightIntervalNs: UInt64 = 90_000_000

  struct Request: Sendable {
    let code: String
    let language: String
    let css: String
    let appearance: String
  }

  private var latestRequest: Request?
  private var isProcessing = false
  private var lastHighlightFinishedUptimeNs: UInt64 = 0

  static func highlightText(_ code: String, language: String = "", css: String) async throws -> AttributedString {
    if let rendered = await offMainHighlighter.highlight(code: code, language: language, css: css) {
      return rendered
    }
    return try await sharedHighlight.attributedText(code, colors: .custom(css: css, background: ""))
  }

  func enqueue(
    _ request: Request,
    cache: CodeBlockHighlightCache = .shared,
    completion: @escaping (String, String, AttributedString) -> Void
  ) {
    latestRequest = request

    if !isProcessing {
      Task {
        await processQueue(cache: cache, completion: completion)
      }
    }
  }

  private func processQueue(
    cache: CodeBlockHighlightCache,
    completion: @escaping (String, String, AttributedString) -> Void
  ) async {
    guard !isProcessing else { return }

    isProcessing = true

    while let pendingRequest = latestRequest {
      if let cached = cache.attributedString(
        for: pendingRequest.code,
        language: pendingRequest.language,
        css: pendingRequest.css,
        appearance: pendingRequest.appearance
      ) {
        latestRequest = nil
        await MainActor.run {
          completion(pendingRequest.code, pendingRequest.appearance, cached)
        }
        continue
      }

      if lastHighlightFinishedUptimeNs > 0 {
        let nowNs = DispatchTime.now().uptimeNanoseconds
        let elapsedNs = nowNs >= lastHighlightFinishedUptimeNs ? nowNs - lastHighlightFinishedUptimeNs : 0
        if elapsedNs < Self.minimumHighlightIntervalNs {
          try? await Task.sleep(nanoseconds: Self.minimumHighlightIntervalNs - elapsedNs)
        }
      }
      guard let request = latestRequest else { break }
      latestRequest = nil

      if let cached = cache.attributedString(
        for: request.code,
        language: request.language,
        css: request.css,
        appearance: request.appearance
      ) {
        await MainActor.run {
          completion(request.code, request.appearance, cached)
        }
        continue
      }

      if let result = try? await Self.highlightText(request.code, language: request.language, css: request.css) {
        cache.store(
          result,
          for: request.code,
          language: request.language,
          css: request.css,
          appearance: request.appearance
        )
        lastHighlightFinishedUptimeNs = DispatchTime.now().uptimeNanoseconds
        await MainActor.run {
          completion(request.code, request.appearance, result)
        }
      } else {
        lastHighlightFinishedUptimeNs = DispatchTime.now().uptimeNanoseconds
      }
    }

    isProcessing = false
  }
}

private struct CodeBlockCopyHitOutsetKey: EnvironmentKey {
  static let defaultValue: CGFloat? = nil
}

public extension EnvironmentValues {
  /// Optional outset that enlarges the header "Copy" control's tap area (icon + label) without changing layout.
  /// The default nil keeps the original text-only tap target.
  var swiftStreamingMarkdownCodeCopyHitOutset: CGFloat? {
    get { self[CodeBlockCopyHitOutsetKey.self] }
    set { self[CodeBlockCopyHitOutsetKey.self] = newValue }
  }
}

public struct CodeBlockView: View {

  let language: String
  let code: String
  let onCodeCopied: (() -> Void)?
  let autoWrap: Bool
  let autoCollapse: Bool
  let headerAccessory: AnyView?

  @State private var expanded = false
  @Environment(\.swiftStreamingMarkdownCodeCopyHitOutset) private var copyHitOutset
  @Environment(\.colorScheme) private var colorScheme

  @State var copied: Bool = false
  @State var attributedString: AttributedString?
  @State private var highlightedCode: String?
  @State private var highlightedAppearance: String?
  @StateObject private var taskManager: HighlightTaskManager = HighlightTaskManager()
  internal let didPrepopulateHighlightFromCache: Bool

  public init(language: String, code: String, onCodeCopied: (() -> Void)? = nil,
              autoWrap: Bool = false, autoCollapse: Bool = false, headerAccessory: AnyView? = nil) {
    self.language = language
    self.code = code
    self.onCodeCopied = onCodeCopied
    self.autoWrap = autoWrap
    self.autoCollapse = autoCollapse
    self.headerAccessory = headerAccessory

    let initialCode = Self.displayedCode(for: code, autoCollapse: autoCollapse, expanded: false)
    let initialAppearance = Self.currentAppearanceKey()
    let initialCss = Self.syntaxHighlightingCss(for: initialAppearance)
    if let cached = CodeBlockHighlightCache.shared.attributedString(
      for: initialCode,
      language: language,
      css: initialCss,
      appearance: initialAppearance
    ) {
      _attributedString = State(initialValue: cached)
      _highlightedCode = State(initialValue: initialCode)
      _highlightedAppearance = State(initialValue: initialAppearance)
      self.didPrepopulateHighlightFromCache = true
    } else {
      _attributedString = State(initialValue: nil)
      _highlightedCode = State(initialValue: nil)
      _highlightedAppearance = State(initialValue: nil)
      self.didPrepopulateHighlightFromCache = false
    }
  }

  internal static func appearanceKey(for colorScheme: ColorScheme) -> String {
    colorScheme == .dark ? "dark" : "light"
  }

  internal static func currentAppearanceKey() -> String {
    #if canImport(UIKit)
    return UITraitCollection.current.userInterfaceStyle == .dark ? "dark" : "light"
    #else
    return "light"
    #endif
  }

  internal static func syntaxHighlightingCss(for appearance: String) -> String {
    _ = appearance
    return syntaxHighlightingCss
  }

  internal static func displayedCode(for code: String, autoCollapse: Bool, expanded: Bool) -> String {
    (autoCollapse && code.count > 500 && !expanded) ? String(code.prefix(300)) : code
  }

  internal static func highlight(
    code: String,
    language: String,
    css: String? = nil,
    appearance: String,
    cache: CodeBlockHighlightCache = .shared
  ) async -> AttributedString? {
    let resolvedCss = css ?? syntaxHighlightingCss(for: appearance)
    if let cached = cache.attributedString(
      for: code,
      language: language,
      css: resolvedCss,
      appearance: appearance
    ) {
      return cached
    }
    guard let result = try? await HighlightTaskManager.highlightText(code, language: language, css: resolvedCss) else {
      return nil
    }
    cache.store(result, for: code, language: language, css: resolvedCss, appearance: appearance)
    return result
  }

  private func copyCode() {
    copied = true
    UIPasteboard.general.string = code
    if let onCodeCopied {
      onCodeCopied()
    }
  }

  @MainActor
  private func updateAttributedString(code: String, appearance: String) async {
    if highlightedCode == code,
       highlightedAppearance == appearance,
       attributedString != nil {
      return
    }
    let css = Self.syntaxHighlightingCss(for: appearance)
    if let cached = CodeBlockHighlightCache.shared.attributedString(
      for: code,
      language: language,
      css: css,
      appearance: appearance
    ) {
      self.highlightedCode = code
      self.highlightedAppearance = appearance
      self.attributedString = cached
      return
    }
    let request = HighlightTaskManager.Request(
      code: code,
      language: language,
      css: css,
      appearance: appearance
    )
    await taskManager.enqueue(request) { processedCode, processedAppearance, newAttributedString in
      let currentAppearance = Self.appearanceKey(for: self.colorScheme)
      guard processedAppearance == currentAppearance else { return }
      let currentCode = self.displayedCode
      guard processedCode == currentCode || currentCode.hasPrefix(processedCode) else { return }
      if self.highlightedAppearance == currentAppearance,
         let existing = self.highlightedCode,
         existing.count > processedCode.count,
         currentCode.hasPrefix(existing) {
        return
      }
      self.highlightedCode = processedCode
      self.highlightedAppearance = processedAppearance
      self.attributedString = newAttributedString
    }
  }

  private var shouldCollapse: Bool {
    autoCollapse && code.count > 500 && !expanded
  }

  private var displayedCode: String {
    Self.displayedCode(for: code, autoCollapse: autoCollapse, expanded: expanded)
  }

  @available(iOS 16.1, *)
  private var renderedAttributedCode: AttributedString {
    let currentCode = displayedCode
    let currentAppearance = Self.appearanceKey(for: colorScheme)
    if let attributedString,
       let highlightedCode,
       highlightedAppearance == currentAppearance {
      if highlightedCode == currentCode {
        return attributedString
      }
      if currentCode.hasPrefix(highlightedCode) {
        var combined = attributedString
        combined.append(AttributedString(String(currentCode.dropFirst(highlightedCode.count))))
        return combined
      }
    }
    let css = Self.syntaxHighlightingCss(for: currentAppearance)
    if let cached = CodeBlockHighlightCache.shared.attributedString(
      for: currentCode,
      language: language,
      css: css,
      appearance: currentAppearance
    ) {
      return cached
    }
    return AttributedString(currentCode)
  }

  @ViewBuilder
  private var codeText: some View {
    if #available(iOS 16.1, *) {
      Text(renderedAttributedCode)
        .font(Typography.codeTextFonts)
        .foregroundStyle(Color.Theme.Component.CodeBlock.Foreground.FunctionParameter)
        .transition(.opacity)
    } else {
      Text(displayedCode)
        .font(Typography.codeTextFonts)
        .foregroundStyle(Color.Theme.Component.CodeBlock.Foreground.FunctionParameter)
        .transition(.opacity)
    }
  }

  var codeblock: some View {
    VStack(alignment: .leading, spacing: 8) {
      if autoWrap || shouldCollapse {
        codeText
          .lineLimit(shouldCollapse ? 8 : nil)
          .frame(maxWidth: .infinity, alignment: .leading)
      } else {
        ScrollView(.horizontal) {
          HStack(alignment: .top) {
            codeText
              .frame(maxWidth: .infinity, maxHeight: .infinity)
          }
        }
        // Keep long code lines inside the proposed chat column width.
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      if shouldCollapse {
        Button("展开（共 \(code.count) 字符）") {
          expanded = true
        }
        .font(Typography.smallTextFonts)
        .foregroundStyle(Color.Static.Stone.Stone350)
        .buttonStyle(.plain)
      }
    }
    .transaction { transaction in
      // The horizontal scrollView resizing animation was causing the code block to animate
      // all janky.
      transaction.animation = nil
    }
    .padding(16)
  }

  public var body: some View {
    VStack(spacing: 0) {
      HStack(alignment: .top) {
        Text(language)
          .font(Typography.smallTextFonts)
          .foregroundStyle(Color.Static.Stone.Stone350)
        Spacer()
        headerAccessory
          .foregroundStyle(Color.Static.Stone.Stone350)
        if let copyHitOutset {
          HStack(alignment: .firstTextBaseline, spacing: 6.0) {
            Image("copyIcon14", bundle: .module)
              .renderingMode(.template)
              .foregroundStyle(Color.Static.Stone.Stone350)
            Text(copied ? String.codeCopiedLabel : String.codeCopyLabel)
              .accessibilityAddTraits(.isButton)
              .font(Typography.smallTextFonts)
              .foregroundStyle(Color.Static.Stone.Stone350)
          }
          .contentShape(Rectangle().inset(by: -copyHitOutset))
          .onTapGesture(perform: copyCode)
        } else {
          HStack(alignment: .firstTextBaseline, spacing: 6.0) {
            Image("copyIcon14", bundle: .module)
              .renderingMode(.template)
              .foregroundStyle(Color.Static.Stone.Stone350)
            Text(copied ? String.codeCopiedLabel : String.codeCopyLabel)
              .accessibilityAddTraits(.isButton)
              .font(Typography.smallTextFonts)
              .foregroundStyle(Color.Static.Stone.Stone350)
              .onTapGesture(perform: copyCode)
          }
        }
      }.frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .background(
          Color.Theme.Component.CodeBlock.Background.Background750
            .clipShape(.rect(
              topLeadingRadius: 20,
              bottomLeadingRadius: 0,
              bottomTrailingRadius: 0,
              topTrailingRadius: 20
            ))
        )
      codeblock
        .fixedSize(horizontal: false, vertical: true)
        .scrollIndicators(.automatic)
        .background(Color.Theme.Component.CodeBlock.Background.Background750
          .clipShape(.rect(
            topLeadingRadius: 0,
            bottomLeadingRadius: 20,
            bottomTrailingRadius: 20,
            topTrailingRadius: 0
          ))
        )
    }.onChange(of: copied, perform: { isCopied in
      if isCopied {
        Task {
          try await Task.sleep(seconds: 3)
          copied = false
        }
      }
    })
    .onChange(of: displayedCode, perform: { value in
      let appearance = Self.appearanceKey(for: colorScheme)
      Task {
        await updateAttributedString(code: value, appearance: appearance)
      }
    })
    .onChange(of: colorScheme, perform: { newScheme in
      let appearance = Self.appearanceKey(for: newScheme)
      let value = displayedCode
      Task {
        await updateAttributedString(code: value, appearance: appearance)
      }
    })
    .onAppear(perform: {
      let appearance = Self.appearanceKey(for: colorScheme)
      let value = displayedCode
      if highlightedCode == value,
         highlightedAppearance == appearance,
         attributedString != nil {
        return
      }
      Task {
        await updateAttributedString(code: value, appearance: appearance)
      }
    })
  }
}

#if DEBUG

#Preview {
  return LazyVStack {
    Spacer()
    CodeBlockView(language: "Python", code: "import random\n\ndef generate_and_add_numbers(num_numbers):\n    # Generate a list of random numbers random_numbers\n    random_numbers = [random.randint(1, 100) for _ in range(num_numbers)]\n\n\n    # Add the numbers together\n    sum_of_numbers = sum(random_numbers)\n\n    return random_numbers, sum_of_numbers\n\n# Example: Generate 5 random numbers and add them together\nnum_numbers = 5\nrandom_numbers, sum_of_numbers = generate_and_add_numbers(num_numbers)\nprint(f\"Generated numbers: {random_numbers}\")\nprint(f\"Sum of numbers: {sum_of_numbers}\")")
    Spacer()
  }.padding(24)
}

#endif

/// Runs highlight.js in a shared background JSContext and converts its
/// `<span class="hljs-...">` HTML directly into an `AttributedString` using the
/// parsed CSS color table — completely off the main thread. This avoids
/// `NSAttributedString(documentType: .html)` / `-[NSHTMLReader _loadUsingWebKit]`,
/// which dispatches WebKit onto the main thread and stalls scroll frames.
private actor OffMainHLJSHighlighter {
  private struct Palette {
    var baseColor: UIColor?
    var classColors: [String: UIColor] = [:]
    var descendantColors: [(ancestor: String, child: String, color: UIColor)] = []

    func color(forStack classStack: [[String]]) -> UIColor? {
      for depth in stride(from: classStack.count - 1, through: 0, by: -1) {
        let classes = classStack[depth]
        for rule in descendantColors {
          if classes.contains(rule.child), depth > 0 {
            var hasAncestor = false
            for ancDepth in 0..<depth {
              if classStack[ancDepth].contains(rule.ancestor) {
                hasAncestor = true
                break
              }
            }
            if hasAncestor {
              return rule.color
            }
          }
        }
        for cls in classes {
          if let color = classColors[cls] {
            return color
          }
        }
      }
      return baseColor
    }
  }

  private var hljsValue: JSValue?
  private var didAttemptLoad = false
  private var paletteCache: [String: Palette] = [:]

  func highlight(code: String, language: String, css: String) -> AttributedString? {
    guard let hljs = loadHLJS() else { return nil }
    let trimmedLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let jsResult: JSValue?
    if !trimmedLang.isEmpty,
       hljs.invokeMethod("getLanguage", withArguments: [trimmedLang])?.isUndefined == false {
      jsResult = hljs.invokeMethod(
        "highlight",
        withArguments: [code, ["language": trimmedLang, "ignoreIllegals": true]]
      )
    } else {
      jsResult = hljs.invokeMethod("highlightAuto", withArguments: [code])
    }
    guard let htmlValue = jsResult?.objectForKeyedSubscript("value")?.toString(),
          htmlValue != "undefined" else {
      return nil
    }
    let palette = palette(for: css)
    return Self.attributedString(fromHLJSHTML: htmlValue, palette: palette)
  }

  private func loadHLJS() -> JSValue? {
    if let hljsValue { return hljsValue }
    guard !didAttemptLoad else { return nil }
    didAttemptLoad = true
    guard let path = Self.locateHighlightMinJS(),
          let script = try? String(contentsOfFile: path, encoding: .utf8),
          let context = JSContext() else {
      return nil
    }
    context.evaluateScript(script)
    guard let hljs = context.objectForKeyedSubscript("hljs"), !hljs.isUndefined else {
      return nil
    }
    self.hljsValue = hljs
    return hljs
  }

  private static func locateHighlightMinJS() -> String? {
    let bundleCandidates: [Bundle?] = [
      Bundle.main.url(forResource: "HighlightSwift_HighlightSwift", withExtension: "bundle").flatMap(Bundle.init(url:)),
      Bundle(for: Highlight.self).url(forResource: "HighlightSwift_HighlightSwift", withExtension: "bundle").flatMap(Bundle.init(url:)),
      Bundle(for: Highlight.self),
      Bundle.main
    ]
    for candidate in bundleCandidates {
      if let path = candidate?.path(forResource: "highlight.min", ofType: "js") {
        return path
      }
    }
    for bundle in Bundle.allBundles + Bundle.allFrameworks {
      if let path = bundle.path(forResource: "highlight.min", ofType: "js") {
        return path
      }
      if let url = bundle.url(forResource: "HighlightSwift_HighlightSwift", withExtension: "bundle"),
         let nested = Bundle(url: url),
         let path = nested.path(forResource: "highlight.min", ofType: "js") {
        return path
      }
    }
    return nil
  }

  private func palette(for css: String) -> Palette {
    if let cached = paletteCache[css] { return cached }
    let parsed = Self.parseCSS(css)
    paletteCache[css] = parsed
    return parsed
  }

  private static func parseCSS(_ css: String) -> Palette {
    var palette = Palette()
    var cursor = css.startIndex
    while let openBrace = css[cursor...].firstIndex(of: "{"),
          let closeBrace = css[openBrace...].firstIndex(of: "}") {
      let selectorBlock = css[cursor..<openBrace]
      let body = css[css.index(after: openBrace)..<closeBrace]
      cursor = css.index(after: closeBrace)

      guard let color = extractColor(from: body) else { continue }
      for rawSelector in selectorBlock.split(separator: ",") {
        let trimmed = rawSelector.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed == "code" {
          palette.baseColor = color
          continue
        }
        let tokens = trimmed.split(whereSeparator: \.isWhitespace).map(String.init)
        if tokens.count == 1, tokens[0].hasPrefix(".") {
          palette.classColors[String(tokens[0].dropFirst())] = color
        } else if tokens.count == 2, tokens[0].hasPrefix("."), tokens[1].hasPrefix(".") {
          palette.descendantColors.append((
            ancestor: String(tokens[0].dropFirst()),
            child: String(tokens[1].dropFirst()),
            color: color
          ))
        }
      }
    }
    return palette
  }

  private static func extractColor(from body: Substring) -> UIColor? {
    for decl in body.split(separator: ";") {
      let parts = decl.split(separator: ":", maxSplits: 1)
      guard parts.count == 2 else { continue }
      let prop = parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
      guard prop == "color" else { continue }
      let hex = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
      if let color = parseHexColor(hex) {
        return color
      }
    }
    return nil
  }

  private static func parseHexColor(_ raw: String) -> UIColor? {
    let cleaned = raw.hasPrefix("#") ? String(raw.dropFirst()) : raw
    guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return nil }
    let r = CGFloat((value >> 16) & 0xFF) / 255.0
    let g = CGFloat((value >> 8) & 0xFF) / 255.0
    let b = CGFloat(value & 0xFF) / 255.0
    return UIColor(red: r, green: g, blue: b, alpha: 1.0)
  }

  private static func attributedString(fromHLJSHTML html: String, palette: Palette) -> AttributedString {
    let result = NSMutableAttributedString()
    var classStack: [[String]] = []
    let bytes = Array(html.utf8)
    let count = bytes.count
    var i = 0
    var textBuffer: [UInt8] = []
    textBuffer.reserveCapacity(min(count, 4096))

    func flushText() {
      guard !textBuffer.isEmpty else { return }
      let chunk = String(decoding: textBuffer, as: UTF8.self)
      textBuffer.removeAll(keepingCapacity: true)
      if let color = palette.color(forStack: classStack) {
        result.append(NSAttributedString(string: chunk, attributes: [.foregroundColor: color]))
      } else {
        result.append(NSAttributedString(string: chunk))
      }
    }

    while i < count {
      let b = bytes[i]
      if b == 0x3C { // '<'
        flushText()
        var j = i + 1
        while j < count && bytes[j] != 0x3E { j += 1 }
        if j < count {
          let tag = String(decoding: bytes[(i + 1)..<j], as: UTF8.self)
          if tag.hasPrefix("/span") {
            if !classStack.isEmpty { classStack.removeLast() }
          } else if tag.hasPrefix("span") {
            let classes = extractClasses(from: tag)
            classStack.append(classes)
          }
          i = j + 1
          continue
        }
      } else if b == 0x26 { // '&'
        if let (decoded, nextIndex) = decodeEntity(in: bytes, startingAt: i) {
          textBuffer.append(contentsOf: decoded.utf8)
          i = nextIndex
          continue
        }
      }
      textBuffer.append(b)
      i += 1
    }
    flushText()

    return (try? AttributedString(result, including: \.uiKit)) ?? AttributedString(result.string)
  }

  private static func extractClasses(from tag: String) -> [String] {
    guard let range = tag.range(of: "class=\"") else { return [] }
    let rest = tag[range.upperBound...]
    guard let endQuote = rest.firstIndex(of: "\"") else { return [] }
    return rest[..<endQuote].split(whereSeparator: \.isWhitespace).map(String.init)
  }

  private static func decodeEntity(in bytes: [UInt8], startingAt start: Int) -> (String, Int)? {
    let limit = min(bytes.count, start + 12)
    var end = start + 1
    while end < limit && bytes[end] != 0x3B { end += 1 }
    guard end < limit, bytes[end] == 0x3B else { return nil }
    let entity = String(decoding: bytes[(start + 1)..<end], as: UTF8.self)
    switch entity {
    case "lt": return ("<", end + 1)
    case "gt": return (">", end + 1)
    case "amp": return ("&", end + 1)
    case "quot": return ("\"", end + 1)
    case "apos": return ("'", end + 1)
    case "nbsp": return ("\u{00A0}", end + 1)
    default:
      if entity.hasPrefix("#x") || entity.hasPrefix("#X"),
         let code = UInt32(entity.dropFirst(2), radix: 16),
         let scalar = UnicodeScalar(code) {
        return (String(scalar), end + 1)
      }
      if entity.hasPrefix("#"),
         let code = UInt32(entity.dropFirst(1), radix: 10),
         let scalar = UnicodeScalar(code) {
        return (String(scalar), end + 1)
      }
      return nil
    }
  }
}
