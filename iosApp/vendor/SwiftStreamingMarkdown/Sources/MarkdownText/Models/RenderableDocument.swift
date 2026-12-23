//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

import Foundation
import Markdown
import SwiftUI

/// A `MarkdownRenderConfig`-aware snapshot of a parsed markdown `Document`,
/// ready to be handed to a `MarkdownView` for rendering. Producing one is
/// the heavyweight step; rendering it is cheap.
public struct RenderableDocument: Equatable, Sendable {
  let renderables: [MarkdownRenderable]

  var containsCodeBlock: Bool {
    return renderables.contains(where: { $0.isCodeBlock })
  }

  var containsBlockQuote: Bool {
    return renderables.contains(where: { $0.isBlockQuote })
  }

  var isEmpty: Bool {
    return renderables.isEmpty
  }

  /// Vendored addition (AmberAgent): stable identifiers of top-level blocks in
  /// document order, used by segmented-delivery hosts to coordinate initial card
  /// entrance without double-animating the first committed block batch.
  public var topLevelBlockIDs: [String] {
    renderables.map(\.id)
  }

  /// Convert a parsed `Document` into a `RenderableDocument` using the supplied config.
  /// - Parameters:
  ///   - document: The parsed markdown tree.
  ///   - config: Styling and behavior used during conversion.
  public init(document: Markdown.Document, config: MarkdownRenderConfig) async {
    let converted = RenderableDocument(renderables: document.convert(with: config))
    self = config.coalescesAdjacentTextBlocks
      ? converted.coalescingAdjacentTextBlocks(config: config)
      : converted
  }

  /// Construct a renderable wrapping a single plain-text paragraph styled
  /// with `config.paragraphStyle`. Useful for showing non-markdown text in a
  /// `MarkdownView` without round-tripping through the parser.
  public init(plainText: String, config: MarkdownRenderConfig) {
    self.init(plainText: plainText, id: UUID().uuidString, config: config)
  }

  /// Construct a single plain-text paragraph with a caller-owned stable id.
  /// Streaming callers should keep this id stable across text updates so SwiftUI
  /// updates the existing paragraph view instead of recreating it from alpha 0.
  ///
  /// `splittingParagraphsOnBlankLines` opts a placeholder document into one
  /// paragraph renderable per blank-line-separated chunk, so its measured height
  /// tracks the parsed document's blockSpacing-based layout instead of rendering
  /// every blank line as a full text line. Default keeps the single-paragraph
  /// behavior unchanged. Chunk ids are the chunk's own index (see the
  /// `Vendored fix (AmberAgent)` note below for why `id` isn't part of them),
  /// which stays stable for append-only text updates.
  public init(
    plainText: String,
    id: String,
    config: MarkdownRenderConfig,
    splittingParagraphsOnBlankLines: Bool = false
  ) {
    var attributes: [NSAttributedString.Key: Any] = [
      .font: config.paragraphStyle.textFonts.normal,
      .foregroundColor: config.paragraphStyle.textColor
    ]
    if let kern = config.paragraphStyle.textFonts.preferredLetterSpacing {
      attributes[.kern] = kern
    }
    attributes = attributes.sanitizedForTextKit()
    if splittingParagraphsOnBlankLines {
      // Match cmark's blank-line semantics: CRLF newlines and lines containing
      // only spaces/tabs also separate paragraphs. Single pass over lines.
      var chunks: [String] = []
      var currentLines: [String] = []
      let normalized = plainText.replacingOccurrences(of: "\r\n", with: "\n")
      for line in normalized.components(separatedBy: "\n") {
        if line.trimmingCharacters(in: .whitespaces).isEmpty {
          if !currentLines.isEmpty {
            chunks.append(currentLines.joined(separator: "\n"))
            currentLines = []
          }
        } else {
          currentLines.append(line)
        }
      }
      if !currentLines.isEmpty {
        chunks.append(currentLines.joined(separator: "\n"))
      }
      if chunks.count > 1 {
        // Vendored fix (AmberAgent): use the bare chunk index as the paragraph
        // id instead of "\(id)-\(index)". A parsed top-level `Markdown.Paragraph`
        // gets its id from `Markup.id` (Markup+ID.swift), which is an
        // indexInParent path with no separator for top-level document
        // children — i.e. plain "0", "1", "2", … For any caller-supplied `id`
        // (this app always passes "0"), the dashed placeholder ids ("0-0",
        // "0-1", …) can never intersect that namespace, so the moment the
        // async parse for the same text lands, `BlockView`'s
        // `ForEach(renderables)` (keyed on this `id`) sees every chunk as a
        // brand-new identity and tears down/rebuilds the whole already-settled
        // prefix instead of updating it in place. Dropping the `id` prefix
        // makes placeholder chunk ids coincide with the real parsed ids for
        // the common flat-paragraph case, so the handoff is a content update,
        // not an identity change. This only affects the
        // `splittingParagraphsOnBlankLines` path (opt-in, AmberAgent's only
        // caller); the default single-paragraph behavior below is unchanged.
        self = Self.finalizing(
          chunks.enumerated().map { index, chunk in
            .paragraph(id: "\(index)", content: NSMutableAttributedString(string: chunk, attributes: attributes))
          },
          config: config
        )
        return
      }
    }
    let content = NSMutableAttributedString(string: plainText, attributes: attributes)
    self = Self.finalizing([.paragraph(id: id, content: content)], config: config)
  }

