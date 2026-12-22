import Foundation
import ImageIO
import UniformTypeIdentifiers

extension ScreenshotUpload.Image {
    enum Issue: String, Error {
        case format = "请选择静态 PNG、JPEG 或 WebP 图片。"
        case dimensions = "每张截图的长宽最多 8192 像素，总像素最多 2000 万。"
        case encoding = "无法处理这张截图，请换一张图片。"
        case size = "压缩后每张截图最多 5 MiB，请缩小后重试。"
    }

    static func prepare(_ urls: [URL]) async throws -> [Self] {
        try urls.map { url in
            try Task.checkCancellation()
            return try autoreleasepool {
                guard url.isFileURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                      CGImageSourceGetCount(source) == 1, let type = CGImageSourceGetType(source) as String?,
                      [UTType.png, .jpeg, .webP].contains(where: { $0.identifier == type }),
                      let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = info[kCGImagePropertyPixelWidth] as? Int,
                      let height = info[kCGImagePropertyPixelHeight] as? Int else { throw Issue.format }
                guard (1...8192).contains(width), (1...8192).contains(height),
                      width * height <= 20_000_000 else { throw Issue.dimensions }
                let options: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceThumbnailMaxPixelSize: max(width, height)
                ]
                guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                    throw Issue.encoding
                }
                return try encode(image, preferPNG: type != UTType.jpeg.identifier, masks: [])
            }
        }
    }

    func redacting(_ masks: [CGRect]) async throws -> Self {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { throw Issue.encoding }
        return try Self.encode(image, preferPNG: format == .png, masks: masks)
    }

    func preview(maxPixelSize: Int) async -> CGImage? {
        guard !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
            kCGImageSourceShouldCacheImmediately: true
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    /// Render only pixels into a new opaque bitmap. Coordinates are fractions of the displayed image, from the top left.
    private static func encode(_ image: CGImage, preferPNG: Bool, masks: [CGRect]) throws -> Self {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: image.width, height: image.height,
                                      bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { throw Issue.encoding }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(rect)
        context.draw(image, in: rect)
        context.setFillColor(gray: 0, alpha: 1)
        for mask in masks {
            context.fill(CGRect(x: mask.minX * rect.width, y: (1 - mask.maxY) * rect.height,
                                width: mask.width * rect.width, height: mask.height * rect.height).integral)
        }
        guard let bitmap = context.makeImage() else { throw Issue.encoding }
        let qualities: [Double] = preferPNG ? [1, 0.9, 0.7, 0.45] : [0.92, 0.7, 0.45]
        for quality in qualities {
            try Task.checkCancellation()
            let png = quality == 1
            let data = NSMutableData()
            let type = png ? UTType.png : .jpeg
            guard let output = CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil) else {
                throw Issue.encoding
            }
            let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
            CGImageDestinationAddImage(output, bitmap, png ? nil : options)
            guard CGImageDestinationFinalize(output) else { throw Issue.encoding }
            if data.length <= 5_242_880 {
                return Self(format: png ? .png : .jpeg, data: data as Data)
            }
        }
        throw Issue.size
    }
}
