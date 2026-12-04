//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

import Foundation
import SwiftUI
import UIKit

/// Aggregate styling and behavior configuration applied to a `MarkdownView`.
///
/// `MarkdownRenderConfig` bundles fonts, colors, citation behavior, and the
/// optional context-menu definition into a single value passed to the view.
/// Use `MarkdownRenderConfig.default` or the `with…` builders on the type for
/// incremental overrides.
public struct MarkdownRenderConfig: Hashable, Sendable {
  private final class Storage: Hashable, @unchecked Sendable {
    let shouldAnimateText: Bool
    let blockQuoteStyle: MarkdownTextStyle
    let headingStyle: MarkdownHeadingTextStyle
    let orderedListStyle: MarkdownTextStyle
    let paragraphStyle: MarkdownTextStyle
    let tableStyle: MarkdownTableTextStyle
    let inlineStyle: MarkdownInlineTextStyle
    let textContextMenu: TextContextMenu?
    let citationConfig: CitationConfig
    let blockSpacing: CGFloat
    let paragraphLineSpacing: CGFloat
    let tableCellHorizontalPadding: CGFloat
    let tableCellVerticalPadding: CGFloat
    let listItemSpacing: CGFloat
    let headingLineSpacing: CGFloat?
    let tableMaxColumnWidth: CGFloat
    let unorderedListBulletWidth: CGFloat
    let collapsesSoftBreaks: Bool
    let coalescesAdjacentTextBlocks: Bool
    let animatesAppendedTailAsUnit: Bool

    init(
      shouldAnimateText: Bool,
      blockQuoteStyle: MarkdownTextStyle,
      headingStyle: MarkdownHeadingTextStyle,
      orderedListStyle: MarkdownTextStyle,
      paragraphStyle: MarkdownTextStyle,
      tableStyle: MarkdownTableTextStyle,
      inlineStyle: MarkdownInlineTextStyle,
      textContextMenu: TextContextMenu?,
      citationConfig: CitationConfig,
      blockSpacing: CGFloat,
      paragraphLineSpacing: CGFloat,
      tableCellHorizontalPadding: CGFloat,
      tableCellVerticalPadding: CGFloat,
      listItemSpacing: CGFloat,
      headingLineSpacing: CGFloat?,
      tableMaxColumnWidth: CGFloat,
      unorderedListBulletWidth: CGFloat,
      collapsesSoftBreaks: Bool,
      coalescesAdjacentTextBlocks: Bool,
      animatesAppendedTailAsUnit: Bool
    ) {
      self.shouldAnimateText = shouldAnimateText
      self.blockQuoteStyle = blockQuoteStyle
      self.headingStyle = headingStyle
      self.orderedListStyle = orderedListStyle
      self.paragraphStyle = paragraphStyle
      self.tableStyle = tableStyle
      self.inlineStyle = inlineStyle
      self.textContextMenu = textContextMenu
      self.citationConfig = citationConfig
      self.blockSpacing = blockSpacing
      self.paragraphLineSpacing = paragraphLineSpacing
      self.tableCellHorizontalPadding = tableCellHorizontalPadding
      self.tableCellVerticalPadding = tableCellVerticalPadding
      self.listItemSpacing = listItemSpacing
      self.headingLineSpacing = headingLineSpacing
      self.tableMaxColumnWidth = tableMaxColumnWidth
      self.unorderedListBulletWidth = unorderedListBulletWidth
      self.collapsesSoftBreaks = collapsesSoftBreaks
      self.coalescesAdjacentTextBlocks = coalescesAdjacentTextBlocks
      self.animatesAppendedTailAsUnit = animatesAppendedTailAsUnit
    }

    static func == (lhs: Storage, rhs: Storage) -> Bool {
      if lhs === rhs { return true }
      return lhs.shouldAnimateText == rhs.shouldAnimateText
        && lhs.blockSpacing == rhs.blockSpacing
        && lhs.paragraphLineSpacing == rhs.paragraphLineSpacing
        && lhs.tableCellHorizontalPadding == rhs.tableCellHorizontalPadding
        && lhs.tableCellVerticalPadding == rhs.tableCellVerticalPadding
        && lhs.listItemSpacing == rhs.listItemSpacing
        && lhs.headingLineSpacing == rhs.headingLineSpacing
        && lhs.tableMaxColumnWidth == rhs.tableMaxColumnWidth
        && lhs.unorderedListBulletWidth == rhs.unorderedListBulletWidth
        && lhs.collapsesSoftBreaks == rhs.collapsesSoftBreaks
        && lhs.coalescesAdjacentTextBlocks == rhs.coalescesAdjacentTextBlocks
        && lhs.animatesAppendedTailAsUnit == rhs.animatesAppendedTailAsUnit
        && lhs.blockQuoteStyle == rhs.blockQuoteStyle
        && lhs.headingStyle == rhs.headingStyle
        && lhs.orderedListStyle == rhs.orderedListStyle
        && lhs.paragraphStyle == rhs.paragraphStyle
        && lhs.tableStyle == rhs.tableStyle
        && lhs.inlineStyle == rhs.inlineStyle
        && lhs.textContextMenu == rhs.textContextMenu
        && lhs.citationConfig == rhs.citationConfig
    }

