import CoreGraphics
import XCTest
@testable import Sunstack

final class PreviewFrameCacheTests: XCTestCase {
    @MainActor
    func testFrameCanBeSharedWhileDisplayedAndReleasedWhenViewsClose() async throws {
        let cache = PreviewFrameCache<CGImage>()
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
        var first: CGImage? = try await cache.frame(for: id, consumer: UUID()) { try capture() }
        observed = first
        var second: CGImage? = try await cache.frame(for: id, consumer: UUID()) { try capture() }
        XCTAssertTrue(first === second)
        XCTAssertEqual(captures, 1)

        first = nil
        second = nil
        XCTAssertNil(observed)
        _ = try await cache.frame(for: id, consumer: UUID()) { try capture() }
        XCTAssertEqual(captures, 2)
    }
    @MainActor
    func testSameWindowRequestsFreshFrameEvenInsideSharingInterval() async throws {
        let cache = PreviewFrameCache<CGImage>()
        let device = UUID()
        let window = UUID()
        let context = try XCTUnwrap(CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8,
                                              bytesPerRow: 16, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let first = try await cache.frame(for: device, consumer: window) { try XCTUnwrap(context.makeImage()) }
        var refreshed = false
        _ = try await cache.frame(for: device, consumer: window) {
            refreshed = true
            return first
        }
        XCTAssertTrue(refreshed)
    }

}
