import AmberPhoneControl
import Foundation

/// Per-invocation prohibitions. Match actual AX metadata, never the candidate's
/// generated prose (which can also contain neighbouring labels).
struct IOSPhoneGoalRestrictions {
    private let actions: [IOSPhoneGoalActionSpec.Action]
    var isEmpty: Bool { actions.isEmpty && labels.isEmpty }
    private let labels: Set<String>
    private let excludesEpisodes: Bool

    init(_ request: IOSPhoneGoalRequest) {
        actions = request.forbiddenActions
        var names = Set(request.forbiddenLabels.map(Self.normalize))
        // Accept explicit negative imperatives only. Free-form constraints should
        // use forbidden_labels for unambiguous control names.
        for match in request.goal.matches(of: /(?:不要|禁止|不许|不得|勿|不)(?:点击|点开|点|打开|进入)\s*([^，,。；;！!\n]+)/) {
            for word in match.1.split(whereSeparator: { "、/或和".contains($0) }) {
                let label = Self.normalize(String(word))
                if !label.isEmpty { names.insert(label) }
                if label.hasPrefix("播放") { names.insert("播放") }
            }
        }
        for match in request.goal.matches(of: /(?:不要|禁止|不得|不许|勿|不)(播放|订阅|点赞|评论|购买)/) {
            names.insert(String(match.1))
        }
        excludesEpisodes = !names.isDisjoint(with: ["节目", "单集", "episode"])
        if excludesEpisodes { names.formUnion(["节目", "单集", "episode"]) }
        labels = names
    }

    private static func normalize(_ value: String) -> String {
        value.lowercased().filter { !$0.isWhitespace && !"「」“”\"'《》".contains($0) }
    }

    private func matches(_ value: String?) -> Bool {
        guard let value, !labels.isEmpty else { return false }
        let text = Self.normalize(value)
        return labels.contains(where: text.contains)
            || (labels.contains("播放") && text.hasPrefix("play"))
            || (excludesEpisodes && text.contains(/榜[，,、]?第[0-9一二三四五六七八九十]+[个名条][，,、]/))
    }

    func allows(_ candidate: IOSPhoneGoalLoop.Candidate, in observation: PhoneObservation) -> Bool {
        guard !actions.contains(candidate.spec.action) else { return false }
        guard !labels.isEmpty else { return true }
        guard let index = candidate.nodeIndex else { return !matches(candidate.spec.target.label) }
        let nodes = observation.nodes
        func blocked(_ node: PhoneObservationNode) -> Bool {
            matches(node.label) || matches(node.identifier) || matches(node.value)
        }
        let node = nodes[index]
        guard !blocked(node) else { return false }
        guard candidate.spec.action == .tap else { return true }
        // A row can expose the same tap through a parent cell and its title.
        var depth = node.depth
        for parent in nodes[..<index].reversed() where parent.depth < depth {
            depth = parent.depth
            if IOSPhoneGoalVerification.concreteLabeledControlTypes.contains(parent.type)
                || (depth > 0 && ["XCUIElementTypeCell", "XCUIElementTypeOther"].contains(parent.type)) {
                if blocked(parent) { return false }
            }
            if depth == 0 { break }
        }
        for child in nodes[(index + 1)...] {
            if child.depth <= node.depth { break }
            if !child.covered && blocked(child) { return false }
        }
        return true
    }
}

extension IOSPhoneSubgoal {
    enum Intent: Equatable {
        case swipe(PhoneSwipeDirection)
        case back
        case tap(String)
        case other
    }

