import XCTest
@testable import Sunstack

final class PreviewCadenceTests: XCTestCase {
    func testChangingForegroundTargetsThirtyCapturesPerSecondWithinBudget() {
        XCTAssertTrue((295...305).contains(simulate(mode: .key, changes: true)))
        XCTAssertTrue((165...170).contains(simulate(mode: .key, changes: true, work: .milliseconds(55))))
    }

    func testStaticAndBackgroundKeepCaptureCountLow() {
        XCTAssertLessThanOrEqual(simulate(mode: .key, changes: false), 17)
        XCTAssertLessThanOrEqual(simulate(mode: .visible, changes: true), 12)
        XCTAssertLessThanOrEqual(simulate(mode: .lowRefresh, changes: true), 12)
        XCTAssertEqual(simulate(mode: .hidden, changes: true), 0)
    }

    func testRecentInputBypassesBackoffOnlyInFocusedWindow() {
        let delays = [PreviewCadence.Mode.key, .visible, .lowRefresh, .hidden].map {
            PreviewCadence.delay(mode: $0, unchangedFrames: 12, recentlyInteracted: true, work: .milliseconds(8))
        }
        XCTAssertEqual(delays, [.milliseconds(25), .milliseconds(1400), .milliseconds(1600), nil])
    }

    func testSlowCaptureStillYieldsBeforeNextCapture() {
        XCTAssertEqual(PreviewCadence.delay(mode: .key, unchangedFrames: 0, recentlyInteracted: false, work: .milliseconds(185)),
                       .milliseconds(4))
    }

    func testStaticForegroundProgressivelyBacksOffAndRecoversOnChanges() {
        let delays = [2, 3, 6, 9, 12, 20, 0].map {
            PreviewCadence.delay(mode: .key, unchangedFrames: $0, recentlyInteracted: false, work: .milliseconds(8))
        }
        XCTAssertEqual(delays, [.milliseconds(25), .milliseconds(100), .milliseconds(400), .seconds(1),
                                .milliseconds(1500), .milliseconds(1500), .milliseconds(25)])
    }

    private func simulate(mode: PreviewCadence.Mode, changes: Bool, work: Duration = .milliseconds(8)) -> Int {
        var elapsed = Duration.zero
        var captures = 0
        while elapsed < .seconds(10) {
            guard let delay = PreviewCadence.delay(mode: mode, unchangedFrames: changes ? 0 : captures,
                                                  recentlyInteracted: false, work: work) else { break }
            captures += 1
            elapsed += work + delay
        }
        return captures
    }
}
