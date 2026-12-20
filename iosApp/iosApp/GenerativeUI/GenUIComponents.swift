import SwiftUI
import Charts

extension Dictionary where Key == String, Value == GenUIJSONValue {
    var ink: Color {
        switch self["tone"]?.stringValue {
        case "positive": AmberTheme.accentGreen
        case "warning": AmberTheme.accentAmber
        case "danger": AmberTheme.accentRed
        case "accent": AmberTheme.accent
        default: AmberTheme.foreground
        }
    }

    var symbol: String? { self["icon"]?.stringValue.flatMap { GenUICompiler.icons[$0] } }
    var hierarchy: Font? {
        switch self["emphasis"]?.stringValue {
        case "hero": .largeTitle.bold()
        case "title": .headline
        case "body": .body
        case "caption": .caption
        default: nil
        }
    }
}

struct GenUINodeStyle: ViewModifier {
    let node: GenUIFields

    func body(content: Content) -> some View {
        let variant = node["variant"]?.stringValue
        let card = node["type"] == .string("Card")
        let block = variant == "tinted" || variant == "outline" || (variant == "surface" && !card)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            if let symbol = node.symbol {
                Image(systemName: symbol).foregroundStyle(node.ink).accessibilityHidden(true)
            }
            content
        }
        .font(node.hierarchy)
        .foregroundStyle(node.ink)
        .tint(node["tone"] == nil ? AmberTheme.accent : node.ink)
        .padding(block && !card ? 10 : 0)
        .background(variant == "tinted" ? node.ink.opacity(0.08) : (block && variant == "surface" ? AmberTheme.surface : .clear), in: shape)
        .overlay { if variant == "outline" { shape.stroke(node.ink.opacity(0.32)) } }
    }
}

struct GenUIBadgeFlow: Layout {
    func rows(_ width: CGFloat, _ views: Subviews) -> ([CGRect], CGSize) {
        var x: CGFloat = 0, y: CGFloat = 0, bottom: CGFloat = 0, right: CGFloat = 0
        var frames: [CGRect] = []
        for view in views {
            let size = view.sizeThatFits(.init(width: width, height: nil))
            if x > 0 && x + size.width > width { x = 0; y = bottom + 6 }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            frames.append(frame)
            x = frame.maxX + 6
            right = max(right,frame.maxX)
            bottom = max(bottom,frame.maxY)
        }
        return (frames, CGSize(width: right, height: bottom))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        rows(proposal.width ?? .infinity, subviews).1
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view,frame) in zip(subviews, rows(bounds.width,subviews).0) {
            view.place(at: CGPoint(x: bounds.minX+frame.minX, y: bounds.minY+frame.minY), proposal: .init(frame.size))
        }
    }
}

struct GenUIBadges: View {
    let items: [GenUIJSONValue]
    var body: some View {
        GenUIBadgeFlow {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                let badge = item.objectValue ?? [:]
                if let label = badge["label"]?.stringValue ?? item.stringValue {
                    HStack(spacing: 4) {
                        if let symbol = badge.symbol { Image(systemName: symbol) }
                        Text(label).fixedSize(horizontal: false, vertical: true)
                    }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(badge.ink)
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(badge.ink.opacity(0.09), in: Capsule())
                }
            }
        }
    }
}

struct GenUIProgress: View {
    let node: GenUIFields
    let value: GenUIJSONValue
    var body: some View {
        let limit = node["max"]?.doubleValue ?? 100
        let ratio = min(1, max(0, (value.doubleValue ?? 0) / (limit > 0 ? limit : 100)))
        let ring = node["style"] == .string("ring")
        HStack(spacing: 12) {
            if ring {
                ZStack {
                    Circle().stroke(node.ink.opacity(0.1), lineWidth: 5)
                    Circle().trim(from: 0, to: ratio).stroke(node.ink, style: .init(lineWidth: 5, lineCap: .round)).rotationEffect(.degrees(-90))
                }.frame(width: 40, height: 40)
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(node["label"]?.stringValue ?? "").font(.subheadline)
                    Spacer()
                    Text(GenUINativeSurface.formatMetric(value: value, format: node["format"]?.stringValue,
                                                        unit: node["unit"]?.stringValue))
                        .font(node.hierarchy ?? .headline).monospacedDigit()
                }
                if !ring { ProgressView(value: ratio).tint(node.ink) }
            }
        }.accessibilityElement(children: .combine)
    }
}

