import XCTest
import SunstackCore
@testable import Sunstack

final class InstallationFeedbackTests: XCTestCase {
    func testBatchLaunchChoicesReflectLastInstalledVersion() throws {
        let app = try APKInfo.parse("package: name='org.example.first'\nlaunchable-activity: name='.Main'")
        let replacement = try APKInfo.parse("package: name='org.example.first'")
        let second = try APKInfo.parse("package: name='org.example.second'\nlaunchable-activity: name='.Main'")
        let result = APKInstallationResult(apps: [app, replacement, second])
        XCTAssertEqual(result.launchable.map(\.packageID), ["org.example.second"])
        XCTAssertTrue(result.summary.contains("无桌面启动入口：org.example.first"))
    }
}
