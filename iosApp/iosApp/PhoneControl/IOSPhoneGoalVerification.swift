import AmberPhoneControl
import Foundation

struct IOSPhoneGoalVerificationResult: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable { case satisfied, unmet, insufficient }

    let status: Status
    let reason: String
    let needsScreenshot: Bool

    enum CodingKeys: String, CodingKey {
        case status, reason
        case needsScreenshot = "needs_screenshot"
    }
}

/// Counts semantic content, not layout wrappers that merely have a positive frame.
struct IOSPhoneTreeQuality {
    static let visualHint = "界面树缺少有效控件。优先用本次 OCR 或截图；缺少时用 phone_observe(include_screen_text=true)。仅用最新截图 ID 定位明确目标，不能凭坐标输入或重放动作。"
    let quality: String
    let actionable, editable, scrollable: Int
    var needsVisual: Bool { quality == "sparse" || quality == "empty" }
    var fields: [String: Any] {
        ["tree_quality": quality, "actionable_nodes": actionable, "editable_nodes": editable,
         "scrollable_nodes": scrollable, "visual_fallback_recommended": needsVisual]
    }

    init(_ observation: PhoneObservation) {
        var actions = 0, inputs = 0, scrolls = 0
        var content = false, visible = false
        guard let bounds = IOSPhoneGoalVerification.validScreenBounds(observation) else {
            quality = "unavailable"
            actionable = 0
            editable = 0
            scrollable = 0
            return
        }
        for node in observation.nodes where IOSPhoneGoalVerification.hasVisibleFrame(node, within: bounds) {
            visible = true
            let named = [node.label, node.identifier, node.value].contains {
                !($0 ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            let input = IOSPhoneGoalVerification.isTextInput(node)
            let scroll = ["XCUIElementTypeScrollView", "XCUIElementTypeTable", "XCUIElementTypeCollectionView"].contains(node.type)
            let control = ["Button", "Link", "Cell", "TabBarItem", "Tab", "Switch", "Toggle", "MenuItem"].contains {
                node.type == "XCUIElementType" + $0
            }
            if named || input || scroll || control || node.focused || node.type.contains("SecureTextField") { content = true }
            guard node.ref != nil, node.enabled, IOSPhoneGoalVerification.hasDecisionFrame(node, within: bounds),
                  !node.type.contains("SecureTextField") else { continue }
            if input { inputs += 1 }
            if scroll { scrolls += 1 }
            if input || scroll || control || (named && ["XCUIElementTypeOther", "XCUIElementTypeStaticText"].contains(node.type)) {
                actions += 1
            }
        }
        actionable = actions
        editable = inputs
        scrollable = scrolls
        quality = content ? "normal" : (visible ? "sparse" : "empty")
    }
}

enum IOSPhoneGoalVerification {
    static func evaluate(action: PhoneAction, expectation: IOSPhoneGoalExpectation,
                         before: PhoneObservation?, after: PhoneObservation) -> IOSPhoneGoalVerificationResult {
        if case .launch(let bundleID) = action {
            guard after.bundleID == bundleID else {
                return .init(status: .insufficient, reason: "launched_app_not_foreground", needsScreenshot: false)
            }
            // Launch intentionally changes the foreground App. An old App's tree
            // cannot provide before-evidence, especially for an absence condition.
            return evaluate(expectation: expectation, before: nil, after: after)
        }
        return evaluate(expectation: expectation, before: before, after: after)
    }

    static func hasMeaningfulChange(before: PhoneObservation, after: PhoneObservation) -> Bool {
        // Different collectors may expose different nodes for an unchanged screen.
        guard before.backend == after.backend else { return false }
        guard before.bundleID == after.bundleID, before.processID == after.processID,
              before.truncated == after.truncated, before.screenBounds == after.screenBounds,
              before.nodes.count == after.nodes.count else { return true }
        return zip(before.nodes, after.nodes).contains { lhs, rhs in
            lhs.depth != rhs.depth || lhs.type != rhs.type || lhs.identifier != rhs.identifier
                || lhs.label != rhs.label || lhs.value != rhs.value || lhs.rect != rhs.rect
                || lhs.enabled != rhs.enabled || lhs.focused != rhs.focused
        }
    }

    static func evaluate(expectation: IOSPhoneGoalExpectation, before: PhoneObservation?,
                         after: PhoneObservation) -> IOSPhoneGoalVerificationResult {
        func result(_ status: IOSPhoneGoalVerificationResult.Status, _ reason: String,
                    screenshot: Bool = false) -> IOSPhoneGoalVerificationResult {
            .init(status: status, reason: reason, needsScreenshot: screenshot)
        }
        guard (try? expectation.validate()) != nil else {
            return result(.insufficient, "invalid_expectation")
        }
        if let before {
            guard before.bundleID == after.bundleID, before.processID == after.processID else {
                return result(.insufficient, "foreground_app_changed")
            }
            guard before.observationID != after.observationID else {
                return result(.insufficient, "fresh_observation_required")
            }
            guard before.backend == after.backend else {
                return result(.insufficient, "observation_backend_changed", screenshot: true)
            }
        }
        guard let bounds = validScreenBounds(after) else {
            return result(.insufficient, "screen_bounds_unavailable", screenshot: true)
        }
        guard after.nodes.contains(where: { hasVisibleFrame($0, within: bounds) }) else {
            return result(.insufficient, "empty_tree", screenshot: true)
        }
        guard let target = expectation.target else {
            return result(.insufficient, "requires_main_model_confirmation")
        }
        let matches = matchingNodes(target: target, in: after)
        guard matches.count <= 1 else {
            return result(.insufficient, "ambiguous_target", screenshot: true)
        }
        switch expectation.kind {
        case .goalReached: return result(.insufficient, "requires_main_model_confirmation")
        case .visible:
            return matches.isEmpty
                ? result(after.truncated ? .insufficient : .unmet,
                         after.truncated ? "truncated_tree" : "target_not_visible", screenshot: true)
                : result(.satisfied, "target_visible")
        case .enabled:
            guard let node = matches.first else {
                return result(after.truncated ? .insufficient : .unmet,
                              after.truncated ? "truncated_tree" : "target_not_visible", screenshot: true)
            }
            return node.enabled ? result(.satisfied, "target_enabled") : result(.unmet, "target_disabled")
        case .absent:
            guard matches.isEmpty else { return result(.unmet, "target_still_visible") }
            guard !after.truncated else { return result(.insufficient, "truncated_tree", screenshot: true) }
            guard let before else { return result(.insufficient, "before_observation_required", screenshot: true) }
            guard validScreenBounds(before) != nil else {
                return result(.insufficient, "previous_screen_bounds_unavailable", screenshot: true)
            }
            guard before.screenBounds == after.screenBounds else {
                return result(.insufficient, "screen_bounds_changed", screenshot: true)
            }
            let previous = matchingNodes(target: target, in: before)
            guard previous.count == 1 else {
                return result(.insufficient, previous.isEmpty ? "target_not_previously_visible" : "ambiguous_previous_target",
                              screenshot: true)
            }
            guard let anchor = expectation.anchor,
                  matchingNodes(target: anchor, in: after).count == 1 else {
                return result(.insufficient, "visible_anchor_required", screenshot: true)
            }
            return result(.satisfied, "target_disappeared_with_visible_anchor")
        case .valueEquals:
            guard !after.truncated else { return result(.insufficient, "truncated_tree", screenshot: true) }
            guard let node = matches.first else { return result(.unmet, "input_not_visible", screenshot: true) }
            guard isTextInput(node) else { return result(.insufficient, "readable_text_input_required", screenshot: true) }
            guard let value = node.value else { return result(.insufficient, "input_value_unavailable", screenshot: true) }
            return value == expectation.value
                ? result(.satisfied, "input_value_matches")
                : result(.unmet, "input_value_differs")
        }
    }

    /// Geometry excludes offscreen nodes and nodes covered by a pushed page; it cannot
    /// establish other occlusion or hittability.
    /// The runner still resolves an actionable ref immediately before acting.
    static func matchingNodes(target: IOSPhoneGoalTarget, in observation: PhoneObservation,
                              executable: Bool = false) -> [PhoneObservationNode] {
        matchingNodeIndices(target: target, in: observation, executable: executable).map(\.node)
    }

    /// Same matching as `matchingNodes`, keeping each match's tree index for context descriptions.
    static func matchingNodeIndices(target: IOSPhoneGoalTarget, in observation: PhoneObservation,
                                    executable: Bool = false) -> [(node: PhoneObservationNode, index: Int)] {
        guard (try? target.validate()) != nil, let bounds = validScreenBounds(observation) else { return [] }
        let matches = observation.nodes.enumerated().filter { _, node in
            hasVisibleFrame(node, within: bounds)
                && (target.label == nil || node.label == target.label)
                && (target.identifier == nil || node.identifier == target.identifier)
                && (target.type == nil || node.type == target.type)
                && center(of: node, within: bounds, fallsInside: target.region)
                && (!executable || (node.enabled && node.ref?.isEmpty == false))
        }
        // A control often exposes its label both on the control and on a nested
        // StaticText. Keep the control match, while preserving same-label
        // controls in other branches or positions as real ambiguity.
        guard target.type == nil else { return matches.map { (node: $0.element, index: $0.offset) } }
        return collapseLabelChildMatches(matches, in: observation)
    }

    static let concreteLabeledControlTypes: Set<String> = [
        "XCUIElementTypeButton", "XCUIElementTypeLink", "XCUIElementTypeSwitch",
        "XCUIElementTypeToggle", "XCUIElementTypeTab", "XCUIElementTypeTabBarItem",
        "XCUIElementTypeMenuItem",
    ]

    /// Removes a named StaticText or non-editable label TextView (`value == nil && !focused`)
    /// that is a DFS descendant of a matching named control whose frame contains it, and drops
    /// unidentified outer `Other`/`Group` wrappers whose frame encloses a matched concrete
    /// control with the exact same label. Sibling controls in other branches/positions remain distinct.
    static func collapseLabelChildMatches(
        _ matches: [(offset: Int, element: PhoneObservationNode)],
        in observation: PhoneObservation
    ) -> [(node: PhoneObservationNode, index: Int)] {
        let matchingIndices = Set(matches.map { $0.offset })
        var ancestors: [Int] = []
        var collapsedIndices = Set<Int>()
        for (index, node) in observation.nodes.enumerated() {
            while let last = ancestors.last, observation.nodes[last].depth >= node.depth {
                ancestors.removeLast()
            }
            let isLabelLeaf = node.type == "XCUIElementTypeStaticText"
                || (node.type == "XCUIElementTypeTextView" && node.value == nil && !node.focused)
            if matchingIndices.contains(index), isLabelLeaf,
               let label = node.label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               ancestors.contains(where: { parentIndex in
                   let parent = observation.nodes[parentIndex]
                   return matchingIndices.contains(parentIndex)
                       && parent.type != "XCUIElementTypeStaticText"
                       && parent.type != "XCUIElementTypeTextView"
                       && parent.label == label
                       && rectContains(parent.rect, node.rect)
               }) {
                collapsedIndices.insert(index)
            }
            ancestors.append(index)
        }

        let remaining = matches.filter { !collapsedIndices.contains($0.offset) }
        for candidate in remaining {
            let wrapper = candidate.element
            guard (wrapper.type == "XCUIElementTypeOther" || wrapper.type == "XCUIElementTypeGroup"),
                  (wrapper.identifier ?? "").isEmpty,
                  let label = wrapper.label, !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  remaining.contains(where: { other in
                      other.offset != candidate.offset
                          && concreteLabeledControlTypes.contains(other.element.type)
                          && other.element.label == label
                          && rectContains(wrapper.rect, other.element.rect)
                  }) else { continue }
            collapsedIndices.insert(candidate.offset)
        }

        return matches.compactMap { match in
            collapsedIndices.contains(match.offset) ? nil : (node: match.element, index: match.offset)
        }
    }

    static func isTextInput(_ node: PhoneObservationNode) -> Bool {
        ["XCUIElementTypeTextField", "XCUIElementTypeTextView", "XCUIElementTypeSearchField"].contains(node.type)
    }

    static func validScreenBounds(_ observation: PhoneObservation) -> PhoneElementRect? {
        guard let bounds = observation.screenBounds,
              [bounds.x, bounds.y, bounds.width, bounds.height, bounds.x + bounds.width,
               bounds.y + bounds.height].allSatisfy(\.isFinite),
              bounds.width > 0, bounds.height > 0 else { return nil }
        return bounds
    }

    static func hasVisibleFrame(_ node: PhoneObservationNode, within bounds: PhoneElementRect) -> Bool {
        let frame = node.rect
        return node.depth > 0 && !node.covered && [frame.x, frame.y, frame.width, frame.height].allSatisfy(\.isFinite)
            && frame.width > 0 && frame.height > 0
            && frame.x < bounds.x + bounds.width && frame.y < bounds.y + bounds.height
            && frame.x + frame.width > bounds.x && frame.y + frame.height > bounds.y
    }

    /// Taps are resolved at the centre. A clipped leading edge can also
    /// belong to a recycled row that has already scrolled past the viewport.
    static func hasDecisionFrame(_ node: PhoneObservationNode, within bounds: PhoneElementRect) -> Bool {
        let frame = node.rect
        return hasVisibleFrame(node, within: bounds) && frame.y >= bounds.y
            && frame.x + frame.width / 2 >= bounds.x && frame.x + frame.width / 2 < bounds.x + bounds.width
            && frame.y + frame.height / 2 < bounds.y + bounds.height
    }

    private static func rectContains(_ parent: PhoneElementRect, _ child: PhoneElementRect) -> Bool {
        parent.x <= child.x && parent.y <= child.y
            && parent.x + parent.width >= child.x + child.width
            && parent.y + parent.height >= child.y + child.height
    }

    private static func center(of node: PhoneObservationNode, within bounds: PhoneElementRect,
                              fallsInside region: IOSPhoneGoalRegion?) -> Bool {
        guard let region else { return true }
        let frame = node.rect
        let x = (frame.x + frame.width / 2 - bounds.x) / bounds.width
        let y = (frame.y + frame.height / 2 - bounds.y) / bounds.height
        return x >= region.x && x <= region.x + region.width
            && y >= region.y && y <= region.y + region.height
    }
}
