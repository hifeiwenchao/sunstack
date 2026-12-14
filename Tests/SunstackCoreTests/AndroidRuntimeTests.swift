import XCTest
import Darwin
@testable import SunstackCore

final class AndroidRuntimeTests: XCTestCase {
    func testClipboardMessageCountsUTF8BytesInProtobufAndGRPCLengths() {
        let content = String(repeating: "晴😀", count: 19)
        let encoded = EmulatorClipboard.encode(content)
        XCTAssertEqual(Data(encoded.prefix(8)), Data([0, 0, 0, 0, 136, 0x0A, 0x85, 0x01]))
        XCTAssertEqual(Data(encoded.dropFirst(8)), Data(content.utf8))
    }

    func testFileListingReturnsOnlySupportedNamesFromSelectedInstance() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            [ "$1" = -s ] && [ "$2" = emulator-5678 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "shell -T if "*)
                    printf '%s\\000' "/sdcard/Download/Sunstack/晴叠 test's file.txt"
                    printf '%s\\000' '/sdcard/Download/Sunstack/.sunstack-transfer-failed'
                    printf '%s\\000' '/sdcard/Download/Sunstack/nested/ignored.txt'
                    printf '%s\\000' '/sdcard/Download/Elsewhere/ignored.txt'
                    ;;
                *) exit 1 ;;
            esac
            """)
        let names = try await runtime.listFiles()
        XCTAssertEqual(names, ["晴叠 test's file.txt"])
    }

    func testPortPairIsUnavailableWhileItsADBPortIsListening() throws {
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw SunstackError("Could not create the test socket") }
        defer { close(listener) }

        for port in stride(from: 5682, through: 5554, by: -2) where AndroidRuntime.arePortsAvailable(port) {
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = UInt16(port + 1).bigEndian
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.bind(listener, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard result == 0 else { continue }
            guard listen(listener, 1) == 0 else { throw SunstackError("Could not listen on the test socket") }
            XCTAssertFalse(AndroidRuntime.arePortsAvailable(port))
            return
        }
        throw XCTSkip("No emulator port pair is available for the test")
    }

    func testCancelledStartTerminatesItsChild() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let pidFile = directory.appendingPathComponent("emulator/pid")
        let runtime = try makeBootFixture(in: directory, bootTimeout: .seconds(10))
        let task = Task { try await runtime.start() }
        let pid = try await waitForPID(at: pidFile)
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected cancellation")
        } catch is CancellationError {}
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testStopTerminatesTrackedChildWhenADBDisconnects() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            adb_dir="${0%/*}"
            if [ "$1" = devices ]; then
                printf 'List of devices attached\\n'
                exit 0
            fi
            [ -f "$adb_dir/../emulator/pid" ] && [ ! -f "$adb_dir/disconnected" ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "shell getprop sys.boot_completed") printf '1\\n' ;;
                *) touch "$adb_dir/unexpected"; exit 1 ;;
            esac
            """)
        try await runtime.start()
        let pid = try await waitForPID(at: directory.appendingPathComponent("emulator/pid"))
        defer { if kill(pid, 0) == 0 { kill(pid, SIGKILL) } }
        try Data().write(to: directory.appendingPathComponent("platform-tools/disconnected"))
        try await runtime.stop()
        XCTAssertEqual(kill(pid, 0), -1)
        let status = await runtime.status()
        XCTAssertEqual(status, .stopped)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("platform-tools/unexpected").path))
    }

    func testRuntimeUsesWindowAndMemoryPreferencesOnEachStart() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        _ = try makeBootFixture(in: directory)
        try writeTool("""
            #!/bin/sh
            printf '%s\\n' "$@" > "${0%/*}/arguments"
            exit 23
            """, at: directory.appendingPathComponent("emulator/emulator"))
        let runtime = AndroidRuntime(sdk: directory, host: .current, root: directory,
                                     avdName: "sunstack_fixture", port: 5678, displayName: "安卓 实例",
                                     bootTimeout: .seconds(4))
        let preferences: [(Bool?, Bool, InstanceMemory, Int)] = [
            (nil, false, .fourGiB, 4096), (false, true, .threeGiB, 3072), (true, false, .fourGiB, 4096)
        ]
        for (windowOverride, expectedFlag, memory, expectedMiB) in preferences {
            do {
                try await runtime.start(showsEmulatorWindow: windowOverride, memory: memory)
                XCTFail("The emulator fixture must exit with its test status")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("23"))
            }
            let file = directory.appendingPathComponent("emulator/arguments")
            let arguments = try String(contentsOf: file, encoding: .utf8).split(separator: "\n").map(String.init)
            let standard = ["-avd", "sunstack_fixture", "-port", "5678", "-no-snapshot", "-no-boot-anim",
                            "-grpc", "15678", "-grpc-use-token"]
            XCTAssertEqual(arguments, expectedFlag ? standard + ["-no-window"] : standard)
            let config = try String(contentsOf: directory.appendingPathComponent("avd/sunstack_fixture.avd/config.ini"), encoding: .utf8)
            XCTAssertTrue(config.split(separator: "\n").contains("hw.ramSize=\(expectedMiB)"))
        }
    }

    func testBootTimeoutTerminatesItsChild() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, bootTimeout: .seconds(2))
        do {
            try await runtime.start()
            XCTFail("Expected boot timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("启动超时"))
        }
        let pid = try await waitForPID(at: directory.appendingPathComponent("emulator/pid"))
        XCTAssertEqual(kill(pid, 0), -1)
    }

    func testReconnectedBootTimeoutLeavesEmulatorRunning() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, bootTimeout: .milliseconds(100), adb: """
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "shell getprop sys.boot_completed") printf '0\\n' ;;
                *) touch "${0%/*}/unexpected"; exit 1 ;;
            esac
            """)
        let status = await runtime.status()
        XCTAssertEqual(status, .booting)
        do {
            try await runtime.start()
            XCTFail("Expected boot timeout")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("启动超时"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("platform-tools/unexpected").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("emulator/pid").path))
    }

    func testStatusAndInstalledPackageRequireExactMatches() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let adbDir = directory.appendingPathComponent("platform-tools")
        let runtime = try makeBootFixture(in: directory, adb: """
            if [ "$1" = devices ]; then
                printf 'List of devices attached\\n'
                [ ! -f "${0%/*}/offline" ] || printf 'emulator-5678\\toffline\\n'
                exit 0
            fi
            case "$3 $4 $5" in
                "emu avd name")
                    [ -f "${0%/*}/ready" ] || exit 1
                    printf 'sunstack_fixture\\nOK\\n' ;;
                "shell getprop sys.boot_completed") printf '1\\n' ;;
                "shell pm list")
                    printf 'package:com.example.app2\\n'
                    [ ! -f "${0%/*}/installed" ] || printf 'package:com.example.app\\n' ;;
                *) exit 1 ;;
            esac
            """)
        let info = try APKInfo.parse("package: name='com.example.app'\nlaunchable-activity: name='.Main'")
        let stopped = await runtime.status()
        XCTAssertEqual(stopped, .stopped)
        try Data().write(to: adbDir.appendingPathComponent("offline"))
        let disconnected = await runtime.status()
        XCTAssertEqual(disconnected, .disconnected)
        try Data().write(to: adbDir.appendingPathComponent("ready"))
        let ready = await runtime.status()
        XCTAssertEqual(ready, .ready)
        let prefixOnly = try await runtime.isInstalled(info)
        XCTAssertFalse(prefixOnly)
        try Data().write(to: adbDir.appendingPathComponent("installed"))
        let exact = try await runtime.isInstalled(info)
        XCTAssertTrue(exact)
    }

    func testRemovingDataOnlyRemovesTheSelectedStoppedInstance() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory)
        let avdHome = directory.appendingPathComponent("avd")
        let avd = avdHome.appendingPathComponent("sunstack_fixture.avd")
        let ini = avdHome.appendingPathComponent("sunstack_fixture.ini")
        let sibling = avdHome.appendingPathComponent("unrelated.avd")
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: sibling, withIntermediateDirectories: true)
        try "AvdId=sunstack_fixture\n".write(to: avd.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        try "path=\(avd.path)\n".write(to: ini, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(at: avd.appendingPathComponent("linked-sibling"), withDestinationURL: sibling)
        try Data().write(to: runtime.emulatorLog)
        try await runtime.removeData()
        XCTAssertFalse(FileManager.default.fileExists(atPath: avd.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ini.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: runtime.emulatorLog.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: sibling.path))
    }

    func testRemovingDataRefusesAnAVDDirectorySymlink() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory)
        let avdHome = directory.appendingPathComponent("avd")
        let avd = avdHome.appendingPathComponent("sunstack_fixture.avd")
        let outside = directory.appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: avdHome, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: avd, withDestinationURL: outside)
        do {
            try await runtime.removeData()
            XCTFail("Expected refusal to delete a symbolic link")
        } catch {}
        XCTAssertTrue(FileManager.default.fileExists(atPath: outside.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: avd.path))
    }
    func testRemovingDataRefusesLockedAVDOnAnotherPort() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory)
        let avd = directory.appendingPathComponent("avd/sunstack_fixture.avd")
        try FileManager.default.createDirectory(at: avd, withIntermediateDirectories: true)
        try "AvdId=sunstack_fixture\n".write(to: avd.appendingPathComponent("config.ini"), atomically: true, encoding: .utf8)
        let lock = open(avd.appendingPathComponent("multiinstance.lock").path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        XCTAssertGreaterThanOrEqual(lock, 0)
        defer { close(lock) }
        XCTAssertEqual(flock(lock, LOCK_SH | LOCK_NB), 0)
        do {
            try await runtime.removeData()
            XCTFail("Expected refusal when the emulator holds the AVD lock")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("实例数据正在被模拟器使用"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: avd.path))
    }

    func testRuntimeUsesSelectedSerialAndExactAVDName() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeTool("""
            #!/bin/sh
            [ "$1" = -s ] && [ "$2" = emulator-5584 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_secondary\nOK\n' ;;
                "shell getprop sys.boot_completed") printf '1\n' ;;
                *) exit 1 ;;
            esac
            """, at: directory.appendingPathComponent("platform-tools/adb"))
        let matching = AndroidRuntime(sdk: directory, avdName: "sunstack_secondary", port: 5584)
        let differentName = AndroidRuntime(sdk: directory, avdName: "sunstack_secondary_other", port: 5584)
        let differentPort = AndroidRuntime(sdk: directory, avdName: "sunstack_secondary", port: 5586)
        let matches = await matching.isRunning()
        let wrongNameMatches = await differentName.isRunning()
        let wrongPortMatches = await differentPort.isRunning()
        XCTAssertTrue(matches)
        XCTAssertFalse(wrongNameMatches)
        XCTAssertFalse(wrongPortMatches)
    }

    func testInstallOnlyAcceptsAPKWithoutLauncherAndDoesNotLaunch() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            [ "$1" = -s ] && [ "$2" = emulator-5678 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "install -r "*)
                    printf '%s\\n' "$5" >> "${0%/*}/installed"
                    printf 'Success\\n' ;;
                *) touch "${0%/*}/unexpected"; exit 1 ;;
            esac
            """)
        let apk = directory.appendingPathComponent("example.apk")
        try Data().write(to: apk)
        let aapt = directory.appendingPathComponent("build-tools/35.0.0/aapt")
        try writeTool("""
            #!/bin/sh
            printf "package: name='com.example.service' versionName='1'\\n"
            """, at: aapt)
        let info = try await runtime.inspect(apk)
        XCTAssertNil(info.component)
        try await runtime.installAPK(apk)
        do {
            _ = try await runtime.installAndLaunch(apk)
            XCTFail("Expected refusal to launch an APK without a launcher entry")
        } catch {}
        do {
            try await runtime.launch(info)
            XCTFail("Expected refusal to launch an APK without a launcher entry")
        } catch {}
        XCTAssertEqual(try String(contentsOf: directory.appendingPathComponent("platform-tools/installed"), encoding: .utf8), "\(apk.path)\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("platform-tools/unexpected").path))
    }

    func testPreviewAndInputUseSelectedAVDAndPreserveBinaryOutput() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            [ "$1" = -s ] && [ "$2" = emulator-5678 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name")
                    if [ -f "${0%/*}/other" ]; then printf 'sunstack_other\\nOK\\n';
                    else printf 'sunstack_fixture\\nOK\\n'; fi ;;
                "exec-out screencap -p") printf '\\211PNG\\015\\012\\032\\012\\000\\377' ;;
                "shell input tap" | "shell input keyevent") printf '%s %s %s\\n' "$5" "$6" "$7" >> "${0%/*}/input" ;;
                *) exit 1 ;;
            esac
            """)
        let data = try await runtime.previewFrame()
        XCTAssertEqual(data, Data([137, 80, 78, 71, 13, 10, 26, 10, 0, 255]))
        try await runtime.tap(x: 100, y: 200)
        try await runtime.press(.left)
        let adbDir = directory.appendingPathComponent("platform-tools")
        let input = adbDir.appendingPathComponent("input")
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "tap 100 200\nkeyevent KEYCODE_DPAD_LEFT \n")
        try Data().write(to: adbDir.appendingPathComponent("other"))
        do {
            try await runtime.press(.home)
            XCTFail("Expected another AVD to refuse input")
        } catch {}
        XCTAssertEqual(try String(contentsOf: input, encoding: .utf8), "tap 100 200\nkeyevent KEYCODE_DPAD_LEFT \n")
    }

    func testPreviewImageReadsRawGuestFrameInItsCurrentOrientation() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            [ "$1" = -s ] && [ "$2" = emulator-5678 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "shell -T screencap") printf '\\003\\000\\000\\000\\002\\000\\000\\000\\001\\000\\000\\000\\001\\000\\000\\000\\377\\000\\002\\377\\001\\002\\003\\377\\004\\005\\006\\377\\007\\010\\011\\377\\012\\013\\014\\377\\015\\016\\017\\377' ;;
                *) exit 1 ;;
            esac
            """)
        let image = try await runtime.previewImage()
        XCTAssertEqual(image.width, 3)
        XCTAssertEqual(image.height, 2)
        XCTAssertEqual(image.bytesPerRow, 12)
        XCTAssertEqual((image.dataProvider?.data as Data?)?.prefix(4), Data([255, 0, 2, 255]))
    }

    func testPreviewImageFallsBackToPNGForMalformedRawFrame() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "shell -T screencap") printf '\\377\\377\\377\\377\\377\\377\\377\\377\\001\\000\\000\\000\\001\\000\\000\\000' ;;
                "exec-out screencap -p") cat "${0%/*}/preview.png" ;;
                *) exit 1 ;;
            esac
            """)
        let png = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aR3sAAAAASUVORK5CYII="))
        try png.write(to: directory.appendingPathComponent("platform-tools/preview.png"))
        let image = try await runtime.previewImage()
        XCTAssertEqual(image.width, 1)
        XCTAssertEqual(image.height, 1)
    }

    func testPreviewReusesWorkingCaptureMethodAndRecoversWhenItStopsWorking() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            [ "$1" = -s ] && [ "$2" = emulator-5678 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_fixture\\nOK\\n' ;;
                "shell -T screencap")
                    echo shell >> "${0%/*}/captures"
                    [ -f "${0%/*}/raw" ] && cat "${0%/*}/raw" ;;
                "exec-out screencap ") echo raw >> "${0%/*}/captures"; exit 1 ;;
                "exec-out screencap -p")
                    echo png >> "${0%/*}/captures"
                    cat "${0%/*}/preview.png" ;;
                *) exit 1 ;;
            esac
            """)
        let tools = directory.appendingPathComponent("platform-tools")
        let png = tools.appendingPathComponent("preview.png")
        let pngData = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aR3sAAAAASUVORK5CYII="))
        try pngData.write(to: png)
        _ = try await runtime.previewImage()
        _ = try await runtime.previewImage()

        try FileManager.default.removeItem(at: png)
        // One opaque RGBA pixel, following Android's four little-endian header words.
        try Data([1,0,0,0, 1,0,0,0, 1,0,0,0, 1,0,0,0, 255,0,0,255])
            .write(to: tools.appendingPathComponent("raw"))
        _ = try await runtime.previewImage()
        _ = try await runtime.previewImage()
        let captures = try String(contentsOf: tools.appendingPathComponent("captures"), encoding: .utf8)
        XCTAssertEqual(captures.components(separatedBy: .newlines).filter { !$0.isEmpty },
                       ["shell", "raw", "png", "png", "png", "shell", "shell"])
    }

    func testSwipeRoutesToExactAVDAndPreservesCoordinatesAndDuration() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            [ "$1" = -s ] && [ "$2" = emulator-5678 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name")
                    if [ -f "${0%/*}/other" ]; then printf 'sunstack_other\\nOK\\n';
                    else printf 'sunstack_fixture\\nOK\\n'; fi ;;
                "shell input swipe")
                    [ "$#" -eq 10 ] || exit 1
                    printf '%s %s %s %s %s\\n' "$6" "$7" "$8" "$9" "${10}" >> "${0%/*}/swipe" ;;
                *) exit 1 ;;
            esac
            """)
        let adbDir = directory.appendingPathComponent("platform-tools")
        let received = adbDir.appendingPathComponent("swipe")
        try await runtime.swipe(fromX: 100, fromY: 200, toX: 400, toY: 500, durationMS: 250)
        XCTAssertEqual(try String(contentsOf: received, encoding: .utf8), "100 200 400 500 250\n")

        try Data().write(to: adbDir.appendingPathComponent("other"))
        do {
            try await runtime.swipe(fromX: 100, fromY: 200, toX: 400, toY: 500, durationMS: 250)
            XCTFail("Expected swipe to refuse another AVD")
        } catch {}
        XCTAssertEqual(try String(contentsOf: received, encoding: .utf8), "100 200 400 500 250\n")
    }

    func testSwipeRejectsInvalidCoordinatesAndDuration() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let runtime = try makeBootFixture(in: directory, adb: """
            touch "${0%/*}/unexpected"
            exit 1
            """)
        for arguments in [(-1, 0, 0, 0, 250), (0, 0, 0, Int.max, 250), (0, 0, 0, 0, 0), (0, 0, 0, 0, Int.max)] {
            do {
                try await runtime.swipe(fromX: arguments.0, fromY: arguments.1,
                                        toX: arguments.2, toY: arguments.3, durationMS: arguments.4)
                XCTFail("Expected invalid swipe argument to be rejected")
            } catch {}
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("platform-tools/unexpected").path))
    }

    func testRuntimeRejectsStartAndStopWhenSelectedPortBelongsToAnotherAVD() async throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        try writeTool("""
            #!/bin/sh
            if [ "$1" = devices ]; then
                printf 'List of devices attached\nemulator-5584\tdevice\n'
                exit 0
            fi
            [ "$1" = -s ] && [ "$2" = emulator-5584 ] || exit 1
            case "$3 $4 $5" in
                "emu avd name") printf 'sunstack_secondary_other\nOK\n' ;;
                *) touch "${0%/*}/unexpected-command"; exit 1 ;;
            esac
            """, at: directory.appendingPathComponent("platform-tools/adb"))
        try writeTool("""
            #!/bin/sh
            touch "${0%/*}/unexpected-launch"
            """, at: directory.appendingPathComponent("emulator/emulator"))
        try writeTool("#!/bin/sh\nexit 0\n", at: directory.appendingPathComponent("build-tools/35.0.0/aapt"))
        let image = SDKLayout(root: directory).image(for: .current)
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        try Data().write(to: image.appendingPathComponent("system.img"))

        let runtime = AndroidRuntime(sdk: directory, root: directory, avdName: "sunstack_secondary", port: 5584)
        do {
            try await runtime.start()
            XCTFail("Must reject the occupied console port")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("端口 5584 被其他实例占用"))
        }
        do {
            try await runtime.stop()
            XCTFail("Must reject stopping another AVD")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("没有连接到 Sunstack 独立实例"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("emulator/unexpected-launch").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("platform-tools/unexpected-command").path))
    }

    func testDefaultRuntimeUsesLegacyIdentity() {
        let runtime = AndroidRuntime(sdk: URL(fileURLWithPath: "/SDK"), host: .intel)
        XCTAssertEqual(runtime.serial, "emulator-5582")
        XCTAssertEqual(runtime.avdName, "sunstack_x86_64")
    }

    func testAVDConfigurationUsesInstanceNameAndKeepsDisplayNameOnOneLine() throws {
        let config = try AVDConfiguration.render(image: "/sdk/image/", architecture: .appleSilicon,
                                                 avdName: "sunstack_secondary", displayName: "副本\r\n安卓")
        let lines = config.components(separatedBy: .newlines)
        XCTAssertTrue(lines.contains("AvdId=sunstack_secondary"))
        XCTAssertTrue(lines.contains("avd.ini.displayname=副本 安卓"))
    }

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return directory
    }

    private func makeBootFixture(in directory: URL, bootTimeout: Duration = .seconds(2), adb: String = """
        [ "$1" = devices ] || exit 1
        printf 'List of devices attached\\n'
        """) throws -> AndroidRuntime {
        try writeTool("#!/bin/sh\n" + adb, at: directory.appendingPathComponent("platform-tools/adb"))
        try writeTool("""
            #!/bin/sh
            printf '%s\\n' "$$" > "${0%/*}/pid"
            exec /bin/sleep 10
            """, at: directory.appendingPathComponent("emulator/emulator"))
        try writeTool("#!/bin/sh\nexit 0\n", at: directory.appendingPathComponent("build-tools/35.0.0/aapt"))
        let image = SDKLayout(root: directory).image(for: .current)
        try FileManager.default.createDirectory(at: image, withIntermediateDirectories: true)
        try Data().write(to: image.appendingPathComponent("system.img"))
        return AndroidRuntime(sdk: directory, host: .current, root: directory,
                              avdName: "sunstack_fixture", port: 5678, displayName: nil, bootTimeout: bootTimeout)
    }

    private func waitForPID(at url: URL) async throws -> pid_t {
        for _ in 0..<100 {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return pid
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw SunstackError("Missing child process ID")
    }

    private func writeTool(_ source: String, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try source.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
