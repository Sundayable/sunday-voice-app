import AppKit
import SwiftUI

/// Sundayable "Sun" design system v2.2 (sundayable-os brand/sundayable/DESIGN.md, tokens.css) for every
/// surface of the app: onboarding, settings, menu header and the recording HUD.
/// Palette only. Sun yellow is never UI chrome; state is shown with Ink and plain text, not colour.
enum Theme {
    // Paper family
    static let paper = Color(hex: 0xFEF9F3)
    static let card = Color(hex: 0xFFFEFD)
    static let surface = Color(hex: 0xF9EDDA)
    static let band = Color(hex: 0xFBF2E4)
    static let line = Color(hex: 0xE6D7C0)
    static let ink = Color(hex: 0x1B2233)
    static let night = Color(hex: 0x001938)
    // Dark-mode panel family (v2.2 email dark set)
    static let nightPanel = Color(hex: 0x0B2447)
    static let nightWell = Color(hex: 0x122D54)
    static let sky = Color(hex: 0x9ABFFE)   // small text on Night only
    // Text
    static let textMuted = Color(hex: 0x5A5F6B)
    // Legacy names kept so existing views compile; all map onto v2.2 tokens.
    static let slate = textMuted
    static let dust = sky
    /// Former "approval" green: state now reads in Ink (light) / Paper (dark) via `structure`.
    static let approval = ink

    /// Light = Paper ground, Card panels, Ink type. Dark = Night ground, Night-panel cards, Paper type, Sky metadata.
    static func ground(_ s: ColorScheme) -> Color { s == .dark ? night : paper }
    static func panel(_ s: ColorScheme) -> Color { s == .dark ? nightPanel : card }
    static func text(_ s: ColorScheme) -> Color { s == .dark ? paper : ink }
    static func muted(_ s: ColorScheme) -> Color { s == .dark ? sky : textMuted }
    static func rule(_ s: ColorScheme) -> Color { s == .dark ? paper.opacity(0.16) : ink.opacity(0.14) }
    static func well(_ s: ColorScheme) -> Color { s == .dark ? nightWell : band }
    static func structure(_ s: ColorScheme) -> Color { s == .dark ? paper : ink }   // borders, primary fills
    static func onStructure(_ s: ColorScheme) -> Color { s == .dark ? night : paper }
    static func state(_ s: ColorScheme) -> Color { structure(s) }

    // Type: Satoshi = display/actions, Figtree = text, IBM Plex Mono = short labels.
    // Satoshi ships only in Sundayable builds (ITF FFL, not in the open-core export); fall back to the system face.
    static func display(_ size: CGFloat, semibold: Bool = false) -> Font {
        NSFont(name: "Satoshi-Bold", size: size) != nil ? .custom(semibold ? "Satoshi-Medium" : "Satoshi-Bold", size: size)
            : .system(size: size, weight: semibold ? .semibold : .bold)
    }
    static func text(_ size: CGFloat = 14, medium: Bool = false) -> Font { .custom(medium ? "Figtree-Medium" : "Figtree-Regular", size: size) }
    static func label(_ size: CGFloat = 11) -> Font { .custom("IBMPlexMono-Medium", size: size) }
    static func nsText(_ size: CGFloat, medium: Bool = false) -> NSFont {
        NSFont(name: medium ? "Figtree-Medium" : "Figtree-Regular", size: size) ?? .systemFont(ofSize: size, weight: medium ? .medium : .regular)
    }
    static func nsDisplay(_ size: CGFloat) -> NSFont { NSFont(name: "Satoshi-Bold", size: size) ?? .boldSystemFont(ofSize: size) }
    static func nsLabel(_ size: CGFloat) -> NSFont { NSFont(name: "IBMPlexMono-Medium", size: size) ?? .monospacedSystemFont(ofSize: size, weight: .medium) }

    /// Fonts ship inside the app (OFL; Satoshi under ITF FFL); register for this process only.
    static func registerFonts() {
        let urls = Bundle.main.urls(forResourcesWithExtension: "ttf", subdirectory: nil) ?? []
        if !urls.isEmpty { CTFontManagerRegisterFontURLs(urls as CFArray, .process, true, nil) }
    }

    // Brand artwork (supplied SVGs, never redrawn).
    static func brandImage(_ name: String) -> NSImage? {
        Bundle.main.url(forResource: name, withExtension: "svg").flatMap(NSImage.init(contentsOf:))
    }
    /// Supplied wordmark: Ink on light, Paper on dark.
    static func wordmark(_ s: ColorScheme) -> NSImage? { brandImage(s == .dark ? "sundayable-wordmark-butter" : "sundayable-wordmark-ink") }
    /// The favicon letterform plate (app icon / small-space use only).
    static var mark: NSImage? { brandImage("sundayable-favicon") }
    static var markOnNight: NSImage? { brandImage("sundayable-square-butter") }
}

extension Color {
    init(hex: UInt32) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}
