import SwiftUI
import XCTest
@testable import AmberMac

@MainActor
final class DesktopGenerativeUIUpgradeTests: XCTestCase {
    func testCatalogAndForwardCompatibleSnapshot() throws {
        let native = try XCTUnwrap(GenUIJSON.object(DesktopGenUIWave2Runtime.renderNativeUiDeclaration.parametersJSON))
        let fields = try XCTUnwrap(native["properties"]?.objectValue?["nodes"]?.objectValue?["items"]?.objectValue?["properties"]?.objectValue)
        XCTAssertEqual(fields["type"]?.objectValue?["enum"]?.stringArrayValue.count, 23)
        XCTAssertEqual(fields["icon"]?.objectValue?["enum"]?.stringArrayValue.count, 20)
        XCTAssertEqual(fields["kind"]?.objectValue?["enum"]?.stringArrayValue.count, 6)
        let live = DesktopGenUIWave2Runtime.renderLiveWidgetDeclaration.parametersJSON
        XCTAssertTrue(live.contains("vchart"))
        XCTAssertTrue(live.contains("28000"))
        let raw = ##"{"fallback":"说明","nodes":[{"id":"root","type":"Grid","columns":9,"tone":"#fff","variant":"bad","emphasis":"bad","icon":"bad","children":["invalid","chart","valid"]},{"id":"invalid","type":"Slider"},{"id":"chart","type":"ChartBasic","bind":"/data/points","kind":"pie"},{"id":"valid","type":"Text","text":"保留","visibleWhen":"foo()","disabledWhen":"bad"}],"data":{"points":[{"x":"a","y":2}]},"initialHeight":9999,"aspectRatio":0}"##
        var compiler = GenUICompiler()
        let surface = try XCTUnwrap(compiler.compile(try XCTUnwrap(GenUIJSON.object(raw)), id:"s", message:"m", tool:"t"))
        XCTAssertEqual(surface.v, 2)
        XCTAssertEqual(surface.nodes["root"]?["columns"], .int(3))
        XCTAssertNil(surface.nodes["root"]?["icon"])
        XCTAssertEqual(surface.nodes["root"]?["tone"], .string("neutral"))
        XCTAssertEqual(surface.initialHeight, 1200)
        XCTAssertNil(surface.aspectRatio)
        XCTAssertNil(surface.nodes["invalid"])
        XCTAssertEqual(surface.nodes["chart"]?["kind"], .string("bar"))
        XCTAssertEqual(surface.nodes["valid"], ["type":.string("Text"),"text":.string("保留")])
        XCTAssertTrue(compiler.codes.contains("defaulted_visibleWhen"))
        XCTAssertEqual(GenUINativeSurface.decodeValidated(from: try XCTUnwrap(surface.toJSONString())), surface)
    }

    func testEligiblePromptKeepsNativeGuidanceLean() {
        let plan = DesktopGenerativeUiRequestPolicy.plan(enabled:true,
            messages:[DesktopMessage(role:.user,text:"比较两种预算方案，让我调整份数")], model:nil,
            hasImageGenTool:false, hasNativeUiTool:true, hasLiveWidgetTool:true)
        XCTAssertTrue(plan.basePrompt.isEmpty)
        for word in ["FilterChips","visibleWhen","price * qty","vchart",".a-fullscreen-only","mediaRef:image1"] {
            XCTAssertTrue(plan.routePrompt.contains(word), word)
        }
    }

    func testExpressionsAndIncrementalEvaluation() throws {
        let data: GenUIObject = ["qty":.int(3),"price":.int(7),"discount":.double(0.5),"plan":.string("pro"),
                                 "numbers":.array([.int(2),.int(4)])]
        let expressions: GenUIObject = [
            "subtotal":.string("/data/price * /data/qty * (1 - /data/discount)"),
            "due":.string("round(percent(subtotal, 100), 1)"),
            "stats":.string("sum(numbers) + avg(1,3)"),
            "limited":.string("clamp(-price, -3, 2)"),
            "test":.string("plan == 'pro' && qty >= 2 && !(price < 1)"),
            "another":.string("price > 2 || qty != 3"),
            "small":.string("qty <= 3"),
            "zero":.string("percent(4, 0)"),
            "literal":.string("if(true, \"OK\", 'bad')"),
            "bad":.string("process.exit()")
        ]
        let result = GenUIFormula.evaluate(data, expressions)
        XCTAssertEqual(result.errors, ["bad":"暂无法计算"])
        XCTAssertEqual(result.values["due"], .double(10.5))
        XCTAssertEqual(result.values["limited"], .int(-3))
        XCTAssertEqual(result.values["stats"], .int(8))
        for key in ["test","another","small"] { XCTAssertEqual(result.values[key], .bool(true)) }
        XCTAssertEqual(result.values["zero"], .int(0))
        XCTAssertEqual(result.values["literal"], .string("OK"))
        var updated = data
        updated["qty"] = .int(1)
        let changed = GenUIFormula.evaluate(updated, expressions, previous: result, changed: ["qty"])
        XCTAssertEqual(changed.values["due"], .double(3.5))
        XCTAssertEqual(changed.values["test"], .bool(false))
        XCTAssertFalse(changed.affectedComputedKeys.contains("stats"))
        XCTAssertThrowsError(try GenUIFormula.Plan(.string("qty"), data: data, computed:["qty":.int(1)]))
    }

