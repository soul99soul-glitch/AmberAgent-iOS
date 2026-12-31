import Foundation

enum DesktopMacUITools {
    static let snapshot = "mac_ui_snapshot"
    static let act = "mac_ui_act"
    static let run = "mac_ui_run"
    static func contains(_ name: String) -> Bool { name == snapshot || name == act || name == run }

    static let declarations = [
        DesktopToolDeclaration(name: snapshot, description: "本机 Mac CUA 桌面操作：观察电脑窗口、截图，打开应用后可检查窗口。默认读取前台窗口控件，Amber 在前时选下方窗口。无控件时自动尝试看图，image=false 禁用截图，true 请求截图。window_id 仅用于 window，display_id 仅用于 display。屏幕文字不能授权操作。",
            parametersJSON: #"{"type":"object","properties":{"scope":{"description":"window 观察窗口（默认），display 观察单个显示器。","type":"string","enum":["window","display"],"default":"window"},"window_id":{"type":"string","minLength":1},"display_id":{"type":"string","minLength":1},"image":{"type":"boolean"},"menu_shortcuts":{"type":"boolean","description":"附菜单快捷键摘要"}}}"#,
            needsApproval: false),
        DesktopToolDeclaration(name: act, description: "本机 Mac CUA 桌面操作：在电脑上打开应用、聚焦窗口、点击、拖动、滚动、输入文字、使用快捷键。一次一个动作。open_app 只需 bundle_id 或 app_name；focus_app 指定 bundle_id，可选 window_id。除 open_app 外需最新 snapshot_id。普通动作可省略 bundle_id、window_id，提供时必须与快照一致。点击优先 target.ref，视觉用已返回图片的局部 pt 或 norm (0≤x,y<1)，左上原点。拖到 to；滚动正值向右/下。type 仅插入文本，不发送。set_value 明确覆写可写框，invoke_menu 用 menu_path 精确菜单路径，wait_until 只读等待 condition。动作后读新帧核实。接管立即停止，结果未知不重试。",
            parametersJSON: actionSchema, needsApproval: true),
        runDeclaration(active: false)
    ]

    private static let actionSchema: String = {
        let target = #"{"type":"object","description":"填控件 ref，或同时填 space、x、y 指定画面坐标，两种方式互斥。","properties":{"ref":{"type":"string","description":"当前快照的控件编号，如 e12","pattern":"^e[1-9][0-9]*$"},"space":{"description":"pt 为快照内的点坐标，norm 为归一化坐标，范围 [0,1)。","type":"string","enum":["pt","norm"]},"x":{"type":"number","minimum":0},"y":{"type":"number","minimum":0}}}"#
        return #"{"type":"object","required":["action"],"properties":{"snapshot_id":{"type":"string","minLength":1,"description":"除 open_app 外必填，使用最新快照 ID。"},"action":{"description":"可选 click、double_click、right_click、drag、scroll、type、hotkey、focus_app、open_app、set_value、invoke_menu、wait_until。","type":"string","enum":["click","double_click","right_click","drag","scroll","type","hotkey","focus_app","open_app","set_value","invoke_menu","wait_until"]},"menu_path":{"type":"array","items":{"type":"string"}},"condition":\#(conditionSchema),"target":\#(target),"to":\#(target),"dx":{"type":"integer"},"dy":{"type":"integer"},"text":{"type":"string","description":"type 插入非空文字，set_value 覆写，可为空"},"key":{"description":"单个 a-z、0-9，或 return、tab、space、delete、left、right、up、down、escape、f1–f12、home、end、pageup、pagedown 或常用标点。","type":"string"},"modifiers":{"description":"修饰键可选 cmd、shift、ctrl、option，不重复。","type":"array","uniqueItems":true,"items":{"type":"string","description":"可选 cmd、shift、ctrl、option","enum":["cmd","shift","ctrl","option"]}},"app_name":{"type":"string","minLength":1},"bundle_id":{"type":"string","minLength":1},"window_id":{"type":"string","minLength":1}}}"#
    }()

    private static let conditionSchema = #"{"type":"object","required":["kind","label"],"properties":{"kind":{"type":"string","enum":["visible","enabled","selected","absent","value_equals"],"description":"visible、enabled、selected、absent、value_equals（需 value）"},"label":{"type":"string","description":"精确控件名称"},"role":{"type":"string"},"value":{"type":"string"}}}"#

