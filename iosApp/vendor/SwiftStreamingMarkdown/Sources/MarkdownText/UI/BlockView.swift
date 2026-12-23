//
//  Copyright (c) Microsoft Corporation. All rights reserved.
//  Licensed under the MIT License. See LICENSE in the project root for license information.
//

import Foundation
import QuartzCore
import SwiftUI

private struct CodeBlockHeaderAccessoryProviderKey: EnvironmentKey {
  static let defaultValue: ((_ code: String, _ language: String?) -> AnyView?)? = nil
}

public extension EnvironmentValues {
  /// Optional host view for each code block's `headerAccessory` slot. The default nil keeps the original header.
  var swiftStreamingMarkdownCodeBlockHeaderAccessory: ((_ code: String, _ language: String?) -> AnyView?)? {
    get { self[CodeBlockHeaderAccessoryProviderKey.self] }
    set { self[CodeBlockHeaderAccessoryProviderKey.self] = newValue }
  }
}

struct BlockView: View {

  @Environment(\.markdownConfig) var config: MarkdownRenderConfig
  @Environment(\.markdownSegmentedBlockEntrance) private var segmentedBlockEntrance
  @Environment(\.markdownSegmentedBlockEntranceNamespace) private var segmentedBlockEntranceNamespace

  let renderables: [MarkdownRenderable]
  let animatesSegmentedEntrance: Bool

  init(renderables: [MarkdownRenderable], animatesSegmentedEntrance: Bool = false) {
    self.renderables = renderables
    self.animatesSegmentedEntrance = animatesSegmentedEntrance
  }

  var body: some View {
    VStack(alignment: .leading, spacing: config.blockSpacing) {
      ForEach(renderables) { renderable in
        // Toggling entrance at completion must not reparent the mounted paragraph.
        // The modifier itself reads isEnabled and stays inert for ordinary text.
        if animatesSegmentedEntrance {
          SingleBlockView(renderable: renderable)
            .equatable()
            .modifier(
              SegmentedBlockEntranceModifier(
                isEnabled: segmentedBlockEntrance,
                entranceKey: segmentedBlockEntranceNamespace.map { "\($0)::\(renderable.id)" }
              )
            )
        } else {
          SingleBlockView(renderable: renderable)
            .equatable()
        }
      }
    }
  }
}

struct SingleBlockView: View, Equatable {

  @Environment(\.markdownConfig) var config: MarkdownRenderConfig
  @Environment(\.markdownUsesTextKit1ForAttachmentFreeText) var usesTextKit1ForAttachmentFreeText
  @Environment(\.swiftStreamingMarkdownCodeBlockHeaderAccessory) private var codeBlockHeaderAccessory
  @State private var hasMountedText = false

  let renderable: MarkdownRenderable

  init(renderable: MarkdownRenderable) {
    self.renderable = renderable
  }

  nonisolated static func == (lhs: SingleBlockView, rhs: SingleBlockView) -> Bool {
    switch (lhs.renderable, rhs.renderable) {
    case let (.paragraph(lid, lContent), .paragraph(rid, rContent)):
      return lid == rid && (lContent === rContent || lContent == rContent)
    case let (.coalescedText(lid, lContent), .coalescedText(rid, rContent)):
      return lid == rid && (lContent === rContent || lContent == rContent)
    case let (.heading(lid, lLevel, lContent), .heading(rid, rLevel, rContent)):
      return lid == rid && lLevel == rLevel && (lContent === rContent || lContent == rContent)
    case let (.table(lid, lHeaders, lRows, lRaw), .table(rid, rHeaders, rRows, rRaw)):
      guard lid == rid, lRows.count == rRows.count, lHeaders.count == rHeaders.count,
            lRaw == rRaw, lHeaders == rHeaders else {
        return false
      }
      var rowIdx = lRows.count - 1
      while rowIdx >= 0 {
        let lRow = lRows[rowIdx]
        let rRow = rRows[rowIdx]
        guard lRow.count == rRow.count else { return false }
        for col in 0..<lRow.count {
          if lRow[col].isIdentical(to: rRow[col]) { continue }
          if lRow[col] != rRow[col] { return false }
        }
        rowIdx -= 1
      }
      return true
    default:
      return lhs.renderable == rhs.renderable
    }
  }

