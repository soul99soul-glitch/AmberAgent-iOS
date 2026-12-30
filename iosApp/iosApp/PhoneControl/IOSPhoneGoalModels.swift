import Foundation

struct IOSPhoneGoalRegion: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let width: Double
    let height: Double

    init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    func validate() throws {
        let values = [x, y, width, height]
        guard values.allSatisfy(\.isFinite),
              (0..<1).contains(x), (0..<1).contains(y),
              width > 0, width <= 1, height > 0, height <= 1,
              x + width <= 1, y + height <= 1 else {
            throw IOSPhoneGoalValidationError.invalid(
                "target region must be a finite rectangle inside normalized screen bounds."
            )
        }
    }
}

struct IOSPhoneGoalTarget: Codable, Equatable, Sendable {
    let label: String?
    let identifier: String?
    let type: String?
    let region: IOSPhoneGoalRegion?

    init(label: String? = nil, identifier: String? = nil, type: String? = nil,
         region: IOSPhoneGoalRegion? = nil) {
        self.label = label
        self.identifier = identifier
        self.type = type
        self.region = region
    }

    func validate() throws {
        guard label != nil || identifier != nil else {
            throw IOSPhoneGoalValidationError.invalid("A target needs an exact label or identifier.")
        }
        for value in [label, identifier].compactMap({ $0 }) {
            try IOSPhoneGoalValidationError.requireText(value, maximum: 512, field: "target label/identifier")
        }
        if let type {
            try IOSPhoneGoalValidationError.requireText(type, maximum: 128, field: "target type")
        }
        try region?.validate()
    }
}

struct IOSPhoneGoalExpectation: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case visible, enabled, absent
        case goalReached = "goal_reached"
        case valueEquals = "value_equals"
    }

    var requiresFullTree: Bool { kind == .absent || kind == .valueEquals }
    let kind: Kind
    let target: IOSPhoneGoalTarget?
    let value: String?
    let anchor: IOSPhoneGoalTarget?

    init(kind: Kind, target: IOSPhoneGoalTarget? = nil, value: String? = nil, anchor: IOSPhoneGoalTarget? = nil) {
        self.kind = kind
        self.target = target
        self.value = value
        self.anchor = anchor
    }

    func validate() throws {
        guard let target else {
            guard kind == .goalReached, value == nil, anchor == nil else {
                throw IOSPhoneGoalValidationError.invalid("Only goal_reached may omit target, and it accepts only kind.")
            }
            return
        }
        try target.validate()
        switch kind {
        case .goalReached: throw IOSPhoneGoalValidationError.invalid("goal_reached accepts only kind.")
        case .visible, .enabled:
            guard value == nil, anchor == nil else {
                throw IOSPhoneGoalValidationError.invalid("\(kind.rawValue) accepts only a target.")
            }
        case .absent:
            guard value == nil, let anchor, anchor != target else {
                throw IOSPhoneGoalValidationError.invalid("absent needs a distinct visible anchor and no value.")
            }
            try anchor.validate()
        case .valueEquals:
            guard let value, value.count <= 4_000, anchor == nil else {
                throw IOSPhoneGoalValidationError.invalid("value_equals needs a value of at most 4000 characters and no anchor.")
            }
        }
    }
}

struct IOSPhoneGoalActionSpec: Codable, Equatable, Sendable {
    enum Action: String, Codable, Sendable { case tap, type, swipe }
    enum Direction: String, Codable, Sendable { case up, down, left, right }

    let action: Action
    let target: IOSPhoneGoalTarget
    let text: String?
    let direction: Direction?

    init(action: Action, target: IOSPhoneGoalTarget, text: String? = nil, direction: Direction? = nil) {
        self.action = action
        self.target = target
        self.text = text
        self.direction = direction
    }

    func validate() throws {
        try target.validate()
        switch action {
        case .tap:
            guard text == nil, direction == nil else {
                throw IOSPhoneGoalValidationError.invalid("tap accepts only a target.")
            }
        case .type:
            guard let text, direction == nil, IOSPhoneTextSlot.isPlainText(text) else {
                throw IOSPhoneGoalValidationError.invalid("type needs text and does not accept a direction.")
            }
            try IOSPhoneGoalValidationError.requireText(text, maximum: 4_000, field: "text")
        case .swipe:
            guard direction != nil, text == nil else {
                throw IOSPhoneGoalValidationError.invalid("swipe needs a direction and does not accept text.")
            }
        }
    }
}

