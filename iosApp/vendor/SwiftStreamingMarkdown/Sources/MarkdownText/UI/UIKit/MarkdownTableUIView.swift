//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// High-performance UIKit-backed Markdown table renderer that replaces SwiftUI's
/// `TableLayout` + `R×C` cell view tree + `2×R×C` `EdgeBorder` shapes + per-cell
/// `TableTextEntranceOverlay` representables with:
/// - A single persistent horizontal `UIScrollView`
/// - Incrementally appended / reused `MarkdownTableRowView` instances
/// - A single `CAShapeLayer` for all internal grid dividers + outer 1pt border
/// - Row-level `CAGradientLayer` sweep entrance animations (zero SwiftUI state flips)
/// - O(Δ) incremental column-width and row-height measurement caching
@MainActor
final class MarkdownTableUIView: UIView, UIGestureRecognizerDelegate {
  struct Snapshot {
    let headings: [AttributedString]
    let rows: [[RowContent]]
    let columnMaxWidths: [Int: CGFloat]
    let config: MarkdownRenderConfig
    let dynamicTypeSize: DynamicTypeSize
    let shouldAnimate: Bool
    let usesLayerBackedAnimation: Bool
    let controller: MarkdownController?
    let onOpenURL: (URL) -> Void
    let onToggleExpand: (() -> Void)?
  }

  let scrollView: UIScrollView = {
    let view = UIScrollView()
    view.showsHorizontalScrollIndicator = false
    view.showsVerticalScrollIndicator = false
    view.alwaysBounceHorizontal = false
    view.alwaysBounceVertical = false
    view.bounces = true
    view.contentInsetAdjustmentBehavior = .never
    view.backgroundColor = .clear
    return view
  }()

  private let gridContainerView: UIView = {
    let view = UIView()
    view.backgroundColor = .clear
    view.clipsToBounds = true
    view.layer.cornerRadius = 12
    view.layer.cornerCurve = .continuous
    return view
  }()

  private let headerBackgroundView: UIView = {
    let view = UIView()
    view.isUserInteractionEnabled = false
    return view
  }()

  private let gridLinesLayer: CAShapeLayer = {
    let layer = CAShapeLayer()
    layer.fillColor = nil
    layer.lineWidth = 1
    layer.actions = [
      "path": NSNull(),
      "bounds": NSNull(),
      "position": NSNull(),
      "strokeColor": NSNull()
    ]
    return layer
  }()

  private let outerBorderLayer: CAShapeLayer = {
    let layer = CAShapeLayer()
    layer.fillColor = nil
    layer.lineWidth = 1
    layer.actions = [
      "path": NSNull(),
      "bounds": NSNull(),
      "position": NSNull(),
      "strokeColor": NSNull()
    ]
    return layer
  }()

  private var headerRowView: MarkdownTableRowView?
  private var bodyRowViews: [MarkdownTableRowView] = []

  // Cached model & style inputs for O(1) incremental diffing.
  private var cachedHeadings: [AttributedString] = []
  private var cachedHeaderPayloads: [NSAttributedString] = []
  private var cachedHeaderHasLinks: [Bool] = []
  private var cachedRows: [[RowContent]] = []
  private var cachedColumnCount: Int = 0
  private var cachedAvailableWidth: CGFloat = 0
  private var cachedColumnMaxWidthOverrides: [Int: CGFloat] = [:]
  private var cachedActualColumnMaxWidths: [CGFloat] = []
  private var cachedHorizontalPadding: CGFloat = 0
  private var cachedVerticalPadding: CGFloat = 0
  private var cachedDynamicTypeSize: DynamicTypeSize = .large
  private var cachedTableStyle: MarkdownRenderConfig.MarkdownTableTextStyle?
  private var cachedShouldAnimateConfig: Bool = false
  private var cachedA11yTotalRowCount: Int = 0
  private var cachedTextContextMenu: TextContextMenu?
  private weak var cachedController: MarkdownController?

  // Incremental measurement caches (index 0 = header row, 1...R = body rows).
  private var rowCellUnconstrainedWidths: [[CGFloat]] = []
  private var columnWidths: [CGFloat] = []
  private var rowCellHeightCache: [[(width: CGFloat, height: CGFloat)]] = []
  private var rowHeights: [CGFloat] = []
  private(set) var measuredContentSize: CGSize = .zero

  // Entrance animation tracking: rows with index < highWaterAnimatedRowCount
  // have already been presented and must never re-animate on future appends.
  private var hasPresentedInitialHeader = false
  private var highWaterPresentedBodyRows = 0

  private var onOpenURL: (URL) -> Void = { _ in }
  private var onToggleExpand: (() -> Void)?
  private var tapRecognizer: UITapGestureRecognizer?
  private var hasPositionedRowsUpTo: Int = 0
  private var lastLaidOutTotalSize: CGSize = .zero
  private var gridGeometryDirty = true

  private static let defaultRowHeight: CGFloat = 44

  override init(frame: CGRect) {
    super.init(frame: frame)
    setupHierarchy()
  }

  required init?(coder: NSCoder) {
    super.init(coder: coder)
    setupHierarchy()
  }

  private func setupHierarchy() {
    backgroundColor = .clear
    addSubview(scrollView)
    scrollView.addSubview(gridContainerView)
    gridContainerView.addSubview(headerBackgroundView)
    gridContainerView.layer.addSublayer(gridLinesLayer)
    gridContainerView.layer.addSublayer(outerBorderLayer)

    let tap = UITapGestureRecognizer(target: self, action: #selector(handleGridTap(_:)))
    tap.delegate = self
    tap.cancelsTouchesInView = false
    gridContainerView.addGestureRecognizer(tap)
    tapRecognizer = tap
  }

  func recycleResources() {
    headerRowView?.recycleAttachmentViews()
    for rowView in bodyRowViews {
      rowView.recycleAttachmentViews()
    }
  }

  override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
    super.traitCollectionDidChange(previousTraitCollection)
    if traitCollection.userInterfaceStyle != previousTraitCollection?.userInterfaceStyle {
      InlineCitationAttachment.updateInterfaceStyle(traitCollection.userInterfaceStyle)
      updateBorderColors()
    }
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window != nil {
      updateBorderColors()
      headerRowView?.startPendingEntranceIfNeeded()
      for rowView in bodyRowViews {
        rowView.startPendingEntranceIfNeeded()
      }
    }
  }

  override var intrinsicContentSize: CGSize {
    let width = cachedAvailableWidth > 0 ? cachedAvailableWidth : measuredContentSize.width
    return CGSize(width: width, height: measuredContentSize.height)
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    if scrollView.frame != bounds {
      scrollView.frame = bounds
    }
    applyGridGeometryIfNeeded()
  }