    private var instruction: String {
        description.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "，。；！？、,.!?;")))
    }

    var intent: Intent {
        let text = instruction
        if text.hasPrefix("上滑") || text.hasPrefix("向上滑") { return .swipe(.up) }
        if text.hasPrefix("下滑") || text.hasPrefix("向下滑") { return .swipe(.down) }
        if text.hasPrefix("返回") || text.lowercased() == "back" { return .back }
        if let match = text.wholeMatch(of: /(?:点击|进入|打开)\s*[「“]?([^，,。；;、→「」“”]+)[」”]?/) {
            return .tap(String(match.1))
        }
        return .other
    }

    static func backButton(_ label: String?) -> Bool {
        guard let label else { return false }
        return ["返回", "返回目录", "返回分类目录", "返回上一级", "上一步", "back"].contains(label.lowercased())
    }

    func accepts(_ candidate: IOSPhoneGoalLoop.Candidate, screen: IOSPhoneGoalProgress.Screen) -> Bool {
        switch intent {
        case .swipe(let direction):
            guard case .swipe(_, let actual) = candidate.action, actual == direction else { return false }
            if completion == nil, let title = instruction.wholeMatch(of: /(?:上滑|下滑)浏览[「“]?([^」”]+)[」”]?/) {
                return screen.text.contains(String(title.1))
            }
            return true
        case .back:
            return candidate.spec.action == .tap && Self.backButton(candidate.spec.target.label)
        case .tap(let name):
            return candidate.spec.action == .tap && (completion != nil || candidate.spec.target.label == name)
        case .other:
            return completion != nil
        }
    }
}

@MainActor
extension IOSPhoneSubgoal {
    func verified(before: PhoneObservation, after: PhoneObservation,
                  from: IOSPhoneGoalProgress.Screen, to: IOSPhoneGoalProgress.Screen) -> Bool {
        guard before.observationID != after.observationID, !to.loading,
              !IOSPhoneGoalLoop.hasAlert(after), after.screenStability?.isSettled != false else { return false }
        if let completion {
            guard IOSPhoneGoalVerification.evaluate(expectation: completion, before: before, after: after).status == .satisfied
            else { return false }
            if IOSPhoneGoalVerification.evaluate(expectation: completion, before: nil, after: before).status == .satisfied {
                guard let target = completion.target, hasNewMatch(target, before: before, after: after) else { return false }
            }
            if intent == .other { return true }
        }
        guard from.fingerprint != to.fingerprint, !after.nodes.isEmpty else { return false }
        switch intent {
        case .swipe: return !to.text.subtracting(from.text).isEmpty
        case .back: return completion != nil || !to.text.subtracting(from.text).isEmpty
        case .tap(let name):
            if completion != nil { return true }
            // AX can assign a ref even to a page heading. Require new target
            // evidence (role or location), not just a still-visible directory row.
            return to.text.contains(name) && hasNewMatch(.init(label: name), before: before, after: after)
        case .other: return false
        }
    }

    private func hasNewMatch(_ target: IOSPhoneGoalTarget, before: PhoneObservation, after: PhoneObservation) -> Bool {
        let old = IOSPhoneGoalVerification.matchingNodes(target: target, in: before)
        return IOSPhoneGoalVerification.matchingNodes(target: target, in: after).contains { node in
            !old.contains { $0.type == node.type && $0.rect == node.rect && $0.identifier == node.identifier }
        }
    }

    func localTap(_ candidates: [IOSPhoneGoalLoop.Candidate], on observation: PhoneObservation) -> String? {
        let exact: [IOSPhoneGoalLoop.Candidate]
        if case .tap(let name) = intent {
            exact = candidates.filter { $0.spec.target.label == name }
        } else {
            exact = candidates
        }
        guard !observation.truncated, !IOSPhoneGoalLoop.hasAlert(observation),
              exact.count == 1, let candidate = exact.first, !candidate.requiresDecision,
              case .tap = candidate.action, let index = candidate.nodeIndex,
              intent != .other, let label = observation.nodes[index].label,
              ["XCUIElementTypeButton", "XCUIElementTypeTabBarItem", "XCUIElementTypeTab"].contains(observation.nodes[index].type),
              IOSPhoneGoalVerification.matchingNodes(target: .init(label: label), in: observation).count == 1,
              IOSPhoneActionRisk.assess(candidate.action, on: observation) == .reuse,
              !IOSPhoneGoalLoop.describesFinalCommit(label),
              !["播放", "订阅", "点赞", "评论", "关注", "取消", "确认"].contains(where: label.contains) else { return nil }
        return candidate.id
    }
}
