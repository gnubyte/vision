import XCTest
@testable import VisionHarnessCore

/// Reading what simctl, adb, the emulator, uiautomator, idb and AXe print.
final class DeviceParsingTests: XCTestCase {

    // MARK: simctl

    static let simctlList = #"""
    {"devices": {
      "com.apple.CoreSimulator.SimRuntime.iOS-17-5": [
        {"udid": "BBBB-1111", "name": "iPhone 15", "state": "Shutdown", "isAvailable": true}
      ],
      "com.apple.CoreSimulator.SimRuntime.iOS-18-2": [
        {"udid": "AAAA-2222", "name": "iPad Air 11-inch (M2)", "state": "Shutdown", "isAvailable": true},
        {"udid": "AAAA-1111", "name": "iPhone 16", "state": "Booted", "isAvailable": true},
        {"udid": "AAAA-3333", "name": "iPhone 16 Pro", "state": "Shutdown", "isAvailable": false}
      ],
      "com.apple.CoreSimulator.SimRuntime.watchOS-11-2": [
        {"udid": "CCCC-1111", "name": "Apple Watch Series 10 (46mm)", "state": "Shutdown", "isAvailable": true}
      ]
    }}
    """#

    func testSimulatorsAreIOSOnlyAvailableRunningFirstThenNewest() {
        let devices = DeviceParsers.simulators(json: Data(Self.simctlList.utf8))
        XCTAssertEqual(devices.map(\.id), ["AAAA-1111", "AAAA-2222", "BBBB-1111"])
        XCTAssertEqual(devices[0].os, "iOS 18.2")
        XCTAssertTrue(devices[0].isRunning)
        XCTAssertEqual(devices[0].kind, .simulator)
        XCTAssertEqual(devices[2].os, "iOS 17.5")
        XCTAssertFalse(devices[2].isRunning)
        XCTAssertTrue(DeviceParsers.simulators(json: Data("not json".utf8)).isEmpty)
    }

    func testRuntimeNames() {
        XCTAssertEqual(DeviceParsers.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-18-2")?.platform, "iOS")
        XCTAssertEqual(DeviceParsers.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-18-2")?.version, "18.2")
        XCTAssertEqual(DeviceParsers.runtimeName("com.apple.CoreSimulator.SimRuntime.xrOS-2-0")?.platform, "xrOS")
        XCTAssertNil(DeviceParsers.runtimeName("iOS 18.2"))
    }

    func testLaunchedPIDAndTheAppsExecutable() {
        XCTAssertEqual(DeviceParsers.launchedPID("com.example.MyApp: 12345\n"), 12345)
        XCTAssertNil(DeviceParsers.launchedPID("An error was encountered processing the command"))
        let appInfo = """
        {
            ApplicationType = User;
            Bundle = "file:///Users/me/Library/Developer/CoreSimulator/Devices/X/data/MyApp.app/";
            CFBundleDisplayName = "My App";
            CFBundleExecutable = MyApp;
            CFBundleIdentifier = "com.example.MyApp";
        }
        """
        XCTAssertEqual(DeviceParsers.bundleExecutable(appInfo: appInfo), "MyApp")
        // Not a property list at all, but the line is there.
        XCTAssertEqual(DeviceParsers.bundleExecutable(appInfo: "junk {\n    CFBundleExecutable = \"Other App\";\n"), "Other App")
        XCTAssertNil(DeviceParsers.bundleExecutable(appInfo: "nothing here"))
    }

    // MARK: adb and the emulator

    func testAdbDevicesWithTheirStates() {
        let text = """
        * daemon not running; starting now at tcp:5037
        * daemon started successfully
        List of devices attached
        emulator-5554          device product:sdk_gphone64_arm64 model:sdk_gphone64_arm64 device:emu64a transport_id:1
        R58M123ABC             unauthorized usb:1-1 transport_id:2
        0123456789ABCDEF       no permissions (missing udev rules? user is in the plugdev group); see [http://developer.android.com/tools/device.html] usb:1-2 transport_id:3
        192.168.1.20:5555      device product:panther model:Pixel_7 device:panther transport_id:4

        """
        let devices = DeviceParsers.adbDevices(text)
        XCTAssertEqual(devices.map(\.id), ["emulator-5554", "R58M123ABC", "0123456789ABCDEF", "192.168.1.20:5555"])
        XCTAssertEqual(devices[0].kind, .emulator)
        XCTAssertTrue(devices[0].isRunning)
        XCTAssertEqual(devices[1].kind, .phone)
        XCTAssertEqual(devices[1].state, "unauthorized")
        XCTAssertFalse(devices[1].isRunning)
        XCTAssertTrue(devices[1].line.contains("Allow USB debugging"), devices[1].line)
        XCTAssertTrue(devices[2].state.hasPrefix("no permissions"), devices[2].state)
        XCTAssertEqual(devices[3].name, "Pixel 7")
        XCTAssertEqual(devices[3].kind, .phone)
        XCTAssertTrue(devices[3].isRunning)
        XCTAssertTrue(DeviceParsers.adbDevices("List of devices attached\n\n").isEmpty)
    }

    func testAVDNamesSkipTheEmulatorsNotices() {
        let text = "INFO    | Storing crashdata in: /tmp/android-me/emu-crash-35.2.10.db\nPixel_8_API_35\nTablet_API_34\nPixel_8_API_35\n"
        XCTAssertEqual(DeviceParsers.avdNames(text), ["Pixel_8_API_35", "Tablet_API_34"])
        XCTAssertEqual(DeviceParsers.avdName(emuOutput: "Pixel_8_API_35\r\nOK\r\n"), "Pixel_8_API_35")
        XCTAssertNil(DeviceParsers.avdName(emuOutput: "KO: unknown command\r\n"))
    }

    func testBadgingSizesActivitiesAndStarts() {
        XCTAssertEqual(DeviceParsers.badgingPackage("package: name='com.example.app' versionCode='1' versionName='1.0'\nsdkVersion:'24'\n"),
                       "com.example.app")
        XCTAssertNil(DeviceParsers.badgingPackage("sdkVersion:'24'"))

        XCTAssertEqual(DeviceParsers.wmSize("Physical size: 1080x2400\n")?.width, 1080)
        XCTAssertEqual(DeviceParsers.wmSize("Physical size: 1080x2400\nOverride size: 720x1600\n")?.height, 1600)
        XCTAssertNil(DeviceParsers.wmSize("error: no devices"))

        let resolved = "priority=0 preferredOrder=0 match=0x108000 specificIndex=-1 isDefault=false\ncom.example.app/.MainActivity\n"
        XCTAssertEqual(DeviceParsers.resolvedActivity(resolved), "com.example.app/.MainActivity")
        XCTAssertNil(DeviceParsers.resolvedActivity("No activity found\n"))

        let started = DeviceParsers.amStart("""
            Starting: Intent { cmp=com.example.app/.MainActivity }
            Status: ok
            LaunchState: COLD
            Activity: com.example.app/.MainActivity
            TotalTime: 812
            WaitTime: 815
            Complete
            """)
        XCTAssertTrue(started.ok)
        XCTAssertEqual(started.totalMs, 812)
        XCTAssertEqual(started.launchState, "COLD")

        let brought = DeviceParsers.amStart("""
            Starting: Intent { cmp=com.example.app/.MainActivity }
            Warning: Activity not started, its current task has been brought to the front
            Status: ok
            """)
        XCTAssertTrue(brought.ok, "already running is not a failure")
        XCTAssertEqual(brought.warning, "Activity not started, its current task has been brought to the front")

        let missing = DeviceParsers.amStart("""
            Starting: Intent { cmp=com.example.app/.Missing }
            Error type 3
            Error: Activity class {com.example.app/com.example.app.Missing} does not exist.
            """)
        XCTAssertFalse(missing.ok)
        XCTAssertEqual(missing.error, "Error: Activity class {com.example.app/com.example.app.Missing} does not exist.")
        XCTAssertFalse(DeviceParsers.amStart("").ok)
    }

    func testPNGSizeFromItsHeader() {
        let header = FakeDevicePrograms.pngHeader(width: 1080, height: 2400)
        XCTAssertEqual(DeviceParsers.pngSize(header)?.width, 1080)
        XCTAssertEqual(DeviceParsers.pngSize(header)?.height, 2400)
        XCTAssertNil(DeviceParsers.pngSize(Data("GIF89a and more bytes to fill it".utf8)))
        XCTAssertNil(DeviceParsers.pngSize(Data()))
    }

    // MARK: Android's UI

    static let dump = #"""
    <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0">
    <node index="0" text="" resource-id="" class="android.widget.FrameLayout" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[0,0][1080,2400]">
    <node index="0" text="Welcome" resource-id="com.example.app:id/title" class="android.widget.TextView" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[100,200][980,300]" />
    <node index="1" text="" resource-id="com.example.app:id/email" class="android.widget.EditText" package="com.example.app" content-desc="" hint="Email" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="true" scrollable="false" long-clickable="true" password="false" selected="false" bounds="[100,400][980,520]" />
    <node index="2" text="Sign in" resource-id="com.example.app:id/sign_in" class="android.widget.Button" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="true" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[100,1000][500,1100]" />
    <node index="3" text="" resource-id="" class="android.widget.LinearLayout" package="com.example.app" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="false" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[0,1200][1080,1300]">
    <node index="0" text="" resource-id="" class="android.widget.Switch" package="com.example.app" content-desc="Remember me" checkable="true" checked="true" clickable="true" enabled="false" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[100,1210][300,1290]" />
    </node>
    </node>
    </hierarchy>
    """#

    func testAnUIAutomatorDumpKeepsWhatCanBeReadOrUsed() throws {
        let snapshot = try XCTUnwrap(DeviceParsers.uiautomator("UI hierchary dumped to: /dev/tty\n" + Self.dump))
        XCTAssertEqual(snapshot.width, 1080)
        XCTAssertEqual(snapshot.height, 2400)
        XCTAssertEqual(snapshot.packages, ["com.example.app"])
        XCTAssertFalse(snapshot.hasEmptyWebView)
        XCTAssertEqual(snapshot.nodes.map(\.kind), ["TextView", "EditText", "Button", "Switch"], "layouts are left out")
        XCTAssertEqual(snapshot.nodes.map(\.ref), [1, 2, 3, 4])

        let lines = snapshot.formatted(scale: 0.5).components(separatedBy: "\n")
        XCTAssertEqual(lines[0], #"[ref=1] TextView "Welcome" id=title [50,100][490,150]"#)
        XCTAssertEqual(lines[1], #"[ref=2] EditText hint="Email" id=email editable focused clickable [50,200][490,260]"#)
        XCTAssertEqual(lines[2], #"[ref=3] Button "Sign in" id=sign_in clickable [50,500][250,550]"#)
        XCTAssertEqual(lines[3], #"[ref=4] Switch desc="Remember me" checked clickable disabled [50,605][150,645]"#)

        XCTAssertEqual(snapshot.formatted(scale: 1, find: "sign").components(separatedBy: "\n"),
                       [#"[ref=3] Button "Sign in" id=sign_in clickable [100,1000][500,1100]"#])
        XCTAssertEqual(snapshot.formatted(scale: 1, find: "zzz"), #"(nothing matches "zzz")"#)
        XCTAssertNil(DeviceParsers.uiautomator("ERROR: could not get idle state."))
    }

    func testAnEmptyWebViewIsNoticed() throws {
        let xml = #"""
        <?xml version='1.0' encoding='UTF-8' standalone='yes' ?><hierarchy rotation="0"><node index="0" text="" resource-id="" class="android.webkit.WebView" package="com.example.web" content-desc="" checkable="false" checked="false" clickable="false" enabled="true" focusable="true" focused="false" scrollable="false" long-clickable="false" password="false" selected="false" bounds="[0,0][1080,2400]" /></hierarchy>
        """#
        let snapshot = try XCTUnwrap(DeviceParsers.uiautomator(xml))
        XCTAssertTrue(snapshot.hasEmptyWebView)
        XCTAssertEqual(snapshot.nodes.first?.kind, "WebView")
    }

    func testAndroidBounds() {
        XCTAssertEqual(DeviceParsers.androidBounds("[10,20][110,220]"), DeviceRect(x: 10, y: 20, width: 100, height: 200))
        XCTAssertNil(DeviceParsers.androidBounds("[10,20]"))
        XCTAssertNil(DeviceParsers.androidBounds(nil))
    }

    // MARK: iOS's UI

    func testIdbsFlatList() throws {
        let json = #"""
        [
         {"AXFrame": "{{0, 0}, {390, 844}}", "AXUniqueId": null, "frame": {"y": 0, "x": 0, "width": 390, "height": 844}, "AXLabel": "MyApp", "type": "Application", "title": null, "help": null, "AXValue": null, "enabled": true, "role": "AXApplication"},
         {"AXFrame": "{{16, 100}, {358, 44}}", "AXUniqueId": "emailField", "frame": {"y": 100, "x": 16, "width": 358, "height": 44}, "AXLabel": "Email", "type": "TextField", "AXValue": "", "enabled": true, "role": "AXTextField", "placeholder": "you@example.com"},
         {"AXFrame": "{{16, 200}, {358, 50}}", "AXUniqueId": "signIn", "frame": {"y": 200, "x": 16, "width": 358, "height": 50}, "AXLabel": "Sign In", "type": "Button", "AXValue": null, "enabled": false, "role": "AXButton"},
         {"AXFrame": "{{16, 300}, {51, 31}}", "AXUniqueId": null, "frame": {"y": 300, "x": 16, "width": 51, "height": 31}, "AXLabel": "Remember me", "type": "Switch", "AXValue": "1", "enabled": true, "role": "AXSwitch"}
        ]
        """#
        let snapshot = try XCTUnwrap(DeviceParsers.iosElements(json: Data(json.utf8)))
        XCTAssertEqual(snapshot.width, 390)
        XCTAssertEqual(snapshot.height, 844)
        let lines = snapshot.formatted(scale: 1).components(separatedBy: "\n")
        XCTAssertEqual(lines, [
            #"[ref=1] TextField desc="Email" hint="you@example.com" id=emailField editable [16,100][374,144]"#,
            #"[ref=2] Button "Sign In" id=signIn clickable disabled [16,200][374,250]"#,
            #"[ref=3] Switch "Remember me" checked [16,300][67,331]"#,
        ])
    }

    func testAXesTree() throws {
        let json = #"""
        [{"type": "Application", "frame": {"x": 0, "y": 0, "width": 393, "height": 852}, "AXLabel": "Demo", "children": [
          {"type": "Other", "frame": {"x": 0, "y": 0, "width": 393, "height": 852}, "AXLabel": null, "children": [
            {"type": "StaticText", "frame": {"x": 20, "y": 80, "width": 200, "height": 30}, "AXLabel": "Hello"},
            {"type": "Button", "frame": {"x": 20, "y": 140, "width": 100, "height": 44}, "AXLabel": "Next", "AXUniqueId": "next",
             "children": [{"type": "Image", "frame": {"x": 24, "y": 150, "width": 20, "height": 20}, "AXLabel": "chevron"}]}
          ]}
        ]}]
        """#
        let snapshot = try XCTUnwrap(DeviceParsers.iosElements(json: Data(json.utf8)))
        XCTAssertEqual(snapshot.width, 393)
        XCTAssertEqual(snapshot.nodes.map(\.kind), ["StaticText", "Button", "Image"])
        XCTAssertEqual(snapshot.nodes.map(\.depth), [0, 0, 1], "inside the button")
        XCTAssertEqual(snapshot.nodes[1].identifier, "next")
        XCTAssertTrue(snapshot.nodes[1].flags.contains("clickable"))
        XCTAssertNil(DeviceParsers.iosElements(json: Data("idb: error".utf8)))
    }

    func testAnAXFrameString() {
        XCTAssertEqual(DeviceParsers.iosFrame(["AXFrame": "{{10.5, 20}, {100, 50}}"]), DeviceRect(x: 10.5, y: 20, width: 100, height: 50))
        XCTAssertNil(DeviceParsers.iosFrame(["AXFrame": "{{10, 20}}"]))
    }

    // MARK: Matching an element again

    func testAnElementIsFoundAgainAfterTheScreenMoved() {
        let button = DeviceUINode(ref: 3, depth: 0, kind: "Button", text: "Sign in", identifier: "sign_in",
                                  frame: DeviceRect(x: 100, y: 1000, width: 400, height: 100))
        let now = DeviceUISnapshot(nodes: [
            DeviceUINode(ref: 1, depth: 0, kind: "Button", text: "Sign in", frame: DeviceRect(x: 100, y: 2000, width: 400, height: 100)),
            DeviceUINode(ref: 2, depth: 0, kind: "Button", text: "Sign in", identifier: "sign_in",
                         frame: DeviceRect(x: 100, y: 1400, width: 400, height: 100)),
            DeviceUINode(ref: 3, depth: 0, kind: "TextView", text: "Sign in", frame: DeviceRect(x: 100, y: 1000, width: 400, height: 100)),
        ])
        XCTAssertEqual(now.match(button)?.ref, 2, "the same kind and words, the nearest")
        let gone = DeviceUINode(ref: 9, depth: 0, kind: "Button", text: "Delete", frame: DeviceRect(x: 0, y: 0, width: 10, height: 10))
        XCTAssertNil(now.match(gone))
        // Nothing to tell it by: only where it was.
        let unnamed = DeviceUINode(ref: 5, depth: 0, kind: "ImageView", frame: DeviceRect(x: 1, y: 2, width: 30, height: 40))
        let same = DeviceUISnapshot(nodes: [DeviceUINode(ref: 7, depth: 0, kind: "ImageView", frame: DeviceRect(x: 1, y: 2, width: 30, height: 40))])
        XCTAssertEqual(same.match(unnamed)?.ref, 7)
        let moved = DeviceUISnapshot(nodes: [DeviceUINode(ref: 7, depth: 0, kind: "ImageView", frame: DeviceRect(x: 1, y: 300, width: 30, height: 40))])
        XCTAssertNil(moved.match(unnamed))
    }

    // MARK: Screen geometry

    func testPicturePixelsMapToTheMiddleOfTheirDeviceBlock() {
        XCTAssertEqual(DeviceScreenGeometry.divisor(width: 1080, height: 2400), 2)
        XCTAssertEqual(DeviceScreenGeometry.divisor(width: 1170, height: 2532), 2)
        XCTAssertEqual(DeviceScreenGeometry.divisor(width: 1290, height: 2796), 2)
        XCTAssertEqual(DeviceScreenGeometry.divisor(width: 2048, height: 2732), 2)
        XCTAssertEqual(DeviceScreenGeometry.divisor(width: 720, height: 1280), 1)
        XCTAssertEqual(DeviceScreenGeometry.divisor(width: 1440, height: 3120), 3)

        let geometry = DeviceScreenGeometry(shotWidth: 540, shotHeight: 1200, deviceWidth: 1080, deviceHeight: 2400)
        XCTAssertEqual(geometry.factorX, 2)
        XCTAssertEqual(geometry.devicePixel(x: 100, y: 200).x, 201)
        XCTAssertEqual(geometry.devicePixel(x: 100, y: 200).y, 401)
        // The last picture pixel stays on the screen.
        XCTAssertEqual(geometry.devicePixel(x: 540, y: 1200).x, 1079)
        XCTAssertEqual(geometry.devicePixel(x: 540, y: 1200).y, 2399)
        let same = DeviceScreenGeometry(shotWidth: 720, shotHeight: 1280, deviceWidth: 720, deviceHeight: 1280)
        XCTAssertEqual(same.devicePixel(x: 10, y: 20).x, 10)
    }

    func testADeviceLineSaysWhatItIs() {
        let line = DeviceInfo.testEmulator.line
        XCTAssertEqual(line, "emulator-5554: Pixel 8 — Android emulator, Android 15, running")
        let avd = DeviceInfo(id: "avd:Tablet_API_34", name: "Tablet API 34", platform: .android, kind: .emulator,
                             state: "stopped", avd: "Tablet_API_34")
        XCTAssertEqual(avd.line, "avd:Tablet_API_34: Tablet API 34 — Android emulator, stopped")
    }

    // MARK: Edge cases the programs really print

    func testARuntimeMadeForOneDeviceKeepsItsVersion() {
        let parsed = DeviceParsers.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS-27-2-iPhone19-4")
        XCTAssertEqual(parsed?.platform, "iOS")
        XCTAssertEqual(parsed?.version, "27.2", "not 27.2.iPhone19.4")
        XCTAssertNil(DeviceParsers.runtimeName("com.apple.CoreSimulator.SimRuntime.iOS"))
    }

    func testTheSimulatorListIsReadPastAWarningBeforeIt() {
        let warned = Data(("objc[123]: Class X is implemented in both A and B.\n" + Self.simctlList).utf8)
        XCTAssertEqual(DeviceParsers.simulators(json: warned).count, DeviceParsers.simulators(json: Data(Self.simctlList.utf8)).count)
        XCTAssertFalse(DeviceParsers.simulators(json: warned).isEmpty)
        XCTAssertTrue(DeviceParsers.simulators(json: Data("no json here".utf8)).isEmpty)
    }

    func testAndroidsChooserIsNotAnActivityToStart() {
        XCTAssertNil(DeviceParsers.resolvedActivity("priority=0 preferredOrder=0\nandroid/com.android.internal.app.ResolverActivity\n"))
    }

    func testAWholePNGEndsWithIEND() {
        let whole = FakeDevicePrograms.pngHeader(width: 10, height: 20)
        XCTAssertTrue(DeviceParsers.isCompletePNG(whole))
        XCTAssertFalse(DeviceParsers.isCompletePNG(whole.dropLast(4)), "cut short")
        XCTAssertFalse(DeviceParsers.isCompletePNG(Data("WARNING: linker: something\n".utf8) + whole), "a warning before it")
        XCTAssertFalse(DeviceParsers.isCompletePNG(Data()))
    }

    func testAnEmulatorsNamePortAndFailures() {
        XCTAssertEqual(DeviceHub.avdProperty("Pixel_8_API_35\n"), "Pixel_8_API_35")
        XCTAssertNil(DeviceHub.avdProperty("\n"))
        XCTAssertNil(DeviceHub.avdProperty("two words"))

        XCTAssertEqual(DeviceHub.freeEmulatorPort(running: []), 5554)
        XCTAssertEqual(DeviceHub.freeEmulatorPort(running: ["emulator-5554", "R58M123ABC"]), 5556)
        XCTAssertEqual(DeviceHub.freeEmulatorPort(running: ["emulator-5555"]), 5558, "5555 and 5556 are taken")
        let all = stride(from: 5554, through: 5584, by: 2).map { "emulator-\($0)" }
        XCTAssertNil(DeviceHub.freeEmulatorPort(running: all))

        XCTAssertTrue(DeviceHub.emulatorFailure("PANIC: Missing emulator engine program", after: 2))
        XCTAssertTrue(DeviceHub.emulatorFailure("ERROR | Unknown AVD name [Nope]", after: 2))
        XCTAssertFalse(DeviceHub.emulatorFailure("ERROR | something it gets over", after: 4), "too early to tell")
        XCTAssertTrue(DeviceHub.emulatorFailure("ERROR | something it gets over", after: 30))
        XCTAssertFalse(DeviceHub.emulatorFailure("INFO | Boot completed", after: 60))
    }

    func testKeyCombinationsNeedAndroid12() {
        XCTAssertEqual(DeviceInput.keyCombinationAPI, 31)
        XCTAssertEqual(DeviceInput.androidKeyCommand("ctrl+a")?.hasPrefix("input keycombination"), true)
    }

    func testASimulatorWindowIsFoundByItsExactName() {
        XCTAssertTrue(SimulatorWindow.titleShows("iPhone 16 \u{2013} iOS 18.2", deviceName: "iPhone 16"))
        XCTAssertTrue(SimulatorWindow.titleShows("iPhone 16", deviceName: "iphone 16"))
        XCTAssertFalse(SimulatorWindow.titleShows("iPhone 16 Pro \u{2013} iOS 18.2", deviceName: "iPhone 16"))
        XCTAssertFalse(SimulatorWindow.titleShows("iPhone 16 Pro", deviceName: "iPhone 16"))
    }
}