  /// Synchronizes model, measurements, and row views incrementally.
  /// Returns the updated content size (totalWidth × totalHeight).
  @discardableResult
  func apply(
    snapshot: Snapshot,
    availableWidth: CGFloat,
    suppressIntrinsicInvalidation: Bool
  ) -> CGSize {
    onOpenURL = snapshot.onOpenURL
    onToggleExpand = snapshot.onToggleExpand
    cachedController = snapshot.controller
    cachedTextContextMenu = snapshot.config.textContextMenu

    let colCount = snapshot.headings.count
    guard colCount > 0 else {
      resetToEmpty()
      if !suppressIntrinsicInvalidation {
        invalidateIntrinsicContentSize()
      }
      return .zero
    }

    let normalizedAvailableWidth = (availableWidth.isFinite && availableWidth > 0)
      ? (availableWidth * 2).rounded() / 2
      : 0
    let horizontalPadding = snapshot.config.tableCellHorizontalPadding
    let verticalPadding = snapshot.config.tableCellVerticalPadding
    let tableStyle = snapshot.config.tableStyle
    let actualMaxWidths = Self.computeActualColumnMaxWidths(
      columnCount: colCount,
      availableWidth: normalizedAvailableWidth,
      overrides: snapshot.columnMaxWidths,
      defaultMaxWidth: snapshot.config.tableMaxColumnWidth
    )
    let a11yTotalRowCount = snapshot.config.shouldAnimateText ? 0 : (snapshot.rows.count + 1)

    let styleChanged = cachedTableStyle != tableStyle
      || cachedHorizontalPadding != horizontalPadding
      || cachedVerticalPadding != verticalPadding
      || cachedDynamicTypeSize != snapshot.dynamicTypeSize
      || cachedColumnCount != colCount
    let maxWidthsChanged = cachedActualColumnMaxWidths != actualMaxWidths

    // Fast path: nothing changed at all. Check from the trailing row backwards
    // because streaming mutations almost always touch the last row first.
    if !styleChanged,
       !maxWidthsChanged,
       cachedA11yTotalRowCount == a11yTotalRowCount,
       cachedRows.count == snapshot.rows.count,
       cachedHeadings == snapshot.headings,
       Self.rowsMatchIdenticalOrEqualReverse(cachedRows, snapshot.rows) {
      #if DEBUG
      MarkdownTablePerfProbe.recordFastExit()
      #endif
      updateInteractiveHandlersOnly(snapshot: snapshot)
      if cachedAvailableWidth != normalizedAvailableWidth {
        cachedAvailableWidth = normalizedAvailableWidth
      }
      return measuredContentSize
    }

    let previousSize = measuredContentSize
    let previousColumnWidths = columnWidths
    let previousRowCount = rowHeights.count // includes header (index 0)
    #if DEBUG
    MarkdownTablePerfProbe.recordFullApply()
    #endif

    // Determine whether header changed.
    let headerChanged = styleChanged || cachedHeadings != snapshot.headings
    if headerChanged {
      cachedHeadings = snapshot.headings
      let headerFont = tableStyle.textFonts.bold ?? tableStyle.textFonts.normal
      cachedHeaderPayloads = snapshot.headings.map { heading in
        Self.themedNSAttributedString(
          from: NSAttributedString(heading),
          defaultForegroundColor: tableStyle.headerTextColor,
          defaultFont: headerFont
        )
      }
      cachedHeaderHasLinks = cachedHeaderPayloads.map(Self.containsLinkAttribute)
    }

    // Determine unchanged body-row prefix length using O(1) pointer-identity fast path.
    let preservedBodyRows: Int
    if styleChanged || headerChanged {
      preservedBodyRows = 0
    } else {
      let shared = min(cachedRows.count, snapshot.rows.count)
      var match = 0
      while match < shared {
        if Self.rowEqualsFast(cachedRows[match], snapshot.rows[match]) {
          match += 1
        } else {
          break
        }
      }
      preservedBodyRows = match
    }

    let totalRows = 1 + snapshot.rows.count // 1 header + R body rows
    let preservedTotalRows = (styleChanged || headerChanged) ? 0 : (1 + preservedBodyRows)

    // Ensure row views exist for header and body rows BEFORE measuring attachment cells.
    syncHeaderRowViewIfNeeded(
      headerChanged: headerChanged,
      colCount: colCount,
      tableStyle: tableStyle,
      horizontalPadding: horizontalPadding,
      verticalPadding: verticalPadding,
      a11yTotalRowCount: a11yTotalRowCount,
      shouldAnimate: snapshot.shouldAnimate && snapshot.usesLayerBackedAnimation
    )

    syncBodyRowViews(
      rows: snapshot.rows,
      preservedBodyRows: preservedBodyRows,
      colCount: colCount,
      tableStyle: tableStyle,
      horizontalPadding: horizontalPadding,
      verticalPadding: verticalPadding,
      a11yTotalRowCount: a11yTotalRowCount,
      shouldAnimate: snapshot.shouldAnimate && snapshot.usesLayerBackedAnimation,
      snapshot: snapshot
    )

    // 1. Incrementally update unconstrained widths for new/changed rows only.
    if preservedTotalRows == 0 {
      rowCellUnconstrainedWidths.removeAll(keepingCapacity: true)
      rowCellUnconstrainedWidths.reserveCapacity(totalRows)
    } else if rowCellUnconstrainedWidths.count > preservedTotalRows {
      rowCellUnconstrainedWidths.removeSubrange(preservedTotalRows..<rowCellUnconstrainedWidths.count)
    } else {
      rowCellUnconstrainedWidths.reserveCapacity(totalRows)
    }

    let defaultBodyFont = tableStyle.textFonts.normal
    let defaultHeaderFont = tableStyle.textFonts.bold ?? defaultBodyFont

    for rowIndex in preservedTotalRows..<totalRows {
      var widths = [CGFloat]()
      widths.reserveCapacity(colCount)
      if rowIndex == 0 {
        for col in 0..<colCount {
          let w = Self.measureUnconstrainedTextWidth(
            cachedHeaderPayloads[col],
            horizontalPadding: horizontalPadding
          )
          widths.append(w)
        }
      } else {
        let bodyIdx = rowIndex - 1
        let rowCells = snapshot.rows[bodyIdx]
        let rowView = bodyRowViews[bodyIdx]
        for col in 0..<colCount {
          let cell = col < rowCells.count ? rowCells[col] : .empty
          let w: CGFloat
          if cell.containsAttachment {
            w = rowView.measureAttachmentUnconstrainedWidth(
              at: col,
              maxWidth: actualMaxWidths[col],
              horizontalPadding: horizontalPadding
            )
          } else {
            let themed = cell.themedAttributedString(
              defaultForegroundColor: tableStyle.regularTextColor,
              defaultFont: defaultBodyFont
            )
            w = Self.measureUnconstrainedTextWidth(
              themed,
              horizontalPadding: horizontalPadding
            )
          }
          widths.append(w)
        }
      }
      rowCellUnconstrainedWidths.append(widths)
    }

    // 2. Compute column widths (O(totalRows × colCount) pure float max — < 5µs for 100 rows).
    var newColumnWidths = Array(repeating: CGFloat(0), count: colCount)
    for rowIndex in 0..<totalRows {
      let rowWidths = rowCellUnconstrainedWidths[rowIndex]
      for col in 0..<colCount {
        let candidate = rowWidths[col]
        if candidate > newColumnWidths[col] {
          newColumnWidths[col] = candidate
        }
      }
    }
    for col in 0..<colCount {
      newColumnWidths[col] = min(newColumnWidths[col], actualMaxWidths[col])
    }

    // 3. Incrementally compute row heights.
    // Even if a single column widens, cells in unchanged columns hit rowCellHeightCache!
    let columnsChanged = styleChanged || previousColumnWidths != newColumnWidths
    if styleChanged {
      rowCellHeightCache.removeAll(keepingCapacity: true)
      rowHeights.removeAll(keepingCapacity: true)
    } else {
      if rowCellHeightCache.count > totalRows {
        rowCellHeightCache.removeSubrange(totalRows..<rowCellHeightCache.count)
      }
      if rowHeights.count > totalRows {
        rowHeights.removeSubrange(totalRows..<rowHeights.count)
      }
    }

    // Truncate modified tail rows from per-cell height cache so changed cells remeasure.
    if preservedTotalRows < rowCellHeightCache.count {
      rowCellHeightCache.removeSubrange(preservedTotalRows..<rowCellHeightCache.count)
    }

    let heightStartRow = columnsChanged ? 0 : min(preservedTotalRows, rowHeights.count)
    if heightStartRow < rowHeights.count {
      rowHeights.removeSubrange(heightStartRow..<rowHeights.count)
    }
    rowHeights.reserveCapacity(totalRows)
    rowCellHeightCache.reserveCapacity(totalRows)

    for rowIndex in heightStartRow..<totalRows {
      let hasExistingCellCache = rowIndex < rowCellHeightCache.count && rowCellHeightCache[rowIndex].count == colCount
      var cellCache = hasExistingCellCache
        ? rowCellHeightCache[rowIndex]
        : Array(repeating: (width: CGFloat(-1), height: CGFloat(0)), count: colCount)

      var maxRowHeight: CGFloat = 0
      if rowIndex == 0 {
        for col in 0..<colCount {
          let targetColWidth = newColumnWidths[col]
          let h: CGFloat
          if cellCache[col].width == targetColWidth {
            h = cellCache[col].height
          } else {
            h = headerRowView?.measureLabelHeight(
              at: col,
              columnWidth: targetColWidth,
              horizontalPadding: horizontalPadding,
              verticalPadding: verticalPadding,
              fallbackFont: defaultHeaderFont
            ) ?? Self.defaultRowHeight
            cellCache[col] = (targetColWidth, h)
          }
          if h > maxRowHeight { maxRowHeight = h }
        }
      } else {
        let bodyIdx = rowIndex - 1
        let rowCells = snapshot.rows[bodyIdx]
        let rowView = bodyRowViews[bodyIdx]
        for col in 0..<colCount {
          let targetColWidth = newColumnWidths[col]
          let h: CGFloat
          if cellCache[col].width == targetColWidth {
            h = cellCache[col].height
          } else {
            let cell = col < rowCells.count ? rowCells[col] : .empty
            if cell.containsAttachment {
              h = rowView.measureAttachmentHeight(
                at: col,
                columnWidth: targetColWidth,
                horizontalPadding: horizontalPadding,
                verticalPadding: verticalPadding
              )
            } else {
              h = rowView.measureLabelHeight(
                at: col,
                columnWidth: targetColWidth,
                horizontalPadding: horizontalPadding,
                verticalPadding: verticalPadding,
                fallbackFont: defaultBodyFont
              )
            }
            cellCache[col] = (targetColWidth, h)
          }
          if h > maxRowHeight { maxRowHeight = h }
        }
      }

      if !maxRowHeight.isFinite || maxRowHeight <= 0 {
        maxRowHeight = Self.defaultRowHeight
      }
      if rowIndex < rowCellHeightCache.count {
        rowCellHeightCache[rowIndex] = cellCache
      } else {
        rowCellHeightCache.append(cellCache)
      }
      rowHeights.append(maxRowHeight)
    }

    // Update cached state.
    cachedRows = snapshot.rows
    cachedColumnCount = colCount
    cachedAvailableWidth = normalizedAvailableWidth
    cachedColumnMaxWidthOverrides = snapshot.columnMaxWidths
    cachedActualColumnMaxWidths = actualMaxWidths
    cachedHorizontalPadding = horizontalPadding
    cachedVerticalPadding = verticalPadding
    cachedDynamicTypeSize = snapshot.dynamicTypeSize
    cachedTableStyle = tableStyle
    cachedShouldAnimateConfig = snapshot.config.shouldAnimateText
    cachedA11yTotalRowCount = a11yTotalRowCount
    columnWidths = newColumnWidths

    let totalWidth = newColumnWidths.reduce(0, +)
    let totalHeight = rowHeights.reduce(0, +)
    measuredContentSize = CGSize(width: totalWidth, height: totalHeight)

    headerBackgroundView.backgroundColor = tableStyle.headerBackgroundColor
    updateBorderColors()

    // Track which row index needs frame repositioning:
    // If columns didn't change and only tail rows were added/changed, rows 0..<preservedTotalRows
    // already have exact frames and are skipped in O(1)!
    if columnsChanged || styleChanged || previousRowCount > totalRows {
      hasPositionedRowsUpTo = 0
    } else {
      hasPositionedRowsUpTo = min(hasPositionedRowsUpTo, preservedTotalRows)
    }
    gridGeometryDirty = true
    applyGridGeometryIfNeeded()

    if !suppressIntrinsicInvalidation,
       abs(previousSize.width - measuredContentSize.width) > 0.25
        || abs(previousSize.height - measuredContentSize.height) > 0.25 {
      invalidateIntrinsicContentSize()
    }

    return measuredContentSize
  }

