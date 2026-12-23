//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

import Foundation
import SwiftUI
import UIKit

/// Reference-backed immutable cell payload for Markdown tables.
///
/// Storing `NSAttributedString` directly avoids the expensive double bridging
/// (`NSMutableAttributedString` → `SwiftUI.AttributedString` → `NSAttributedString`)
/// on every cell of every streaming parse, and provides an O(1) pointer-identity
/// fast path for reused prefix rows plus an O(1) hash fast-reject for mutated cells.
struct RowContent: Equatable, @unchecked Sendable {
  private final class Storage: @unchecked Sendable {
    let attributedString: NSAttributedString
    let containsAttachment: Bool
    let containsLink: Bool
    let fastHash: Int

    // Main-actor themed attributed string cache so repeated lookups across
    // column-width reflows avoid reallocating NSMutableAttributedString.
    @MainActor private var cachedThemeColor: UIColor?
    @MainActor private var cachedThemeFont: UIFont?
    @MainActor private var cachedThemed: NSAttributedString?

    init(_ source: NSAttributedString) {
      let immutable: NSAttributedString = (source.copy() as? NSAttributedString) ?? NSAttributedString(attributedString: source)
      self.attributedString = immutable

      let length = immutable.length
      let fullRange = NSRange(location: 0, length: length)
      var hasAttachment = false
      var hasLink = false
      var firstFontPointSize: CGFloat = 0
      var firstFontName: String = ""

      if length > 0 {
        immutable.enumerateAttributes(in: fullRange, options: []) { attrs, _, _ in
          if !hasAttachment, attrs[.attachment] != nil {
            hasAttachment = true
          }
          if !hasLink, attrs[.link] != nil {
            hasLink = true
          }
          if firstFontPointSize == 0, let font = attrs[.font] as? UIFont {
            firstFontPointSize = font.pointSize
            firstFontName = font.fontName
          }
        }
      }

      self.containsAttachment = hasAttachment
      self.containsLink = hasLink

      var hasher = Hasher()
      hasher.combine(length)
      hasher.combine(hasAttachment)
      hasher.combine(hasLink)
      hasher.combine(firstFontPointSize)
      hasher.combine(firstFontName)
      hasher.combine(immutable.string)
      self.fastHash = hasher.finalize()
    }

    @MainActor
    func themedAttributedString(
      defaultForegroundColor: UIColor,
      defaultFont: UIFont
    ) -> NSAttributedString {
      if let cachedThemed, let cachedThemeColor, let cachedThemeFont,
         cachedThemeColor === defaultForegroundColor || cachedThemeColor.isEqual(defaultForegroundColor),
         cachedThemeFont === defaultFont || cachedThemeFont.isEqual(defaultFont) {
        return cachedThemed
      }
      let themed = MarkdownTableUIView.themedNSAttributedString(
        from: attributedString,
        defaultForegroundColor: defaultForegroundColor,
        defaultFont: defaultFont
      )
      cachedThemeColor = defaultForegroundColor
      cachedThemeFont = defaultFont
      cachedThemed = themed
      return themed
    }
  }

  static let empty = RowContent(NSAttributedString(string: ""))
  private let storage: Storage

  init(_ content: NSMutableAttributedString) {
    self.storage = Storage(content)
  }

  init(_ content: NSAttributedString) {
    self.storage = Storage(content)
  }

  init(attributedString: AttributedString) {
    self.storage = Storage(NSAttributedString(attributedString))
  }

  var attributedString: NSAttributedString {
    storage.attributedString
  }

  var containsAttachment: Bool {
    storage.containsAttachment
  }

  var containsLink: Bool {
    storage.containsLink
  }

  func isIdentical(to other: RowContent) -> Bool {
    storage === other.storage
  }

  @MainActor
  func themedAttributedString(
    defaultForegroundColor: UIColor,
    defaultFont: UIFont
  ) -> NSAttributedString {
    storage.themedAttributedString(
      defaultForegroundColor: defaultForegroundColor,
      defaultFont: defaultFont
    )
  }