struct GenUIChart: View {
    typealias Point = (label: String, value: Double)
    let node: GenUIFields
    let points: [Point]
    @State private var selection: Int?
    private var kind: String { node["kind"]?.stringValue ?? "bar" }
    private var color: Color { node["tone"] == nil ? AmberTheme.accent : node.ink }
    private var show: Bool { node["showValues"]?.boolValue ?? ["bar","donut"].contains(kind) }
    private func readout(_ i: Int) -> String {
        points[i].label + "  " + GenUIJSONValue.double(points[i].value).displayText + (node["unit"]?.stringValue ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let label = node["label"]?.stringValue { Text(label).font(.footnote.bold()) }
            if points.isEmpty {
                Text("暂无图表数据").font(.footnote)
            } else {
                Group {
                    if kind == "radar" || kind == "donut" { polar }
                    else { cartesian }
                }
                .frame(height: kind == "sparkline" ? 56 : 164)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(node["label"]?.stringValue ?? "图表")
                .accessibilityValue(points.indices.map(readout).joined(separator: "，"))
                if show && (kind == "donut" || kind == "radar") {
                    GenUIBadges(items: points.indices.map { .string(readout($0)) })
                }
                Text(readout(selection.flatMap { points.indices.contains($0) ? $0 : nil } ?? (points.count - 1)))
                    .font(.caption.monospacedDigit()).lineLimit(1).foregroundStyle(color)
            }
        }
        .padding(12)
        .background(AmberTheme.surface2, in: RoundedRectangle(cornerRadius: 12))
    }

    private var cartesian: some View {
        Chart(points.indices, id: \.self) { i in
            let x = PlottableValue.value("项目", String(i))
            let y = PlottableValue.value("数值", points[i].value)
            if kind == "bar" {
                BarMark(x: x, y: y).cornerRadius(4)
                    .foregroundStyle(color.opacity(selection == i ? 1 : 0.73))
            } else {
                if kind == "area" {
                    AreaMark(x: x, y: y).foregroundStyle(color.opacity(0.14))
                }
                LineMark(x: x, y: y).foregroundStyle(color)
                if kind != "sparkline" || selection == i {
                    PointMark(x: x, y: y).foregroundStyle(color)
                }
            }
            if show && points.count <= 8 {
                PointMark(x: x, y: y).symbolSize(0).annotation(position: .top) {
                    Text(GenUIJSONValue.double(points[i].value).displayText).font(.caption2)
                }
            }
        }
        .chartXAxis {
            if kind != "sparkline" {
                AxisMarks { value in
                    if let raw = value.as(String.self), let index = Int(raw), points.indices.contains(index) {
                        AxisValueLabel { Text(points[index].label).lineLimit(1) }
                    }
                }
            }
        }
        .chartYAxis(kind == "sparkline" ? .hidden : .automatic)
        .chartXSelection(value: Binding<String?>(
            get: { selection.map(String.init) },
            set: { if let raw = $0 { selection = Int(raw) } }
        ))
        .chartOverlay { chart in
            GeometryReader { proxy in
                Color.clear.contentShape(Rectangle()).onTapGesture { tap in
                    guard let frame = chart.plotFrame else { return }
                    let x = tap.x - proxy[frame].minX
                    if let raw: String = chart.value(atX: x) { selection = Int(raw) }
                }
            }
        }
    }

    private var polar: some View {
        let donut = kind == "donut"
        let weights = points.map { max(0,$0.value) }
        let maximum = max(weights.max() ?? 0, Double.leastNormalMagnitude)
        let normalized = weights.map { $0 / maximum }
        let total = normalized.reduce(0,+)
        return GeometryReader { proxy in
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let r = min(size.width,size.height) * 0.39
                var path = Path()
                var start = -Double.pi / 2
                for i in points.indices {
                    if donut {
                        let end = start + 2 * .pi * normalized[i] / max(1, total)
                        var arc = Path()
                        arc.addArc(center: center, radius: r, startAngle: .radians(start), endAngle: .radians(end), clockwise: false)
                        let alpha = 0.42 + 0.55 * Double(i+1) / Double(points.count)
                        context.stroke(arc, with: .color(color.opacity(alpha)), lineWidth: selection == i ? 24 : 17)
                        start = end
                    } else {
                        let angle = 2 * .pi * Double(i) / Double(points.count)
                        func point(_ f: Double) -> CGPoint {
                            CGPoint(x: center.x + sin(angle)*r*f, y: center.y - cos(angle)*r*f)
                        }
                        var axis = Path()
                        axis.move(to: center)
                        axis.addLine(to: point(1))
                        context.stroke(axis, with: .color(AmberTheme.muted.opacity(0.45)))
                        if i == 0 { path.move(to: point(normalized[i])) }
                        else { path.addLine(to: point(normalized[i])) }
                        if points.count <= 10 {
                            context.draw(Text(points[i].label.prefix(6)).font(.caption2), at: point(1.15))
                        }
                    }
                }
                if !donut {
                    path.closeSubpath()
                    context.fill(path, with: .color(color.opacity(0.16)))
                    context.stroke(path, with: .color(color), lineWidth: 2)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { p in
                let angle = atan2(p.x - proxy.size.width/2, proxy.size.height/2 - p.y)
                let fraction = (angle < 0 ? angle + 2 * .pi : angle) / (2 * .pi)
                if donut {
                    var sum = 0.0
                    selection = normalized.indices.first { i in sum += normalized[i]; return sum >= fraction * total }
                } else { selection = Int((fraction * Double(points.count)).rounded()) % points.count }
            }
        }
    }
}