struct IOSPhoneSequenceStep: Codable, Equatable, Sendable {
    let pageAnchor: IOSPhoneGoalTarget
    let actions: [IOSPhoneGoalActionSpec]
    let expectation: IOSPhoneGoalExpectation
    let waitForStability: Bool

    enum CodingKeys: String, CodingKey {
        case actions, expectation
        case pageAnchor = "page_anchor"
        case waitForStability = "wait_for_stability"
    }

    init(pageAnchor: IOSPhoneGoalTarget, actions: [IOSPhoneGoalActionSpec],
         expectation: IOSPhoneGoalExpectation, waitForStability: Bool = false) {
        self.pageAnchor = pageAnchor
        self.actions = actions
        self.expectation = expectation
        self.waitForStability = waitForStability
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        pageAnchor = try container.decode(IOSPhoneGoalTarget.self, forKey: .pageAnchor)
        actions = try container.decode([IOSPhoneGoalActionSpec].self, forKey: .actions)
        expectation = try container.decode(IOSPhoneGoalExpectation.self, forKey: .expectation)
        waitForStability = try container.decodeIfPresent(Bool.self, forKey: .waitForStability) ?? false
    }

    func validate() throws {
        try pageAnchor.validate()
        try IOSPhoneGoalRequest.validateActions(actions)
        try expectation.validate()
    }
}

struct IOSPhoneTextSlot: Codable, Equatable, Sendable {
    let slotID: String
    let purpose: String
    let text: String

    enum CodingKeys: String, CodingKey {
        case slotID = "slot_id"
        case purpose, text
    }

    static func sensitive(_ value: String) -> Bool {
        let compact = value.lowercased().filter { !$0.isWhitespace && !"-_".contains($0) }
        return ["密码", "口令", "验证码", "动态码", "支付", "付款", "银行卡", "信用卡", "安全码",
                "apikey", "password", "passcode", "otp", "verificationcode", "payment", "creditcard", "cvv", "pin码", "pincode", "pinfield", "onetimecode"]
            .contains(where: compact.contains) || compact == "pin"
    }

    func validate() throws {
        try IOSPhoneGoalValidationError.requireText(purpose, maximum: 128, field: "purpose")
        try IOSPhoneGoalValidationError.requireText(text, maximum: 4000, field: "text")
        guard slotID.range(of: #"^[a-zA-Z0-9_-]{1,40}$"#, options: .regularExpression) != nil,
              ![slotID, purpose, text].contains(where: Self.sensitive),
              [slotID, purpose, text].allSatisfy({ IOSCredentialRedactor.redactCredentials($0) == $0 }),
              text.range(of: #"^\s*(?:\d[ -]?){4,8}\s*$|(?:\d[ -]?){13,19}"#, options: .regularExpression) == nil,
              [slotID, purpose, text].allSatisfy(Self.isPlainText) else {
            throw IOSPhoneGoalValidationError.invalid("输入槽仅支持非敏感普通文字，不能包含密码、验证码、支付信息或控制键。")
        }
    }

    static func isPlainText(_ value: String) -> Bool {
        !value.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
                || (0xE000...0xE0FF).contains($0.value)
        }
    }
}

struct IOSPhoneSubgoal: Codable, Equatable, Sendable {
    let description: String
    var completion: IOSPhoneGoalExpectation? = nil
}

struct IOSPhoneGoalRequest: Codable, Equatable, Sendable {
    /// Action budget per invocation. A liveness heartbeat keeps long goal runs alive,
    /// so the loop's own 180-second budget is the effective bound.
    static let defaultMaxSteps = 15
    static let maximumSteps = 30

    let goal: String
    let bundleID: String
    let pageAnchor: IOSPhoneGoalTarget?
    let actions: [IOSPhoneGoalActionSpec]
    let steps: [IOSPhoneSequenceStep]?
    let completion: IOSPhoneGoalExpectation
    let maxSteps: Int
    let usesLiveCandidates: Bool
    var subgoals: [IOSPhoneSubgoal] = []
    var forbiddenLabels: [String] = []
    var forbiddenActions: [IOSPhoneGoalActionSpec.Action] = []
    var textSlots: [IOSPhoneTextSlot] = []
    enum Scope: String, Codable, Sendable { case sameApp = "same_app", samePage = "same_page" }
    var controlScope: Scope { pageAnchor == nil ? .sameApp : .samePage }