  static func == (lhs: RowContent, rhs: RowContent) -> Bool {
    if lhs.storage === rhs.storage {
      return true
    }
    if lhs.storage.fastHash != rhs.storage.fastHash {
      return false
    }
    if lhs.storage.attributedString.length != rhs.storage.attributedString.length {
      return false
    }
    return lhs.storage.attributedString.isEqual(to: rhs.storage.attributedString)
  }
}

struct TableView: View, Equatable {
  @Environment(\.markdownConfig) var config: MarkdownRenderConfig
  @Environment(\.markdownAnimateInitialText) var animateInitialText
  @Environment(\.markdownController) var controller: MarkdownController?
  @Environment(\.markdownUsesLayerBackedTableAnimation) var usesLayerBackedTableAnimation

  let headings: [AttributedString]
  let rows: [[RowContent]]
  let columnMaxWidths: [Int: CGFloat]

  @State private var isExpanded: Bool = false
  @State private var isCopyPressed: Bool = false
  @State private var isCopyScaled: Bool = false

  private let rawMarkdown: String

  init(headings: [AttributedString], rows: [[RowContent]], columnMaxWidths: [Int: CGFloat] = [:], rawMarkdown: String = "") {
    self.headings = headings
    self.rows = rows
    self.columnMaxWidths = columnMaxWidths
    self.rawMarkdown = rawMarkdown
  }

  init(headings: [NSMutableAttributedString], rows: [[NSMutableAttributedString]], columnMaxWidths: [Int: CGFloat] = [:], rawMarkdown: String = "") {
    self.init(
      headings: headings.map { AttributedString($0) },
      rows: rows.map { $0.map(RowContent.init) },
      columnMaxWidths: columnMaxWidths,
      rawMarkdown: rawMarkdown
    )
  }

  static func == (lhs: TableView, rhs: TableView) -> Bool {
    guard lhs.rows.count == rhs.rows.count,
          lhs.headings.count == rhs.headings.count,
          lhs.columnMaxWidths == rhs.columnMaxWidths,
          lhs.rawMarkdown == rhs.rawMarkdown,
          lhs.headings == rhs.headings else {
      return false
    }
    // Check from the trailing row backwards: streaming appends/edits mutate the tail first.
    var rowIdx = lhs.rows.count - 1
    while rowIdx >= 0 {
      let lRow = lhs.rows[rowIdx]
      let rRow = rhs.rows[rowIdx]
      guard lRow.count == rRow.count else { return false }
      for col in 0..<lRow.count {
        if lRow[col].isIdentical(to: rRow[col]) { continue }
        if lRow[col] != rRow[col] { return false }
      }
      rowIdx -= 1
    }
    return true
  }

  private var numOfRows: Int {
    rows.count
  }

  private var shouldAnimateTableEntrance: Bool {
    TableViewAnimationPolicy.shouldAnimateCellText(
      configShouldAnimateText: config.shouldAnimateText && animateInitialText,
      headingCount: headings.count,
      rowCount: numOfRows,
      characterCount: 0
    )
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      MarkdownTableRepresentable(
        headings: headings,
        rows: rows,
        columnMaxWidths: columnMaxWidths,
        config: config,
        shouldAnimate: shouldAnimateTableEntrance,
        usesLayerBackedAnimation: usesLayerBackedTableAnimation || shouldAnimateTableEntrance,
        controller: controller,
        onToggleExpand: controller != nil ? {
          withAnimation(.easeInOut(duration: 0.2)) {
            isExpanded.toggle()
          }
        } : nil
      )

      if isExpanded {
        HStack(spacing: 0) {
          tableCopyButton
          tableDownloadButton
        }
        .padding(.top, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .transition(.opacity)
      }
    }
  }