  /// Vendored addition (AmberAgent): placeholder documents must go through the
  /// same coalescing as parsed ones, or the placeholder→parsed handoff would flip
  /// `.paragraph` to `.coalescedText` and re-fade already-displayed text.
  private static func finalizing(
    _ renderables: [MarkdownRenderable],
    config: MarkdownRenderConfig
  ) -> RenderableDocument {
    let document = RenderableDocument(renderables: renderables)
    guard config.coalescesAdjacentTextBlocks else { return document }
    return document.coalescingAdjacentTextBlocks(config: config)
  }

  init(renderables: [MarkdownRenderable]) {
    self.renderables = renderables
  }

  /// An empty document, equivalent to `RenderableDocument(plainText: "", …)`
  /// but allocation-free.
  public static let empty = RenderableDocument(renderables: [])

  /// Preserves object identity for the unchanged leading renderables of an
  /// append-only document. Parsing and conversion still produce the complete
  /// document; this only keeps stable SwiftUI/TextKit subtrees from receiving
  /// freshly allocated attributed strings on every streamed suffix.
  public func reusingUnchangedPrefix(from previous: RenderableDocument) -> RenderableDocument {
    let (merged, reusedAll) = Self.reusingUnchangedPrefix(
      in: renderables,
      from: previous.renderables
    )
    if reusedAll {
      return previous
    }
    return RenderableDocument(renderables: merged)
  }

  private static func reusingUnchangedPrefix(
    in current: [MarkdownRenderable],
    from previous: [MarkdownRenderable]
  ) -> (renderables: [MarkdownRenderable], reusedAll: Bool) {
    var merged = current
    let sharedCount = min(merged.count, previous.count)
    var index = 0
    while index < sharedCount,
          merged[index].id == previous[index].id {
      if case let (.table(id, headers, rows, rawMarkdown), .table(_, prevHeaders, prevRows, prevRawMarkdown)) = (merged[index], previous[index]) {
        let headersEqual = headers == prevHeaders
        let reusedHeaders = headersEqual ? prevHeaders : headers
        var reusedRows = rows
        let sharedRows = min(rows.count, prevRows.count)
        var allSharedRowsMatched = true
        for rowIndex in 0..<sharedRows {
          if Self.tableRowMatches(rows[rowIndex], prevRows[rowIndex]) {
            reusedRows[rowIndex] = prevRows[rowIndex]
          } else {
            allSharedRowsMatched = false
          }
        }
        if headersEqual && allSharedRowsMatched && rows.count == prevRows.count && rawMarkdown == prevRawMarkdown {
          merged[index] = previous[index]
          index += 1
          continue
        }
        merged[index] = .table(
          id: id,
          headers: reusedHeaders,
          rows: reusedRows,
          rawMarkdown: rawMarkdown
        )
        break
      }
      if merged[index] == previous[index] {
        merged[index] = previous[index]
        index += 1
        continue
      }
      switch (merged[index], previous[index]) {
      case let (.orderedList(id, items), .orderedList(_, prevItems)):
        merged[index] = .orderedList(
          id: id,
          items: reusingUnchangedListItems(in: items, from: prevItems)
        )
      case let (.unorderedList(id, items, nestedLevel), .unorderedList(_, prevItems, prevNestedLevel))
        where nestedLevel == prevNestedLevel:
        merged[index] = .unorderedList(
          id: id,
          items: reusingUnchangedListItems(in: items, from: prevItems),
          nestedLevel: nestedLevel
        )
      default:
        break
      }
      break
    }
    let reusedAll = index == merged.count && merged.count == previous.count
    return (merged, reusedAll)
  }