  private func updateInteractiveHandlersOnly(snapshot: Snapshot) {
    for rowView in bodyRowViews {
      rowView.updateAttachmentControllers(
        onOpenURL: snapshot.onOpenURL,
        contextMenu: snapshot.config.textContextMenu,
        controller: snapshot.controller
      )
    }
  }

  private func resetToEmpty() {
    headerRowView?.recycleAttachmentViews()
    headerRowView?.removeFromSuperview()
    headerRowView = nil
    for rowView in bodyRowViews {
      rowView.recycleAttachmentViews()
      rowView.removeFromSuperview()
    }
    bodyRowViews.removeAll(keepingCapacity: true)
    cachedHeadings = []
    cachedHeaderPayloads = []
    cachedHeaderHasLinks = []
    cachedRows = []
    cachedColumnCount = 0
    rowCellUnconstrainedWidths.removeAll(keepingCapacity: true)
    columnWidths.removeAll(keepingCapacity: true)
    rowCellHeightCache.removeAll(keepingCapacity: true)
    rowHeights.removeAll(keepingCapacity: true)
    measuredContentSize = .zero
    hasPresentedInitialHeader = false
    highWaterPresentedBodyRows = 0
    hasPositionedRowsUpTo = 0
    lastLaidOutTotalSize = .zero
    gridLinesLayer.path = nil
    outerBorderLayer.path = nil
    scrollView.contentSize = .zero
    gridContainerView.frame = .zero
  }

