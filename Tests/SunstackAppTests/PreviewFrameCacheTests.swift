import CoreGraphics
import XCTest
@testable import Sunstack

final class PreviewFrameCacheTests: XCTestCase {
    @MainActor
    func testFrameCanBeSharedWhileDisplayedAndReleasedWhenViewsClose() async throws {
        let cache = PreviewFrameCache()
        let id = UUID()
        var captures = 0
        func capture() throws -> CGImage {
            captures += 1
            let context = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8,
                                    bytesPerRow: 128, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            return try XCTUnwrap(context?.makeImage())
        }

        weak var observed: CGImage?
        var first: CGImage? = try await cache.frame(for: id) { try capture() }
        observed = first
        var second: CGImage? = try await cache.frame(for: id) { try capture() }
        XCTAssertTrue(first === second)
        XCTAssertEqual(captures, 1)

        first = nil
        second = nil
        XCTAssertNil(observed)
        _ = try await cache.frame(for: id) { try capture() }
        XCTAssertEqual(captures, 2)
    }
}