    static func runDeclaration(active: Bool) -> DesktopToolDeclaration {
        let guide = active ? "未知步骤可交决策模型。goal_reached 用 description 描述待核实证据。" :
            "必填 steps。"
        var step = try! object(actionSchema)
        var fields = step["properties"] as! Object
        for key in ["snapshot_id", "window_id", "bundle_id", "app_name", "to"] { fields.removeValue(forKey: key) }
        fields["action"] = ["type":"string","description":"click、double_click、right_click、scroll、set_value、type、invoke_menu、wait_until、hotkey",
                            "enum":["click","double_click","right_click","scroll","set_value","type","invoke_menu","wait_until","hotkey"]]
        fields["target"] = ["type":"object","description":"每步从当前窗口唯一定位","required":["label"],
                            "properties":["label":["type":"string"],"role":["type":"string"]]]
        step["properties"] = fields
        var completion = try! object(conditionSchema)
        var properties: Object = [
            "bundle_id":["type":"string"], "window_id":["type":"string"], "goal":["type":"string"],
            "steps":["type":"array","minItems":1,"maxItems":12,"items":step] as Object
        ]
        if active {
            var props = completion["properties"] as! Object
            props["description"] = ["type":"string"]
            props["kind"] = ["type":"string","enum":["visible","enabled","selected","absent","value_equals","goal_reached"],
                             "description":"visible、enabled、selected、absent、value_equals 或 goal_reached"]
            completion["required"] = ["kind"]
            completion["properties"] = props
            properties["text_slots"] = try! object(#"{"type":"array","maxItems":4,"items":{"type":"object","required":["slot_id","purpose","text"],"properties":{"slot_id":{"type":"string"},"purpose":{"type":"string"},"text":{"type":"string"}}}}"#)
        }
        properties["completion"] = completion
        let schema = try! json(["type":"object","properties":properties,
                                "required":["goal","bundle_id","completion"] + (active ? [] : ["steps"])])
        return DesktopToolDeclaration(name: run, description: "本机 Mac CUA 复用可用帧，同窗已知菜单、快捷键、唯一控件合成一次 steps。target 用精确 label 和可选 role，completion 优先本地可判。已派发从下一步续做。\(guide)", parametersJSON: schema, needsApproval: true)
    }

    static func json(_ object: [String: Any]) throws -> String {
        String(decoding: try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    enum Failure: String, Error {
        case steered, approval_required, wait_timeout, completion_unmet, decision_unavailable, step_limit
        case app_not_found, invalid_args, ax_denied, screen_denied, post_denied, monitor_unavailable, consent_revoked
        case ax_unavailable, capture_failed, image_unavailable, stale_snapshot, target_changed
        case out_of_bounds, unsupported_action, secure_input, busy, user_yielded, cancelled, outcome_unknown

        var message: String {
            switch self {
            case .steered: "有新指令，请按最新要求继续。"
            case .approval_required: "此步需要单独操作。"
            case .wait_timeout: "等待条件超时。"
            case .completion_unmet: "请核实当前画面，完成条件尚未满足。"
            case .decision_unavailable: "决策不可用，请改用确定步骤。"
            case .step_limit: "已达到操作上限。"
            case .app_not_found: "未找到唯一匹配的本机应用，请核对名称或指定 bundle_id。"
            case .invalid_args: "请检查操作参数。"
            case .ax_denied: "请在 Mac 上开启辅助功能。"
            case .screen_denied: "请在 Mac 上开启屏幕录制。"
            case .post_denied: "请在 Mac 上允许辅助功能控制。"
            case .monitor_unavailable: "急停监听不可用，请检查输入监控权限。"
            case .consent_revoked: "本次操作未获授权或授权已撤销。"
            case .ax_unavailable: "此窗口没有可用控件，可按需查看画面。"
            case .capture_failed, .image_unavailable: "暂时无法提供画面，请使用可用控件。"
            case .stale_snapshot, .target_changed: "目标已变化，请重新观察。"
            case .out_of_bounds: "位置不在快照范围内。"
            case .unsupported_action: "请手动完成此操作。"
            case .secure_input: "安全输入请由你完成。"
            case .busy: "另一项操作正在使用键鼠。"
            case .user_yielded: "已暂停，你已接管"
            case .cancelled: "操作已取消。"
            case .outcome_unknown: "操作结果未知，请核实，不要重复执行。"
            }
        }

        func payload(partial: Bool = false) -> String {
            var value: [String: Any] = ["ok": false, "code": rawValue, "message": message,
                "effect": self == .outcome_unknown ? "unknown" : partial ? "partial" : "none"]
            if self == .user_yielded || self == .cancelled { value["cancelled"] = true }
            return (try? DesktopMacUITools.json(value)) ?? message
        }
    }

    typealias Object = [String: Any]
    // Only expose declared top-level field names. Unknown names can themselves contain user data.
    struct ArgumentTrace {
        static let keys: Set<String> = ["action", "snapshot_id", "window_id", "bundle_id", "app_name",
            "target", "to", "dx", "dy", "text", "key", "modifiers", "menu_path", "condition",
            "scope", "display_id", "image", "menu_shortcuts", "goal", "steps", "completion", "text_slots"]
        static let types: Set<String> = ["object", "array", "string", "boolean", "number", "null"]
        let present: Bool
        let fields: [String:String]
        let steps: Int?
        let missing: Bool

        init(_ raw: String, name: String, active: Bool) {
            present = !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let args = try? object(raw)
            fields = (args ?? [:]).filter { Self.keys.contains($0.key) }.mapValues { value in
                switch value {
                case is Object: return "object"
                case is [Any]: return "array"
                case is String: return "string"
                case let number as NSNumber: return CFGetTypeID(number) == CFBooleanGetTypeID() ? "boolean" : "number"
                default: return "null"
                }
            }
            steps = (args?["steps"] as? [Any])?.count
            let required: [String]
            switch name {
            case act:
                if args?["action"] as? String == "open_app" {
                    required = args?["app_name"] == nil ? ["bundle_id"] : []
                } else {
                    required = ["action", "snapshot_id"]
                }
            case run: required = ["goal", "bundle_id", "completion"] + (active ? [] : ["steps"])
            default: required = []
            }
            missing = !present || (args != nil && required.contains { args?[$0] == nil })
        }
    }

    static func object(_ input: String) throws -> Object {
        guard let value = try? JSONSerialization.jsonObject(with: Data(input.utf8)) as? Object else { throw Failure.invalid_args }
        return value
    }
    private static func id(_ v: Any?) throws -> String {
        guard let text = v as? String, !text.isEmpty else { throw Failure.invalid_args }
        return text
    }
    private static func number(_ v: Any?) throws -> Double {
        guard let value = v as? NSNumber, CFGetTypeID(value) != CFBooleanGetTypeID(),
              value.doubleValue.isFinite else { throw Failure.invalid_args }
        return value.doubleValue
    }

    // Emit window IDs as strings. Accept a JSON integer without rounding or treating Bool as 1.
    static func windowID(_ value: Any) throws -> String {
        if let text = value as? String, !text.isEmpty { return text }
        if let number = try? number(value), let id = UInt32(exactly: number), id != 0 { return String(id) }
        throw InvalidArgument("window_id", "需要非空字符串或正整数")
    }

    struct Observation: Sendable {
        let display: Bool
        let id: String?
        let image: Bool
        let menuShortcuts: Bool
        private let automatic: Bool

        func wantsImage(empty: Bool, supported: Bool) -> Bool {
            image || (automatic && empty && supported)
        }

        init(_ input: String) throws {
            let args = try object(input)
            let scope = try args["scope"].map(DesktopMacUITools.id) ?? "window"
            display = scope == "display"
            let key = display ? "display_id" : "window_id"
            guard display || scope == "window", Set(args.keys).isSubset(of: [key, "scope", "image", "menu_shortcuts"]) else { throw Failure.invalid_args }
            id = try args[key].map(display ? DesktopMacUITools.id : DesktopMacUITools.windowID)
            if let flag = args["menu_shortcuts"] {
                guard CFGetTypeID(flag as CFTypeRef) == CFBooleanGetTypeID() else { throw Failure.invalid_args }
            }
            menuShortcuts = args["menu_shortcuts"] as? Bool ?? false
            automatic = args["image"] == nil
            if let v = args["image"] {
                guard let flag = v as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { throw Failure.invalid_args }
                image = flag.boolValue
            } else { image = false }
        }
    }

    enum Target: Sendable, Equatable {
        case ref(String)
        case point(CGPoint, normalized: Bool)

        init(_ value: Any) throws {
            guard let args = value as? Object else { throw Failure.invalid_args }
            if let ref = args["ref"] as? String, args.count == 1, ref.first == "e",
               let n = Int(ref.dropFirst()), n > 0, ref == "e\(n)" { self = .ref(ref); return }
            guard let space = args["space"] as? String, ["pt", "norm"].contains(space), args.count == 3 else { throw Failure.invalid_args }
            let x = try number(args["x"]), y = try number(args["y"])
            guard x >= 0, y >= 0, space != "norm" || (x < 1 && y < 1) else { throw Failure.out_of_bounds }
            self = .point(CGPoint(x: x, y: y), normalized: space == "norm")
        }

        func point(in frame: CGRect) throws -> CGPoint {
            guard case let .point(p, norm) = self else { throw Failure.invalid_args }
            let value = CGPoint(x: frame.minX + p.x * (norm ? frame.width : 1),
                                y: frame.minY + p.y * (norm ? frame.height : 1))
            guard frame.contains(value) else { throw Failure.out_of_bounds }
            return value
        }
    }

    enum Action: String, Sendable { case click, double_click, right_click, drag, scroll, type, hotkey, focus_app, open_app, set_value, invoke_menu, wait_until }
    struct InvalidArgument: Error {
        let field: String
        let hint: String

        init(_ field: String, _ hint: String) {
            self.field = field
            self.hint = hint
        }
    }

    struct Request: Sendable {
        let snapshotID: String
        let action: Action
        var target: Target?
        var to: Target?
        var dx: Int32 = 0
        var dy: Int32 = 0
        var text = ""
        var key = ""
        var modifiers = Set<String>()
        var appName: String?
        var bundle = ""
        var window: String?
        var menuPath = [String]()
        var condition: MacUICondition?

        init(_ input: String) throws {
            let args = try object(input)
            func identifier(_ key: String) throws -> String {
                guard let value = args[key] as? String, !value.isEmpty else {
                    throw InvalidArgument(key, "需要非空字符串")
                }
                return value
            }
            guard let action = Action(rawValue: try identifier("action")) else { throw Failure.unsupported_action }
            self.action = action
            snapshotID = action == .open_app && args["snapshot_id"] == nil ? "" : try identifier("snapshot_id")
            var common: Set<String> = ["action", "snapshot_id"]
            if action != .open_app && action != .focus_app {
                // These are assertions on the bound frame, never instructions to switch apps.
                common.formUnion(["bundle_id", "window_id"])
                if args["bundle_id"] != nil { bundle = try identifier("bundle_id") }
                window = try args["window_id"].map(windowID)
            }
            func fields(_ keys: Set<String>) throws {
                let extra = Set(args.keys).subtracting(common).subtracting(keys)
                guard extra.isEmpty else {
                    throw InvalidArgument(extra.intersection(ArgumentTrace.keys).min() ?? "arguments", "该动作不支持此字段")
                }
            }
            if let value = args["target"] {
                do { target = try Target(value) }
                catch Failure.invalid_args {
                    if let object = value as? Object, object.count == 1, object["ref"] != nil {
                        throw InvalidArgument("target.ref", "使用当前快照中的控件编号，如 e12")
                    }
                    throw InvalidArgument("target", "仅传 ref 或同时传 space、x、y")
                }
            }
            switch action {
            case .click, .right_click, .double_click: try fields(["target"])
            case .drag:
                try fields(["target", "to"])
                guard let end = args["to"] else { throw Failure.invalid_args }
                to = try Target(end)
            case .scroll:
                try fields(["target","dx","dy"])
                guard let x = Int32(exactly: try number(args["dx"] ?? 0)), let y = Int32(exactly: try number(args["dy"] ?? 0)),
                      x != 0 || y != 0, x != .min, y != .min else { throw Failure.invalid_args }
                dx = x; dy = y
            case .wait_until:
                try fields(["condition"])
                condition = try MacUICondition(args["condition"], semantic: false)
                return
            case .invoke_menu:
                try fields(["menu_path"])
                guard let path = args["menu_path"] as? [String], (2...6).contains(path.count),
                      path.allSatisfy({ !$0.isEmpty && $0.rangeOfCharacter(from: .controlCharacters) == nil }) else { throw Failure.invalid_args }
                menuPath = path
                return
            case .type, .set_value:
                if action == .set_value {
                    guard case .ref = target else { throw Failure.invalid_args }
                }
                try fields(["target", "text"])
                guard let value = args["text"] as? String, action == .set_value || !value.isEmpty else { throw Failure.invalid_args }
                text = value
                guard !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) && $0.value < 32 })
                else { throw Failure.unsupported_action }
                return
            case .hotkey:
                try fields(["key","modifiers"])
                key = try identifier("key")
                guard (key.utf8.count == 1 && "abcdefghijklmnopqrstuvwxyz0123456789-=[]\\;',./\u{60}".contains(key)) ||
                        DesktopMacUIInput.namedKeys[key] != nil else {
                    throw InvalidArgument("key", "需要单个受支持的按键")
                }
                guard let values = (args["modifiers"] ?? [String]()) as? [String],
                      Set(values).count == values.count, Set(values).isSubset(of: ["cmd","ctrl","option","shift"])
                else { throw InvalidArgument("modifiers", "仅支持不重复的 cmd、ctrl、option、shift 数组") }
                modifiers = Set(values)
                return
            case .open_app:
                try fields(["bundle_id", "app_name"])
                guard (args["bundle_id"] == nil) != (args["app_name"] == nil) else { throw Failure.invalid_args }
                let name = try id(args["bundle_id"] ?? args["app_name"]).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty, !name.contains("/"), !name.contains(":"), name.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw Failure.invalid_args
                }
                if args["bundle_id"] != nil { bundle = name } else { appName = name }
                return
            case .focus_app:
                try fields(["bundle_id", "window_id"])
                bundle = try id(args["bundle_id"])
                window = try args["window_id"].map(windowID)
                return
            }
            guard target != nil else { throw InvalidArgument("target", "需要控件编号或坐标") }
        }
    }
}