  private func syncHeaderRowViewIfNeeded(
    headerChanged: Bool,
    colCount: Int,
    tableStyle: MarkdownRenderConfig.MarkdownTableTextStyle,
    horizontalPadding: CGFloat,
    verticalPadding: CGFloat,
    a11yTotalRowCount: Int,
    shouldAnimate: Bool
  ) {
    let rowView: MarkdownTableRowView
    let isNewlyCreated: Bool
    if let existing = headerRowView {
      rowView = existing
      isNewlyCreated = false
    } else {
      rowView = MarkdownTableRowView(isHeader: true)
      headerRowView = rowView
      gridContainerView.insertSubview(rowView, aboveSubview: headerBackgroundView)
      isNewlyCreated = true
    }

    if isNewlyCreated || headerChanged || cachedA11yTotalRowCount != a11yTotalRowCount {
      rowView.configureHeader(
        attributedStrings: cachedHeaderPayloads,
        hasLinks: cachedHeaderHasLinks,
        horizontalPadding: horizontalPadding,
        verticalPadding: verticalPadding,
        a11yTotalRowCount: a11yTotalRowCount
      )
    }

    if !hasPresentedInitialHeader {
      hasPresentedInitialHeader = true
      if shouldAnimate {
        rowView.scheduleSweepEntrance()
      }
    }
  }

  private func syncBodyRowViews(
    rows: [[RowContent]],
    preservedBodyRows: Int,
    colCount: Int,
    tableStyle: MarkdownRenderConfig.MarkdownTableTextStyle,
    horizontalPadding: CGFloat,
    verticalPadding: CGFloat,
    a11yTotalRowCount: Int,
    shouldAnimate: Bool,
    snapshot: Snapshot
  ) {
    let desiredCount = rows.count
    // Remove excess row views if table shrank.
    if bodyRowViews.count > desiredCount {
      for idx in desiredCount..<bodyRowViews.count {
        bodyRowViews[idx].recycleAttachmentViews()
        bodyRowViews[idx].removeFromSuperview()
      }
      bodyRowViews.removeSubrange(desiredCount..<bodyRowViews.count)
      highWaterPresentedBodyRows = min(highWaterPresentedBodyRows, desiredCount)
    }

    let a11yChanged = cachedA11yTotalRowCount != a11yTotalRowCount
    if a11yChanged && preservedBodyRows > 0 {
      for idx in 0..<min(preservedBodyRows, bodyRowViews.count) {
        bodyRowViews[idx].updateAccessibilityPositions(
          rowIndex: idx + 2,
          a11yTotalRowCount: a11yTotalRowCount,
          colCount: colCount
        )
      }
    }

    let defaultBodyFont = tableStyle.textFonts.normal
    for idx in preservedBodyRows..<desiredCount {
      let rowView: MarkdownTableRowView
      if idx < bodyRowViews.count {
        rowView = bodyRowViews[idx]
      } else {
        rowView = MarkdownTableRowView(isHeader: false)
        bodyRowViews.append(rowView)
        gridContainerView.addSubview(rowView)
      }

      rowView.configureBody(
        cells: rows[idx],
        rowIndex: idx,
        colCount: colCount,
        regularTextColor: tableStyle.regularTextColor,
        defaultFont: defaultBodyFont,
        horizontalPadding: horizontalPadding,
        verticalPadding: verticalPadding,
        a11yTotalRowCount: a11yTotalRowCount,
        onOpenURL: snapshot.onOpenURL,
        contextMenu: snapshot.config.textContextMenu,
        controller: snapshot.controller
      )

      if idx >= highWaterPresentedBodyRows {
        if shouldAnimate {
          rowView.scheduleSweepEntrance()
        }
      }
    }
    highWaterPresentedBodyRows = max(highWaterPresentedBodyRows, desiredCount)

    // Keep grid lines & outer border layers above all row subviews.
    gridContainerView.layer.addSublayer(gridLinesLayer)
    gridContainerView.layer.addSublayer(outerBorderLayer)
  }

