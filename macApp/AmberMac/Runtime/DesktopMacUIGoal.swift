import AppKit
import Vision

struct MacUITextSlot: Sendable {
    let id: String
    let purpose: String
    let text: String

    init(_ raw: [String:String]) throws {
        guard raw.count == 3, let id = raw["slot_id"], let purpose = raw["purpose"], let text = raw["text"],
              id.count <= 40, purpose.count <= 150, text.count <= 500,
              raw.values.allSatisfy({ !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil && Self.safe($0) })
        else { throw MacUIError.invalid_args }
        self.id = id
        self.purpose = purpose
        self.text = text
    }

    static func safe(_ value: String) -> Bool {
        !["password","passcode","密码","口令","验证码","otp","cvv","信用卡","密钥","secret","token","支付码","pin code"]
            .contains { value.localizedCaseInsensitiveContains($0) } && DesktopHistoryRedaction.redact(value) == value
    }
}

extension MacUIFrame {
    var visibleLabels: Set<String> { Set(tree.rows.map(\.node.label).filter { !$0.isEmpty }) }
    var fingerprint: String {
        tree.rows.compactMap { row -> String? in
            let node = row.node
            guard !["AXScrollBar","AXStatusItem","AXClock","AXProgressIndicator"].contains(node.role),
                  node.label.range(of: #"^\d{1,2}:\d\d(:\d\d)?$"#, options: .regularExpression) == nil else { return nil }
            return "\(node.role)|\(node.label)|\(node.selected)|\(node.enabled)|\(node.focused)"
        }.joined(separator: "\n")
    }

    var needsMarks: Bool {
        let names = tree.rows.filter { $0.node.actions.contains(kAXPressAction) }.map(\.node.label).filter { !$0.isEmpty }
        return names.count < 12 || Set(names).count < names.count || canvas != nil
    }

    var canvas: CGRect? {
        tree.rows.compactMap { row -> CGRect? in
            guard ["AXImage","AXCanvas","AXGroup","AXWebArea"].contains(row.node.role),
                  let rect = row.node.bounds?.intersection(region), rect.width * rect.height > region.width * region.height * 0.35
            else { return nil }
            return rect
        }.first
    }

    // Source pixels have passed the host's secure-field mask. OCR runs before drawing the marks.
    func marks(_ masked: CGImage) -> (Data?, [(String, CGPoint)]) {
        guard maskCoverage == "complete" else { return (nil, []) }
        let scale = min(1, 896 / CGFloat(max(masked.width, masked.height)))
        let width = Int(CGFloat(masked.width) * scale), height = Int(CGFloat(masked.height) * scale)
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { return (nil, []) }
        ctx.draw(masked, in: CGRect(x: 0, y: 0, width: width, height: height))
        let roi = canvas ?? region
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .fast
        request.usesLanguageCorrection = false
        request.regionOfInterest = CGRect(x: (roi.minX-region.minX)/region.width, y: (region.maxY-roi.maxY)/region.height,
                                          width: roi.width/region.width, height: roi.height/region.height)
        if let image = ctx.makeImage() { try? VNImageRequestHandler(cgImage: image).perform([request]) }
        let ocr = (request.results ?? []).prefix(32).compactMap { result -> (String, CGPoint)? in
            guard let value = result.topCandidates(1).first?.string, MacUITextSlot.safe(value) else { return nil }
            let box = result.boundingBox
            let point = CGPoint(x: box.midX * region.width, y: (1 - box.midY) * region.height)
            let absolute = CGPoint(x: region.minX + point.x, y: region.minY + point.y)
            guard !tree.masks.contains(where: { $0.contains(absolute) }) else { return nil }
            return (String(value.prefix(120)), point)
        }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
        for row in tree.rows {
            guard let rect = row.node.bounds?.intersection(region), !rect.isEmpty else { continue }
            let point = CGPoint(x: min(CGFloat(width)-28, (rect.minX-region.minX)*CGFloat(width)/region.width),
                                y: max(0, (region.maxY-rect.minY)*CGFloat(height)/region.height-13))
            (row.ref as NSString).draw(at: point, withAttributes: [.font:NSFont.boldSystemFont(ofSize: 10),
                .foregroundColor:NSColor.white,.backgroundColor:NSColor.systemBlue])
        }
        let data = ctx.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor:0.55]) }
        return (data, ocr)
    }
}

struct DesktopMacUIGoal {
    struct Candidate {
        let description: String
        let request: String
        var slot: String?
        var ref: String?
    }
    var slots: [MacUITextSlot]

    func candidates(_ frame: MacUIFrame, watchdog: DeterministicLoopWatchdog? = nil) throws -> [String:Candidate] {
        var choices = [String:Candidate]()
        let screen = frame.fingerprint
        for row in frame.tree.rows where row.node.enabled && !row.node.secure && !row.node.hidden && row.node.actionsKnown {
            guard let bounds = row.node.bounds else { continue }
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            guard frame.region.contains(center), !frame.tree.masks.contains(where: { $0.contains(center) }) else { continue }
            func add(_ action: String, _ fields: [String:Any] = [:], slot: MacUITextSlot? = nil) throws {
                guard choices.count < 60 else { return }
                if action == "click", watchdog?.isIneffective(screenFingerprint: screen,
                    actionKey: DesktopMacUITools.Plan.clickKey(node: row.node, point: nil)) == true { return }
                var args = fields
                args["action"] = action
                args["snapshot_id"] = frame.id
                args["target"] = ["ref":row.ref]
                let label = String(DesktopHistoryRedaction.redact(row.node.label).prefix(48))
                var description = "\(action) \(row.ref) \(row.node.role)"
                if !label.isEmpty { description += " " + String(reflecting: label) }
                if let slot { description += " slot " + slot.purpose }
                if let dy = fields["dy"] { description += " dy=\(dy)" }
                choices["a\(choices.count + 1)"] = try Candidate(description: description,
                    request: DesktopMacUITools.json(args), slot: slot?.id, ref: row.ref)
            }
            if row.node.editable && MacUITextSlot.safe(row.node.label) {
                for slot in slots { try add("type", ["text":slot.text], slot: slot) }
            }
            if row.node.actions.contains(kAXPressAction) || ["AXButton","AXTab","AXRow","AXLink"].contains(row.node.role) { try add("click") }
            if ["AXScrollArea","AXTable","AXList","AXWebArea"].contains(row.node.role) {
                try add("scroll", ["dy":480])
                try add("scroll", ["dy":-480])
            }
        }
        return choices
    }

