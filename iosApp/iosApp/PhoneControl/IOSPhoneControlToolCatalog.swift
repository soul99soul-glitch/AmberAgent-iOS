import Foundation
@preconcurrency import Shared

/// Native iPhone tools are exposed for user-started runs while the persistent switch is enabled.
enum IOSPhoneControlToolCatalog {
    static let preflightToolName = "phone_control_preflight"

    static var preflightDeclaration: Tool {
        declaration(
            name: preflightToolName,
            description: "只读检查 iPhone 手机控制准备度（总开关、配对文件、VPN连接、授权App数、占用状态）与阻塞原因，并返回直达设置深链；不启动控制连接、不占用租约、免审批。",
            schema: #"{"type":"object","properties":{},"required":[],"additionalProperties":false}"#,
            effect: "pure"
        )
    }

    static let toolNames: Set<String> = [
        "phone_status", "phone_apps", "phone_add_app", "phone_launch_app", "phone_observe", "phone_act", "phone_run_goal", "phone_run_flow", "phone_scroll_until", "phone_collect_list", "phone_return_to_amber", "phone_clipboard", "phone_system", "phone_stop",
    ]

    static func isPhoneTool(name: String) -> Bool {
        toolNames.contains(name)
    }

    private static let applicationIDSchema = #"{"type":"object","properties":{"bundle_id":{"type":"string","minLength":1,"description":"phone_apps 返回的准确 Bundle ID。"}},"required":["bundle_id"],"additionalProperties":false}"#

