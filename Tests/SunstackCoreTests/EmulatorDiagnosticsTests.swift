import Foundation
import XCTest
@testable import SunstackCore

final class EmulatorDiagnosticsTests: XCTestCase {
    func testCPUUsesMonotonicElapsedTimeAndResetsWhenProcessChanges() {
        let start = ContinuousClock.now
        let first = EmulatorProcessSample(startedAt: 1, timestamp: start, cpuNanoseconds: 300_000_000, residentBytes: 100)
        let second = EmulatorProcessSample(startedAt: 1, timestamp: start + .seconds(2), cpuNanoseconds: 3_300_000_000, residentBytes: 200)
        let replaced = EmulatorProcessSample(startedAt: 2, timestamp: start + .seconds(3), cpuNanoseconds: 4_300_000_000, residentBytes: 300)
        XCTAssertEqual(second.cpuPercent(since: first), 150)
        XCTAssertNil(replaced.cpuPercent(since: second))
        XCTAssertNil(first.cpuPercent(since: second))
    }

    func testReadsPhysicalDisplayAndGuestOverride() {
        let display = EmulatorDisplay(output: "Physical size: 720x1280\r\nOverride size: 540x960\r\n")
        XCTAssertEqual(display.physical, "720 × 1280")
        XCTAssertEqual(display.effective, "540 × 960")
        XCTAssertNil(EmulatorDisplay(output: "adb: offline").effective)
    }

    func testRendererShowsActualGLESAndVulkanModes() {
        let log = "INFO | emuglConfig_init: vulkan_mode_selected:lavapipe gles_mode_selected:swangle\n"
        XCTAssertEqual(EmulatorDiagnostics.renderer(in: log), "OpenGL ES swangle · Vulkan lavapipe")
        XCTAssertNil(EmulatorDiagnostics.renderer(in: "INFO | Graphics backend: gfxstream"))
    }
}
