import Foundation
import XCTest
@testable import SunstackCore

final class EmulatorScreenshotTests: XCTestCase {
    func testFrameRequiresMatchingNaturalOrientationAndScreenSize() throws {
        let portrait = try XCTUnwrap(EmulatorScreenshot.Viewport(output: "Viewport INTERNAL: displayId=0, orientation=0, logicalFrame=[0, 0, 2, 1], physicalFrame=[0, 0, 2, 1], deviceSize=[2, 1], isActive=[1]"))
        let actual = try EmulatorScreenshot.decode(response(rotation: 0, timestamp: 1), matching: portrait)
        XCTAssertEqual(actual.image.width, 2)
        XCTAssertEqual(actual.image.height, 1)
        XCTAssertEqual(actual.image.dataProvider?.data as Data?, Data([1, 2, 3, 255, 4, 5, 6, 255]))
        XCTAssertTrue(actual.matches(try EmulatorScreenshot.decode(response(rotation: 0, timestamp: 2), matching: portrait)))
        XCTAssertThrowsError(try EmulatorScreenshot.decode(response(rotation: 2, timestamp: 3), matching: portrait))
        XCTAssertThrowsError(try EmulatorScreenshot.decode(Data(response(rotation: 0, timestamp: 1).dropLast()), matching: portrait))
        XCTAssertNil(EmulatorScreenshot.Viewport(output: "Viewport INTERNAL: displayId=0, orientation=2, logicalFrame=[0, 0, 2, 1], physicalFrame=[0, 0, 2, 1], deviceSize=[2, 1], isActive=[1]"))
        XCTAssertNil(EmulatorScreenshot.Viewport(output: "Viewport INTERNAL: displayId=0, orientation=0, logicalFrame=[0, 0, 1, 1], physicalFrame=[0, 0, 2, 1], deviceSize=[2, 1], isActive=[1]"))
    }

    private func response(rotation: UInt8, timestamp: UInt8) -> Data {
        let payload: [UInt8] = [10, 10, 8, 1, 18, 2, 8, rotation, 24, 2, 32, 1,
                                34, 8, 1, 2, 3, 255, 4, 5, 6, 255, 48, timestamp]
        return Data([0, 0, 0, 0, UInt8(payload.count)] + payload)
    }
}