  private func applyGridGeometryIfNeeded() {
    guard gridGeometryDirty else { return }
    gridGeometryDirty = false

    let totalWidth = measuredContentSize.width
    let totalHeight = measuredContentSize.height
    guard totalWidth > 0, totalHeight > 0, !rowHeights.isEmpty else {
      scrollView.contentSize = .zero
      gridContainerView.frame = .zero
      gridLinesLayer.path = nil
      outerBorderLayer.path = nil
      return
    }

    let targetContentSize = CGSize(width: totalWidth, height: totalHeight)
    if scrollView.contentSize != targetContentSize {
      scrollView.contentSize = targetContentSize
    }
    let gridFrame = CGRect(origin: .zero, size: targetContentSize)
    if gridContainerView.frame != gridFrame {
      gridContainerView.frame = gridFrame
    }

    let headerHeight = rowHeights[0]
    let headerBgFrame = CGRect(x: 0, y: 0, width: totalWidth, height: headerHeight)
    if headerBackgroundView.frame != headerBgFrame {
      headerBackgroundView.frame = headerBgFrame
    }

    // Compute starting Y for incremental row positioning.
    let startRow = min(hasPositionedRowsUpTo, rowHeights.count)
    var y: CGFloat = 0
    if startRow > 0 {
      for r in 0..<startRow {
        y += rowHeights[r]
      }
    }

    for rowIndex in startRow..<rowHeights.count {
      let rowHeight = rowHeights[rowIndex]
      let rowFrame = CGRect(x: 0, y: y, width: totalWidth, height: rowHeight)
      if rowIndex == 0 {
        if let headerRowView {
          if headerRowView.frame != rowFrame {
            headerRowView.frame = rowFrame
          }
          headerRowView.layoutCells(
            columnWidths: columnWidths,
            rowHeight: rowHeight,
            horizontalPadding: cachedHorizontalPadding,
            verticalPadding: cachedVerticalPadding
          )
          headerRowView.startPendingEntranceIfNeeded()
        }
      } else {
        let bodyIdx = rowIndex - 1
        if bodyIdx < bodyRowViews.count {
          let rowView = bodyRowViews[bodyIdx]
          if rowView.frame != rowFrame {
            rowView.frame = rowFrame
          }
          rowView.layoutCells(
            columnWidths: columnWidths,
            rowHeight: rowHeight,
            horizontalPadding: cachedHorizontalPadding,
            verticalPadding: cachedVerticalPadding
          )
          rowView.startPendingEntranceIfNeeded()
        }
      }
      y += rowHeight
    }
    hasPositionedRowsUpTo = rowHeights.count

    // Rebuild single CAShapeLayer path for all grid dividers + outer 1pt border.
    gridLinesLayer.frame = gridFrame
    outerBorderLayer.frame = gridFrame

    let gridPath = CGMutablePath()
    // Header bottom divider (matches TableHeaderCellView applyHeaderBorder .bottom).
    let headerDividerY = headerHeight - 0.5
    gridPath.move(to: CGPoint(x: 0, y: headerDividerY))
    gridPath.addLine(to: CGPoint(x: totalWidth, y: headerDividerY))

    // Body row bottom dividers (for rows 0 ..< bodyRowCount - 1).
    var cumulativeY = headerHeight
    if rowHeights.count > 2 {
      for rowIndex in 1..<(rowHeights.count - 1) {
        cumulativeY += rowHeights[rowIndex]
        let dividerY = cumulativeY - 0.5
        gridPath.move(to: CGPoint(x: 0, y: dividerY))
        gridPath.addLine(to: CGPoint(x: totalWidth, y: dividerY))
      }
    }

    // Column trailing dividers (for columns 0 ..< colCount - 1).
    var cumulativeX: CGFloat = 0
    if columnWidths.count > 1 {
      for col in 0..<(columnWidths.count - 1) {
        cumulativeX += columnWidths[col]
        let dividerX = cumulativeX - 0.5
        gridPath.move(to: CGPoint(x: dividerX, y: 0))
        gridPath.addLine(to: CGPoint(x: dividerX, y: totalHeight))
      }
    }
    gridLinesLayer.path = gridPath

    if lastLaidOutTotalSize != targetContentSize || outerBorderLayer.path == nil {
      let insetRect = gridFrame.insetBy(dx: 0.5, dy: 0.5)
      outerBorderLayer.path = UIBezierPath(
        roundedRect: insetRect,
        cornerRadius: 11.5
      ).cgPath
      lastLaidOutTotalSize = targetContentSize
    }
  }

  private func updateBorderColors() {
    guard let borderColor = cachedTableStyle?.borderColor else { return }
    let resolved = borderColor.resolvedColor(with: traitCollection).cgColor
    gridLinesLayer.strokeColor = resolved
    outerBorderLayer.strokeColor = resolved
  }

  func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
    guard gestureRecognizer === tapRecognizer else { return true }
    return acceptsGridTap(from: touch.view)
  }

  // Attachment cells own their text interactions, including citation label subviews.
  func acceptsGridTap(from view: UIView?) -> Bool {
    var current = view
    while let candidate = current, candidate !== gridContainerView {
      if let paragraph = candidate as? ParagraphUIView {
        // Keep formula-only cells tappable. Interactive text handles its own tap or selection.
        let text = paragraph.attributedText ?? NSAttributedString(string: "")
        var interactive = false
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attributes, _, stop in
          if attributes[.link] != nil || attributes[.attachment] is InlineCitationAttachment {
            interactive = true
            stop.pointee = true
          }
        }
        return !interactive
      }
      current = candidate.superview
    }
    return true
  }

  @objc private func handleGridTap(_ recognizer: UITapGestureRecognizer) {
    let point = recognizer.location(in: gridContainerView)
    // First check if tap hit a link inside header or any body row.
    if let headerRowView, headerRowView.frame.contains(point) {
      let localPoint = gridContainerView.convert(point, to: headerRowView)
      if let url = headerRowView.linkURL(at: localPoint) {
        onOpenURL(url)
        return
      }
    } else {
      // Binary search body row by y-coordinate in O(log R).
      var low = 0
      var high = bodyRowViews.count - 1
      while low <= high {
        let mid = (low + high) >> 1
        let frame = bodyRowViews[mid].frame
        if point.y < frame.minY {
          high = mid - 1
        } else if point.y > frame.maxY {
          low = mid + 1
        } else {
          let localPoint = gridContainerView.convert(point, to: bodyRowViews[mid])
          if let url = bodyRowViews[mid].linkURL(at: localPoint) {
            onOpenURL(url)
            return
          }
          break
        }
      }
    }
    onToggleExpand?()
  }

  // MARK: - Measurement & Comparison Helpers

  static func computeActualColumnMaxWidths(
    columnCount: Int,
    availableWidth: CGFloat,
    overrides: [Int: CGFloat],
    defaultMaxWidth: CGFloat
  ) -> [CGFloat] {
    guard columnCount > 0 else { return [] }
    let averageWidth = availableWidth > 0 ? availableWidth / CGFloat(columnCount) : 0
    var result = Array(repeating: CGFloat(0), count: columnCount)
    for idx in 0..<columnCount {
      let maxColumnWidth = overrides[idx] ?? defaultMaxWidth
      result[idx] = max(averageWidth, maxColumnWidth)
    }
    return result
  }

  private static func measureUnconstrainedTextWidth(
    _ attributedString: NSAttributedString,
    horizontalPadding: CGFloat
  ) -> CGFloat {
    guard attributedString.length > 0 else {
      return horizontalPadding * 2
    }
    let rect = attributedString.boundingRect(
      with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude),
      options: [.usesLineFragmentOrigin, .usesFontLeading],
      context: nil
    )
    // Add 0.5pt rounding slack so UILabel never prematurely wraps a single-line cell.
    return ceil(rect.width + 0.5) + horizontalPadding * 2
  }

  static func themedNSAttributedString(
    from source: NSAttributedString,
    defaultForegroundColor: UIColor,
    defaultFont: UIFont
  ) -> NSAttributedString {
    let mutable = NSMutableAttributedString(attributedString: source)
    let fullRange = NSRange(location: 0, length: mutable.length)
    guard fullRange.length > 0 else { return mutable }

    mutable.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { value, range, _ in
      if value == nil {
        mutable.addAttribute(.foregroundColor, value: defaultForegroundColor, range: range)
      }
    }
    mutable.enumerateAttribute(.font, in: fullRange, options: []) { value, range, _ in
      if value == nil {
        mutable.addAttribute(.font, value: defaultFont, range: range)
      }
    }
    mutable.sanitizeNumericTextKitAttributes()
    return mutable
  }

  static func themedAttachmentAttributedString(
    from source: NSAttributedString,
    regularTextColor: UIColor
  ) -> NSMutableAttributedString {
    let mutableAttributedString = NSMutableAttributedString(attributedString: source)
    let fullRange = NSRange(location: 0, length: mutableAttributedString.length)

    mutableAttributedString.enumerateAttribute(.foregroundColor, in: fullRange, options: []) { existingColor, range, _ in
      if existingColor == nil {
        mutableAttributedString.addAttribute(.foregroundColor, value: regularTextColor, range: range)
      }
    }

    var containsCitationAttachments = false
    var containsNonAttachmentContent = false
    var citationRanges: [NSRange] = []

    mutableAttributedString.enumerateAttributes(in: fullRange, options: []) { attributes, range, _ in
      guard range.length > 0 else { return }
      if let citationAttachment = attributes[.attachment] as? InlineCitationAttachment,
         citationAttachment.citationData != nil {
        containsCitationAttachments = true
        citationRanges.append(range)
        return
      }
      if attributes[.link] != nil {
        containsNonAttachmentContent = true
        return
      }
      containsNonAttachmentContent = true
    }

    if containsCitationAttachments && containsNonAttachmentContent {
      let baselineOffsetValue = Typography.base.uiFont.descender
      for range in citationRanges {
        mutableAttributedString.addAttribute(.baselineOffset, value: baselineOffsetValue, range: range)
      }
    }

    return mutableAttributedString
  }

  private static func containsLinkAttribute(_ attributedString: NSAttributedString) -> Bool {
    guard attributedString.length > 0 else { return false }
    var found = false
    attributedString.enumerateAttribute(
      .link,
      in: NSRange(location: 0, length: attributedString.length),
      options: []
    ) { value, _, stop in
      if value != nil {
        found = true
        stop.pointee = true
      }
    }
    return found
  }

  private static func rowEqualsFast(_ lhs: [RowContent], _ rhs: [RowContent]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    for idx in 0..<lhs.count {
      if lhs[idx].isIdentical(to: rhs[idx]) { continue }
      if lhs[idx] != rhs[idx] { return false }
    }
    return true
  }

  private static func rowsMatchIdenticalOrEqualReverse(_ lhs: [[RowContent]], _ rhs: [[RowContent]]) -> Bool {
    guard lhs.count == rhs.count else { return false }
    var idx = lhs.count - 1
    while idx >= 0 {
      if !rowEqualsFast(lhs[idx], rhs[idx]) { return false }
      idx -= 1
    }
    return true
  }
}

