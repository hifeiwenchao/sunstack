import Foundation
import XCTest
import SunstackCore
@testable import Sunstack

final class AppModelTests: XCTestCase {
    func testInstanceMemoryDecodesLegacySettingsAndPersistsSelection() throws {
        let legacy = Data(#"{"highResolution":true,"lowRefresh":false,"compatibleGraphics":true}"#.utf8)
        var performance = try JSONDecoder().decode(InstancePerformance.self, from: legacy)
        XCTAssertEqual(performance.memory, .fourGiB)
        XCTAssertTrue(performance.highResolution)
        performance.memory = .threeGiB
        XCTAssertEqual(try JSONDecoder().decode(InstancePerformance.self, from: JSONEncoder().encode(performance)), performance)
    }

    @MainActor
    func testInstanceAddedDuringRepeatedSDKRefreshCanStart() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let model = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !model.busy }
        model.refresh()
        model.addInstance(named: "刷新期间创建")
        let id = try XCTUnwrap(model.selectedID)
        try await settle { !model.busy }
        model.start(id)
        XCTAssertTrue(model.canCancelBoot(id))
        model.cancelBoot(id)
        try await settle { model.state(for: id).operation == nil }
    }

    @MainActor
    func testRestoresLegacyAVDFromDiskWithSpacedDisplayName() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let id = UUID()
        let avdName = "sunstack_\(id.uuidString.lowercased())"
        let displayName = "老存档 游戏 Room"
        let avdHome = fixture.dataRoot.appendingPathComponent("avd")
        let directory = avdHome.appendingPathComponent("\(avdName).avd")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let metadata = """
            avd.ini.encoding=UTF-8
            path=\(directory.path)
            target=android-35
            """
        try metadata.write(to: avdHome.appendingPathComponent("\(avdName).ini"), atomically: true, encoding: .utf8)
        let config = try AVDConfiguration.render(image: "/legacy SDK/system-images/android-35/", architecture: .current,
                                                 avdName: avdName, displayName: displayName)
        try config.write(to: directory.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        let guestData = directory.appendingPathComponent("userdata-qemu.img")
        try Data([4, 5, 6]).write(to: guestData)

        let model = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !model.busy }
        XCTAssertEqual(model.archived.map(\.id), [id])
        XCTAssertEqual(model.archived.first?.name, displayName)
        model.restoreInstance(id)

        let selected = try XCTUnwrap(model.selectedInstance)
        XCTAssertEqual(selected.id, id)
        XCTAssertEqual(selected.name, displayName)
        XCTAssertEqual(selected.avdName, avdName)
        XCTAssertTrue(model.archived.isEmpty)
        XCTAssertEqual(try Data(contentsOf: guestData), Data([4, 5, 6]))
        let reopened = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !reopened.busy }
        XCTAssertTrue(reopened.archived.isEmpty)
        XCTAssertEqual(try XCTUnwrap(reopened.selectedInstance).name, displayName)
    }

    @MainActor
    func testRetainedInstanceRestoresWithItsDataAndOverridesWhenFormerPortIsReused() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        fixture.preferences.set(true, forKey: "highResolutionDisplay")
        fixture.preferences.set(true, forKey: "compatibleGraphics")

        let model = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !model.busy }
        XCTAssertTrue(model.environmentReady, model.environmentError ?? "")

        model.addInstance(named: "常用 实例")
        let archived = try XCTUnwrap(model.selectedInstance)
        XCTAssertNotEqual(archived.id, model.instances.first?.id)
        let overrides = InstancePerformance(highResolution: false, lowRefresh: true, compatibleGraphics: false)
        model.setPerformance(overrides, for: archived.id)
        let avd = fixture.dataRoot.appendingPathComponent("avd/\(archived.avdName).avd")
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true)
        let guestData = avd.appendingPathComponent("userdata-qemu.img")
        try Data([1, 2, 3]).write(to: guestData)

        model.removeInstance(archived.id, deleteData: false)
        try await settle { model.archived.contains { $0.id == archived.id } }
        XCTAssertFalse(model.instances.contains { $0.id == archived.id })
        XCTAssertEqual(model.selectedID, model.instances.first?.id)
        XCTAssertEqual(try Data(contentsOf: guestData), Data([1, 2, 3]))

        model.addInstance(named: "第二 台")
        let other = try XCTUnwrap(model.selectedInstance)
        XCTAssertNotEqual(other.id, archived.id)
        XCTAssertEqual(other.port, archived.port)
        XCTAssertEqual(model.performance(for: other.id),
                       InstancePerformance(highResolution: true, lowRefresh: false, compatibleGraphics: true))

        let relaunched = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !relaunched.busy }
        XCTAssertTrue(relaunched.archived.contains { $0.id == archived.id })
        relaunched.restoreInstance(archived.id)

        let restored = try XCTUnwrap(relaunched.instances.first { $0.id == archived.id })
        XCTAssertEqual(restored.avdName, archived.avdName)
        XCTAssertEqual(restored.name, archived.name)
        XCTAssertNotEqual(restored.port, other.port)
        XCTAssertEqual(relaunched.instances.first { $0.id == other.id }?.port, other.port)
        XCTAssertEqual(Set(relaunched.instances.map(\.port)).count, relaunched.instances.count)
        XCTAssertEqual(relaunched.selectedID, archived.id)
        XCTAssertEqual(relaunched.performance(for: archived.id), overrides)
        XCTAssertEqual(relaunched.performance(for: other.id), model.performance(for: other.id))
        XCTAssertFalse(relaunched.archived.contains { $0.id == archived.id })
        XCTAssertEqual(try Data(contentsOf: guestData), Data([1, 2, 3]))

        let reopened = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !reopened.busy }
        XCTAssertEqual(reopened.instances.first { $0.id == restored.id }?.port, restored.port)
        XCTAssertEqual(reopened.performance(for: restored.id), overrides)
        XCTAssertFalse(reopened.archived.contains { $0.id == restored.id })
    }

    @MainActor
    func testDeletingDefaultInstanceKeepsOtherInstanceAndItsData() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = try fixture.prepareDefaultInstance()
        let originalData = Data([1, 2, 3])
        let originalImage = try fixture.writeGuestData(originalData, for: original)
        let model = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !model.busy }
        model.addInstance(named: "保留实例")
        let other = try XCTUnwrap(model.selectedInstance)
        XCTAssertNotEqual(other.id, original.id)
        let otherData = Data([4, 5, 6])
        let otherImage = try fixture.writeGuestData(otherData, for: other)
        model.selectInstance(original.id)

        XCTAssertTrue(model.canRemoveInstance(original.id))
        model.removeInstance(original.id, deleteData: true)
        try await settle { model.state(for: original.id).operation == nil }
        XCTAssertEqual(model.instances.map(\.id), [other.id])
        XCTAssertEqual(model.selectedID, other.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: originalImage.deletingLastPathComponent().path))
        XCTAssertEqual(try Data(contentsOf: otherImage), otherData)

        let reopened = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !reopened.busy }
        XCTAssertEqual(reopened.instances.map(\.id), [other.id])
        XCTAssertEqual(reopened.selectedID, other.id)
        XCTAssertTrue(reopened.archived.isEmpty)
    }

    @MainActor
    func testDeletingLastInstanceLeavesEmptyCatalogOnRelaunchAndAllowsCreatingInstance() async throws {
        let fixture = try Fixture()
        defer { fixture.cleanup() }
        let original = try fixture.prepareDefaultInstance()
        let model = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !model.busy }

        XCTAssertTrue(model.canRemoveInstance(original.id))
        model.removeInstance(original.id, deleteData: true)
        try await settle { model.state(for: original.id).operation == nil }
        XCTAssertTrue(model.instances.isEmpty)
        XCTAssertNil(model.selectedID)
        XCTAssertNil(model.selectedInstance)

        let reopened = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !reopened.busy }
        XCTAssertTrue(reopened.instances.isEmpty)
        XCTAssertNil(reopened.selectedID)
        XCTAssertNil(reopened.selectedInstance)

        reopened.addInstance(named: "新建实例")
        let added = try XCTUnwrap(reopened.selectedInstance)
        XCTAssertEqual(reopened.instances.map(\.id), [added.id])
        XCTAssertEqual(added.name, "新建实例")
        XCTAssertNotEqual(added.id, original.id)

        let reopenedAfterAdding = AppModel(defaults: fixture.preferences, dataRoot: fixture.dataRoot)
        try await settle { !reopenedAfterAdding.busy }
        XCTAssertEqual(reopenedAfterAdding.instances.map(\.id), [added.id])
        XCTAssertEqual(reopenedAfterAdding.selectedID, added.id)
    }

    @MainActor
    private func settle(_ finished: () -> Bool) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while !finished() {
            guard clock.now < deadline else { throw SunstackError("AppModel did not reach the expected state") }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private struct Fixture {
        let root: URL
        let dataRoot: URL
        let preferences: UserDefaults
        let suite: String

        init() throws {
            let identifier = UUID().uuidString
            suite = "dev.sunstack.tests.\(identifier)"
            preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
            root = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
            dataRoot = root.appendingPathComponent("data", isDirectory: true)
            let sdk = root.appendingPathComponent("sdk", isDirectory: true)
            do {
                try writeTool("""
                    #!/bin/sh
                    if [ "$1" = devices ]; then
                        printf 'List of devices attached\n'
                    else
                        exit 1
                    fi
                    """, to: sdk.appendingPathComponent("platform-tools/adb"))
                try writeTool("#!/bin/sh\nexit 1\n", to: sdk.appendingPathComponent("emulator/emulator"))
                try writeTool("#!/bin/sh\nexit 1\n", to: sdk.appendingPathComponent("build-tools/35.0.0/aapt"))
                let image = SDKLayout(root: sdk).image(for: .current)
                try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
                try Data().write(to: image.appendingPathComponent("system.img"))
                preferences.set(sdk.path, forKey: "sdkPath")
            } catch {
                cleanup()
                throw error
            }
        }

        func cleanup() {
            preferences.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: root)
        }

        func prepareDefaultInstance() throws -> ManagedInstance {
            let catalog = InstanceCatalog.load(from: preferences, avdHome: dataRoot.appendingPathComponent("avd"))
            var instance = try XCTUnwrap(catalog.active.first)
            if !AndroidRuntime.arePortsAvailable(instance.port) {
                instance.port = try XCTUnwrap(catalog.availablePort())
                try InstanceCatalog(active: [instance], archived: []).save(to: preferences)
            }
            return instance
        }

        func writeGuestData(_ data: Data, for instance: ManagedInstance) throws -> URL {
            let home = dataRoot.appendingPathComponent("avd")
            let device = home.appendingPathComponent("\(instance.avdName).avd")
            try FileManager.default.createDirectory(at: device, withIntermediateDirectories: true)
            let config = device.appendingPathComponent("config.ini")
            try "AvdId=\(instance.avdName)\n".write(to: config, atomically: true, encoding: .utf8)
            let metadata = home.appendingPathComponent("\(instance.avdName).ini")
            try "path=\(device.path)\n".write(to: metadata, atomically: true, encoding: .utf8)
            let image = device.appendingPathComponent("userdata-qemu.img")
            try data.write(to: image)
            return image
        }

        private func writeTool(_ contents: String, to destination: URL) throws {
            let files = FileManager.default
            try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try contents.write(to: destination, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path)
        }
    }
}
