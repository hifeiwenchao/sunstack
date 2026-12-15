import CoreGraphics
import Foundation
import ImageIO

// The immutable capture bytes and CGImage may be shared by multiple windows.
package final class PreviewFrame: @unchecked Sendable {
    package let image: CGImage
    private let bytes: NSData
    private let isRaw: Bool
    private let comparisonRange: Range<Int>?

    fileprivate init(image: CGImage, bytes: NSData, isRaw: Bool, comparisonRange: Range<Int>? = nil) {
        self.image = image
        self.bytes = bytes
        self.isRaw = isRaw
        self.comparisonRange = comparisonRange
    }

    /// The capture payload includes geometry, color space and every pixel.
    package func matches(_ previous: PreviewFrame) -> Bool {
        if self === previous { return true }
        if let range = comparisonRange, let other = previous.comparisonRange {
            return image.width == previous.image.width && image.height == previous.image.height && range.count == other.count
                && memcmp(bytes.bytes.advanced(by: range.lowerBound), previous.bytes.bytes.advanced(by: other.lowerBound), range.count) == 0
        }
        return comparisonRange == nil && previous.comparisonRange == nil && isRaw == previous.isRaw && bytes.isEqual(previous.bytes)
    }
}

/// Capture methods in preferred order for a newly started device.
enum ScreenCaptureMethod: CaseIterable {
    case rawShell, rawExec, png

    var arguments: [String] {
        switch self {
        case .rawShell: return ["shell", "-T", "screencap"]
        case .rawExec: return ["exec-out", "screencap"]
        case .png: return ["exec-out", "screencap", "-p"]
        }
    }

    func decodeFrame(_ data: Data) throws -> PreviewFrame {
        switch self {
        case .rawShell, .rawExec:
            if let frame = Self.decodeRawFrame(data) { return frame }
        case .png:
            try Self.validatePNG(data)
            let options = [kCGImageSourceShouldCacheImmediately: true] as CFDictionary
            let bytes = data as NSData
            if let source = CGImageSourceCreateWithData(bytes as CFData, nil),
               let image = CGImageSourceCreateImageAtIndex(source, 0, options) {
                return PreviewFrame(image: image, bytes: bytes, isRaw: false)
            }
        }
        throw SunstackError("无法读取安卓画面。")
    }

    static func validatePNG(_ data: Data) throws {
        guard data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) else {
            throw SunstackError("模拟器未返回有效的 PNG 画面。")
        }
    }

    private static func decodeRawFrame(_ data: Data) -> PreviewFrame? {
        // Android 15 screencap sends four little-endian UInt32s followed by tightly packed RGBA rows.
        let headerSize = 16
        guard data.count >= headerSize else { return nil }
        let (width, height, pixelFormat, colorSpaceID) = data.withUnsafeBytes { bytes in
            func value(at offset: Int) -> UInt32 {
                UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt32.self))
            }
            return (value(at: 0), value(at: 4), value(at: 8), value(at: 12))
        }
        guard pixelFormat == 1, (1...8192).contains(width), (1...8192).contains(height) else { return nil }
        let bytesPerRow = Int(width) * 4
        guard data.count == headerSize + bytesPerRow * Int(height) else { return nil }
        return rgbaFrame(data, pixels: headerSize..<data.count, width: Int(width), height: Int(height), colorSpaceID: colorSpaceID,
                         comparePixelsOnly: false)
    }

    static func rgbaFrame(_ data: Data, pixels: Range<Int>, width: Int, height: Int, colorSpaceID: UInt32,
                          comparePixelsOnly: Bool = true) -> PreviewFrame? {
        guard (1...8192).contains(width), (1...8192).contains(height),
              pixels.lowerBound >= 0, pixels.upperBound <= data.count,
              pixels.count == width * height * 4 else { return nil }
        let colorSpaceName = colorSpaceID == 2 ? CGColorSpace.displayP3 : CGColorSpace.sRGB
        guard let colorSpace = CGColorSpace(name: colorSpaceName) else { return nil }
        let bytes = data as NSData
        // The image and comparison share storage. The provider owns a retain so the image can outlive its frame.
        let owner = Unmanaged.passRetained(bytes)
        guard let provider = CGDataProvider(dataInfo: owner.toOpaque(), data: bytes.bytes.advanced(by: pixels.lowerBound),
                                            size: pixels.count, releaseData: { info, _, _ in
            if let info { Unmanaged<NSData>.fromOpaque(info).release() }
        }) else {
            owner.release()
            return nil
        }
        guard let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                  bytesPerRow: width * 4, space: colorSpace,
                                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent) else { return nil }
        return PreviewFrame(image: image, bytes: bytes, isRaw: true, comparisonRange: comparePixelsOnly ? pixels : nil)
    }
}
