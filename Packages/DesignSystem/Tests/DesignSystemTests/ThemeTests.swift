import AppKit
import Foundation
import Testing
@testable import DesignSystem

@Test func parsesHexRgbaAndSystemColors() throws {
    let c = try #require(ColorToken.parse("#FF000080").usingColorSpace(.sRGB))
    #expect(abs(c.redComponent - 1) < 0.01 && abs(c.alphaComponent - 0.5) < 0.01)
    let glass = try #require(ColorToken.parse("rgba(255,255,255,0.12)").usingColorSpace(.sRGB))
    #expect(abs(glass.redComponent - 1) < 0.01 && abs(glass.alphaComponent - 0.12) < 0.01)
    #expect(ColorToken.parse("system:controlAccentColor") == .controlAccentColor)
    #expect(ColorToken.parse("bad") == .magenta)
}

@Test func pixonTokensMatchTheApprovedDesktopPalette() {
    let t = Theme.standard
    #expect(t.appearance == .dark)
    #expect(t.colors.bgBase == ColorToken(light: "#fafaf9", dark: "#222126"))
    #expect(t.colors.bgGlow == t.colors.bgBase)
    #expect(t.colors.surfaceRaised.dark == t.colors.bgBase.dark)
    #expect(t.colors.surfaceCard.dark == "#2b2a2f")
    #expect(t.colors.ink.dark == "#e6e5eb")
    #expect(t.colors.accentAmber == ColorToken(light: "#865416", dark: "#ebc58a"))
    #expect(t.metrics.sidebarWidth == 216 && t.metrics.floatingInset == 0)
    #expect(t.metrics.space(4) == 16 && t.metrics.space(6) == 24)
    #expect(t.typography.mediaTitle.weight == 300 && t.typography.statHero.size == 44)
    #expect(Theme.rex(.light).colors == t.colors)
}

@Test func pageTintIsDarkAndKeepsHue() throws {
    let warm = ArtworkColor(red: 0.8, green: 0.5, blue: 0.2)
    let tint = try #require(NSColor(warm.pageTint(dark: true)).usingColorSpace(.sRGB))
    var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
    tint.getHue(&h, saturation: &s, brightness: &b, alpha: &a)
    #expect(b <= 0.31)
    #expect(h > 0.05 && h < 0.12)
}

@Test func selectionTintKeepsArtworkHueAndContrastsWithThemeText() throws {
    func luminance(_ color: NSColor) -> Double {
        func linear(_ c: Double) -> Double { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(color.redComponent) + 0.7152 * linear(color.greenComponent)
            + 0.0722 * linear(color.blueComponent)
    }

    let base = Theme.standard.colors.bgBase
    for dark in [true, false] {
        let ink = luminance(try #require(ColorToken.parse(dark ? base.dark : base.light).usingColorSpace(.sRGB)))
        for hue in stride(from: 0.0, to: 1, by: 1.0 / 24) {
            let sample = NSColor(hue: hue, saturation: 1, brightness: dark ? 0.2 : 1, alpha: 1)
            let source = try #require(sample.usingColorSpace(.sRGB))
            let artwork = ArtworkColor(red: source.redComponent, green: source.greenComponent, blue: source.blueComponent)
            let fill = try #require(NSColor(artwork.selectionTint(dark: dark)).usingColorSpace(.sRGB))
            let difference = abs(fill.hueComponent - source.hueComponent)
            #expect(min(difference, 1 - difference) < 0.01)
            let background = luminance(fill)
            #expect((max(ink, background) + 0.05) / (min(ink, background) + 0.05) >= 4.5)
        }
    }
}

@Test func backdropTintPicksTheMainHueAndIgnoresNeutralAreas() async throws {
    let context = try #require(CGContext(data: nil, width: 24, height: 24, bitsPerComponent: 8, bytesPerRow: 96,
                                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(gray: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
    let neutral = DecodedImage(cgImage: try #require(context.makeImage()))
    #expect(await ImagePipeline.shared.dominantColor(in: neutral) == nil)

    context.setFillColor(red: 0.2, green: 0.4, blue: 0.8, alpha: 1)
    context.fill(CGRect(x: 0, y: 0, width: 10, height: 24))
    context.setFillColor(red: 1, green: 0.4, blue: 0, alpha: 1)
    context.fill(CGRect(x: 10, y: 0, width: 2, height: 24))
    let cool = DecodedImage(cgImage: try #require(context.makeImage()))
    let blue = try #require(await ImagePipeline.shared.dominantColor(in: cool))
    #expect(blue.blue > blue.red && blue.blue > blue.green)

    context.fill(CGRect(x: 10, y: 0, width: 14, height: 24))
    let warm = DecodedImage(cgImage: try #require(context.makeImage()))
    let orange = try #require(await ImagePipeline.shared.dominantColor(in: warm))
    #expect(orange.red > orange.green && orange.green > orange.blue)
}

@MainActor
@Test func storeRemembersAppearance() throws {
    let defaults = try #require(UserDefaults(suiteName: UUID().uuidString))
    let store = ThemeStore(defaults: defaults)
    #expect(store.appearance == .dark)
    store.appearance = .system
    #expect(store.current.colorScheme == nil)
    #expect(ThemeStore(defaults: defaults).appearance == .system)
}