    func hash(into hasher: inout Hasher) {
      hasher.combine(shouldAnimateText)
      hasher.combine(blockQuoteStyle)
      hasher.combine(headingStyle)
      hasher.combine(orderedListStyle)
      hasher.combine(paragraphStyle)
      hasher.combine(tableStyle)
      hasher.combine(inlineStyle)
      hasher.combine(textContextMenu)
      hasher.combine(citationConfig)
      hasher.combine(blockSpacing)
      hasher.combine(paragraphLineSpacing)
      hasher.combine(tableCellHorizontalPadding)
      hasher.combine(tableCellVerticalPadding)
      hasher.combine(listItemSpacing)
      hasher.combine(headingLineSpacing)
      hasher.combine(tableMaxColumnWidth)
      hasher.combine(unorderedListBulletWidth)
      hasher.combine(collapsesSoftBreaks)
      hasher.combine(coalescesAdjacentTextBlocks)
      hasher.combine(animatesAppendedTailAsUnit)
    }
  }

  private let storage: Storage

  public static func == (lhs: MarkdownRenderConfig, rhs: MarkdownRenderConfig) -> Bool {
    lhs.storage === rhs.storage || lhs.storage == rhs.storage
  }

  public func hash(into hasher: inout Hasher) {
    storage.hash(into: &hasher)
  }

  /// When `true`, newly appended text fades in instead of appearing instantly.
  public var shouldAnimateText: Bool { storage.shouldAnimateText }
  /// Styling applied to block-quote content.
  public var blockQuoteStyle: MarkdownTextStyle { storage.blockQuoteStyle }
  /// Per-level heading styling.
  public var headingStyle: MarkdownHeadingTextStyle { storage.headingStyle }
  /// Styling applied to ordered list items.
  public var orderedListStyle: MarkdownTextStyle { storage.orderedListStyle }
  /// Styling applied to paragraph text.
  public var paragraphStyle: MarkdownTextStyle { storage.paragraphStyle }
  /// Styling applied to tables.
  public var tableStyle: MarkdownTableTextStyle { storage.tableStyle }
  /// Styling applied to inline runs such as bold, links, and inline code.
  public var inlineStyle: MarkdownInlineTextStyle { storage.inlineStyle }
  /// Optional context-menu provider invoked on text selection. `nil` disables
  /// the custom menu and falls back to the system menu.
  public var textContextMenu: TextContextMenu? { storage.textContextMenu }
  /// Configuration that controls inline citation parsing and rendering.
  public var citationConfig: CitationConfig { storage.citationConfig }
  /// Vertical spacing between adjacent blocks (paragraphs, headings,
  /// code blocks, lists, etc.). Defaults to 30.
  public var blockSpacing: CGFloat { storage.blockSpacing }
  /// Extra line spacing applied within a paragraph's `UITextView`, on top of
  /// each glyph run's natural line height. Defaults to 5.
  public var paragraphLineSpacing: CGFloat { storage.paragraphLineSpacing }
  /// Horizontal padding applied inside each table cell (header and body). Defaults to 12.
  public var tableCellHorizontalPadding: CGFloat { storage.tableCellHorizontalPadding }
  /// Vertical padding applied inside each table cell (header and body). Defaults to 12.
  public var tableCellVerticalPadding: CGFloat { storage.tableCellVerticalPadding }
  /// Vertical spacing between items in an ordered/unordered list. Defaults to 8.
  public var listItemSpacing: CGFloat { storage.listItemSpacing }
  /// Extra line spacing applied to heading paragraphs. `nil` (default) keeps
  /// the font's natural line height.
  public var headingLineSpacing: CGFloat? { storage.headingLineSpacing }
  /// Maximum width a table column may grow to before its content wraps.
  /// Defaults to 200.
  public var tableMaxColumnWidth: CGFloat { storage.tableMaxColumnWidth }
  /// Width reserved for the bullet glyph column in unordered lists (the item
  /// content starts after this width plus the item spacing). Defaults to 22.
  public var unorderedListBulletWidth: CGFloat { storage.unorderedListBulletWidth }
  /// When `true`, soft breaks (single newlines inside a paragraph) collapse to
  /// a space per CommonMark — or to nothing between CJK characters — instead
  /// of rendering as hard line breaks. Defaults to `false` (hard line breaks).
  public var collapsesSoftBreaks: Bool { storage.collapsesSoftBreaks }
  /// Vendored addition (AmberAgent). When `true`, runs of adjacent
  /// attachment-free paragraphs are merged into a single `.coalescedText`
  /// renderable backed by one text view instead of one view per paragraph.
  /// Defaults to `false`, which keeps upstream's one-view-per-block behavior.
  /// See `RenderableDocument+Coalescing.swift`.
  public var coalescesAdjacentTextBlocks: Bool { storage.coalescesAdjacentTextBlocks }
  /// Vendored addition (AmberAgent). When `true`, streaming append fades the
  /// whole appended tail as a single unit instead of one animation per word,
  /// and animates even before the view is attached to a window (streaming
  /// publishes land during cell configuration). Both cut main-thread work and
  /// stop beats from popping in unfaded. Defaults to `false` (upstream
  /// per-word, window-gated behavior).
  public var animatesAppendedTailAsUnit: Bool { storage.animatesAppendedTailAsUnit }

