import Foundation
@preconcurrency import Shared

enum GenUICatalog {
    static let functions = "add sub mul div min max round count if eq neq gt gte lt lte and or not sum avg clamp percent"
    static let liveHelp = "高级图表、物理模拟或 3D 才用 Live。仅离线 HTML，禁外链、联网和事件属性。声明 runtime [three,motion,lucide,vchart] 中所需项。用 .a-shell .a-card .a-row .a-kpi .a-btn .a-tabs .a-range，.a-inline-only 预览，.a-fullscreen-only 展开。图片 src=\"/media/image1\" 仅引用本轮第 1 张本地图片，依次编号。"

    static func guidance(_ prompt: String, native: Bool, fence: Bool, live: Bool, liveFence: Bool) -> String {
        guard prompt.contains("**Amber Native UI v2**") else { return prompt }
        let liveFence = liveFence && prompt.contains("add /live/html")
        let shared = GenUiCatalog.shared.buildPromptGuidance(hasNativeTool: native, allowFenceFallback: fence,
                                                            hasLiveTool: live, allowLiveFence: liveFence)
        guard !shared.isEmpty, prompt.contains(shared) else { return prompt }
        var lines = ["**Amber Native UI v2**", "先给结论。闲聊、简单事实、等待进度只用文字。每轮最多一张卡，不重复已有结果。"]
        if native || fence {
            lines.append(native ? "选择、比较和调参优先 render_native_ui。" :
                "独占行 genui JSONL 围栏，首行 {\"v\":2,\"op\":\"open\",\"mode\":\"native\",\"fallback\":\"...\"}，patch 的 ops 只写 /nodes/{id}、/data/{key}、/computed/{key}，末行 {\"op\":\"seal\"}。")
            lines.append("23 原语 " + GenUICompiler.types.joined(separator: " ") + "。根 id=root，非空 fallback，克制使用 tone/emphasis/variant/icon，不写色值。")
            lines.append("输入绑定 /data/<key>，只读结果 /computed/<key>。computed、visibleWhen、disabledWhen 可写 price * qty 或 qty >= 2，支持 {fn,args}/{ref}。ActionBar 仅 submit/ask/reset，显式 fields。MediaImage 的 mediaRef 用 image1 等本轮本地图片编号。")
        }
        if live || liveFence {
            lines.append((live ? "render_live_widget " : "genui 的 mode=live 仅整项 add /live/html、/live/runtime 并 seal。") + liveHelp)
        }
        lines.append("失败按提示修正，仅成功后告知已生成。")
        return prompt.replacingOccurrences(of: shared, with: lines.joined(separator: "\n"))
    }

    static func upgrade(_ tool: Tool) -> Tool {
        typealias Object = [String:Any]
        guard let raw = tool.parametersJsonSchema(), var schema = ChatToolCallParsing.jsonObject(raw),
              var properties = schema["properties"] as? Object else { return tool }
        func options(_ values: [String]) -> Object { ["type":"string","enum":values] }
        if tool.name == GenUINativeSurface.renderNativeToolName {
            guard var nodes = properties["nodes"] as? Object, var items = nodes["items"] as? Object,
                  var fields = items["properties"] as? Object else { return tool }
            fields["type"] = options(GenUICompiler.types)
            fields["tone"] = options(GenUICompiler.tones)
            fields["variant"] = options(GenUICompiler.variants)
            fields["emphasis"] = options(GenUICompiler.emphasis)
            fields["kind"] = options(GenUICompiler.kinds)
            fields["icon"] = options(GenUICompiler.icons.keys.sorted())
            for name in ["style","mediaRef","caption"] { fields[name] = ["type":"string"] }
            for name in ["defaultExpanded","multiSelect","showValues"] { fields[name] = ["type":"boolean"] }
            fields["aspectRatio"] = ["type":"number"]
            fields["items"] = ["type":"array", "items":["type":"object","properties":[
                "label":["type":"string"],"tone":fields["tone"]!,"icon":fields["icon"]!],"required":["label"]]]
            if var opts = fields["options"] as? Object, var item = opts["items"] as? Object, var obj = item["properties"] as? Object {
                obj["icon"] = fields["icon"]
                item["properties"] = obj
                opts["items"] = item
                fields["options"] = opts
            }
            for key in ["visibleWhen","disabledWhen"] {
                fields[key] = ["anyOf":[["type":"string"],["type":"object"]]]
            }
            items["properties"] = fields
            nodes["items"] = items
            properties["nodes"] = nodes
            properties["computed"] = ["type":"object", "description":"Expressions (price * qty) or {fn,args}/{ref}. " + functions]
        } else {
            properties["runtime"] = ["type":"array","items":options(GenUILiveSandbox.runtimes)]
            properties["html"] = ["type":"string","minLength":1,"description":liveHelp]
        }
        schema["properties"] = properties
        guard let encoded = try? JSONSerialization.data(withJSONObject: schema, options: [.sortedKeys]) else { return tool }
        let declaration = IosToolExposureBridgeKt.createDynamicWorkflowToolDeclaration(
            toolId: tool.name, version: "2", description: tool.description_,
            inputsJson: String(decoding: encoded, as: UTF8.self), effectClass: "pure")
        return tool.doCopy(name: tool.name, description: tool.description_, parameters: declaration.parameters,
                           systemPrompt: tool.systemPrompt, needsApproval: tool.needsApproval,
                           allowsAutoApproval: tool.allowsAutoApproval, mandatoryApproval: tool.mandatoryApproval,
                           execute: tool.execute)
    }
}