    enum CodingKeys: String, CodingKey {
        case goal, actions, steps, completion, subgoals
        case forbiddenLabels = "forbidden_labels"
        case forbiddenActions = "forbidden_actions"
        case bundleID = "bundle_id"
        case pageAnchor = "page_anchor"
        case maxSteps = "max_steps"
        case textSlots = "text_slots"
        case controlScope = "control_scope"
    }

    init(goal: String, bundleID: String, actions: [IOSPhoneGoalActionSpec],
         completion: IOSPhoneGoalExpectation, maxSteps: Int = IOSPhoneGoalRequest.defaultMaxSteps,
         pageAnchor: IOSPhoneGoalTarget? = nil) {
        self.goal = goal
        self.bundleID = bundleID
        self.pageAnchor = pageAnchor
        self.actions = actions
        self.steps = nil
        self.completion = completion
        self.maxSteps = maxSteps
        self.usesLiveCandidates = false
    }

    init(goal: String, bundleID: String, steps: [IOSPhoneSequenceStep],
         completion: IOSPhoneGoalExpectation, maxSteps: Int? = nil) {
        self.goal = goal
        self.bundleID = bundleID
        self.pageAnchor = nil
        self.actions = []
        self.steps = steps
        self.completion = completion
        self.maxSteps = maxSteps ?? Self.defaultMaxSteps(for: steps)
        self.usesLiveCandidates = false
    }

    init(goal: String, bundleID: String, completion: IOSPhoneGoalExpectation,
         maxSteps: Int = IOSPhoneGoalRequest.defaultMaxSteps,
         pageAnchor: IOSPhoneGoalTarget? = nil, subgoals: [IOSPhoneSubgoal] = [],
         forbiddenLabels: [String] = [], forbiddenActions: [IOSPhoneGoalActionSpec.Action] = []) {
        self.goal = goal
        self.bundleID = bundleID
        self.pageAnchor = pageAnchor
        self.subgoals = subgoals
        self.forbiddenLabels = forbiddenLabels
        self.forbiddenActions = forbiddenActions
        self.actions = []
        self.steps = nil
        self.completion = completion
        self.maxSteps = maxSteps
        self.usesLiveCandidates = true
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        goal = try container.decode(String.self, forKey: .goal)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        pageAnchor = try container.decodeIfPresent(IOSPhoneGoalTarget.self, forKey: .pageAnchor)
        steps = try container.decodeIfPresent([IOSPhoneSequenceStep].self, forKey: .steps)
        actions = try container.decodeIfPresent([IOSPhoneGoalActionSpec].self, forKey: .actions) ?? []
        completion = try container.decode(IOSPhoneGoalExpectation.self, forKey: .completion)
        maxSteps = try container.decodeIfPresent(Int.self, forKey: .maxSteps)
            ?? steps.map(Self.defaultMaxSteps(for:)) ?? Self.defaultMaxSteps
        if container.contains(.subgoals) {
            subgoals = try container.decode([IOSPhoneSubgoal].self, forKey: .subgoals)
            guard !subgoals.isEmpty else { throw IOSPhoneGoalValidationError.invalid("subgoals 不能为空。") }
        }
        if container.contains(.forbiddenLabels) {
            forbiddenLabels = try container.decode([String].self, forKey: .forbiddenLabels)
        }
        if container.contains(.forbiddenActions) {
            forbiddenActions = try container.decode([IOSPhoneGoalActionSpec.Action].self, forKey: .forbiddenActions)
        }
        textSlots = try container.decodeIfPresent([IOSPhoneTextSlot].self, forKey: .textSlots) ?? []
        if let scope = try container.decodeIfPresent(Scope.self, forKey: .controlScope),
           scope == .samePage && pageAnchor == nil {
            throw IOSPhoneGoalValidationError.invalid("same_page requires page_anchor.")
        }
        usesLiveCandidates = !container.contains(.actions) && !container.contains(.steps)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(goal, forKey: .goal)
        try container.encode(bundleID, forKey: .bundleID)
        try container.encodeIfPresent(pageAnchor, forKey: .pageAnchor)
        if let steps { try container.encode(steps, forKey: .steps) }
        else if !usesLiveCandidates { try container.encode(actions, forKey: .actions) }
        try container.encode(completion, forKey: .completion)
        if !subgoals.isEmpty { try container.encode(subgoals, forKey: .subgoals) }
        if !forbiddenLabels.isEmpty { try container.encode(forbiddenLabels, forKey: .forbiddenLabels) }
        if !forbiddenActions.isEmpty { try container.encode(forbiddenActions, forKey: .forbiddenActions) }
        if !textSlots.isEmpty { try container.encode(textSlots, forKey: .textSlots) }
        try container.encode(maxSteps, forKey: .maxSteps)
    }