  /// Font and color style for a uniformly-styled run of markdown text.
  public struct MarkdownTextStyle: Hashable, Sendable {
    /// Font set used for normal, bold, and italic variants.
    public let textFonts: TextFonts
    /// Foreground color applied to the text.
    public let textColor: UIColor

    /// Create a text style with the given fonts and foreground color.
    public init(textFonts: TextFonts, textColor: UIColor) {
      self.textFonts = textFonts
      self.textColor = textColor
    }
  }

  /// Styling applied to markdown tables, covering both header and body cells
  /// plus chrome such as borders and the "view full table" action button.
  public struct MarkdownTableTextStyle: Hashable, Sendable {
    /// Font set used in both header and body cells.
    public let textFonts: TextFonts
    /// Foreground color applied to header cell text.
    public let headerTextColor: UIColor
    /// Foreground color applied to body cell text.
    public let regularTextColor: UIColor
    /// Background color of the header row.
    public let headerBackgroundColor: UIColor
    /// Color used for table borders and dividers.
    public let borderColor: UIColor
    /// Tint color of the action button shown in the table footer.
    public let actionButtonColor: UIColor

    /// Create a table style with the supplied fonts and color palette.
    public init(textFonts: TextFonts, headerTextColor: UIColor, regularTextColor: UIColor, headerBackgroundColor: UIColor, borderColor: UIColor, actionButtonColor: UIColor) {
      self.textFonts = textFonts
      self.headerTextColor = headerTextColor
      self.regularTextColor = regularTextColor
      self.headerBackgroundColor = headerBackgroundColor
      self.borderColor = borderColor
      self.actionButtonColor = actionButtonColor
    }
  }

  /// Per-level fonts and shared foreground color for markdown headings.
  public struct MarkdownHeadingTextStyle: Hashable, Sendable {
    /// Font set for level-1 headings.
    public let h1Font: TextFonts
    /// Font set for level-2 headings.
    public let h2Font: TextFonts
    /// Font set for level-3 headings.
    public let h3Font: TextFonts
    /// Font set for level-4 headings.
    public let h4Font: TextFonts
    /// Font set for level-5 headings.
    public let h5Font: TextFonts
    /// Font set for level-6 headings.
    public let h6Font: TextFonts
    /// Foreground color shared by every heading level.
    public let textColor: UIColor

    /// Create a heading style with explicit fonts per level and a shared color.
    public init(h1Font: TextFonts, h2Font: TextFonts, h3Font: TextFonts, h4Font: TextFonts, h5Font: TextFonts, h6Font: TextFonts, textColor: UIColor) {
      self.h1Font = h1Font
      self.h2Font = h2Font
      self.h3Font = h3Font
      self.h4Font = h4Font
      self.h5Font = h5Font
      self.h6Font = h6Font
      self.textColor = textColor
    }
  }

  /// Styling for inline runs: bold emphasis, links, and inline code spans.
  public struct MarkdownInlineTextStyle: Hashable, Sendable {
    /// Foreground color applied to bold-emphasis runs.
    public let boldTextColor: UIColor
    /// Font used for link runs.
    public let linkTextFont: UIFont
    /// Foreground color applied to link runs.
    public let linkTextColor: UIColor
    /// Font used for inline code spans.
    public let codeTextFont: UIFont
    /// Foreground color applied to inline code spans.
    public let codeTextColor: UIColor
    /// Background fill behind inline code spans.
    public let codeBackgroundColor: UIColor
    /// Underline color drawn beneath inline code spans.
    public let codeUnderlineColor: UIColor