  private static func tableRowMatches(_ lhs: [RowContent], _ rhs: [RowContent]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for col in 0..<lhs.count {
      if lhs[col].isIdentical(to: rhs[col]) { continue }
      if lhs[col] != rhs[col] { return false }
    }
    return true
  }

  private static func reusingUnchangedListItems(
    in current: [MarkdownListItem],
    from previous: [MarkdownListItem]
  ) -> [MarkdownListItem] {
    var merged = current
    let sharedCount = min(merged.count, previous.count)
    var itemIndex = 0
    while itemIndex < sharedCount {
      if merged[itemIndex] == previous[itemIndex] {
        merged[itemIndex] = previous[itemIndex]
        itemIndex += 1
        continue
      }
      if merged[itemIndex].startsWithBold == previous[itemIndex].startsWithBold {
        let (reusedChildren, _) = reusingUnchangedPrefix(
          in: merged[itemIndex].children,
          from: previous[itemIndex].children
        )
        merged[itemIndex] = MarkdownListItem(
          children: reusedChildren,
          startsWithBold: merged[itemIndex].startsWithBold
        )
      }
      break
    }
    return merged
  }

}

extension RenderableDocument {
  var attributedStrings: [NSAttributedString] {
    return renderables.flatMap { $0.extractAttributedStrings() }
  }

  /// Vendored addition (AmberAgent): trailing mutable attributed string backing
  /// the last attachment-free `ParagraphUIView` in this document, or `nil` when
  /// the document ends in a non-paragraph block (table, code block, blockquote,
  /// math block, thematic break) or an attachment-bearing paragraph.
  public var trailingAppendableAttributedContent: NSMutableAttributedString? {
    renderables.last?.trailingAppendableAttributedContent
  }
}

extension MarkdownRenderable {
  var trailingAppendableAttributedContent: NSMutableAttributedString? {
    switch self {
    case .coalescedText(_, let content):
      return content
    case .paragraph(_, let content), .heading(_, _, let content):
      let fullRange = NSRange(location: 0, length: content.length)
      return content.containsAttachments(in: fullRange) ? nil : content
    case .orderedList(_, let items), .unorderedList(_, let items, _):
      return items.last?.children.last?.trailingAppendableAttributedContent
    default:
      return nil
    }
  }

  func extractAttributedStrings() -> [NSAttributedString] {
    switch self {
    case .paragraph(_, let str):
      return [str]
    case .coalescedText(_, let str):
      return [str]
    case .orderedList(_, let items):
      return items.flatMap { $0.attributedStrings() }
    case .unorderedList(_, let items, _):
      return items.flatMap { $0.attributedStrings() }
    case .table(_, let headers, let rows, _):
      return headers.map(NSAttributedString.init) + rows.flatMap { $0.map(\.attributedString) }
    default:
      return []
    }
  }
}

extension MarkdownListItem {
  func attributedStrings() -> [NSAttributedString] {
    return self.children.flatMap { $0.extractAttributedStrings() }
  }
}
