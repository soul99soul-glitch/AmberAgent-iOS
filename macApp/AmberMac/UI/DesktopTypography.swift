import AppKit
import SwiftUI

extension DesktopMessageFontFamily {
    func swiftUIFont(size: Double, weight: Font.Weight = .regular) -> Font {
        let design: Font.Design = switch self {
        case .system: .default
        case .serif: .serif
        case .mono: .monospaced
        }
        return .system(size: size, weight: weight, design: design)
    }

    func nsFont(size: Double, weight: NSFont.Weight = .regular) -> NSFont {
        let cgSize = CGFloat(size)
        switch self {
        case .system:
            return NSFont.systemFont(ofSize: cgSize, weight: weight)
        case .serif:
            let base = NSFont.systemFont(ofSize: cgSize, weight: weight)
            if let descriptor = base.fontDescriptor.withDesign(.serif),
               let serif = NSFont(descriptor: descriptor, size: cgSize) {
                return serif
            }
            return DesktopMarkdownAttributedBuilder.songtiFont(size: cgSize, weight: weight)
        case .mono:
            return NSFont.monospacedSystemFont(ofSize: cgSize, weight: weight)
        }
    }
}