    /// Create an inline text style with the supplied fonts and color palette.
    public init(boldTextColor: UIColor, linkTextFont: UIFont, linkTextColor: UIColor, codeTextFont: UIFont, codeTextColor: UIColor, codeBackgroundColor: UIColor, codeUnderlineColor: UIColor) {
      self.boldTextColor = boldTextColor
      self.linkTextFont = linkTextFont
      self.linkTextColor = linkTextColor
      self.codeTextFont = codeTextFont
      self.codeTextColor = codeTextColor
      self.codeBackgroundColor = codeBackgroundColor
      self.codeUnderlineColor = codeUnderlineColor
    }
  }

  /// Controls whether inline citations are parsed and how they are rendered.
  public struct CitationConfig: Hashable, Sendable {
    /// When `false`, citation markers are left as plain text.
    public let isEnabled: Bool
    /// Encoder/decoder used to embed citation payloads into the markdown.
    public let coder: CitationCoder
    /// Font applied to the rendered citation chip.
    public let font: UIFont
    /// Foreground color of the citation chip text.
    public let textColor: UIColor
    /// Background fill of the citation chip.
    public let backgroundColor: UIColor

    /// Create a citation configuration.
    /// - Parameters:
    ///   - isEnabled: See `isEnabled`. Defaults to `true`.
    ///   - coder: See `coder`. Defaults to `CitationCoder.default`.
    ///   - font: See `font`.
    ///   - textColor: See `textColor`.
    ///   - backgroundColor: See `backgroundColor`.
    public init(
      isEnabled: Bool = true,
      coder: CitationCoder = .default,
      font: UIFont,
      textColor: UIColor,
      backgroundColor: UIColor
    ) {
      self.isEnabled = isEnabled
      self.coder = coder
      self.font = font
      self.textColor = textColor
      self.backgroundColor = backgroundColor
    }

    /// Default citation styling derived from the bundled `Typography` and `Color.Theme` palette.
    public static let `default` = CitationConfig(
      font: Typography.tripleExtraSmallCustom450.uiFont,
      textColor: UIColor(Color.Theme.Foreground.Primary.Primary750),
      backgroundColor: UIColor(Color.Theme.Overlay.Black.Black5)
    )
  }

  /// Default inter-block spacing.
  public static let defaultBlockSpacing: CGFloat = 30

  /// Default paragraph line spacing.
  public static let defaultParagraphLineSpacing: CGFloat = 5

  /// Default table cell horizontal padding.
  public static let defaultTableCellHorizontalPadding: CGFloat = 12

  /// Default table cell vertical padding.
  public static let defaultTableCellVerticalPadding: CGFloat = 12

  /// Default list item spacing.
  public static let defaultListItemSpacing: CGFloat = 8

  /// Default maximum table column width.
  public static let defaultTableMaxColumnWidth: CGFloat = 200

  /// Default unordered-list bullet column width.
  public static let defaultUnorderedListBulletWidth: CGFloat = 22

  /// Default styling for `blockQuoteStyle`.
  public static let defaultBlockQuoteStyle = MarkdownTextStyle(
    textFonts: Typography.baseTextFonts,
    textColor: UIColor(Color.Theme.Foreground.Primary.Primary750)
  )

  /// Default styling for `headingStyle`.
  public static let defaultHeadingStyle = MarkdownHeadingTextStyle(
    h1Font: Typography.extraLargeTextFonts,
    h2Font: Typography.largeTextFonts,
    h3Font: Typography.mediumTextFonts,
    h4Font: Typography.mediumTextFonts,
    h5Font: Typography.mediumTextFonts,
    h6Font: Typography.mediumTextFonts,
    textColor: UIColor(Color.Theme.Foreground.Primary.Primary750)
  )

  /// Default styling for `orderedListStyle`.
  public static let defaultOrderedListStyle = MarkdownTextStyle(
    textFonts: Typography.baseTextFonts,
    textColor: UIColor(Color.Theme.Foreground.Primary.Primary450)
  )

  /// Default styling for `paragraphStyle`.
  public static let defaultParagraphStyle = MarkdownTextStyle(
    textFonts: Typography.baseTextFonts,
    textColor: UIColor(Color.Theme.Foreground.Primary.Primary750)
  )

