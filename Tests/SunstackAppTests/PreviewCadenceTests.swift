import XCTest
@testable import Sunstack

final class PreviewCadenceTests: XCTestCase {
    func testChangingKeyWindowTargetsAboutTenCapturesPerSecond() {
        let result = simulate(mode: .key, changes: true)
        XCTAssertGreaterThanOrEqual(result, 90)
        XCTAssertLessThanOrEqual(result, 100)
        print("10-second changing foreground simulation: \(result) captures")
    }

    func testStaticAndBackgroundKeepCaptureCountLow() {
        let stalled = simulate(mode: .key, changes: false)
        let visible = simulate(mode: .visible, changes: true)
        let lowRefresh = simulate(mode: .lowRefresh, changes: true)
        XCTAssertLessThanOrEqual(stalled, 17)
        XCTAssertLessThanOrEqual(visible, 12)
        XCTAssertLessThanOrEqual(lowRefresh, 12)
        XCTAssertEqual(simulate(mode: .hidden, changes: true), 0)
        print("10-second static foreground, visible background, and low-refresh simulations: \(stalled), \(visible), \(lowRefresh) captures")
    }

    func testRecentInputTemporarilySpeedsUpStaticForeground() {
        XCTAssertEqual(PreviewCadence.delay(mode: .key, unchangedFrames: 3, recentlyInteracted: true, work: .milliseconds(55)),
                       .milliseconds(50))
        XCTAssertEqual(PreviewCadence.delay(mode: .key, unchangedFrames: 3, recentlyInteracted: false, work: .milliseconds(55)),
                       .milliseconds(750))
    }

    func testSlowCaptureDoesNotCauseAnOverlappingOrImmediateCapture() {
        XCTAssertEqual(PreviewCadence.delay(mode: .key, unchangedFrames: 0, recentlyInteracted: false, work: .milliseconds(185)),
                       .milliseconds(15))
    }

    func testStaticForegroundProgressivelyBacksOffAndRecoversOnChanges() {
        let delays = [3, 6, 12, 20].map {
            PreviewCadence.delay(mode: .key, unchangedFrames: $0, recentlyInteracted: false, work: .milliseconds(55))
        }
        XCTAssertEqual(delays, [.milliseconds(750), .seconds(1), .milliseconds(1500), .milliseconds(1500)])
        XCTAssertEqual(PreviewCadence.delay(mode: .key, unchangedFrames: 0, recentlyInteracted: false, work: .milliseconds(55)),
                       .milliseconds(50))
        XCTAssertEqual(PreviewCadence.delay(mode: .key, unchangedFrames: 20, recentlyInteracted: true, work: .milliseconds(55)),
                       .milliseconds(50))
    }

    private func simulate(mode: PreviewCadence.Mode, changes: Bool) -> Int {
        let frameWork = Duration.milliseconds(55)
        var elapsed = Duration.zero
        var captures = 0
        while elapsed < .seconds(10) {
            guard let delay = PreviewCadence.delay(mode: mode, unchangedFrames: changes ? 0 : captures, recentlyInteracted: false,
                                                  work: frameWork) else { break }
            captures += 1
            elapsed += frameWork + delay
        }
        return captures
    }
}