// MARK: - Row View

@MainActor
private final class MarkdownTableRowView: UIView {
  private enum CellSlot {
    case label(UILabel, hasLink: Bool)
    case attachment(ParagraphUIView)

    var view: UIView {
      switch self {
      case .label(let label, _): return label
      case .attachment(let textView): return textView
      }
    }
  }

  private let isHeader: Bool
  private var slots: [CellSlot] = []
  private var pendingEntrance = false
  private var hasStartedEntrance = false

  init(isHeader: Bool) {
    self.isHeader = isHeader
    super.init(frame: .zero)
    backgroundColor = .clear
    isOpaque = false
  }

  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  func configureHeader(
    attributedStrings: [NSAttributedString],
    hasLinks: [Bool],
    horizontalPadding: CGFloat,
    verticalPadding: CGFloat,
    a11yTotalRowCount: Int
  ) {
    let colCount = attributedStrings.count
    trimSlots(to: colCount)
    for col in 0..<colCount {
      let attr = attributedStrings[col]
      let label = ensureLabelSlot(at: col, hasLink: hasLinks[col])
      label.attributedText = attr
      label.isAccessibilityElement = true
      label.accessibilityLabel = attr.string
      label.accessibilityValue = a11yTotalRowCount > 0
        ? String.itemPositionInTable(
          rowIndex: 1,
          totalRow: a11yTotalRowCount,
          columnIndex: col + 1,
          totalColumn: colCount
        )
        : nil
    }
  }

  func configureBody(
    cells: [RowContent],
    rowIndex: Int,
    colCount: Int,
    regularTextColor: UIColor,
    defaultFont: UIFont,
    horizontalPadding: CGFloat,
    verticalPadding: CGFloat,
    a11yTotalRowCount: Int,
    onOpenURL: @escaping (URL) -> Void,
    contextMenu: TextContextMenu?,
    controller: MarkdownController?
  ) {
    trimSlots(to: colCount)
    for col in 0..<colCount {
      let cell = col < cells.count ? cells[col] : .empty
      let a11yValue = a11yTotalRowCount > 0
        ? String.itemPositionInTable(
          rowIndex: rowIndex + 2,
          totalRow: a11yTotalRowCount,
          columnIndex: col + 1,
          totalColumn: colCount
        )
        : nil

      if cell.containsAttachment {
        let paragraphView = ensureAttachmentSlot(at: col)
        let themed = MarkdownTableUIView.themedAttachmentAttributedString(
          from: cell.attributedString,
          regularTextColor: regularTextColor
        )
        paragraphView.onUrlTap = onOpenURL
        paragraphView.setTextContextMenu(contextMenu)
        paragraphView.setMarkdownController(controller)
        if !paragraphView.isUpToDate(with: themed, lineSpacing: nil) {
          paragraphView.setParagraphContents(
            themed,
            lineSpacing: nil,
            animatedByWord: false,
            suppressIntrinsicInvalidation: true
          )
        }
        paragraphView.accessibilityValue = a11yValue
      } else {
        let label = ensureLabelSlot(at: col, hasLink: cell.containsLink)
        let themed = cell.themedAttributedString(
          defaultForegroundColor: regularTextColor,
          defaultFont: defaultFont
        )
        label.attributedText = themed
        label.isAccessibilityElement = true
        label.accessibilityLabel = themed.string
        label.accessibilityValue = a11yValue
      }
    }
  }

