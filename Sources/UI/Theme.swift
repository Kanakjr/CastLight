import SwiftUI

enum CastTheme {
    static let accent = Color(red: 0.18, green: 0.85, blue: 0.48)
    static let accentWarm = Color(red: 0.98, green: 0.56, blue: 0.28)
    static let cardBg = Color(white: 0.11)
    static let surfaceBg = Color(white: 0.15)
    static let windowBg = Color(red: 0.05, green: 0.055, blue: 0.07)
    static let secondaryText = Color(white: 0.68)
}

extension View {
    @ViewBuilder
    func castGlassCapsule() -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular.interactive(), in: .capsule)
        } else {
            background(.ultraThinMaterial, in: Capsule())
        }
    }

    @ViewBuilder
    func castGlassCard(cornerRadius: CGFloat = 14) -> some View {
        if #available(macOS 26.0, *) {
            glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius))
        }
    }
}