    @MainActor mutating func next(service: DesktopMacUIService, frame: MacUIFrame, flow: DesktopMacUIFlow, progress: DesktopMacUIFlow.Progress,
                                 requireImage: Bool = false) async throws
        -> (answer: SharedGUIDecisionLoopCore.Decision, request: String?) {
        guard let decision = service.decision, service.verifyPeer == nil, decision.reason == nil else { throw MacUIError.decision_unavailable }
        try service.checkStep()
        let generation = decision.generation
        var choices = try candidates(frame, watchdog: progress.watchdog)
        var image: Data?
        var lines = frame.lines(prioritizing: Set(choices.values.compactMap(\.ref)))
        if decision.screenshots, decision.provider.supportsImages, requireImage || frame.needsMarks, frame.maskCoverage == "complete",
           CGPreflightScreenCaptureAccess() {
            guard service.isCurrent(frame) else { throw MacUIError.target_changed }
            let capture: (CGImage, CGFloat)?
            if !requireImage, let existing = frame.image { capture = (existing, frame.scale) } else { capture = try? await service.capture(frame) }
            if let (masked, scale) = capture {
                let result = try await MacAX.perform { frame.marks(masked) }
                image = result.0
                lines += "\nOCR:\n" + result.1.map { String(reflecting: $0.0) }.joined(separator: "\n")
                if image != nil, service.canPerform(.l3), !result.1.isEmpty {
                    try service.retainForHitTest(masked, scale: scale, snapshot: frame.id)
                    let screen = frame.fingerprint
                    for (text, point) in result.1 where choices.count < 60 {
                        let absolute = CGPoint(x: frame.region.minX + point.x, y: frame.region.minY + point.y)
                        let key = DesktopMacUITools.Plan.clickKey(node: nil, point: absolute)
                        if progress.watchdog.isIneffective(screenFingerprint: screen, actionKey: key) { continue }
                        let target: [String:Any] = ["space":"pt","x":point.x,"y":point.y]
                        let raw = try DesktopMacUITools.json(["action":"click","snapshot_id":frame.id,"target":target])
                        choices["a\(choices.count + 1)"] = Candidate(description: "click OCR " + String(reflecting: text), request: raw)
                    }
                }
            }
        }
        if requireImage && image == nil { throw GUIHandbackReason.handback }
        if service.canPerform(.l3), frame.tree.rows.contains(where: { $0.node.focused && $0.node.editable }), choices.count < 60 {
            let raw = try DesktopMacUITools.json(["action":"hotkey","snapshot_id":frame.id,"key":"return"])
            choices["a\(choices.count + 1)"] = Candidate(description: "return on focused input, only if goal explicitly requests submit", request: raw)
        }
        try await service.verifyAccess()
        try service.checkStep()
        guard generation == decision.generation, service.frame?.id == frame.id, image == nil || CGPreflightScreenCaptureAccess() else { throw MacUIError.target_changed }
        let start = ContinuousClock.now
        defer { service.metrics.decideMs += start.elapsedMs }
        guard service.isCurrent(frame) else { throw MacUIError.target_changed }
        service.metrics.decisionRequests += 1
        service.call.route = decision.provider.rawValue
        service.call.candidates = choices.count
        service.call.imageSent = image != nil
        service.call.confidence = nil
        let semantic = flow.completion.kind == .goal_reached
        let goal = flow.goal + "\nCompletion: " + flow.completion.kind.rawValue + " " + flow.completion.label
        let answer: SharedGUIDecisionLoopCore.Decision
        do {
            answer = try await decision.choose(goal: goal, lines: lines, candidates: choices.mapValues { $0.description },
                                               semantic: semantic, image: image, recentSteps: progress.recentSteps, localAutonomy: service.canPerform(.l3),
                                               confidence: { score in
                service.call.confidence = score < 0.60 ? "below_060" : score < 0.85 ? "060_to_085" : "085_plus"
            })
        } catch { throw MacUIError.decision_unavailable }
        try service.checkStep()
        if decision.mode == .shadow { return (answer, nil) }
        guard service.isCurrent(frame) else { throw MacUIError.target_changed }
        guard decision.active, service.frame?.id == frame.id else { throw MacUIError.decision_unavailable }
        if case .select(let id) = answer.action {
            guard let choice = choices[id] else { throw GUIHandbackReason.invalidAnswer }
            if let slot = choice.slot { slots.removeAll { $0.id == slot } }
            return (answer, choice.request)
        }
        return (answer, nil)
    }
}

extension MacUIFrame {
    func hasNewEvidence(comparedTo previous: MacUIFrame) -> Bool {
        guard let window, window == previous.window, root != nil, root == previous.root, !tree.truncated,
              !tree.trimmed, !tree.blockImage, !tree.rows.isEmpty else { return false }
        return previous.tree.truncated || previous.tree.trimmed || fingerprint != previous.fingerprint
    }
}
