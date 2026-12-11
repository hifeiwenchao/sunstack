import Foundation
import XCTest
import SunstackCore
@testable import Sunstack

final class DevicePairTests: XCTestCase {
    @MainActor
    func testNamedPairRetainsOrderAndCanBeEditedAndDeletedAcrossReloads() async throws {
        let suite = "dev.sunstack.tests.pairs.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let left = UUID()
        let right = UUID()
        let store = DevicePairStore(defaults: defaults)
        XCTAssertFalse(store.save(id: nil, name: " ", left: left, right: right))
        XCTAssertFalse(store.save(id: nil, name: "无效", left: left, right: left))
        XCTAssertTrue(store.save(id: nil, name: " 常用 双开 ", left: left, right: right))

        let reopened = DevicePairStore(defaults: defaults)
        let pair = try XCTUnwrap(reopened.pairs.first)
        XCTAssertEqual(pair.name, "常用 双开")
        XCTAssertEqual(pair.instanceIDs, [left, right])
        XCTAssertTrue(reopened.save(id: pair.id, name: "对换", left: right, right: left))
        let edited = DevicePairStore(defaults: defaults)
        XCTAssertEqual(edited.pairs.map(\.id), [pair.id])
        XCTAssertEqual(edited.pairs.first?.instanceIDs, [right, left])
        edited.remove(pair.id)
        XCTAssertTrue(DevicePairStore(defaults: defaults).pairs.isEmpty)
    }

    func testLaunchPlanStartsOnlyStoppedInstancesAndRejectsMissingOrBusyInstances() throws {
        let left = UUID()
        let right = UUID()
        let pair = DevicePair(id: UUID(), name: "双开", left: left, right: right)
        func state(_ status: InstanceStatus, operation: String? = nil) -> InstanceState {
            var state = InstanceState()
            state.runtimeStatus = status
            state.operation = operation
            return state
        }
        let stopped = state(.stopped)
        let ready = state(.ready)
        let booting = state(.booting, operation: "正在启动安卓")
        let stopping = state(.ready, operation: "正在停止安卓")
        let disconnected = state(.disconnected)
        func planned(_ states: [UUID: InstanceState], bootingIDs: Set<UUID> = []) -> [UUID]? {
            pair.instancesToStart(states: states, bootingIDs: bootingIDs)
        }
        XCTAssertEqual(planned([left: stopped, right: ready]), [left])
        XCTAssertEqual(planned([left: stopped, right: stopped]), [left, right])
        XCTAssertEqual(planned([left: booting, right: ready], bootingIDs: [left]), [])
        XCTAssertNil(planned([left: stopping, right: ready]))
        XCTAssertNil(planned([left: disconnected, right: ready]))
        XCTAssertNil(planned([left: ready]))
    }
}