  func updateAccessibilityPositions(rowIndex: Int, a11yTotalRowCount: Int, colCount: Int) {
    for col in 0..<min(colCount, slots.count) {
      let value = a11yTotalRowCount > 0
        ? String.itemPositionInTable(
          rowIndex: rowIndex,
          totalRow: a11yTotalRowCount,
          columnIndex: col + 1,
          totalColumn: colCount
        )
        : nil
      slots[col].view.accessibilityValue = value
    }
  }

  func updateAttachmentControllers(
    onOpenURL: @escaping (URL) -> Void,
    contextMenu: TextContextMenu?,
    controller: MarkdownController?
  ) {
    for slot in slots {
      if case .attachment(let view) = slot {
        view.onUrlTap = onOpenURL
        view.setTextContextMenu(contextMenu)
        view.setMarkdownController(controller)
      }
    }
  }

  func measureAttachmentUnconstrainedWidth(
    at col: Int,
    maxWidth: CGFloat,
    horizontalPadding: CGFloat
  ) -> CGFloat {
    guard col < slots.count, case .attachment(let view) = slots[col] else {
      return horizontalPadding * 2
    }
    let measured = view.sizeThatFits(CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
    return min(ceil(measured.width) + horizontalPadding * 2, maxWidth)
  }

  // Measure the configured UILabel itself so font leading and wrapping match placement.
  func measureLabelHeight(
    at col: Int, columnWidth: CGFloat, horizontalPadding: CGFloat,
    verticalPadding: CGFloat, fallbackFont: UIFont
  ) -> CGFloat {
    let minimum = ceil(fallbackFont.lineHeight)
    guard slots.indices.contains(col), case .label(let label, _) = slots[col] else {
      return minimum + 2 * verticalPadding
    }
    let width = max(1, columnWidth - 2 * horizontalPadding)
    let fitted = label.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
    return max(minimum, ceil(fitted.height)) + 2 * verticalPadding
  }

  func measureAttachmentHeight(
    at col: Int,
    columnWidth: CGFloat,
    horizontalPadding: CGFloat,
    verticalPadding: CGFloat
  ) -> CGFloat {
    guard col < slots.count, case .attachment(let view) = slots[col] else {
      return verticalPadding * 2
    }
    let contentWidth = max(1, columnWidth - horizontalPadding * 2)
    let measured = view.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
    return ceil(measured.height) + verticalPadding * 2
  }

  func layoutCells(
    columnWidths: [CGFloat],
    rowHeight: CGFloat,
    horizontalPadding: CGFloat,
    verticalPadding: CGFloat
  ) {
    var x: CGFloat = 0
    for col in 0..<min(columnWidths.count, slots.count) {
      let colWidth = columnWidths[col]
      let contentWidth = max(0, colWidth - horizontalPadding * 2)
      let maxContentHeight = max(0, rowHeight - verticalPadding * 2)

      switch slots[col] {
      case .label(let label, _):
        let fitted = label.sizeThatFits(CGSize(width: contentWidth, height: .greatestFiniteMagnitude))
        let labelHeight = min(ceil(fitted.height), maxContentHeight)
        let yOffset: CGFloat
        if isHeader {
          // Header cells are vertically centered (matches SwiftUI `.frame(..., alignment: .leading)`).
          yOffset = verticalPadding + max(0, (maxContentHeight - labelHeight) * 0.5)
        } else {
          // Body cells are top-leading aligned (matches SwiftUI `.frame(..., alignment: .topLeading)`).
          yOffset = verticalPadding
        }
        let targetFrame = CGRect(
          x: x + horizontalPadding,
          y: yOffset,
          width: contentWidth,
          height: labelHeight
        )
        if label.frame != targetFrame {
          label.frame = targetFrame
        }
      case .attachment(let view):
        let targetFrame = CGRect(
          x: x + horizontalPadding,
          y: verticalPadding,
          width: contentWidth,
          height: maxContentHeight
        )
        if view.frame != targetFrame {
          view.frame = targetFrame
        }
      }
      x += colWidth
    }
  }

  func linkURL(at point: CGPoint) -> URL? {
    for slot in slots {
      guard case .label(let label, let hasLink) = slot,
            hasLink,
            label.frame.contains(point),
            let attributedText = label.attributedText,
            attributedText.length > 0 else {
        continue
      }
      let localPoint = CGPoint(x: point.x - label.frame.minX, y: point.y - label.frame.minY)
      if let url = Self.hitTestLink(in: attributedText, bounds: label.bounds.size, at: localPoint) {
        return url
      }
    }
    return nil
  }

  func scheduleSweepEntrance() {
    guard !hasStartedEntrance else { return }
    pendingEntrance = true
    startPendingEntranceIfNeeded()
  }

  func startPendingEntranceIfNeeded() {
    guard !UIAccessibility.isReduceMotionEnabled else { pendingEntrance = false; return }
    guard pendingEntrance, !hasStartedEntrance, window != nil, bounds.width > 0, bounds.height > 0 else {
      return
    }
    pendingEntrance = false
    hasStartedEntrance = true

    // Pure Core Animation row-level gradient sweep + subtle upward settle.
    // Never mutates layout bounds or SwiftUI state.
    let gradient = CAGradientLayer()
    gradient.colors = [
      UIColor.white.cgColor,
      UIColor.white.cgColor,
      UIColor.clear.cgColor,
      UIColor.clear.cgColor
    ]
    gradient.locations = [0, 0.55, 0.65, 1]
    gradient.startPoint = CGPoint(x: 0, y: 0.5)
    gradient.endPoint = CGPoint(x: 1, y: 0.5)
    gradient.frame = CGRect(x: 0, y: 0, width: bounds.width * 2, height: bounds.height)
    layer.mask = gradient

    let sweep = CABasicAnimation(keyPath: "transform.translation.x")
    sweep.fromValue = -bounds.width * 2
    sweep.toValue = 0
    sweep.duration = 0.34
    sweep.timingFunction = CAMediaTimingFunction(name: .easeOut)
    sweep.fillMode = .forwards
    sweep.isRemovedOnCompletion = false
    gradient.add(sweep, forKey: "table-row-reveal")

    transform = CGAffineTransform(translationX: 0, y: 3).scaledBy(x: 0.995, y: 0.995)
    UIView.animate(
      withDuration: 0.34,
      delay: 0,
      options: [.curveEaseOut, .allowUserInteraction, .beginFromCurrentState]
    ) {
      self.transform = .identity
    } completion: { _ in
      if self.layer.mask === gradient {
        self.layer.mask = nil
      }
    }
  }

  func recycleAttachmentViews() {
    for slot in slots {
      if case .attachment(let view) = slot {
        view.removeFromSuperview()
        ParagraphUIViewCache.shared.recycle(view)
      }
    }
  }

  private func trimSlots(to count: Int) {
    guard slots.count > count else { return }
    for idx in count..<slots.count {
      switch slots[idx] {
      case .label(let label, _):
        label.removeFromSuperview()
      case .attachment(let view):
        view.removeFromSuperview()
        ParagraphUIViewCache.shared.recycle(view)
      }
    }
    slots.removeSubrange(count..<slots.count)
  }

  private func ensureLabelSlot(at index: Int, hasLink: Bool) -> UILabel {
    if index < slots.count {
      switch slots[index] {
      case .label(let label, _):
        slots[index] = .label(label, hasLink: hasLink)
        return label
      case .attachment(let oldView):
        oldView.removeFromSuperview()
        ParagraphUIViewCache.shared.recycle(oldView)
        let label = Self.makeCellLabel()
        addSubview(label)
        slots[index] = .label(label, hasLink: hasLink)
        return label
      }
    }
    let label = Self.makeCellLabel()
    addSubview(label)
    slots.append(.label(label, hasLink: hasLink))
    return label
  }

  private func ensureAttachmentSlot(at index: Int) -> ParagraphUIView {
    if index < slots.count {
      switch slots[index] {
      case .attachment(let view):
        return view
      case .label(let oldLabel, _):
        oldLabel.removeFromSuperview()
        let view = ParagraphUIViewCache.shared.createOrReuseParagraphUIView(
          contents: NSMutableAttributedString(),
          lineSpacing: nil,
          usesTextKit1: false
        )
        addSubview(view)
        slots[index] = .attachment(view)
        return view
      }
    }
    let view = ParagraphUIViewCache.shared.createOrReuseParagraphUIView(
      contents: NSMutableAttributedString(),
      lineSpacing: nil,
      usesTextKit1: false
    )
    addSubview(view)
    slots.append(.attachment(view))
    return view
  }

  private static func makeCellLabel() -> UILabel {
    let label = UILabel()
    label.numberOfLines = 0
    label.lineBreakMode = .byWordWrapping
    label.backgroundColor = .clear
    label.isUserInteractionEnabled = false
    return label
  }

  private static func hitTestLink(
    in attributedText: NSAttributedString,
    bounds: CGSize,
    at point: CGPoint
  ) -> URL? {
    guard bounds.width > 0, bounds.height > 0 else { return nil }
    let textStorage = NSTextStorage(attributedString: attributedText)
    let layoutManager = NSLayoutManager()
    let textContainer = NSTextContainer(size: bounds)
    textContainer.lineFragmentPadding = 0
    textContainer.maximumNumberOfLines = 0
    textContainer.lineBreakMode = .byWordWrapping
    layoutManager.addTextContainer(textContainer)
    textStorage.addLayoutManager(layoutManager)
    layoutManager.ensureLayout(for: textContainer)

    var fraction: CGFloat = 0
    let charIndex = layoutManager.characterIndex(
      for: point,
      in: textContainer,
      fractionOfDistanceBetweenInsertionPoints: &fraction
    )
    guard charIndex < textStorage.length else { return nil }
    let glyphIndex = layoutManager.glyphIndexForCharacter(at: charIndex)
    let glyphRect = layoutManager.boundingRect(forGlyphRange: NSRange(location: glyphIndex, length: 1), in: textContainer)
    guard glyphRect.insetBy(dx: -4, dy: -4).contains(point) else { return nil }

    let value = textStorage.attribute(.link, at: charIndex, effectiveRange: nil)
    if let url = value as? URL {
      return url
    }
    if let urlString = value as? String {
      return URL(string: urlString)
    }
    return nil
  }
}

// MARK: - SwiftUI Representable Host

struct MarkdownTableRepresentable: UIViewRepresentable {
  @Environment(\.openURL) private var openURL
  @Environment(\.dynamicTypeSize) private var dynamicTypeSize

