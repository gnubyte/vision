import XCTest
@testable import VisionHarnessCore

/// The device hub against stand-ins for xcrun, adb, idb and sips: which device a call means, how a picture's pixels
/// and an element's ref become a tap, and what launching, installing and reading the log say.
final class DeviceHubTests: XCTestCase {
    private var scratch: URL!

    override func setUpWithError() throws {
        scratch = FileManager.default.temporaryDirectory.appendingPathComponent("device-hub-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: scratch)
    }

    // MARK: Which device

    private func everyKindOfDevice() -> FakeDevicePrograms {
        let fake = FakeDevicePrograms()
        fake.answer("xcrun simctl list devices --json", text: DeviceParsingTests.simctlList)
        fake.answer("adb devices -l", text: """
            List of devices attached
            emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
            R58M123ABC             unauthorized usb:1-1 transport_id:2

            """)
        fake.answer("adb -s emulator-5554 emu avd name", text: "Pixel_8_API_35\r\nOK\r\n")
        fake.answer("adb -s emulator-5554 shell getprop ro.build.version.release; getprop ro.build.version.sdk", text: "15\n35\n")
        fake.answer("emulator -list-avds", text: "INFO    | Storing crashdata in: /tmp/x\nPixel_8_API_35\nTablet_API_34\n")
        return fake
    }

    func testTheListHasEveryKindRunningOnesFirst() async {
        let hub = everyKindOfDevice().hub(xcrun: true, emulator: true)
        let devices = await hub.list()
        XCTAssertEqual(devices.map(\.id), ["AAAA-1111", "emulator-5554", "AAAA-2222", "BBBB-1111", "R58M123ABC", "avd:Tablet_API_34"],
                       "a running emulator's AVD isn't listed again")
        let emulator = devices[1]
        XCTAssertEqual(emulator.name, "Pixel 8 API 35")
        XCTAssertEqual(emulator.avd, "Pixel_8_API_35")
        XCTAssertEqual(emulator.os, "Android 15")
        XCTAssertEqual(emulator.api, 35)
    }

    func testACallMeansTheNamedDeviceElseTheOneInUse() async {
        let hub = everyKindOfDevice().hub(xcrun: true, emulator: true)

        guard case .failure(let several) = await hub.resolve(nil) else { return XCTFail("two are running") }
        XCTAssertTrue(several.message.contains("several devices are running"), several.message)

        guard case .success(let pixel) = await hub.resolve("pixel") else { return XCTFail("a part of the name") }
        XCTAssertEqual(pixel.id, "emulator-5554")
        guard case .success(let inUse) = await hub.resolve(nil) else { return XCTFail("the one used last") }
        XCTAssertEqual(inUse.id, "emulator-5554")
        let active = await hub.activeDeviceID()
        XCTAssertEqual(active, "emulator-5554")

        guard case .success(let iphone) = await hub.resolve("iPhone 16") else { return XCTFail("by name") }
        XCTAssertEqual(iphone.id, "AAAA-1111")

        guard case .failure(let phone) = await hub.resolve("R58M123ABC") else { return XCTFail("not authorized yet") }
        XCTAssertTrue(phone.message.contains("Allow USB debugging"), phone.message)

        guard case .failure(let off) = await hub.resolve("Tablet_API_34") else { return XCTFail("not running") }
        XCTAssertTrue(off.message.contains(#"device_start {"name": "Tablet_API_34"}"#), off.message)

        guard case .failure(let unknown) = await hub.resolve("Nokia 3310") else { return XCTFail("no such device") }
        XCTAssertTrue(unknown.message.contains("there is no device \"Nokia 3310\""), unknown.message)
    }

    func testWithNothingRunningItSaysToStartOne() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb devices -l", text: "List of devices attached\n\n")
        guard case .failure(let error) = await fake.hub().resolve(nil) else { return XCTFail("nothing runs") }
        XCTAssertTrue(error.message.contains("no device is running"), error.message)
    }

    func testDeviceMatching() {
        let devices = [DeviceInfo.testSimulator, DeviceInfo.testEmulator,
                       DeviceInfo(id: "avd:Tablet_API_34", name: "Tablet API 34", platform: .android, kind: .emulator,
                                  state: "stopped", avd: "Tablet_API_34")]
        XCTAssertEqual(DeviceHub.match("AAAA-1111", in: devices)?.name, "iPhone 14")
        XCTAssertEqual(DeviceHub.match("aaaa-1111", in: devices)?.name, "iPhone 14")
        XCTAssertEqual(DeviceHub.match("avd:pixel_8_api_35", in: devices)?.id, "emulator-5554")
        XCTAssertEqual(DeviceHub.match("Tablet_API_34", in: devices)?.id, "avd:Tablet_API_34")
        XCTAssertEqual(DeviceHub.match("iphone", in: devices)?.id, "AAAA-1111")
        XCTAssertNil(DeviceHub.match("Galaxy", in: devices))
    }

    // MARK: Taps

    func testAPicturesPixelIsTappedAtTheMiddleOfItsDeviceBlock() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 exec-out screencap -p", DeviceCommandResult(status: 0, output: FakeDevicePrograms.pngHeader(width: 1080, height: 2400)))
        fake.answer("adb -s emulator-5554 shell input tap 201 401", text: "")
        let hub = fake.hub()

        guard case .success(let shot) = await hub.screenshot(of: .testEmulator) else { return XCTFail("screenshot") }
        XCTAssertEqual(shot.geometry, DeviceScreenGeometry(shotWidth: 540, shotHeight: 1200, deviceWidth: 1080, deviceHeight: 2400))
        XCTAssertEqual(DeviceParsers.pngSize(shot.png)?.width, 540, "shrunk by a whole number")

        let tapped = await hub.tap(.testEmulator, target: .picture(x: 100, y: 200))
        guard case .success(let text) = tapped else { return XCTFail("\(tapped) — ran \(fake.commands)") }
        XCTAssertTrue(text.hasPrefix("Tapped (100,200) on Pixel 8."), text)
        XCTAssertTrue(fake.commands.contains("adb -s emulator-5554 shell input tap 201 401"), "\(fake.commands)")

        guard case .failure(let off) = await hub.tap(.testEmulator, target: .picture(x: 600, y: 10)) else { return XCTFail("off the screen") }
        XCTAssertEqual(off.message, "(600,10) is off the screen, which is 540×1200 in screenshot pixels")
    }

    func testALongPressIsASwipeThatDoesntMove() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 exec-out screencap -p", DeviceCommandResult(status: 0, output: FakeDevicePrograms.pngHeader(width: 720, height: 1280)))
        fake.answer("adb -s emulator-5554 shell input swipe 10 20 10 20 1000", text: "")
        let held = await fake.hub().tap(.testEmulator, target: .picture(x: 10, y: 20), holdSeconds: 1)
        guard case .success(let text) = held else { return XCTFail("\(held) — ran \(fake.commands)") }
        XCTAssertTrue(text.hasPrefix("Long-pressed (10,20)"), text)
    }