    func validate() throws {
        try IOSPhoneGoalValidationError.requireText(goal, maximum: 1_000, field: "goal")
        try IOSPhoneGoalValidationError.requireText(bundleID, maximum: 255, field: "bundle_id")
        guard bundleID.rangeOfCharacter(from: .whitespacesAndNewlines) == nil else {
            throw IOSPhoneGoalValidationError.invalid("bundle_id cannot contain whitespace.")
        }
        guard (1...Self.maximumSteps).contains(maxSteps) else {
            throw IOSPhoneGoalValidationError.invalid("max_steps must be 1–\(Self.maximumSteps).")
        }
        if let pageAnchor {
            guard steps == nil else {
                throw IOSPhoneGoalValidationError.invalid("Root page_anchor cannot be combined with ordered steps.")
            }
            try pageAnchor.validate()
        }
        if let steps {
            guard actions.isEmpty, (1...12).contains(steps.count) else {
                throw IOSPhoneGoalValidationError.invalid("Provide either actions or 1–12 ordered steps.")
            }
            for step in steps { try step.validate() }
        } else if !usesLiveCandidates {
            try Self.validateActions(actions)
        }
        guard subgoals.count <= Self.maximumSteps, subgoals.isEmpty || usesLiveCandidates else {
            throw IOSPhoneGoalValidationError.invalid("subgoals 仅用于动态目标，最多 30 项，不能与 actions 或 steps 混用。")
        }
        for step in subgoals {
            try IOSPhoneGoalValidationError.requireText(step.description, maximum: 256, field: "subgoal description")
            guard step.completion?.kind != .goalReached, step.completion != nil || step.intent != .other else {
                throw IOSPhoneGoalValidationError.invalid("子目标需要能在本机验证的完成条件。")
            }
            try step.completion?.validate()
        }
        guard forbiddenLabels.count <= 32, forbiddenActions.count <= 3 else {
            throw IOSPhoneGoalValidationError.invalid("最多提供 32 个禁用标签和 3 种禁用动作。")
        }
        for label in forbiddenLabels {
            try IOSPhoneGoalValidationError.requireText(label, maximum: 128, field: "forbidden_labels")
        }
        guard textSlots.count <= 4, Set(textSlots.map(\.slotID)).count == textSlots.count,
              usesLiveCandidates || textSlots.isEmpty else {
            throw IOSPhoneGoalValidationError.invalid("动态目标最多允许四个不重名的输入槽。")
        }
        try textSlots.forEach { try $0.validate() }
        try completion.validate()
    }

    /// Ordered steps keep room for in-call recovery when the screen deviates from the plan.
    static func defaultMaxSteps(for steps: [IOSPhoneSequenceStep]) -> Int {
        min(maximumSteps, max(steps.count, defaultMaxSteps))
    }

    static func validateActions(_ actions: [IOSPhoneGoalActionSpec]) throws {
        guard (1...12).contains(actions.count) else {
            throw IOSPhoneGoalValidationError.invalid("Provide 1–12 candidate actions.")
        }
        for (index, action) in actions.enumerated() {
            try action.validate()
            guard !actions[..<index].contains(action) else {
                throw IOSPhoneGoalValidationError.invalid("Candidate actions cannot contain identical duplicates.")
            }
        }
    }
}

enum IOSPhoneGoalValidationError: LocalizedError {
    case invalid(String)

    var errorDescription: String? {
        switch self { case .invalid(let message): return message }
    }

    static func requireText(_ value: String, maximum: Int, field: String) throws {
        guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, value.count <= maximum else {
            throw Self.invalid("\(field) must contain 1–\(maximum) characters.")
        }
    }
}