  let headings: [AttributedString]
  let rows: [[RowContent]]
  let columnMaxWidths: [Int: CGFloat]
  let config: MarkdownRenderConfig
  let shouldAnimate: Bool
  let usesLayerBackedAnimation: Bool
  let controller: MarkdownController?
  let onToggleExpand: (() -> Void)?

  func makeCoordinator() -> Coordinator {
    Coordinator()
  }

  func makeUIView(context: Context) -> MarkdownTableUIView {
    let view = MarkdownTableUIView()
    view.apply(
      snapshot: makeSnapshot(),
      availableWidth: context.coordinator.lastProposedWidth ?? 0,
      suppressIntrinsicInvalidation: true
    )
    return view
  }

  func updateUIView(_ uiView: MarkdownTableUIView, context: Context) {
    uiView.apply(
      snapshot: makeSnapshot(),
      availableWidth: context.coordinator.lastProposedWidth ?? uiView.bounds.width,
      suppressIntrinsicInvalidation: false
    )
  }

  func sizeThatFits(
    _ proposal: ProposedViewSize,
    uiView: MarkdownTableUIView,
    context: Context
  ) -> CGSize? {
    let proposedWidth: CGFloat
    if let width = proposal.width, width > 0, width.isFinite {
      proposedWidth = width
      context.coordinator.lastProposedWidth = width
    } else if let last = context.coordinator.lastProposedWidth, last > 0, last.isFinite {
      proposedWidth = last
    } else {
      proposedWidth = 0
    }

    let contentSize = uiView.apply(
      snapshot: makeSnapshot(),
      availableWidth: proposedWidth,
      suppressIntrinsicInvalidation: true
    )
    return CGSize(
      width: proposedWidth > 0 ? proposedWidth : contentSize.width,
      height: contentSize.height
    )
  }

  static func dismantleUIView(_ uiView: MarkdownTableUIView, coordinator: Coordinator) {
    uiView.recycleResources()
  }

  private func makeSnapshot() -> MarkdownTableUIView.Snapshot {
    let openURLAction = openURL
    return MarkdownTableUIView.Snapshot(
      headings: headings,
      rows: rows,
      columnMaxWidths: columnMaxWidths,
      config: config,
      dynamicTypeSize: dynamicTypeSize,
      shouldAnimate: shouldAnimate,
      usesLayerBackedAnimation: usesLayerBackedAnimation,
      controller: controller,
      onOpenURL: { url in openURLAction(url) },
      onToggleExpand: onToggleExpand
    )
  }

  final class Coordinator {
    var lastProposedWidth: CGFloat?
  }
}

#if DEBUG
@MainActor
public enum MarkdownTablePerfProbe {
  public static var fastExitCount = 0
  public static var fullApplyCount = 0

  public static func reset() {
    fastExitCount = 0
    fullApplyCount = 0
  }
  static func recordFastExit() { fastExitCount += 1 }
  static func recordFullApply() { fullApplyCount += 1 }
}
#endif