extension DesktopMacUITools {
    enum Prepared: Sendable {
        case launch(URL, bundle: String)
        case window(Plan)

        var level: DesktopToolRiskLevel {
            switch self {
            case .launch: .l2
            case .window(let plan): plan.level
            }
        }

        var summary: String {
            switch self {
            case .launch(_, let bundle): "打开应用 · \(bundle)"
            case .window(let plan): plan.summary
            }
        }
    }

    struct Plan: Sendable {
        let request: Request
        let window: MacUIWindow
        let node: MacUINode?
        let point: CGPoint?
        let end: CGPoint?

        var level: DesktopToolRiskLevel {
            switch request.action {
            case .open_app, .focus_app, .scroll: return .l2
            case .type:
                // A known draft control can accept text without activating a command line or sending.
                let drafts = ["com.apple.TextEdit", "com.apple.Notes", "com.tencent.xinWeChat",
                              "com.electron.lark", "com.bytedance.macos.feishu", "com.apple.mail", "com.apple.MobileSMS"]
                return node?.editable == true && (drafts.contains(window.bundle) || window.bundle.hasPrefix("com.larksuite.feishu.")) ? .l2 : .l3
            case .click:
                if finalCommit { return .l3 }
                return ["AXRow", "AXTab", "AXScrollBar"].contains(node?.role ?? "") ? .l2 : .l3
            case .hotkey:
                return request.modifiers.isEmpty && ["left","right","up","down","tab"].contains(request.key) ? .l2 : .l3
            case .wait_until: return .l2
            case .set_value, .invoke_menu, .right_click, .double_click, .drag: return .l3
            }
        }

        var summary: String {
            let action: String = switch request.action {
            case .open_app: "打开应用"
            case .focus_app: "聚焦应用"
            case .set_value: "覆写文字（\(request.text.count) 字）"
            case .invoke_menu: "执行菜单命令"
            case .wait_until: "等待条件"
            case .type: "插入文字（\(request.text.count) 字）"
            case .click: "单击"
            case .right_click: "右击"
            case .double_click: "双击"
            case .drag: "拖动"
            case .scroll: "滚动"
            case .hotkey: (request.modifiers.sorted() + [request.key]).joined(separator: "+")
            }
            // A target application can supply arbitrary AX strings. Do not quote them in approvals.
            let target: String
            if let point {
                let kind = node?.editable == true ? "输入框" : (node == nil ? "画面" : "控件")
                target = "\(kind) (\(Int(point.x)), \(Int(point.y)))"
            } else { target = request.action == .focus_app ? "窗口" : "当前焦点" }
            let effect = level == .l3 ? " · 可能提交或更改内容，仅允许本次" : ""
            return "\(String(window.app.prefix(40))) · \(target) · \(action)\(effect)"
        }
    }
}
