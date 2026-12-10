import XCTest
@testable import SunstackCore

final class CoreTests: XCTestCase {
    let badging = """
    package: name='com.leisu.sports' versionCode='2026121010' versionName='11.3.0'
    sdkVersion:'26'
    application-label:'雷速体育'
    launchable-activity: name='com.leisu.sports.ui.splash.SplashActivity' label='雷速体育'
    native-code: 'arm64-v8a' 'armeabi-v7a'
    """
    func testAPKMetadata() throws {
        let apk = try APKInfo.parse(badging)
        XCTAssertEqual(apk.packageID, "com.leisu.sports")
        XCTAssertEqual(apk.label, "雷速体育")
        XCTAssertEqual(apk.minimumAPI, 26)
        XCTAssertEqual(apk.nativeABIs, ["arm64-v8a", "armeabi-v7a"])
        XCTAssertTrue(apk.isCompatible(with: .appleSilicon))
        XCTAssertFalse(apk.isCompatible(with: .intel))
    }
    func testPureJavaAPKSupportsBothHosts() throws {
        let apk = try APKInfo.parse("package: name='org.example.app' versionName='1'\nlaunchable-activity: name='org.example.app.Main'")
        XCTAssertTrue(apk.isCompatible(with: .intel))
        XCTAssertTrue(apk.isCompatible(with: .appleSilicon))
    }
    func testInvalidManifestRejected() {
        XCTAssertThrowsError(try APKInfo.parse("garbage"))
        XCTAssertThrowsError(try APKInfo.parse("package: name='com.example;bad'\nlaunchable-activity: name='Main'"))
        XCTAssertThrowsError(try APKInfo.parse("package: name='com.example.test'\nlaunchable-activity: name='bad;activity'"))
    }
    func testAPKWithoutLauncherRetainsPackageMetadata() throws {
        let apk = try APKInfo.parse("package: name='com.example.service' versionName='2'\nsdkVersion:'26'\napplication-label:'Service'\nnative-code: 'arm64-v8a'")
        XCTAssertEqual(apk.packageID, "com.example.service")
        XCTAssertEqual(apk.version, "2")
        XCTAssertEqual(apk.label, "Service")
        XCTAssertEqual(apk.minimumAPI, 26)
        XCTAssertTrue(apk.isCompatible(with: .appleSilicon))
        XCTAssertNil(apk.activity)
        XCTAssertNil(apk.component)
    }
    func testArm32OnlyDoesNotPassArm64Check() throws {
        let apk = try APKInfo.parse("package: name='org.example.app'\nlaunchable-activity: name='.Main'\nnative-code: 'armeabi-v7a'")
        XCTAssertFalse(apk.isCompatible(with: .appleSilicon))
    }
    func testCompactDisplayPreservesLogicalScreenSize() throws {
        let compact = try AVDConfiguration.render(image: "/sdk/", architecture: .appleSilicon, compactDisplay: true)
        XCTAssertTrue(compact.contains("hw.lcd.width=720\nhw.lcd.height=1280\nhw.lcd.density=280"))
        let full = try AVDConfiguration.render(image: "/sdk/", architecture: .appleSilicon)
        XCTAssertTrue(full.contains("hw.lcd.width=1080\nhw.lcd.height=1920\nhw.lcd.density=420"))
    }

    func testAVDConfigurationHandlesSpacesAndRejectsNewline() throws {
        let text = try AVDConfiguration.render(image: "/SDK folder/镜像/", architecture: .intel)
        XCTAssertTrue(text.contains("image.sysdir.1=/SDK folder/镜像/"))
        XCTAssertTrue(text.contains("hw.cpu.arch=x86_64"))
        XCTAssertThrowsError(try AVDConfiguration.render(image: "/bad\nnew=key", architecture: .intel))
    }
    func testArgumentsAreNotShellExpanded() async throws {
        let result = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/printf"), ["%s", "space $(echo nope) ; 中文"])
        XCTAssertEqual(result.text, "space $(echo nope) ; 中文")
    }
    func testNonzeroExitIsError() async {
        do {
            _ = try await CommandRunner.run(URL(fileURLWithPath: "/usr/bin/false"), [])
            XCTFail("Must throw for nonzero exit")
        } catch { XCTAssertTrue(error.localizedDescription.contains("1")) }
    }
    func testTimeoutStopsProcess() async {
        let start = Date()
        do {
            _ = try await CommandRunner.run(URL(fileURLWithPath: "/bin/sleep"), ["5"], timeout: 0.15)
            XCTFail("Must time out")
        } catch { XCTAssertLessThan(Date().timeIntervalSince(start), 3) }
    }
    func testBinaryCommandKeepsStandardErrorOutOfImageBytes() async throws {
        let data = try await CommandRunner.runData(URL(fileURLWithPath: "/bin/sh"),
                                                   ["-c", "printf '\\211PNG'; printf warning >&2"])
        XCTAssertEqual(data, Data([0x89, 0x50, 0x4E, 0x47]))
    }
    func testCancelledCommandStopsWaitingBeforeTimeout() async throws {
        let start = Date()
        let command = Task {
            try await CommandRunner.run(URL(fileURLWithPath: "/bin/sleep"), ["5"])
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        command.cancel()
        do {
            _ = try await command.value
            XCTFail("Must throw CancellationError")
        } catch is CancellationError {
            XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        }
    }
    func testAVDOwnershipMustMatchExactName() {
        XCTAssertTrue(AVDConfiguration.owns("sunstack_arm64\nOK\n", expected: "sunstack_arm64"))
        XCTAssertFalse(AVDConfiguration.owns("another_avd\nOK\n", expected: "sunstack_arm64"))
        XCTAssertFalse(AVDConfiguration.owns("sunstack_arm64_other\nOK\n", expected: "sunstack_arm64"))
    }
}
