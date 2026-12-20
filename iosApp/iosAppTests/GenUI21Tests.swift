import XCTest
import SwiftUI
@preconcurrency import Shared
@testable import iosApp

@MainActor
final class GenUI21Tests: XCTestCase {
    private let input = """
    {"fallback":"本月预算","nodes":[
      {"id":"root","type":"Card","title":"本月预算","variant":"inline","children":["note","bad","badge","progress","chips","step","more","graph"]},
      {"id":"bad","type":"Slider","bind":"/data/qty","max":-1,"min":5},
      {"id":"note","type":"Callout","title":"计划内","text":"周末出发","icon":"spark","tone":"positive"},
      {"id":"badge","type":"BadgeRow","items":[{"label":"已确认","icon":"check","tone":"positive"},{"label":"本地"}]},
      {"id":"progress","type":"Progress","bind":"/computed/ratio","style":"ring","format":"PERCENT","tone":"accent","label":"预算使用"},
      {"id":"chips","type":"FilterChips","bind":"/data/plan","options":[{"id":"pro","label":"舒适"},{"id":"basic","label":"经济"}]},
      {"id":"step","type":"Stepper","bind":"/data/qty","min":1,"max":10,"unit":"晚","label":"住宿","disabledWhen":"qty >= 5"},
      {"id":"more","type":"Accordion","title":"行程详情","children":["image"],"visibleWhen":"plan == 'pro' && qty >= 2"},
      {"id":"image","type":"MediaImage","caption":"湖边小屋","mediaRef":"image1","aspectRatio":100},
      {"id":"graph","type":"ChartBasic","tone":"#fff","kind":"area","bind":"/data/history"}],
      "data":{"plan":"pro","qty":2,"history":[{"x":"周一","y":3},{"x":"周二","y":6},{"x":"周三","y":4}]},
      "computed":{"ratio":"round(percent(qty, 5), 1)"}}
    """

    private func normalize(_ raw: String) throws -> GenUINativeSurface {
        let result = GenUINativeBridgeClient.normalizeRenderNativeTool(toolInputJson: raw, surfaceId:"native_t",
            sourceMessageId:"m",sourceToolCallId:"t")
        return try XCTUnwrap(result.surface,result.failureReason ?? "missing")
    }