    func testOpenFenceDraftSurvivesLaterPatchAndCanonicalSeal() throws {
        let open = """
        ```genui
        {"v":2,"op":"open","mode":"native","fallback":"参数"}
        {"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Accordion","title":"参数","children":["qty","later"]}},{"op":"add","path":"/data/qty","value":1},{"op":"add","path":"/nodes/qty","value":{"type":"Stepper","bind":"/data/qty"}}]}
        """ + "\n"
        XCTAssertTrue(GenUISegmentedFenceTag.genui.supportsInlineStreamingPreview)
        var message = DesktopMessage(role:.assistant, text:open, state:.streaming)
        let blocks = message.streamingGenUIBlocks(message.orderedDisplayBlocks(streaming:true), active:[])
        guard case .genUiSurface(let json, _, _) = blocks.first else { return XCTFail("No OPEN preview") }
        let preview = try XCTUnwrap(GenUINativeSurface.decodeValidated(from: json))
        XCTAssertEqual(preview.nodes["root"]?["children"]?.stringArrayValue, ["qty"])
        let source = GenUINativeSource(conversationID:"c", branchNodeID:"main", messageID:message.id.uuidString,
                                       surfaceID:preview.surfaceId, revision:1)
        let host = GenUINativeHost(stateStore: IOSIntelligentUIStateStore()) { _,_,_,_ in .saved }
        host.updateField(source:source, key:"qty", value:.int(5))
        host.updateTab(source:source, nodeID:"root", tabID:"open")
        message.text += """
        {"op":"patch","ops":[{"op":"replace","path":"/data/qty","value":2},{"op":"add","path":"/nodes/later","value":{"type":"Text","text":"已到达","visibleWhen":"qty > 3"}}]}
        {"op":"seal"}
        ```
        """
        message.state = .complete
        let saved = DesktopGenUIWave2Runtime.finalizeAssistantGenUIFences(in: message, succeeded:true, enabled:true)
        let sealed = try XCTUnwrap(GenUINativeSurface.decodeValidated(from: try XCTUnwrap(saved.parts.first?.genUiSurfaceJSON)))
        XCTAssertEqual(sealed.surfaceId, preview.surfaceId)
        XCTAssertEqual(sealed.nodes["root"]?["children"]?.stringArrayValue, ["qty","later"])
        XCTAssertEqual(host.effectiveData(for: source, surface: sealed)["qty"], .int(5))
        XCTAssertEqual(host.tabSelection(for:source,nodeID:"root",defaultTabID:nil),"open")
        XCTAssertFalse(saved.text.contains("genui"))
    }