    static var declarations: [Tool] {
        [
            declaration(
                name: "phone_return_to_amber",
                description: "抓取结束或需要展示阶段结果时切回 Amber 本轮对话。verified 才证明切回成功，旧 ref 和截图失效。人工接管或结果未知时不抢前台。",
                schema: #"{"type":"object","properties":{},"required":[],"additionalProperties":false}"#,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_clipboard",
                description: "仅按任务需要在 Amber 前台读写系统剪贴板文本，iOS 可能询问许可。写入覆盖原值。读取默认 20000 字符，最多 100000，unavailable 不代表为空。",
                schema: #"{"type":"object","properties":{"action":{"type":"string","description":"剪贴板读写方式。","enum":["read","write"],"default":"read"},"text":{"type":"string","maxLength":100000},"max_chars":{"type":"integer","minimum":1,"maximum":100000,"default":20000}},"required":[],"additionalProperties":false}"#,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_system",
                description: "observe 读系统界面，home 返回主屏并重读。可调音量、收键盘、查锁态和锁屏，unlock 仅限无密码。可附截图，后续只用新 ref 或坐标。不绕过系统权限和认证。普通 App 用 phone_launch_app。",
                schema: #"{"type":"object","properties":{"action":{"type":"string","description":"系统操作。","enum":["observe","home","volume_up","volume_down","dismiss_keyboard","lock","unlock","lock_state"]},"include_screenshot":{"type":"boolean","default":false}},"required":["action"],"additionalProperties":false}"#,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_status",
                description: "查询手机本机 iPhone 自控状态、准备情况和当前应用范围。只读，不启动或重新配对控制服务。总开关开启后，由用户发起的任务即可使用；no_scope 时先 phone_apps 查询，再 phone_add_app 添加目标应用。",
                schema: #"{"type":"object","properties":{},"required":[],"additionalProperties":false}"#,
                effect: "pure"
            ),
            declaration(
                name: "phone_apps",
                description: "查询本机已装应用和准确 Bundle ID。可按名称或 ID 搜索，支持分页。未授权应用先 phone_add_app，不猜 ID。",
                schema: #"{"type":"object","properties":{"query":{"type":"string","description":"可选的名称或 Bundle ID 关键词；留空列出应用。"},"offset":{"type":"integer","minimum":0,"default":0},"limit":{"type":"integer","minimum":1,"maximum":100,"default":50}},"required":[],"additionalProperties":false}"#,
                effect: "pure"
            ),
            declaration(
                name: "phone_add_app",
                description: "把 phone_apps 查到的准确 Bundle ID 加入允许控制列表，并在当前任务立即生效，后续任务也保留。仅为当前用户任务需要的应用添加；重名时先结合 ID 确认目标，不猜测。此工具不打开应用、不执行点击或输入；添加后再用 phone_launch_app。",
                schema: applicationIDSchema,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_launch_app",
                description: "在这部 iPhone 上打开或切换到已授权的应用。只传 phone_apps 返回的 bundle_id，selected=false 时先用 phone_add_app 授权。启动后先核对返回的新界面，再单独执行搜索、输入或滑动。若没有新界面，先用 phone_observe 核对。连接启动失败或结果未知时停止，禁止重放。",
                schema: applicationIDSchema,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_observe",
                description: "读取前台授权 App 的新树和 ref。已有新帧就复用。缺字时 include_screen_text 开启端侧 OCR，图标用 include_screenshot，坐标仅绑定本次 screenshot_observation_id。首次连接失败即停。",
                schema: #"{"type":"object","properties":{"max_nodes":{"type":"integer","minimum":1,"maximum":2000,"description":"最多返回的 UI 节点数，默认 500；若 truncated=true 且缺少目标控件，可提高到 2000 重新观察。"},"include_screenshot":{"type":"boolean","default":false,"description":"明确需要视觉判断时才请求 PNG 截图。"},"ocr_mode":{"type":"string","enum":["accurate","navigation"],"description":"导航用 navigation，细字精读默认 accurate。"},"include_screen_text":{"type":"boolean","default":false,"description":"需要读取树缺少的可见文字时，对本次截图做端侧OCR；无需同时发送图像，图标仍需截图。"}},"required":[],"additionalProperties":false}"#,
                effect: "pure"
            ),
            declaration(
                name: "phone_act",
                description: "单步或用户明确授权的最终提交。多步动态任务用 phone_run_goal。tap/type/swipe/long_press 用最新 ref，tap_alert 用弹窗按钮 ref。无 ref 时仅对最新 screenshot_observation_id 使用整图比例坐标，避开遮挡和进度卡。type 追加文字，submit 按回车。clear 需 value_equals 空串验收后再输入。密码、系统授权交给本人。completed 仅是动作回执，复用新树核验，缺帧再观察。unknown 停手，禁止重放。",
                schema: addingExpectation(to: #"{"type":"object","properties":{"action":{"type":"string","description":"单步动作类型。","enum":["tap","tap_point","type","clear","swipe","swipe_point","long_press","long_press_point","tap_alert"]},"ref":{"type":"string","minLength":1,"description":"tap/type/clear/swipe/long_press/tap_alert 的最新 UI tree 元素引用。"},"observation_id":{"type":"string","minLength":1,"description":"tap_point/swipe_point/long_press_point 必需：最新截图或 OCR 结果返回的 screenshot_observation_id。"},"x":{"type":"number","minimum":0,"exclusiveMaximum":1,"description":"点击位置或滑动起点占整张截图宽度的比例。"},"y":{"type":"number","minimum":0,"exclusiveMaximum":1,"description":"点击位置或滑动起点占整张截图高度的比例。"},"text":{"type":"string","minLength":1,"description":"type 追加输入的文字，不自动清空现有内容。"},"submit":{"type":"boolean","description":"type 输入后按键盘回车（聊天类 App 的键盘「发送」键）。发送按钮不在界面树中时用它发送；这是最终提交，只在用户要求发送时使用，不要同时附 value_equals 验收。"},"direction":{"type":"string","enum":["up","down","left","right"],"description":"swipe 的手指移动方向。"},"end_x":{"type":"number","minimum":0,"exclusiveMaximum":1,"description":"swipe_point 终点占整张截图宽度的比例。"},"end_y":{"type":"number","minimum":0,"exclusiveMaximum":1,"description":"swipe_point 终点占整张截图高度的比例。"},"duration_ms":{"type":"integer","minimum":300,"maximum":3000,"default":750,"description":"long_press/long_press_point的按住时长。"}},"required":["action"],"additionalProperties":false}"#),
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_run_goal",
                description: "在已打开的授权 App 内完成一段动态目标，默认同 App 跨页，单页才给 page_anchor。给 goal、bundle_id、completion，优先用可验证条件，否则用 goal_reached 交回读屏确认。多段浏览按序给 subgoals，禁点目标和动作写入 forbidden_labels、forbidden_actions。可预置 text_slots，判断模型只选本机候选。确定顺序可给 steps。最终提交交回主模型核对原始授权后单独 phone_act。handback 只规划剩余内容，unknown 停手禁止重放。最多 180 秒。",
                schema: goalSchema,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_run_flow",
                description: "确定顺序且每步可验收的 1–12 步小流程，无需判断模型。用唯一 label/identifier 定位非敏感目标，输入仅限空框。每步及整体完成都须新界面证明。需动态判断用 phone_run_goal，最终提交交回主模型。handback 重新规划，unknown 停手，禁止重放。限 60 秒。",
                schema: flowSchema,
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_scroll_until",
                description: "在唯一已观察容器中滑动寻找精确文字或 identifier，不点击。默认 3 次，最多 8 次或 60 秒。按 swipe_count 核对已执行动作，unknown 停手，不整体重放。",
                schema: encodedSchema(["type": "object", "properties": [
                    "target": targetSchema, "container": targetSchema,
                    "direction": ["type": "string", "description": "手指滑动方向。", "enum": ["up", "down", "left", "right"]],
                    "max_swipes": ["type": "integer", "minimum": 1, "maximum": 8, "default": 3],
                ], "required": ["target", "container", "direction"], "additionalProperties": false]),
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_collect_list",
                description: "逐屏读取唯一列表的可见行。仅按稳定 identifier 去重，无稳定身份可能重复。coverage 仅表示已观察范围。max_swipes=0 只读当前屏，unknown 停手，不整体重放。",
                schema: encodedSchema(["type": "object", "properties": [
                    "container": targetSchema,
                    "direction": ["type": "string", "description": "手指滑动方向。", "enum": ["up", "down"]],
                    "max_swipes": ["type": "integer", "minimum": 0, "maximum": 8, "default": 3],
                    "max_items": ["type": "integer", "minimum": 1, "maximum": 200, "default": 50],
                ], "required": ["container", "direction"], "additionalProperties": false]),
                effect: "sideEffect"
            ),
            declaration(
                name: "phone_stop",
                description: "结束当前有界 iPhone 手机自控会话并释放本机启动器，停止接受后续动作。不能撤销已经发送给系统的点击、输入或滑动；仅结束当前 run 的控制权限。默认按「完成后返回 Amber」开关返回本次对话；用户要求留在当前 App 时传 return_to_amber=false。结果未知、人工接管或显式取消不抢前台。",
                schema: #"{"type":"object","properties":{"return_to_amber":{"type":"boolean","default":true}},"required":[],"additionalProperties":false}"#,
                effect: "sideEffect"
            ),
        ]
    }

    private static var targetSchema: [String: Any] {
        ["type": "object", "properties": [
            "label": ["type": "string", "minLength": 1, "maxLength": 512],
            "identifier": ["type": "string", "minLength": 1, "maxLength": 512],
            "type": ["type": "string", "description": "可选完整元素类型，如 XCUIElementTypeButton。可用于区分实际重名的控件；普通文字或自定义控件不要求显式指定。"],
            "region": ["type": "object", "properties": [
                "x": ["type": "number", "minimum": 0, "exclusiveMaximum": 1],
                "y": ["type": "number", "minimum": 0, "exclusiveMaximum": 1],
                "width": ["type": "number", "exclusiveMinimum": 0, "maximum": 1],
                "height": ["type": "number", "exclusiveMinimum": 0, "maximum": 1],
            ], "required": ["x", "y", "width", "height"], "additionalProperties": false,
                "description": "可选的屏幕比例矩形，不能超出屏幕；仅匹配中心落在该区域的元素。依据当前观察的 rect 和屏幕尺寸填写，用于区分源区域与目标区域中的同名内容。"],
        ], "description": "label/identifier 至少一个，均精确匹配；type 和 region 可消除重名，不能单独作为目标；不得用过期 ref 或猜测。", "additionalProperties": false]
    }

    private static var expectationSchema: [String: Any] { expectation(goal: false) }

    private static func expectation(goal: Bool) -> [String: Any] {
        ["type": "object", "properties": [
            "kind": ["type": "string", "description": goal ? "goal_reached 只传 kind，停步交回主模型确认。其它条件必传 target。" : "按目标控件验收。", "enum": ["visible", "enabled", "absent", "value_equals"] + (goal ? ["goal_reached"] : [])],
            "target": targetSchema,
            "value": ["type": "string", "maxLength": 4000, "description": "value_equals 必需：输入框期望的完整文字。"],
            "anchor": targetSchema,
        ], "required": goal ? ["kind"] : ["kind", "target"], "additionalProperties": false,
         "description": "visible=目标在最新界面可见，只传 kind 和 target；enabled=新界面中唯一可见目标 enabled 为 true，不接受 value/anchor；absent=原目标消失且指定 anchor 仍可见；value_equals=唯一非敏感输入框值精确一致。"]
    }

    private static var goalSchema: String {
        encodedSchema(["type": "object", "properties": [
            "goal": ["type": "string", "minLength": 1, "maxLength": 1000],
            "bundle_id": ["type": "string", "description": "当前已打开的授权 App 的准确 ID。"],
            "page_anchor": targetSchema,
            "subgoals": ["type": "array", "minItems": 1, "maxItems": 30,
                "description": "动态目标按序验收，每项一个动作，不能与 steps/actions 混用。优先附动作后可核验的 completion。省略时仅支持明确的上滑、下滑、返回、进入或点击准确标签。",
                "items": ["type": "object", "properties": [
                    "description": ["type": "string", "minLength": 1, "maxLength": 256],
                    "completion": expectationSchema,
                ], "required": ["description"], "additionalProperties": false]],
            "forbidden_labels": ["type": "array", "maxItems": 32, "description": "禁用控件标签或标识中的文字，如节目、播放。",
                "items": ["type": "string", "minLength": 1, "maxLength": 128]],
            "forbidden_actions": ["type": "array", "maxItems": 3, "description": "禁用动作，tap 包含弹窗点击。",
                "items": ["type": "string", "description": "动作类型。", "enum": ["tap", "type", "swipe"]]],
            "steps": ["type": "array", "minItems": 1, "maxItems": 12, "description": "已知顺序时使用的有序步骤；每步 actions 表示候选分支，并需具体页面锚点和本步验收条件。不提供 steps 时使用目标模式。", "items": [
                "type": "object", "properties": [
                    "page_anchor": targetSchema,
                    "actions": ["type": "array", "minItems": 1, "maxItems": 12, "items": [
                        "type": "object", "properties": [
                            "action": ["type": "string", "description": "语义动作。", "enum": ["tap", "type", "swipe"]],
                            "target": targetSchema,
                            "text": ["type": "string", "minLength": 1, "maxLength": 4000],
                            "direction": ["type": "string", "description": "手指滑动方向。", "enum": ["up", "down", "left", "right"]],
                        ], "required": ["action", "target"], "additionalProperties": false,
                    ]],
                    "expectation": expectationSchema,
                    "wait_for_stability": ["type": "boolean", "default": false],
                ], "required": ["page_anchor", "actions", "expectation"], "additionalProperties": false,
            ]],
            "control_scope": ["type": "string", "enum": ["same_app", "same_page"], "description": "默认 same_app，same_page 必传 page_anchor。"],
            "text_slots": ["type": "array", "maxItems": 4, "description": "动态目标可用的非敏感输入，不含控制键、密码、验证码、支付信息。", "items": [
                "type": "object", "properties": [
                    "slot_id": ["type": "string", "description": "唯一标识，限英文、数字、下划线和短横线。", "maxLength": 40],
                    "purpose": ["type": "string", "description": "用途，如搜索词。", "maxLength": 128],
                    "text": ["type": "string", "minLength": 1, "maxLength": 4000],
                ], "required": ["slot_id", "purpose", "text"], "additionalProperties": false,
            ]],
            "completion": expectation(goal: true),
            "max_steps": ["type": "integer", "minimum": 1, "maximum": 30, "description": "本次调用最多派发的动作数，决策主导默认 20，主模型默认 15，最多 30。"],
        ], "required": ["goal", "bundle_id", "completion"], "additionalProperties": false])
    }

    private static var operationSchema: [String: Any] {
        ["type": "object", "properties": [
            "action": ["type": "string", "description": "语义动作。", "enum": ["tap", "type", "swipe"]],
            "target": targetSchema,
            "text": ["type": "string", "minLength": 1, "maxLength": 4000],
            "direction": ["type": "string", "description": "手指滑动方向。", "enum": ["up", "down", "left", "right"]],
        ], "required": ["action", "target"], "additionalProperties": false]
    }

    private static var flowSchema: String {
        encodedSchema(["type": "object", "properties": [
            "goal": ["type": "string", "minLength": 1, "maxLength": 1000],
            "bundle_id": ["type": "string", "minLength": 1],
            "steps": ["type": "array", "minItems": 1, "maxItems": 12, "items": [
                "type": "object", "properties": [
                    "operation": operationSchema, "expectation": expectationSchema,
                ], "required": ["operation", "expectation"], "additionalProperties": false,
            ]],
            "completion": expectationSchema,
        ], "required": ["goal", "bundle_id", "steps", "completion"], "additionalProperties": false])
    }

    private static func addingExpectation(to schema: String) -> String {
        var object = try! JSONSerialization.jsonObject(with: Data(schema.utf8)) as! [String: Any]
        var properties = object["properties"] as! [String: Any]
        properties["expectation"] = expectationSchema
        object["properties"] = properties
        return encodedSchema(object)
    }

    private static func encodedSchema(_ object: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]), as: UTF8.self)
    }

    private static func declaration(name: String, description: String, schema: String, effect: String) -> Tool {
        IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: name,
            version: "1",
            description: description,
            inputsJson: schema,
            effectClass: effect
        )
    }
}