  /// Lazily formats GFM Markdown only when the user explicitly taps Copy or Download,
  /// eliminating eager full-table serialization on every streaming delta.
  private func resolvedRawMarkdown() -> String {
    if !rawMarkdown.isEmpty {
      return rawMarkdown
    }
    return Self.formatMarkdownTable(headings: headings, rows: rows, citationCoder: config.citationConfig.coder)
  }

  static func formatMarkdownTable(
    headings: [AttributedString], rows: [[RowContent]], citationCoder: CitationCoder = .default
  ) -> String {
    guard !headings.isEmpty else { return "" }
    // Recover inline Markdown only on export. Never serialize the entire table during a delta.
    func escapedCell(_ value: NSAttributedString, header: Bool = false) -> String {
      let source = value.string as NSString
      var raw = ""
      value.enumerateAttributes(in: NSRange(location: 0, length: value.length)) { attributes, range, _ in
        if let attachment = attributes[.attachment] as? NSTextAttachment {
          if let citation = (attachment as? InlineCitationAttachment)?.citationData {
            // The query carries the title. The link label must be the marker for round-tripping.
            raw += "[\(citationCoder.citationMarker)](\(citation.url.absoluteString))"
          } else if let data = attachment.contents,
                    let math = try? JSONDecoder().decode(LatexAttachmentData.self, from: data) {
            raw += "$\(math.latex)$"
          }
          return
        }
        var text = source.substring(with: range).replacingOccurrences(of: "\u{FFFC}", with: "")
        if (attributes[.underlineStyle] as? NSNumber)?.intValue == NSUnderlineStyle.patternDot.rawValue,
           attributes[.backgroundColor] != nil {
          let longest = text.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
          let fence = String(repeating: "`", count: longest + 1)
          let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
          text = fence + pad + text + pad + fence
        } else if let font = attributes[.font] as? UIFont {
          let traits = font.fontDescriptor.symbolicTraits
          let fonts = attributes[.typography] as? TextFonts
          if !header && (traits.contains(.traitBold) || font == fonts?.bold || font == fonts?.boldItalic) {
            text = "**" + text + "**"
          }
          if traits.contains(.traitItalic) { text = "*" + text + "*" }
        }
        if let url = (attributes[.link] as? URL)?.absoluteString ?? (attributes[.link] as? String) {
          text = "[\(text)](\(url))"
        }
        raw += text
      }
      return raw
        .replacingOccurrences(of: "|", with: "\\|")
        .replacingOccurrences(of: "\r\n", with: "<br>")
        .replacingOccurrences(of: "\n", with: "<br>")
        .replacingOccurrences(of: "\r", with: "<br>")
        .trimmingCharacters(in: .whitespaces)
    }

    var lines: [String] = []
    lines.reserveCapacity(rows.count + 2)

    let headerCells = headings.map { escapedCell(NSAttributedString($0), header: true) }
    lines.append("| " + headerCells.joined(separator: " | ") + " |")
    lines.append("| " + Array(repeating: "---", count: headings.count).joined(separator: " | ") + " |")

    for row in rows {
      var formattedCells: [String] = []
      formattedCells.reserveCapacity(headings.count)
      for col in 0..<headings.count {
        if col < row.count {
          formattedCells.append(escapedCell(row[col].attributedString))
        } else {
          formattedCells.append("")
        }
      }
      lines.append("| " + formattedCells.joined(separator: " | ") + " |")
    }
    return lines.joined(separator: "\n")
  }

