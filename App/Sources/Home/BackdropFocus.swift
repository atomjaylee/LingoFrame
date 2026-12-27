import CoreGraphics
import Foundation
import Synchronization
import Vision

/// 大图裁切的焦点：先找人脸，没有人脸再找画面里最显眼的区域，都找不到就偏上取景。
/// 坐标归一化到 0...1，原点在左上角。每张图只算一次，按地址缓存。
actor BackdropFocus {
    static let shared = BackdropFocus(detect: detect)
    static let server = BackdropFocus(detect: people)
    private let detector: @Sendable (CGImage) -> CGPoint?

    private init(detect: @escaping @Sendable (CGImage) -> CGPoint?) {
        detector = detect
    }

    /// 识别不到主体时的焦点：海报的人物和主体大多在上半部分，底部又压着渐变和文字。
    static let fallback = CGPoint(x: 0.5, y: 0.3)

    private nonisolated let cache = Mutex<[URL: CGPoint]>([:])

    nonisolated func cachedPoint(for url: URL) -> CGPoint? {
        cache.withLock { $0[url] }
    }

    func point(for image: CGImage, url: URL) -> CGPoint {
        if let cached = cachedPoint(for: url) { return cached }
        let point = detector(image) ?? Self.fallback
        cache.withLock { $0[url] = point }
        return point
    }

    /// 较矮的单服横幅要照顾远景里的小人物。用人物框上部定位，不让大片天空抢走焦点。
    private static func people(in image: CGImage) -> CGPoint? {
        let request = VNDetectHumanRectanglesRequest()
        request.upperBodyOnly = false
        try? VNImageRequestHandler(cgImage: image).perform([request])
        let boxes = (request.results ?? []).map(\.boundingBox)
        guard let largest = boxes.map({ $0.height }).max() else { return nil }
        let people = boxes.filter { $0.height >= largest * 0.5 }
        let top = people.map { 1 - $0.maxY + 0.15 * $0.height }.min() ?? 0
        return CGPoint(x: 0.5, y: top)
    }

    private static func detect(in image: CGImage) -> CGPoint? {
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        let faces = VNDetectFaceRectanglesRequest()
        let saliency = VNGenerateAttentionBasedSaliencyImageRequest()
        try? handler.perform([faces, saliency])

        // 太小的脸多半是背景里的路人，只看最大那张脸一半尺寸以上的。
        let faceBoxes = (faces.results ?? []).map(\.boundingBox)
        if let largest = faceBoxes.map({ $0.width * $0.height }).max() {
            let main = faceBoxes.filter { $0.width * $0.height >= largest * 0.25 }
            return topLeftCenter(of: main)
        }
        let salient = (saliency.results ?? []).flatMap { $0.salientObjects ?? [] }.map(\.boundingBox)
        return salient.isEmpty ? nil : topLeftCenter(of: salient)
    }

    /// Vision 的坐标原点在左下角，转成左上角。
    private static func topLeftCenter(of boxes: [CGRect]) -> CGPoint? {
        guard let first = boxes.first else { return nil }
        let union = boxes.dropFirst().reduce(first) { $0.union($1) }
        return CGPoint(x: union.midX, y: 1 - union.midY)
    }
}