  /// Default styling for `tableStyle`.
  public static let defaultTableStyle = MarkdownTableTextStyle(
    textFonts: Typography.smallTextFonts,
    headerTextColor: UIColor(Color.Theme.Foreground.Primary.Primary750),
    regularTextColor: UIColor(Color.Theme.Foreground.Primary.Primary800),
    headerBackgroundColor: UIColor(Color.Theme.Component.Table.Background.Header),
    borderColor: UIColor(Color.Theme.Stroke.Default.Default250),
    actionButtonColor: UIColor(Color.Theme.Component.Button.Foreground.Rest)
  )

  /// Default styling for `inlineStyle`.
  public static let defaultInlineStyle = MarkdownInlineTextStyle(
    boldTextColor: UIColor(Color.Theme.Foreground.Primary.Primary750),
    linkTextFont: Typography.baseTextFonts.normal,
    linkTextColor: UIColor(Color.Theme.Accent.Accent600),
    codeTextFont: Typography.codeTextFonts.normal,
    codeTextColor: UIColor(Color.Theme.Foreground.Primary.Primary750),
    codeBackgroundColor: UIColor(Color.Theme.Component.Table.Background.Header),
    codeUnderlineColor: UIColor(Color.Theme.Component.CodeBlock.Foreground.Header)
  )

  /// Create a render config. Every parameter has a sensible default that
  /// matches the bundled `Typography`/`Color.Theme` palette, so callers can
  /// override only the fields they care about.
  public init(
    shouldAnimateText: Bool = false,
    blockQuoteStyle: MarkdownTextStyle = MarkdownRenderConfig.defaultBlockQuoteStyle,
    headingStyle: MarkdownHeadingTextStyle = MarkdownRenderConfig.defaultHeadingStyle,
    orderedListStyle: MarkdownTextStyle = MarkdownRenderConfig.defaultOrderedListStyle,
    paragraphStyle: MarkdownTextStyle = MarkdownRenderConfig.defaultParagraphStyle,
    tableStyle: MarkdownTableTextStyle = MarkdownRenderConfig.defaultTableStyle,
    inlineStyle: MarkdownInlineTextStyle = MarkdownRenderConfig.defaultInlineStyle,
    textContextMenu: TextContextMenu? = nil,
    citationConfig: CitationConfig = .default,
    blockSpacing: CGFloat = MarkdownRenderConfig.defaultBlockSpacing,
    paragraphLineSpacing: CGFloat = MarkdownRenderConfig.defaultParagraphLineSpacing,
    tableCellHorizontalPadding: CGFloat = MarkdownRenderConfig.defaultTableCellHorizontalPadding,
    tableCellVerticalPadding: CGFloat = MarkdownRenderConfig.defaultTableCellVerticalPadding,
    listItemSpacing: CGFloat = MarkdownRenderConfig.defaultListItemSpacing,
    headingLineSpacing: CGFloat? = nil,
    tableMaxColumnWidth: CGFloat = MarkdownRenderConfig.defaultTableMaxColumnWidth,
    unorderedListBulletWidth: CGFloat = MarkdownRenderConfig.defaultUnorderedListBulletWidth,
    collapsesSoftBreaks: Bool = false,
    coalescesAdjacentTextBlocks: Bool = false,
    animatesAppendedTailAsUnit: Bool = false
  ) {
    self.storage = Storage(
      shouldAnimateText: shouldAnimateText,
      blockQuoteStyle: blockQuoteStyle,
      headingStyle: headingStyle,
      orderedListStyle: orderedListStyle,
      paragraphStyle: paragraphStyle,
      tableStyle: tableStyle,
      inlineStyle: inlineStyle,
      textContextMenu: textContextMenu,
      citationConfig: citationConfig,
      blockSpacing: blockSpacing,
      paragraphLineSpacing: paragraphLineSpacing,
      tableCellHorizontalPadding: tableCellHorizontalPadding,
      tableCellVerticalPadding: tableCellVerticalPadding,
      listItemSpacing: listItemSpacing,
      headingLineSpacing: headingLineSpacing,
      tableMaxColumnWidth: tableMaxColumnWidth,
      unorderedListBulletWidth: unorderedListBulletWidth,
      collapsesSoftBreaks: collapsesSoftBreaks,
      coalescesAdjacentTextBlocks: coalescesAdjacentTextBlocks,
      animatesAppendedTailAsUnit: animatesAppendedTailAsUnit
    )
  }

  /// The default render config, equivalent to calling `init()` with no
  /// arguments.
  public static let `default` = MarkdownRenderConfig(shouldAnimateText: false)
}
