import XCTest
@testable import Sunstack

final class StoppedInstancePollingTests: XCTestCase {
    func testIdleBackoffIsPerDeviceAndResetsOnActivity() {
        var schedule = StoppedInstancePolling()
        let id = UUID()
        var now = ContinuousClock.now
        for seconds in [8, 16, 32, 64, 64] {
            XCTAssertTrue(schedule.isDue(id, now: now))
            schedule.record(.stopped, for: id, now: now)
            XCTAssertFalse(schedule.isDue(id, now: now + .seconds(seconds - 1)))
            XCTAssertTrue(schedule.isDue(UUID(), now: now))
            now += .seconds(seconds)
        }
        schedule.record(.ready, for: id, now: now)
        XCTAssertTrue(schedule.isDue(id, now: now))
        schedule.record(.stopped, for: id, now: now)
        schedule.reset(id)
        XCTAssertTrue(schedule.isDue(id, now: now))
    }
}