  private var tableCopyButton: some View {
    Button(action: {
      controller?.onTableCopyTap(content: resolvedRawMarkdown())
      isCopyPressed = true
      withAnimation(.easeInOut(duration: 0.2)) {
        isCopyScaled = true
      }
      Task { @MainActor in
        try? await Task.sleep(nanoseconds: 200_000_000)
        withAnimation(.easeInOut(duration: 0.25)) {
          isCopyPressed = false
          isCopyScaled = false
        }
      }
    }, label: {
      ZStack {
        Image("Copy", bundle: .module)
          .renderingMode(.template)
          .foregroundStyle(Color(config.tableStyle.actionButtonColor))
          .frame(width: 20, height: 20)
          .opacity(isCopyPressed ? 0.0 : 1.0)

        Image("CopyFilled", bundle: .module)
          .renderingMode(.template)
          .foregroundStyle(Color(config.tableStyle.actionButtonColor))
          .frame(width: 20, height: 20)
          .opacity(isCopyPressed ? 1.0 : 0.0)
      }
      .scaleEffect(isCopyScaled ? 1.3 : 1.0)
    })
    .frame(width: 32, height: 32)
    .contentShape(Rectangle())
  }

  private var tableDownloadButton: some View {
    Button(action: {
      controller?.onTableDownloadTap(content: resolvedRawMarkdown())
    }, label: {
      Image("downloadArrow", bundle: .module)
        .renderingMode(.template)
        .foregroundStyle(Color(config.tableStyle.actionButtonColor))
        .frame(width: 20, height: 20)
        .padding(2)
    })
    .frame(width: 32, height: 32)
    .contentShape(Rectangle())
  }
}

enum TableViewAnimationPolicy {
  static func shouldAnimateCellText(
    configShouldAnimateText: Bool,
    headingCount: Int,
    rowCount: Int,
    characterCount: Int
  ) -> Bool {
    configShouldAnimateText
  }
}

#if DEBUG

let tableViewHeadingMock: [NSMutableAttributedString] = [
  NSMutableAttributedString(string: "Table Heading"),
  NSMutableAttributedString(string: "heading2"),
  NSMutableAttributedString(string: "heading3"),
  NSMutableAttributedString(string: "heading4"),
  NSMutableAttributedString(string: "heading5")
]

let tableviewRowsMock: [[NSMutableAttributedString]] = [
  [
    NSMutableAttributedString(string: "row1-1 cell Dragon"),
    NSMutableAttributedString(string: "Table body"),
    NSMutableAttributedString(string: "row1-3 cell"),
    NSMutableAttributedString(string: "row1-4 cell"),
    NSMutableAttributedString(string: "row1-5 cell")
  ],
  [
    NSMutableAttributedString(string: "row2-1 cell"),
    NSMutableAttributedString(string: "row2-2 cell"),
    NSMutableAttributedString(string: "row2-3 cell"),
    NSMutableAttributedString(string: "row2-4 cell"),
    NSMutableAttributedString(string: "row2-5 cell")
  ],
  [
    NSMutableAttributedString(string: "row3-1 cell"),
    NSMutableAttributedString(string: "row3-2 cell"),
    NSMutableAttributedString(string: "row3-3 cell"),
    NSMutableAttributedString(string: "row3-4 cell"),
    NSMutableAttributedString(string: "row3-5 cell")
  ]
]

#Preview("Full Table", body: {
  return VStack {
    Spacer()
      .frame(maxHeight: .infinity)
    TableView(
      headings: tableViewHeadingMock,
      rows: tableviewRowsMock
    )
    Spacer()
      .frame(maxHeight: .infinity)
  }
})

#Preview("Header Only", body: {
  return VStack {
    Spacer()
      .frame(maxHeight: .infinity)
    TableView(
      headings: tableViewHeadingMock,
      rows: []
    )
    Spacer()
      .frame(maxHeight: .infinity)
  }
})

#Preview("Compact Table", body: {
  let headings = [
    NSMutableAttributedString(string: "Item"),
    NSMutableAttributedString(string: "Value")
  ]

  let rows = [
    [NSMutableAttributedString(string: "Price"), NSMutableAttributedString(string: "$29.99")],
    [NSMutableAttributedString(string: "Tax"), NSMutableAttributedString(string: "$2.40")],
    [NSMutableAttributedString(string: "Total"), NSMutableAttributedString(string: "$32.39")]
  ]

  return VStack {
    TableView(
      headings: headings,
      rows: rows
    )
    Spacer()
  }
})

#endif