    static let movedDump = DeviceParsingTests.dump.replacingOccurrences(of: "[100,1000][500,1100]", with: "[100,1600][500,1700]")

    func testARefIsTappedWhereItsElementIsNow() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 exec-out screencap -p", DeviceCommandResult(status: 0, output: FakeDevicePrograms.pngHeader(width: 1080, height: 2400)))
        fake.answer("adb -s emulator-5554 shell uiautomator dump /data/local/tmp/vision-ui.xml",
                    text: "UI hierchary dumped to: /data/local/tmp/vision-ui.xml\n")
        fake.answer("adb -s emulator-5554 exec-out cat /data/local/tmp/vision-ui.xml",
                    .text(DeviceParsingTests.dump), .text(Self.movedDump))
        fake.answer("adb -s emulator-5554 shell input tap 300 1050", text: "")
        fake.answer("adb -s emulator-5554 shell input tap 300 1650", text: "")
        let hub = fake.hub()

        guard case .failure(let early) = await hub.tap(.testEmulator, target: .ref(3)) else { return XCTFail("no list yet") }
        XCTAssertTrue(early.message.contains("run device_ui first"), early.message)

        guard case .success(let listed) = await hub.ui(.testEmulator, find: nil) else { return XCTFail("ui — ran \(fake.commands)") }
        XCTAssertTrue(listed.contains(#"[ref=3] Button "Sign in" id=sign_in clickable [50,500][250,550]"#), listed)
        XCTAssertTrue(listed.contains("App in front: com.example.app"), listed)
        XCTAssertTrue(listed.contains("540×1200"), listed)

        guard case .success(let first) = await hub.tap(.testEmulator, target: .ref(3)) else { return XCTFail("tap — ran \(fake.commands)") }
        XCTAssertTrue(first.hasPrefix(#"Tapped [ref=3] Button "Sign in" on Pixel 8"#), first)
        XCTAssertEqual(fake.commands.last, "adb -s emulator-5554 shell input tap 300 1050")

        // The tap changed the screen: the button is found again where it went.
        guard case .success = await hub.tap(.testEmulator, target: .ref(3)) else { return XCTFail("again — ran \(fake.commands)") }
        XCTAssertEqual(fake.commands.last, "adb -s emulator-5554 shell input tap 300 1650")

        guard case .failure(let missing) = await hub.tap(.testEmulator, target: .ref(9)) else { return XCTFail("no ref 9") }
        XCTAssertTrue(missing.message.contains("there is no [ref=9]"), missing.message)
    }

    func testASimulatorTapGoesToIdbInPoints() async {
        let fake = FakeDevicePrograms()
        fake.screenshot("xcrun simctl io AAAA-1111 screenshot --type=png", width: 1170, height: 2532)
        fake.answer("idb ui tap 67 134 --udid AAAA-1111", text: "")
        let hub = fake.hub(xcrun: true, idb: true, adb: false)
        let tapped = await hub.tap(.testSimulator, target: .picture(x: 100, y: 200))
        guard case .success(let text) = tapped else { return XCTFail("\(tapped) — ran \(fake.commands)") }
        XCTAssertTrue(text.contains("(idb, at 67,134 points)"), text)
        let usesWindow = await hub.usesSimulatorWindow(.testSimulator)
        XCTAssertFalse(usesWindow)
    }

    func testScrollingSwipesAcrossTheMiddleOfTheScreen() {
        let down = DeviceHub.scrollPoints("down", width: 1000, height: 2000)
        XCTAssertEqual(down?.x1, 500)
        XCTAssertEqual(down?.y1, 1400)
        XCTAssertEqual(down?.y2, 600)
        XCTAssertEqual(DeviceHub.scrollPoints("Up", width: 1000, height: 2000)?.y1, 600)
        XCTAssertEqual(DeviceHub.scrollPoints("right", width: 1000, height: 2000)?.x1, 800)
        XCTAssertEqual(DeviceHub.scrollPoints("left", width: 1000, height: 2000)?.x2, 800)
        XCTAssertNil(DeviceHub.scrollPoints("sideways", width: 1000, height: 2000))
    }

    // MARK: Typing and keys

    func testTypingOnAndroid() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 shell input text 'hi%sthere'", text: "")
        fake.answer("adb -s emulator-5554 shell input keycombination KEYCODE_CTRL_LEFT KEYCODE_A && input keyevent KEYCODE_DEL", text: "")
        fake.answer("adb -s emulator-5554 shell input keyevent KEYCODE_BACK", text: "")
        let hub = fake.hub()

        guard case .success(let typed) = await hub.type(.testEmulator, text: "hi there") else { return XCTFail("\(fake.commands)") }
        XCTAssertTrue(typed.hasPrefix(#"Typed "hi there" on Pixel 8."#), typed)
        guard case .success(let cleared) = await hub.type(.testEmulator, text: "", clear: true) else { return XCTFail("\(fake.commands)") }
        XCTAssertEqual(cleared, "Cleared the focused field on Pixel 8.")
        guard case .success(let back) = await hub.key(.testEmulator, key: "back") else { return XCTFail("\(fake.commands)") }
        XCTAssertTrue(back.hasPrefix("Pressed back on Pixel 8."), back)
        guard case .failure(let unknown) = await hub.key(.testEmulator, key: "hyperspace") else { return XCTFail("not a key") }
        XCTAssertTrue(unknown.message.contains("isn't a key"), unknown.message)
    }

    func testClearingBeforeAndroid13GoesOneCharacterAtATime() {
        XCTAssertEqual(DeviceHub.androidClearCommand(api: 33), "input keycombination KEYCODE_CTRL_LEFT KEYCODE_A && input keyevent KEYCODE_DEL")
        let old = DeviceHub.androidClearCommand(api: 30)
        XCTAssertTrue(old.hasPrefix("input keyevent KEYCODE_MOVE_END && input keyevent KEYCODE_DEL KEYCODE_DEL"), old)
        XCTAssertEqual(old.components(separatedBy: "KEYCODE_DEL").count - 1, 120)
        XCTAssertEqual(DeviceHub.androidClearCommand(api: nil), old)
    }

    func testIOSHasNoBackKey() async {
        let hub = FakeDevicePrograms().hub(xcrun: true, idb: true, adb: false)
        guard case .failure(let error) = await hub.key(.testSimulator, key: "back") else { return XCTFail("no back key") }
        XCTAssertTrue(error.message.contains("iOS has no back key"), error.message)
    }

    // MARK: Apps

    func testLaunchingAnAppThatCrashesSaysSoAndTheLogLeadsWithIt() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 shell date +%s", text: "1730000000\n")
        fake.answer("adb -s emulator-5554 shell cmd package resolve-activity --brief -c android.intent.category.LAUNCHER com.example.app",
                    text: "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false\ncom.example.app/.MainActivity\n")
        fake.answer("adb -s emulator-5554 shell am start -W -S -n com.example.app/.MainActivity",
                    text: "Starting: Intent { cmp=com.example.app/.MainActivity }\nStatus: ok\nLaunchState: COLD\nTotalTime: 812\nComplete\n")
        fake.answer("adb -s emulator-5554 logcat -d -v threadtime -b crash -T 1730000000.000", text: DeviceCrashTests.crashBuffer)
        fake.answer("adb -s emulator-5554 logcat -d -v threadtime -T 1730000000.000 -s ActivityManager:E", text: "")
        fake.answer("adb -s emulator-5554 shell pidof com.example.app", .text("", status: 1))
        fake.answer("adb -s emulator-5554 logcat -d -v threadtime -T 1730000000.000 --pid=4321 *:E", text: "")
        fake.answer("adb -s emulator-5554 logcat -d -v threadtime -T 1730000000.000 *:E",
                    text: "11-01 10:00:01.234  4321  4321 E AndroidRuntime: FATAL EXCEPTION: main\n")
        let hub = fake.hub()

        let launched = await hub.launch(.testEmulator, appID: "com.example.app")
        guard case .success(let text) = launched else { return XCTFail("\(launched) — ran \(fake.commands)") }
        XCTAssertTrue(text.hasPrefix("Launched com.example.app/.MainActivity on Pixel 8, and it crashed:"), text)
        XCTAssertTrue(text.contains("CRASH: com.example.app at 11-01 10:00:01.234 — java.lang.IllegalStateException: boom"), text)
        XCTAssertTrue(text.contains("ANR"), "the app's ANR is its crash too")
        XCTAssertFalse(text.contains("m.example.myap"), "another app's crash")

        let logs = await hub.logs(.testEmulator, appID: nil, level: "error", lines: 50)
        guard case .success(let log) = logs else { return XCTFail("\(logs) — ran \(fake.commands)") }
        XCTAssertTrue(log.hasPrefix("CRASH: com.example.app"), log)
        XCTAssertTrue(log.contains("the device's log (com.example.app isn't running) (since com.example.app was launched, error and up, at most 50 lines):"), log)
        XCTAssertTrue(fake.commands.contains("adb -s emulator-5554 logcat -d -v threadtime -T 1730000000.000 *:E"), "\(fake.commands)")
    }

    func testAnAppIDMustLookLikeOne() async {
        let hub = FakeDevicePrograms().hub()
        guard case .failure(let error) = await hub.launch(.testEmulator, appID: "rm -rf /") else { return XCTFail("not an app id") }
        XCTAssertTrue(error.message.hasPrefix("app_id is the bundle id"), error.message)
        XCTAssertTrue(DeviceHub.isAppID("com.example.my-app_2"))
        XCTAssertFalse(DeviceHub.isAppID("example"))
        XCTAssertFalse(DeviceHub.isAppID(".example.app"))
        XCTAssertFalse(DeviceHub.isAppID("com.example.app; reboot"))
        XCTAssertTrue(DeviceHub.isPackageName("com.example.app"))
        XCTAssertFalse(DeviceHub.isPackageName("com.example.my-app"), "Android packages have no dashes")
        XCTAssertTrue(DeviceHub.isActivityName("com.example.app/.MainActivity"))
        XCTAssertFalse(DeviceHub.isActivityName(".Main; reboot"))
    }

    func testAnAPKSignedWithAnotherKey() async throws {
        let apk = scratch.appendingPathComponent("app-debug.apk")
        try Data("apk".utf8).write(to: apk)
        let failure = DeviceCommandResult(status: 1, output: Data("Performing Streamed Install\n".utf8),
                                          error: "adb: failed to install \(apk.path): Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package com.example.app signatures do not match newer version; ignoring!]\n")
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 install -r -t \(apk.path)", failure)
        guard case .failure(let refused) = await fake.hub().install(.testEmulator, path: apk.path) else { return XCTFail("signed with another key") }
        XCTAssertTrue(refused.message.contains("uninstall_first: true"), refused.message)

        let again = FakeDevicePrograms()
        again.answer("adb -s emulator-5554 install -r -t \(apk.path)", failure, .text("Performing Streamed Install\nSuccess\n"))
        again.answer("adb -s emulator-5554 uninstall com.example.app", text: "Success\n")
        let installed = await again.hub().install(.testEmulator, path: apk.path, uninstallFirst: true)
        guard case .success(let text) = installed else { return XCTFail("\(installed) — ran \(again.commands)") }
        XCTAssertTrue(text.hasPrefix("Installed app-debug.apk on Pixel 8 (app id com.example.app) (the old copy, signed with another key"), text)
        XCTAssertTrue(again.commands.contains("adb -s emulator-5554 uninstall com.example.app"))
    }

    func testInstallWantsTheRightKindOfBuild() async throws {
        let hub = FakeDevicePrograms().hub(xcrun: true)
        guard case .failure(let missing) = await hub.install(.testEmulator, path: scratch.appendingPathComponent("nope.apk").path) else {
            return XCTFail("not there")
        }
        XCTAssertTrue(missing.message.contains("build the app first"), missing.message)
        let bundle = scratch.appendingPathComponent("app.aab")
        try Data().write(to: bundle)
        guard case .failure(let aab) = await hub.install(.testEmulator, path: bundle.path) else { return XCTFail("an .aab") }
        XCTAssertTrue(aab.message.contains("an .aab can't be installed directly"), aab.message)
        let apk = scratch.appendingPathComponent("app.apk")
        try Data().write(to: apk)
        guard case .failure(let wrong) = await hub.install(.testSimulator, path: apk.path) else { return XCTFail("an apk on iOS") }
        XCTAssertTrue(wrong.message.contains("the iOS Simulator installs a .app"), wrong.message)
    }

    func testInstallFailuresNameThePackage() {
        let line = DeviceHub.failureLine("Performing Streamed Install\nadb: failed to install x.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package com.example.app signatures do not match newer version; ignoring!]")
        XCTAssertEqual(line, "adb: failed to install x.apk: Failure [INSTALL_FAILED_UPDATE_INCOMPATIBLE: Package com.example.app signatures do not match newer version; ignoring!]")
        XCTAssertEqual(DeviceHub.packageNamed(in: line ?? ""), "com.example.app")
        XCTAssertNil(DeviceHub.failureLine("Success"))
    }

    func testTheNewestBuildIsInstalledFromAFolder() throws {
        let manager = FileManager.default
        let older = scratch.appendingPathComponent("app/build/outputs/apk/debug/app-debug.apk")
        let newer = scratch.appendingPathComponent("app/build/outputs/apk/release/app-release.apk")
        let tests = scratch.appendingPathComponent("app/build/outputs/apk/androidTest/debug/app-debug-androidTest.apk")
        for file in [older, newer, tests] {
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data().write(to: file)
        }
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: older.path)
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: newer.path)
        try manager.setAttributes([.modificationDate: Date()], ofItemAtPath: tests.path)
        XCTAssertEqual(DeviceHub.newestBuild(in: scratch, ext: "apk")?.lastPathComponent, "app-release.apk")

        let products = scratch.appendingPathComponent("DerivedData/Build/Products/Debug-iphonesimulator")
        let app = products.appendingPathComponent("MyApp.app")
        let runner = products.appendingPathComponent("MyAppUITests-Runner.app")
        try manager.createDirectory(at: app, withIntermediateDirectories: true)
        try manager.createDirectory(at: runner, withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "com.example.MyApp"], format: .xml, options: 0)
        try plist.write(to: app.appendingPathComponent("Info.plist"))
        try manager.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -60)], ofItemAtPath: app.path)
        try manager.setAttributes([.modificationDate: Date()], ofItemAtPath: runner.path)
        XCTAssertEqual(DeviceHub.newestBuild(in: scratch.appendingPathComponent("DerivedData"), ext: "app")?.lastPathComponent, "MyApp.app")
        XCTAssertEqual(DeviceHub.bundleID(ofApp: app.path), "com.example.MyApp")
        XCTAssertNil(DeviceHub.bundleID(ofApp: runner.path))
    }

    func testALocalhostLinksPort() {
        XCTAssertEqual(DeviceHub.localPort(URL(string: "http://localhost:3000/app")!), 3000)
        XCTAssertEqual(DeviceHub.localPort(URL(string: "http://127.0.0.1/")!), 80)
        XCTAssertEqual(DeviceHub.localPort(URL(string: "https://localhost")!), 443)
        XCTAssertNil(DeviceHub.localPort(URL(string: "https://example.com:3000")!))
        XCTAssertNil(DeviceHub.localPort(URL(string: "myapp://localhost/open")!))

        XCTAssertTrue(DeviceHub.isHostAndPort("localhost:5173", scheme: "localhost"))
        XCTAssertTrue(DeviceHub.isHostAndPort("example.com:8080/app", scheme: "example.com"))
        XCTAssertFalse(DeviceHub.isHostAndPort("com.example.app://callback", scheme: "com.example.app"))
        XCTAssertFalse(DeviceHub.isHostAndPort("tel:5551234", scheme: "tel"))
    }

    func testOpeningALocalLinkOnAndroidForwardsItsPort() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb -s emulator-5554 reverse tcp:5173 tcp:5173", text: "5173\n")
        fake.answer("adb -s emulator-5554 shell am start -W -a android.intent.action.VIEW -d 'http://localhost:5173/'",
                    text: "Starting: Intent { act=android.intent.action.VIEW dat=http://localhost:5173/... }\nStatus: ok\nComplete\n")
        let opened = await fake.hub().openURL(.testEmulator, url: "http://localhost:5173/")
        guard case .success(let text) = opened else { return XCTFail("\(opened) — ran \(fake.commands)") }
        XCTAssertTrue(text.contains("port 5173 on the device is forwarded to this Mac"), text)
        guard case .failure(let bad) = await fake.hub().openURL(.testEmulator, url: "localhost:5173") else { return XCTFail("no scheme") }
        XCTAssertTrue(bad.message.contains("scheme"), bad.message)
    }

    // MARK: Finding the programs

    func testTheProgramsAreFoundInTheSDKAndOnPath() {
        let xcode = "/Applications/Xcode.app/Contents/Developer"
        let present: Set<String> = ["/usr/bin/xcrun", xcode + "/usr/bin/simctl", "/sdk/platform-tools/adb",
                                    "/sdk/emulator/emulator", "/opt/homebrew/bin/axe"]
        let box = DeviceToolbox.find(environment: ["ANDROID_HOME": "/sdk/", "PATH": "/usr/bin:/bin"], home: "/Users/me",
                                     selectedDeveloper: { xcode + "/" }, isExecutable: { present.contains($0) })
        XCTAssertEqual(box.xcrun, "/usr/bin/xcrun")
        XCTAssertEqual(box.developer, xcode)
        XCTAssertEqual(box.adb, "/sdk/platform-tools/adb")
        XCTAssertEqual(box.androidSDK, "/sdk")
        XCTAssertEqual(box.emulator, "/sdk/emulator/emulator")
        XCTAssertEqual(box.axe, "/opt/homebrew/bin/axe", "Homebrew's folder, which an app opened from the Finder lacks on PATH")
        XCTAssertNil(box.idb)
        XCTAssertTrue(box.summary.contains("AXe"), box.summary)

        let none = DeviceToolbox.find(environment: ["PATH": "/usr/bin"], home: "/Users/me", selectedDeveloper: { nil },
                                      isExecutable: { _ in false })
        XCTAssertTrue(none.summary.contains("install Xcode"), none.summary)
        XCTAssertTrue(none.summary.contains("no adb"), none.summary)
        XCTAssertEqual(DeviceToolbox.androidSDKCandidates(environment: ["ANDROID_SDK_ROOT": "~/Android/sdk"], home: "/Users/me"),
                       ["/Users/me/Android/sdk", "/Users/me/Library/Android/sdk"])
    }

    func testXcrunAloneIsNotTheSimulator() {
        // Every Mac has /usr/bin/xcrun; with only the command line tools selected there is no simctl.
        let tools = DeviceToolbox.find(environment: ["PATH": "/usr/bin"], home: "/Users/me",
                                       selectedDeveloper: { "/Library/Developer/CommandLineTools" },
                                       isExecutable: { $0 == "/usr/bin/xcrun" })
        XCTAssertNil(tools.xcrun)
        XCTAssertNil(tools.developer)
        XCTAssertTrue(tools.summary.contains("install Xcode"), tools.summary)

        // DEVELOPER_DIR wins over xcode-select, and may name the app rather than its Developer folder.
        let app = DeviceToolbox.find(environment: ["DEVELOPER_DIR": "/Applications/Xcode-beta.app", "PATH": "/usr/bin"],
                                     home: "/Users/me", selectedDeveloper: { XCTFail("not asked"); return nil },
                                     isExecutable: { ["/usr/bin/xcrun", "/Applications/Xcode-beta.app/Contents/Developer/usr/bin/simctl"].contains($0) })
        XCTAssertEqual(app.xcrun, "/usr/bin/xcrun")
        XCTAssertEqual(app.developer, "/Applications/Xcode-beta.app/Contents/Developer")
    }

    func testTheProgramsGetHomebrewAndTheSDKOnPath() {
        let env = DeviceProcess.environment(base: ["PATH": "/usr/bin:/bin"], home: "/Users/me", isDirectory: { _ in false })
        let path = env["PATH"]?.components(separatedBy: ":") ?? []
        XCTAssertEqual(Array(path.prefix(2)), ["/usr/bin", "/bin"])
        XCTAssertTrue(path.contains("/opt/homebrew/bin"))
        XCTAssertTrue(path.contains("/Users/me/Library/Android/sdk/platform-tools"))
        XCTAssertEqual(env["HOME"], "/Users/me")
        XCTAssertNil(env["ANDROID_HOME"], "no SDK there")
    }

    func testTheSDKsAdbComesFirstAndADeviceChoiceInTheEnvironmentIsLeftOut() {
        let sdk = "/Users/me/Library/Android/sdk"
        let env = DeviceProcess.environment(base: ["PATH": "/opt/homebrew/bin:/usr/bin", "ANDROID_SERIAL": "emulator-5556",
                                                   "ANDROID_LOG_TAGS": "*:S"],
                                            home: "/Users/me", isDirectory: { $0 == sdk })
        let path = env["PATH"]?.components(separatedBy: ":") ?? []
        XCTAssertEqual(Array(path.prefix(3)), [sdk + "/platform-tools", sdk + "/emulator", "/opt/homebrew/bin"],
                       "Homebrew's adb, of another version, would restart the adb server")
        XCTAssertEqual(path.filter { $0 == sdk + "/platform-tools" }.count, 1)
        XCTAssertEqual(env["ANDROID_HOME"], sdk)
        XCTAssertNil(env["ANDROID_SERIAL"])
        XCTAssertNil(env["ANDROID_LOG_TAGS"])

        let chosen = DeviceProcess.environment(base: ["PATH": "/usr/bin", "ANDROID_HOME": "/elsewhere/sdk"], home: "/Users/me",
                                               isDirectory: { _ in true })
        XCTAssertEqual(chosen["ANDROID_HOME"], "/elsewhere/sdk", "the user's own setting stays")
        XCTAssertEqual(chosen["PATH"]?.components(separatedBy: ":").first, "/elsewhere/sdk/platform-tools")
    }

    // MARK: The real runner

    func testTheRunnerRunsAProgramFeedsItAndStopsItInTime() async {
        let echo = await DeviceProcess.run("/bin/echo", ["hello"], 10, nil)
        XCTAssertEqual(echo.status, 0)
        XCTAssertEqual(echo.text, "hello\n")

        let cat = await DeviceProcess.run("/bin/cat", [], 10, Data("typed through stdin".utf8))
        XCTAssertEqual(cat.text, "typed through stdin")

        let missing = await DeviceProcess.run("/nonexistent/program", [], 10, nil)
        XCTAssertFalse(missing.ok)
        XCTAssertTrue(missing.error.contains("didn't start"), missing.error)

        let slow = await DeviceProcess.run("/bin/sleep", ["5"], 1, nil)
        XCTAssertTrue(slow.timedOut)
        XCTAssertFalse(slow.ok)
        XCTAssertEqual(slow.problem, "it took too long and was stopped")

        // A program that never reads its input is still stopped in time (the input is written on its own thread).
        let deaf = await DeviceProcess.run("/bin/sleep", ["5"], 1, Data(repeating: 65, count: 1_000_000))
        XCTAssertTrue(deaf.timedOut)

        let failed = await DeviceProcess.run("/bin/sh", ["-c", "exit 3"], 10, nil)
        XCTAssertEqual(failed.status, 3)
        let killed = await DeviceProcess.run("/bin/sh", ["-c", "kill -9 $$"], 10, nil)
        XCTAssertEqual(killed.status, 137, "128 + SIGKILL, as a shell reports it")
    }
}