    func testNativeRoundTripAndVisualFallback() throws {
        let surface = try normalize(input)
        XCTAssertEqual(surface.v,2)
        XCTAssertEqual(surface.nodes.count,9)
        XCTAssertNil(surface.nodes["bad"])
        XCTAssertNil(surface.nodes["graph"]?["tone"])
        XCTAssertNil(surface.nodes["image"]?["aspectRatio"])
        XCTAssertEqual(surface.nodes["more"]?["type"],.string("Accordion"))
        XCTAssertEqual(surface.nodes["chips"]?["type"],.string("FilterChips"))
        XCTAssertEqual(surface.nodes["step"]?["type"],.string("Stepper"))
        XCTAssertTrue(surface.diagnostics.contains("defaulted_tone"))
        XCTAssertTrue(surface.diagnostics.contains("pruned_node"))
        let restored = try XCTUnwrap(GenUINativeSurface.decodeValidated(from: try XCTUnwrap(surface.toJSONString())))
        XCTAssertEqual(restored.toJSONString(),surface.toJSONString())
        for kind in GenUICompiler.kinds + ["unknown"] {
            let chart = try normalize(input.replacingOccurrences(of:"\"area\"",with:"\"\(kind)\""))
            XCTAssertEqual(chart.nodes["graph"]?["kind"], .string(kind == "unknown" ? "bar" : kind))
        }
        let renderer = ImageRenderer(content: GenUINativeSurfaceView(surface:surface).frame(width:350).padding().background(Color.white))
        let image = try XCTUnwrap(renderer.uiImage)
        XCTAssertGreaterThan(image.size.height,300)
        let attachment = XCTAttachment(image: image)
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    func testAllOperatorsAndIncrementalRecompute() {
        let data: GenUIFields = ["qty":.int(2),"plan":.string("pro"),"prices":.array([.int(2),.int(6)])]
        let expressions = [
            "qty + 1","qty - 1","qty * 3","qty / 2","min(qty,1)","max(qty,3)","round(1.6)","count(prices)",
            "if(qty == 2, 7, 0)","plan == 'pro'","qty != 2","qty > 1","qty >= 2","qty < 2","qty <= 2",
            "true && false","false || true","!true","sum(prices)","avg(2, 6)","clamp(-1,0,3)","percent(3,0)"
        ]
        let expected: [GenUIJSONValue] = [.int(3),.int(1),.int(6),.int(1),.int(1),.int(3),.int(2),.int(2),
            .int(7),.bool(true),.bool(false),.bool(true),.bool(true),.bool(false),.bool(true),.bool(false),
            .bool(true),.bool(false),.int(8),.int(4),.int(0),.int(0)]
        for (expression,value) in zip(expressions,expected) {
            XCTAssertEqual(GenUIFormula.run(data:data,computed:["x":.string(expression)]).values["x"],value,expression)
        }
        let formulas: GenUIFields = ["total":.string("/data/qty * (1 - 0.25)"),"next":.string("total + 1"),"same":.string("sum(prices)")]
        let initial = GenUIFormula.run(data:data,computed:formulas)
        var changed = data
        changed["qty"] = .int(4)
        let next = GenUIFormula.run(data:changed,computed:formulas,previous:initial,changed:["qty"])
        XCTAssertEqual(next.affectedComputedKeys,["total","next"])
        XCTAssertEqual(next.values,["total":.int(3),"next":.int(4),"same":.int(8)])
        XCTAssertNil(GenUIFormula.compile(.string("qty"),data:data,computed:data))
        XCTAssertNil(GenUIFormula.condition(.string("oops()"),data:data,computed:[:]))
    }

    func testStreamingJSONLAndToolDraftPriority() throws {
        let header = #"{"op":"open","v":2,"mode":"native","fallback":"预算"}"#
        let patch = #"{"op":"patch","ops":[{"op":"add","path":"/nodes/root","value":{"type":"Card","children":["step","late"]}},{"op":"add","path":"/nodes/step","value":{"type":"Stepper","min":1,"max":9,"bind":"/data/qty"}},{"op":"add","path":"/data/qty","value":2}]}"#
        let body = header+"\n"+patch+"\n"
        let prefix = "~~~genui\n"+body
        var scanner = ChatSegmentedMarkdownCommitScanner()
        XCTAssertEqual(scanner.committedUTF16Count(in:prefix,isStreaming:true),prefix.utf16.count)
        let preview = try XCTUnwrap(GenUINativeBridgeClient.parseFenceBody(body+"{\"op\":",surfaceId:"s",
            sourceMessageId:"m",isStreaming:true))
        XCTAssertFalse(preview.isSealed)
        XCTAssertEqual(preview.snapshot?.nodes["root"]?["children"]?.stringArrayValue,["step"])
        XCTAssertEqual(preview.snapshot?.nodes["step"]?["type"],.string("Stepper"))
        let final = try XCTUnwrap(GenUINativeBridgeClient.parseFenceBody(body + #"{"op":"seal"}"#,
            surfaceId:"s",sourceMessageId:"m",isStreaming:false)?.snapshot)
        XCTAssertEqual(final.nodes["root"]?["children"]?.stringArrayValue,["step"])
        let source = GenUINativeSource(conversationID:"c",branchNodeID:"b",messageID:"m",surfaceID:"s",revision:1)
        let host = GenUINativeHost(stateStore: IOSIntelligentUIStateStore(fileURL:nil)) { _,_,_,_ in .saved }
        host.updateField(source:source,key:"qty",value:.int(5))
        host.updateTab(source:source,nodeID:"a",tabID:"open")
        XCTAssertEqual(host.effectiveData(for:source,surface:final)["qty"],.int(5))
        XCTAssertEqual(host.tabSelection(for:source,nodeID:"a",defaultTabID:nil),"open")
        let partial = String(input.prefix(upTo: try XCTUnwrap(input.range(of:"\"id\":\"graph\"")?.lowerBound)))
        let tool = UIMessagePart.Tool(toolCallId:"t",toolName:"render_native_ui",input:partial,output:[],
            approvalState:ToolApprovalState.Auto.shared,streamIndex:nil,metadata:nil)
        XCTAssertTrue(ChatTaskStreamGrouping.isMediaBearing(tool))
        let open = try XCTUnwrap(IOSGenUIWave2Runtime.toolSurface(in:tool,messageID:"m",preview:true))
        XCTAssertEqual(open.surfaceId,try normalize(input).surfaceId)
        XCTAssertNotNil(open.nodes["chips"])
        XCTAssertNil(IOSGenUIWave2Runtime.toolSurface(in:tool,messageID:"m",preview:false))
    }

    func testLiveBudgetKitAndSchema() throws {
        let html = "<style>.demo{}</style><p>" + String(repeating:"x",count:15500) + "</p>"
        let result = GenUILiveSandbox.prepareInlineDocument(rawHTML:html,runtimes:["vchart"],
            theme:.current(isDark:true),channelToken:"test")
        let doc = try XCTUnwrap(result.prepared)
        XCTAssertTrue(doc.html.contains("amber-full-html://runtime/vchart.min.js"))
        XCTAssertTrue(doc.html.contains(".a-fullscreen-only"))
        XCTAssertTrue(doc.contentSecurityPolicy.contains("img-src data: amber-full-html://live/media/;"))
        XCTAssertLessThan(try XCTUnwrap(doc.html.range(of:"amber-live-host-theme")?.lowerBound),
                          try XCTUnwrap(doc.html.range(of:"amber-live-kit")?.lowerBound))
        XCTAssertLessThan(try XCTUnwrap(doc.html.range(of:"amber-live-kit")?.lowerBound),
                          try XCTUnwrap(doc.html.range(of:".demo")?.lowerBound))
        XCTAssertFalse(GenUILiveSandbox.prepareInlineDocument(rawHTML:String(repeating:"x",count:28001),
            runtimes:[],theme:.current(isDark:false),channelToken:"test").valid)
        let live = GenUINativeBridgeClient.normalizeRenderLiveTool(toolInputJson:
            #"{"fallback":"摘要","html":"<p>图</p>","runtime":["vchart"]}"#,surfaceId:"a",sourceMessageId:"b",sourceToolCallId:"c")
        let raw = try XCTUnwrap(live.surface?.toJSONString())
        XCTAssertEqual(GenUINativeSurface.decodeValidated(from:raw)?.live?.runtime,["vchart"])
        let schema = try XCTUnwrap(GenUICatalog.upgrade(GenUiCatalog.shared.renderNativeUiToolDeclaration()).parametersJsonSchema())
        for key in GenUICompiler.types + ["visibleWhen","disabledWhen","tone","icon","variant","emphasis"] {
            XCTAssertTrue(schema.contains("\"\(key)\""),key)
        }
        XCTAssertTrue(GenUICatalog.upgrade(GenUiCatalog.shared.renderLiveWidgetToolDeclaration()).parametersJsonSchema()?.contains("vchart") == true)
    }
}