  var body: some View {
    Group {
      switch renderable {
      case .heading(_, _, let contents):
        let usesTextKit1 = shouldUseTextKit1(for: contents)
        // Vendored fix (AmberAgent): bind to the proposed column width instead of
        // HStack { ParagraphView; Spacer() }. The spacer pattern lets UITextView's
        // screen-width intrinsic ideal expand the chat column; SwiftUI then centers
        // the oversized row and clips both edges (and eats horizontal padding).
        ParagraphView(
          contents: contents,
          lineSpacing: config.headingLineSpacing,
          usesTextKit1: usesTextKit1,
          suppressesInitialFade: hasMountedText && usesTextKit1ForAttachmentFreeText
        )
          .id(usesTextKit1)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .transition(.opacity)
          .accessibilityAddTraits(.isHeader)
          .onAppear { hasMountedText = true }
      case .paragraph(_, let contents):
        let usesTextKit1 = shouldUseTextKit1(for: contents)
        ParagraphView(
          contents: contents,
          lineSpacing: config.paragraphLineSpacing,
          usesTextKit1: usesTextKit1,
          suppressesInitialFade: hasMountedText && usesTextKit1ForAttachmentFreeText
        )
          .id(usesTextKit1)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .transition(.opacity)
          .onAppear { hasMountedText = true }
      case .coalescedText(_, let contents):
        // Vendored addition (AmberAgent): line spacing and block spacing are
        // already baked into `contents`' paragraph styles, so `lineSpacing` must
        // stay nil — passing a value here would make `setParagraphContents`
        // overwrite the merged styles on the appended suffix and flatten the
        // paragraph gaps. See RenderableDocument+Coalescing.swift.
        // `coalescedText` is produced only by `coalescingAdjacentTextBlocks`,
        // which admits attachment-free paragraphs by construction. Do not scan
        // the entire attributed string on every SwiftUI body evaluation just to
        // rediscover that invariant; long streaming answers otherwise pay an
        // O(text length) main-thread walk for the same stable block.
        let usesTextKit1 = usesTextKit1ForAttachmentFreeText
        ParagraphView(
          contents: contents,
          lineSpacing: nil,
          usesTextKit1: usesTextKit1,
          suppressesInitialFade: hasMountedText && usesTextKit1ForAttachmentFreeText
        )
          .id(usesTextKit1)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
          .transition(.opacity)
          .onAppear { hasMountedText = true }
      case .latex(_, let latexString):
        ScrollView(.horizontal) {
          HStack(spacing: 0) {
            BlockMathView(
              latex: latexString,
              color: Color(config.paragraphStyle.textColor),
              pointSize: Typography.base.uiFont.pointSize
            )
            Spacer()
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .scrollIndicators(.hidden)
      case .orderedList(_, let items):
        OrderedListView(items: items)
      case .unorderedList(_, let items, let nestedLevel):
        UnorderedListView(items: items, nestedLevel: nestedLevel)
      case .codeBlock(_, let language, let code):
        CodeBlockView(language: language ?? "",
                      code: code,
                      headerAccessory: codeBlockHeaderAccessory?(code, language))
      case .thematicBreak:
        ThematicBreakView()
      case .table(_, let headers, let rows, let rawMarkdown):
        TableView(headings: headers,
                  rows: rows,
                  rawMarkdown: rawMarkdown)
          .equatable()
      case .blockQuote(_, let item):
        BlockQuoteView(item: item)
      }
    }
  }

  private func shouldUseTextKit1(for contents: NSAttributedString) -> Bool {
    guard usesTextKit1ForAttachmentFreeText else { return false }
    let length = contents.length
    guard length > 0 else { return true }
    return !contents.containsAttachments(in: NSRange(location: 0, length: length))
  }
}

/// Vendored addition (AmberAgent): restrained, high-craft entrance motion parameters
/// shared across segmented blocks, assistant headers, and live-streaming bubbles.
public enum MarkdownEntranceMotion {
  public static let offsetY: CGFloat = 8
  public static let scale: CGFloat = 0.985
  public static let springResponse: Double = 0.32
  public static let springDampingFraction: Double = 0.88
  public static let reduceMotionDuration: Double = 0.16

  public static func animation(reduceMotion: Bool) -> Animation {
    reduceMotion
      ? .easeOut(duration: reduceMotionDuration)
      : .spring(response: springResponse, dampingFraction: springDampingFraction)
  }

  public static func metrics(
    isHidden: Bool,
    reduceMotion: Bool
  ) -> (opacity: Double, scale: CGFloat, offsetY: CGFloat) {
    guard isHidden else {
      return (opacity: 1, scale: 1, offsetY: 0)
    }
    guard !reduceMotion else {
      return (opacity: 0, scale: 1, offsetY: 0)
    }
    return (opacity: 0, scale: scale, offsetY: offsetY)
  }
}

/// Batches entrances after a display opportunity for the hidden initial state.
@MainActor
public final class MarkdownEntranceFrameScheduler {
  public static let shared = MarkdownEntranceFrameScheduler()

  @MainActor
  public final class Token {
    fileprivate weak var scheduler: MarkdownEntranceFrameScheduler?
    fileprivate var cancelled = false

    public func cancel() {
      guard !cancelled else { return }
      cancelled = true
      scheduler?.remove(self)
    }
  }

  private struct PendingEntry {
    let token: Token
    let startFrame: UInt64
    let earliestFrame: UInt64
    let requiresDisplayTickBeforeFallback: Bool
    let deadline: DispatchTime
    let action: @MainActor () -> Void
  }

  private var pending: [PendingEntry] = []
  private var displayFrame: UInt64 = 0
  #if os(iOS) || os(tvOS)
  private var displayLink: CADisplayLink?
  #endif
  private var fallbackWorkItem: DispatchWorkItem?

  private init() {}

  public static func shouldFlushEntry(
    displayFrame: UInt64,
    startFrame: UInt64,
    earliestFrame: UInt64,
    deadlineReached: Bool,
    requiresDisplayTickBeforeFallback: Bool
  ) -> Bool {
    if displayFrame >= earliestFrame {
      return true
    }
    guard deadlineReached else { return false }
    if requiresDisplayTickBeforeFallback {
      return displayFrame >= startFrame &+ 1
    }
    return true
  }

  @discardableResult
  public func scheduleNextFrame(
    requireDisplayTickBeforeFallback: Bool = false,
    _ action: @escaping @MainActor () -> Void
  ) -> Token {
    let token = Token()
    token.scheduler = self
    let start = displayFrame
    // A tick may arrive in the same run-loop turn as the mount.
    pending.append(PendingEntry(
      token: token,
      startFrame: start,
      earliestFrame: start &+ 2,
      requiresDisplayTickBeforeFallback: requireDisplayTickBeforeFallback,
      deadline: .now() + .milliseconds(40),
      action: action
    ))
    armIfNeeded()
    return token
  }

  private func armIfNeeded() {
    guard !pending.isEmpty else { return }
    #if os(iOS) || os(tvOS)
    if displayLink == nil {
      let link = CADisplayLink(target: self, selector: #selector(handleDisplayLink(_:)))
      link.add(to: .main, forMode: .common)
      displayLink = link
    }
    #endif
    if fallbackWorkItem == nil {
      let now = DispatchTime.now()
      let nextFallbackDeadline: DispatchTime? = pending.compactMap { entry in
        #if os(iOS) || os(tvOS)
        // Once the 40ms deadline passes under heavy load with zero display ticks yet,
        // wait for CADisplayLink's first tick instead of spinning a 0ms timer loop.
        if entry.requiresDisplayTickBeforeFallback,
           now >= entry.deadline,
           displayFrame < entry.startFrame &+ 1 {
          return nil
        }
        #endif
        return entry.deadline
      }.min()
      if let nextFallbackDeadline {
        let work = DispatchWorkItem { [weak self] in
          guard let self else { return }
          fallbackWorkItem = nil
          flush()
        }
        fallbackWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: nextFallbackDeadline, execute: work)
      }
    }
  }

  #if os(iOS) || os(tvOS)
  @objc private func handleDisplayLink(_ link: CADisplayLink) {
    guard link === displayLink else { return }
    displayFrame &+= 1
    flush()
  }
  #endif

  private func remove(_ token: Token) {
    pending.removeAll { $0.token === token }
    if pending.isEmpty { tearDownDrivers() }
  }

  private func flush() {
    let now = DispatchTime.now()
    var ready: [PendingEntry] = []
    pending.removeAll { entry in
      #if os(iOS) || os(tvOS)
      let requiresTick = entry.requiresDisplayTickBeforeFallback
      #else
      let requiresTick = false
      #endif
      guard Self.shouldFlushEntry(
        displayFrame: displayFrame,
        startFrame: entry.startFrame,
        earliestFrame: entry.earliestFrame,
        deadlineReached: now >= entry.deadline,
        requiresDisplayTickBeforeFallback: requiresTick
      ) else { return false }
      ready.append(entry)
      return true
    }

    if pending.isEmpty {
      tearDownDrivers()
    } else {
      armIfNeeded()
    }

    for entry in ready where !entry.token.cancelled {
      entry.action()
    }
  }

  private func tearDownDrivers() {
    #if os(iOS) || os(tvOS)
    displayLink?.invalidate()
    displayLink = nil
    #endif
    fallbackWorkItem?.cancel()
    fallbackWorkItem = nil
  }
}

/// Vendored addition (AmberAgent): bounded anti-replay registry for segmented top-level
/// Markdown blocks so history rows, scroll reuse, completion switches, and reflows
/// never blink or replay their one-shot entrance.
@MainActor
public enum MarkdownSegmentedBlockEntranceRegistry {
  private static var entered: Set<String> = []
  private static var order: [String] = []
  private static let capacity = 1024

  public static func hasEntered(_ key: String) -> Bool {
    entered.contains(key)
  }

  @discardableResult
  public static func claim(_ key: String) -> Bool {
    guard entered.insert(key).inserted else { return false }
    order.append(key)
    if order.count > capacity {
      entered.remove(order.removeFirst())
    }
    return true
  }

  public static func resetForTesting() {
    entered.removeAll()
    order.removeAll()
  }
}

enum SegmentedBlockEntranceStateMachine {
  enum Phase: Equatable {
    case pending
    case hidden
    case animating
    case settled
  }

  static func isVisuallyHidden(
    phase: Phase,
    isEnabled: Bool,
    alreadyEntered: Bool
  ) -> Bool {
    switch phase {
    case .hidden:
      // Once claimed and awaiting next-frame launch, stay hidden until the scheduled
      // animation starts even if `isEnabled` flips to `false`.
      return true
    case .pending:
      return isEnabled && !alreadyEntered
    case .animating, .settled:
      return false
    }
  }
}

private struct SegmentedBlockEntranceModifier: ViewModifier {
  let isEnabled: Bool
  let entranceKey: String?

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.scenePhase) private var scenePhase
  @State private var phase: SegmentedBlockEntranceStateMachine.Phase
  @State private var frameToken: MarkdownEntranceFrameScheduler.Token?

  init(isEnabled: Bool, entranceKey: String?) {
    self.isEnabled = isEnabled
    self.entranceKey = entranceKey
    self._phase = State(initialValue: isEnabled ? .pending : .settled)
  }

  func body(content: Content) -> some View {
    let alreadyEntered = entranceKey.map { MarkdownSegmentedBlockEntranceRegistry.hasEntered($0) } ?? false
    let isHidden = SegmentedBlockEntranceStateMachine.isVisuallyHidden(
      phase: phase,
      isEnabled: isEnabled,
      alreadyEntered: alreadyEntered
    )
    let metrics = MarkdownEntranceMotion.metrics(isHidden: isHidden, reduceMotion: reduceMotion)

    content
      .opacity(metrics.opacity)
      .scaleEffect(metrics.scale, anchor: .topLeading)
      .offset(y: metrics.offsetY)
      .onAppear {
        guard phase == .pending else { return }
        guard isEnabled, scenePhase != .background else {
          phase = .settled
          return
        }
        if let entranceKey, !MarkdownSegmentedBlockEntranceRegistry.claim(entranceKey) {
          phase = .settled
          return
        }
        phase = .hidden
        frameToken?.cancel()
        let reduce = reduceMotion
        frameToken = MarkdownEntranceFrameScheduler.shared.scheduleNextFrame(
          requireDisplayTickBeforeFallback: scenePhase == .active
        ) {
          frameToken = nil
          guard phase == .hidden else { return }
          withAnimation(MarkdownEntranceMotion.animation(reduceMotion: reduce)) {
            phase = .animating
          }
        }
      }
      .onDisappear {
        frameToken?.cancel()
        frameToken = nil
        if phase == .hidden {
          var transaction = Transaction()
          transaction.disablesAnimations = true
          withTransaction(transaction) {
            phase = .settled
          }
        }
      }
      .onChange(of: scenePhase, perform: { next in
        if next == .background {
          frameToken?.cancel()
          frameToken = nil
          if phase == .pending || phase == .hidden || phase == .animating {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
              phase = .settled
            }
          }
        }
      })
  }
}
