import CoreGraphics
import Foundation
import Testing
@testable import DesignSystem

@MainActor @Test func remoteImageTriesTheFallbackOnlyOnce() {
    let wide = URL(filePath: "/wide.jpg")
    let poster = URL(filePath: "/poster.jpg")
    #expect(RemoteImage(url: wide, fallbackURL: poster).urls == [wide, poster])
    #expect(RemoteImage(url: nil, fallbackURL: poster).urls == [poster])
    #expect(RemoteImage(url: wide, fallbackURL: wide).urls == [wide])
    #expect(RemoteImage(url: nil).urls.isEmpty)
}

@Test func carouselRetainsOnlyCurrentAndNextDespiteLateLoads() throws {
    let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                         bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    let image = try DecodedImage(cgImage: #require(context.makeImage()))
    let urls = (0..<5).map { URL(filePath: "/backdrop-\($0)") }
    var cache = BackdropCache()
    for i in urls.indices {
        let current = urls[i], next = urls[(i + 1) % urls.count]
        cache.select(current, next: next)
        if i > 0 { #expect(cache[current]?.cgImage === image.cgImage) }
        cache[current] = image
        cache[next] = image
        for url in urls where url != current && url != next {
            cache[url] = image
            #expect(cache[url] == nil)
        }
        #expect(cache[current] != nil && cache[next] != nil)
    }
    cache.select(urls[0], next: nil)
    #expect(cache[urls[0]] != nil && cache[urls[4]] == nil)
}
