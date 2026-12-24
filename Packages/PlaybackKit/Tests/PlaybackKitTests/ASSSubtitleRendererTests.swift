import AppKit
import SwiftLibass
import Testing
@testable import PlaybackNative

struct ASSSubtitleRendererTests {
    static let header = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 640
    PlayResY: 360
    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,Helvetica,36,&H0000FF00,&H0000FF00,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,0,0,7,0,0,0,1
    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    """

    @Test func bundledRendererUsesPatchedLibass() {
        // Swift 封装的版本与实际链接的 libass 版本无关。
        #expect(ass_library_version() >= 0x01705000)
    }

    @Test func bilingualSubtitlesRenderBothLines() throws {
        let renderer = try #require(ASSSubtitleRenderer(header: Self.header, fonts: []))
        renderer.add(event: "0,0,Default,,0,0,0,,{\\pos(40,40)}Hello, world!", start: 0, end: 3)
        renderer.add(event: "1,0,Default,,0,0,0,,{\\pos(40,160)}你好，世界！", start: 1, end: 2)
        let size = CGSize(width: 640, height: 360)
        let first = try #require(renderer.render(at: 0.5, size: size).image)
        let both = try #require(renderer.render(at: 1.5, size: size).image)
        #expect(both.position.height > first.position.height + 0.25)
        let last = try #require(renderer.render(at: 2.5, size: size).image)
        #expect(first.position == last.position)
    }

    @Test func preservesPositionColorAndRepeatedReadOrder() throws {
        let renderer = try #require(ASSSubtitleRenderer(header: Self.header, fonts: []))
        renderer.add(event: "0,0,Default,,0,0,0,,{\\pos(80,60)}Original style", start: 0, end: 2)
        renderer.add(event: "0,0,Default,,0,0,0,,{\\pos(320,240)}Second line", start: 2, end: 4)
        let first = try #require(renderer.render(at: 1, size: CGSize(width: 640, height: 360)).image)
        #expect(first.position.minX > 0.1 && first.position.minX < 0.2)
        #expect(first.position.minY > 0.1 && first.position.minY < 0.3)
        let bitmap = NSBitmapImageRep(cgImage: first.cgImage)
        let colors = (0..<bitmap.pixelsHigh).flatMap { y in
            (0..<bitmap.pixelsWide).compactMap { bitmap.colorAt(x: $0, y: y)?.usingColorSpace(.deviceRGB) }
        }
        #expect(colors.contains { $0.alphaComponent > 0.5 && $0.greenComponent > 0.7
            && $0.redComponent < 0.2 && $0.blueComponent < 0.2 })
        #expect(!renderer.render(at: 1, size: CGSize(width: 640, height: 360)).changed)
        let second = try #require(renderer.render(at: 3, size: CGSize(width: 640, height: 360)).image)
        #expect(second.position.minX > 0.45)
        #expect(second.position.minY > 0.6)
        #expect(renderer.render(at: 5, size: CGSize(width: 640, height: 360)).image == nil)
    }

    @Test func preservesMotionAndRelativePositionAfterResize() throws {
        let renderer = try #require(ASSSubtitleRenderer(header: Self.header, fonts: []))
        renderer.add(event: "0,0,Default,,0,0,0,,{\\move(40,60,340,60)}Moving", start: 0, end: 4)
        let first = try #require(renderer.render(at: 1, size: CGSize(width: 640, height: 360)).image)
        let later = try #require(renderer.render(at: 2, size: CGSize(width: 640, height: 360)).image)
        #expect(later.position.minX > first.position.minX + 0.1)
        let resized = try #require(renderer.render(at: 2, size: CGSize(width: 1280, height: 720)).image)
        #expect(abs(resized.position.minX - later.position.minX) < 0.01)
        #expect(abs(resized.position.minY - later.position.minY) < 0.01)
        #expect(resized.cgImage.width > later.cgImage.width * 18 / 10)
    }

    @Test func keepsSimultaneousLayers() throws {
        let renderer = try #require(ASSSubtitleRenderer(header: Self.header, fonts: []))
        renderer.add(event: "0,0,Default,,0,0,0,,{\\pos(80,60)}Original style", start: 0.1, end: 89.9)
        _ = renderer.render(at: 13, size: CGSize(width: 640, height: 360))
        renderer.add(event: "1,1,Default,,0,0,0,,{\\an5\\pos(320,180)\\c&H0088FF&}Second layer", start: 0.1, end: 89.9)
        let image = try #require(renderer.render(at: 13, size: CGSize(width: 640, height: 360)).image)
        #expect(image.position.height > 0.3)
        let bitmap = NSBitmapImageRep(cgImage: image.cgImage)
        let colors = (0..<bitmap.pixelsHigh).flatMap { y in
            (0..<bitmap.pixelsWide).compactMap { bitmap.colorAt(x: $0, y: y)?.usingColorSpace(.deviceRGB) }
        }
        #expect(colors.contains { $0.alphaComponent > 0.5 && $0.greenComponent > 0.7 && $0.redComponent < 0.2 })
        #expect(colors.contains { $0.alphaComponent > 0.5 && $0.redComponent > 0.7 && $0.greenComponent > 0.2 && $0.blueComponent < 0.2 })
    }
}

extension ASSSubtitleRendererTests {
    @MainActor
    @Test func latestFrameSurvivesBurstAndInvalidation() async throws {
        var displayed: [NativeSubtitleImage?] = []
        let queue = ASSRenderQueue(header: Self.header, fonts: []) { displayed.append($0) }
        queue.cues = [.init(id: 1, startTime: 1, endTime: 3, body: .text("0,0,Default,,0,0,0,,Hello"))]
        let size = CGSize(width: 640, height: 360)
        for i in 0..<500 {
            queue.render(at: i.isMultiple(of: 2) ? 2 : 4, size: size)
        }
        queue.invalidateFrame()
        queue.render(at: 2, size: size)
        for _ in 0..<200 where displayed.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(displayed.count == 1)
        #expect(displayed.first??.canvasSize == size)
        queue.render(at: 4, size: size)
        for _ in 0..<200 where displayed.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(displayed.count == 2)
        #expect(displayed.last.flatMap { $0 } == nil)
    }
}

@Test func insertingEarlierASSCuesReusesOnlyUnchangedDialogue() {
    let cached = NativePlayerEngine.NativeCue(id: 2, startTime: 2, endTime: 4,
                                              text: "已清理", assEvent: "{\\i1}原文", image: nil)
    let result = NativePlayerEngine.mapCues([
        .init(id: 1, startTime: 0, endTime: 1, body: .text("{\\i1}前插")),
        .init(id: 2, startTime: 2, endTime: 4, body: .text("{\\i1}原文")),
    ], isASS: true, previous: [cached])
    #expect(result.compactMap(\.text) == ["前插", "已清理"])
    let changed = NativePlayerEngine.mapCues([
        .init(id: 2, startTime: 2, endTime: 4, body: .text("{\\i1}修改")),
    ], isASS: true, previous: result)
    #expect(changed.first?.text == "修改")
}
