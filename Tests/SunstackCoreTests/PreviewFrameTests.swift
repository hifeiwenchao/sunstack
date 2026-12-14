import Foundation
import XCTest
@testable import SunstackCore

final class PreviewFrameTests: XCTestCase {
    func testRawFrameComparisonDetectsOneChangedPixel() throws {
        var original = Data([2, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 2, 3, 255, 4, 5, 6, 255])
        let first = try ScreenCaptureMethod.rawShell.decodeFrame(original)
        XCTAssertTrue(first.matches(try ScreenCaptureMethod.rawExec.decodeFrame(original)))
        original[22] = 7
        XCTAssertFalse(first.matches(try ScreenCaptureMethod.rawShell.decodeFrame(original)))
        original[22] = 6
        original[12] = 2
        XCTAssertFalse(first.matches(try ScreenCaptureMethod.rawShell.decodeFrame(original)))
    }

    func testRawImageKeepsItsPixelsAfterCaptureFrameIsReleased() throws {
        var frame: PreviewFrame? = try ScreenCaptureMethod.rawShell.decodeFrame(
            Data([1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 1, 0, 0, 0, 10, 20, 30, 255]))
        let image = try XCTUnwrap(frame?.image)
        frame = nil
        let provider = try XCTUnwrap(image.dataProvider)
        let pixels = try XCTUnwrap(provider.data) as Data
        XCTAssertEqual(pixels, Data([10, 20, 30, 255]))
    }
}