    func testPartialToolAndNativeRendering() throws {
        let start = #"{"fallback":"计划","data":{"qty":2,"plan":"a","points":[{"x":"A","y":3},{"x":"B","y":5},{"x":"C","y":4}]},"nodes":[{"id":"root","type":"Card","title":"本周进展","children":["note","chips","count","chart","progress","details","badges"]},{"id":"note","type":"Callout","icon":"spark","tone":"positive","text":"接近目标"},{"id":"chips","type":"FilterChips","bind":"/data/plan","options":[{"id":"a","label":"本周"},{"id":"b","label":"上周"}]},"#
        let partial = DesktopToolCall(id:"call",name:"render_native_ui",input:start + "{\"id\":\"count",status:.running)
        let preview = try XCTUnwrap(GenUIStream.toolPreview(partial, message:"m"))
        XCTAssertEqual(preview.nodes.count, 3)
        let rest = #"{"id":"count","type":"Stepper","bind":"/data/qty","label":"份数"},{"id":"chart","type":"ChartBasic","bind":"/data/points","kind":"KIND"},{"id":"progress","type":"Progress","label":"目标","max":5,"bind":"/data/qty","style":"ring"},{"id":"details","type":"Accordion","title":"详情","defaultExpanded":true,"children":["photo"]},{"id":"photo","type":"MediaImage","mediaRef":"image1","caption":"本地图片"},{"id":"badges","type":"BadgeRow","items":[{"label":"进行中","icon":"clock"}]}]}"#
        for kind in GenUICompiler.charts {
            let raw = start + rest.replacingOccurrences(of:"KIND",with:kind)
            let result = GenUINativeBridgeClient.normalizeRenderNativeTool(toolInputJson:raw,
                surfaceId:"mac_native_call",sourceMessageId:"m",sourceToolCallId:"call")
            let surface = try XCTUnwrap(result.surface)
            XCTAssertEqual(surface.nodes.count, 9)
            XCTAssertEqual(surface.surfaceId, preview.surfaceId)
            let content = GenUINativeSurfaceView(surface:surface).frame(width:480).padding()
            let host = NSHostingView(rootView:content)
            host.frame.size = host.fittingSize
            host.layoutSubtreeIfNeeded()
            XCTAssertGreaterThan(host.fittingSize.height, 250)
            if kind == "bar", let output = ProcessInfo.processInfo.environment["AMBER_GENUI_SNAPSHOT"] {
                let rep = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in:host.bounds))
                host.cacheDisplay(in:host.bounds,to:rep)
                try rep.representation(using:.png,properties:[:])?.write(to:URL(fileURLWithPath:output))
            }
        }
    }

    func testClippedProjectionReadsOnlyMatchingCanonicalTool() throws {
        let prefix = "{\"fallback\":\"摘要\",\"data\":{\"x\":\"" + String(repeating: "a", count: 4100)
        let payload = prefix + #""},"nodes":[{"id":"root","type":"Text","text":"预览"}]}"#
        let tool = DesktopToolCall(id:"correct", name:"render_native_ui", input:String(prefix.prefix(4000)) + "\n…", status:.running)
        var message = DesktopMessage(role:.assistant, text:"", state:.streaming)
        for id in ["wrong","correct"] {
            let root = ["parts":[["type":"tool","toolCallId":id,"toolName":tool.name,"input":payload]]]
            message.canonicalJSON = String(decoding:try JSONSerialization.data(withJSONObject:root),as:UTF8.self)
            let blocks = message.streamingGenUIBlocks([],active:[tool])
            XCTAssertEqual(blocks.count, id == "correct" ? 1 : 0)
        }
    }

    func testConditionalAndCollapsedFieldsStayOutOfReceipt() async {
        let surface = GenUINativeSurface(surfaceId: "privacy", fallback: "选择", nodes: [
            "root": ["type":.string("Card"), "bind":.string("/data/hidden"),
                     "children":.array([.string("shown"), .string("hidden"), .string("folded")])],
            "shown": ["type":.string("Stepper"), "bind":.string("/data/qty")],
            "hidden": ["type":.string("Input"), "bind":.string("/data/hidden"), "visibleWhen":.string("qty > 2")],
            "folded": ["type":.string("Accordion"), "children":.array([.string("child")])],
            "child": ["type":.string("Input"), "bind":.string("/data/detail")]
        ], data:["qty":.int(1),"hidden":.string("hidden"),"detail":.string("detail")])
        let source = GenUINativeSource(conversationID:"c", branchNodeID:"main", messageID:"m",
                                       surfaceID:surface.surfaceId, revision:1)
        let host = GenUINativeHost(stateStore: IOSIntelligentUIStateStore()) { _,_,receipt,_ in
            XCTAssertEqual(receipt.values, ["qty":.int(1)])
            return .saved
        }
        let result = await host.submit(source:source, surface:surface, action:"submit",
                                       actionLabel:"确认", fields:["qty","hidden","detail"])
        XCTAssertEqual(result,.saved)
    }

    func testKitAndRuntimeInjection() throws {
        let html = "<style>.demo{display:block}</style>" + String(repeating:"a",count:13000)
        let doc = try XCTUnwrap(GenUILiveSandbox.prepareInlineDocument(rawHTML:html,runtimes:["vchart"],
            theme:.current(isDark:true),channelToken:"test").prepared)
        let theme = try XCTUnwrap(doc.html.range(of:"amber-live-host-theme"))
        let kit = try XCTUnwrap(doc.html.range(of:"amber-live-kit"))
        XCTAssertLessThan(theme.lowerBound, kit.lowerBound)
        XCTAssertLessThan(kit.lowerBound, try XCTUnwrap(doc.html.range(of:".demo")).lowerBound)
        XCTAssertTrue(doc.html.contains(".a-fullscreen-only"))
        XCTAssertTrue(doc.html.contains(".a-inline-only"))
        XCTAssertTrue(doc.html.contains(GenUILiveSandbox.vchartURL))
        XCTAssertFalse(GenUILiveSandbox.prepareInlineDocument(rawHTML:String(repeating:"x",count:28001),
            runtimes:[],theme:.current(isDark:false),channelToken:"t").valid)
    }
}
