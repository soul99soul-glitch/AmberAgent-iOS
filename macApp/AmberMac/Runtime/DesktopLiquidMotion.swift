import SwiftUI

enum DesktopLiquidMotion {
    static func panelAnimation(reduceMotion: Bool) -> Animation {
        reduceMotion
            ? .easeOut(duration: 0.16)
            : .spring(response: 0.34, dampingFraction: 0.84)
    }
}
