import Charts
import SwiftUI

struct GenUIChart: View {
    let points: [(label: String, value: Double)]
    let kind: String
    let color: Color
    let unit: String
    let showValues: Bool
    @State private var selection: Int?
    @State private var angle: Double?

    private var selected: Int? {
        if kind == "donut", let angle {
            var total = 0.0
            return points.indices.first { i in
                total += max(0, points[i].value)
                return angle <= total
            }
        }
        guard let selection, points.indices.contains(selection) else { return nil }
        return selection
    }

    private func readout(_ i: Int) -> String {
        points[i].label + "  " + GenUIJSONValue.double(points[i].value).displayText + unit
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if kind == "radar" {
                radar
            } else if kind == "donut" {
                Chart(points.indices, id: \.self) { i in
                    SectorMark(angle: .value("占比", max(0, points[i].value)), innerRadius: .ratio(0.64),
                               outerRadius: .ratio(selected == i ? 1 : 0.93), angularInset: 1.5)
                        .cornerRadius(3)
                        .foregroundStyle(color.opacity(1 - Double(i % 5) * 0.14))
                }
                .chartAngleSelection(value: $angle)
                .frame(height: 156)
            } else {
                series
            }
            if showValues {
                DesktopWrappingFlowLayout(horizontalSpacing: 10) {
                    ForEach(points.indices, id: \.self) { i in
                        Text(readout(i)).foregroundStyle(selected == i ? color : AmberTheme.foreground2)
                            .onHover { if $0 { select(i) } }
                            .onTapGesture { select(i) }
                    }
                }
            } else {
                Text(selected.map(readout) ?? " ").lineLimit(1).foregroundStyle(color)
            }
        }
        .font(.caption.monospacedDigit())
    }

    private func select(_ i: Int) {
        selection = i
        if kind == "donut" {
            angle = points.prefix(i).reduce(0.0) { $0 + max(0,$1.value) } + max(0, points[i].value) / 2
        }
    }

    private var series: some View {
        Chart(points.indices, id: \.self) { i in
            let x = PlottableValue.value("项目", i)
            let y = PlottableValue.value("数值", points[i].value)
            if kind == "bar" {
                BarMark(x: x, y: y, width: .fixed(min(28, 240 / CGFloat(points.count)))).foregroundStyle(color.opacity(selected == i ? 1 : 0.74)).cornerRadius(4)
            } else {
                if kind == "area" {
                    AreaMark(x: x, y: y).foregroundStyle(color.opacity(0.14))
                }
                LineMark(x: x, y: y).foregroundStyle(color)
                if selected == i || points.count == 1 {
                    PointMark(x: x, y: y).foregroundStyle(color)
                }
            }
        }
        .chartXScale(range: .plotDimension(startPadding: 18, endPadding: 18))
        .chartXAxis {
            if kind != "sparkline" {
                AxisMarks(values: .automatic(desiredCount: min(6, points.count))) { axis in
                    if let index = axis.as(Int.self), points.indices.contains(index) {
                        AxisValueLabel { Text(points[index].label) }
                    }
                }
            }
        }
        .chartYAxis(kind == "sparkline" ? .hidden : .automatic)
        .chartXSelection(value: $selection)
        .frame(height: kind == "sparkline" ? 52 : 156)
    }

    private var radar: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2, y: size.height / 2)
            let radius = min(center.x, center.y) * 0.78
            let maxValue = points.map { abs($0.value) }.max() ?? 1
            func point(_ i: Int, _ scale: Double) -> CGPoint {
                let radians = Double(i) * 2 * .pi / Double(points.count) - .pi / 2
                return CGPoint(x: center.x + cos(radians) * radius * scale,
                               y: center.y + sin(radians) * radius * scale)
            }
            for ring in 1...5 {
                var path = Path()
                for i in points.indices {
                    let scale = ring == 5 ? max(0,points[i].value) / max(maxValue,0.000001) : Double(ring) / 4
                    let p = point(i, scale)
                    if i == 0 { path.move(to: p) } else { path.addLine(to: p) }
                    if ring == 4 {
                        context.draw(Text(points[i].label).font(.caption2), at: point(i, 1.15))
                    }
                }
                path.closeSubpath()
                if ring == 5 { context.fill(path, with: .color(color.opacity(0.15))) }
                context.stroke(path, with: .color(color.opacity(ring == 5 ? 1 : 0.18)), lineWidth: ring == 5 ? 2 : 1)
            }
        }
        .frame(height: 194)
    }
}
