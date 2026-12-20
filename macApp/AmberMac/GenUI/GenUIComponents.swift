import SwiftUI

extension Dictionary where Key == String, Value == GenUIJSONValue {
    var ink: Color {
        switch self["tone"]?.stringValue {
        case "accent": AmberTheme.accent
        case "positive": AmberTheme.accentGreen
        case "warning": AmberTheme.accentYellow
        case "danger": AmberTheme.accentRed
        default: AmberTheme.foreground
        }
    }
    var symbol: String? { self["icon"]?.stringValue.flatMap { GenUICompiler.symbols[$0] } }
    var emphasisFont: Font? {
        switch self["emphasis"]?.stringValue {
        case "hero": .largeTitle.bold()
        case "title": .title3.weight(.semibold)
        case "caption": .caption
        case "body": .body
        default: nil
        }
    }
}

struct GenUIStyle: ViewModifier {
    let node: GenUIObject
    func body(content: Content) -> some View {
        let type = node["type"]?.stringValue
        let variant = node["variant"]?.stringValue
        let decorated = type != "Card" && type != "Callout" && (variant == "outline" || variant == "tinted")
        HStack(alignment: .top, spacing: 7) {
            if let icon = node.symbol { Image(systemName: icon).foregroundStyle(node.ink) }
            content
        }
        .font(node.emphasisFont ?? .body)
        .foregroundStyle(node.ink)
        .tint(node["tone"] == nil ? AmberTheme.accent : node.ink)
        .padding(decorated ? 10 : 0)
        .background(decorated && variant == "tinted" ? node.ink.opacity(0.07) : .clear, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(decorated && variant == "outline" ? node.ink.opacity(0.38) : .clear))
    }
}

struct GenUIChips: View {
    let node: GenUIObject
    let value: GenUIJSONValue?
    let change: ((GenUIJSONValue) -> Void)?
    var body: some View {
        let multi = node["multiSelect"]?.boolValue == true
        let items = change == nil ? (value ?? node["items"])?.arrayValue : node["options"]?.arrayValue
        DesktopWrappingFlowLayout {
            ForEach(Array((items ?? []).enumerated()), id: \.offset) { _, item in
                let obj = item.objectValue ?? [:]
                let key = obj["id"]?.stringValue ?? ""
                let title = obj["label"]?.stringValue ?? item.stringValue ?? key
                let selected = multi ? value?.stringArrayValue.contains(key) == true : value?.stringValue == key
                let color = obj["tone"] != nil ? obj.ink : node.ink
                let label = HStack(spacing: 4) {
                    if let icon = obj.symbol { Image(systemName: icon) }
                    if selected && change != nil { Image(systemName: "checkmark") }
                    Text(title).lineLimit(1)
                }
                .font(node.emphasisFont ?? .caption.weight(.medium))
                .foregroundStyle(selected ? AmberTheme.accentInk : color)
                .padding(.horizontal, 10).padding(.vertical, change == nil ? 4 : 7)
                .background(selected ? AmberTheme.accentTint : color.opacity(0.07), in: Capsule())
                if let change {
                    Button {
                        if multi {
                            var keys = value?.stringArrayValue ?? []
                            if selected { keys.removeAll { $0 == key } } else { keys.append(key) }
                            change(.array(keys.map(GenUIJSONValue.string)))
                        } else { change(.string(key)) }
                    } label: { label }
                    .buttonStyle(.plain).help(obj["detail"]?.stringValue ?? title)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                } else { label }
            }
        }
    }
}

struct GenUIProgress: View {
    let node: GenUIObject
    let value: GenUIJSONValue?
    var body: some View {
        let maximum = node["max"]?.doubleValue ?? 100
        let fraction = min(1,max(0,(value?.doubleValue ?? 0) / (maximum > 0 ? maximum : 100)))
        let color = node["tone"] == nil ? AmberTheme.accent : node.ink
        HStack(spacing: 10) {
            Text(node["label"]?.stringValue ?? "")
            if node["style"] == .string("ring") {
                ZStack {
                    Circle().stroke(color.opacity(0.12), lineWidth: 5)
                    Circle().trim(from: 0, to: fraction).stroke(color, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                }.frame(width: 42, height: 42)
            } else { ProgressView(value: fraction).tint(color) }
            Text(value.map { GenUINativeSurface.formatMetric(value: $0, format: node["format"]?.stringValue,
                unit: node["unit"]?.stringValue) } ?? GenUINativeSurface.formulaErrorText).monospacedDigit()
        }
    }
}
