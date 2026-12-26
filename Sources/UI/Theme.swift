import SwiftUI
#if canImport(AppKit)
import AppKit
#endif

enum CastTheme {
    /// Mint teal from the app icon.
    static let accent = Color(red: 0.36, green: 0.79, blue: 0.65)
    /// Dark teal for text and icons on `accent`.
    static let onAccent = Color(red: 0.02, green: 0.20, blue: 0.17)
    static let accentWarm = Color(red: 0.98, green: 0.56, blue: 0.28)
    static let cardBg = Color(white: 1, opacity: 0.055)
    static let cardStroke = Color(white: 1, opacity: 0.09)
    static let surfaceBg = Color(white: 0.15)
    static let windowBg = Color(red: 0.055, green: 0.07, blue: 0.07)
    static let secondaryText = Color(white: 0.66)
}

/// The main call to action: a filled accent button with dark text.
struct CastPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(CastTheme.onAccent)
            .padding(.horizontal, 22)
            .padding(.vertical, 11)
            .background(CastTheme.accent.opacity(configuration.isPressed ? 0.8 : 1), in: RoundedRectangle(cornerRadius: 10))
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
    }
}

/// The app's own icon, for headers.
struct AppIconImage: View {
    var size: CGFloat = 48
    var body: some View {
        icon
            .resizable()
            .interpolation(.high)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }

    #if canImport(AppKit)
    private var icon: Image { Image(nsImage: NSApplication.shared.applicationIconImage) }
    #else
    private var icon: Image { Image("AppMark") }
    #endif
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

    /// A flat card on the dark window background.
    func castCard(cornerRadius: CGFloat = 14) -> some View {
        background(CastTheme.cardBg, in: RoundedRectangle(cornerRadius: cornerRadius))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius).stroke(CastTheme.cardStroke))
    }
}
