import XCTest
@testable import VisionHarnessCore

/// The device tools: their specs, what they ask the user before using a device, and the errors they give before
/// touching one.
final class DeviceToolsTests: XCTestCase {

    /// Counts the questions put to the user, and answers them.
    final class Asker: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        let allow: Bool

        init(allow: Bool) { self.allow = allow }

        var questions: [String] {
            lock.lock(); defer { lock.unlock() }
            return asked
        }

        func ask(_ detail: String) -> Bool {
            lock.lock(); asked.append(detail); lock.unlock()
            return allow
        }
    }

    private func context(_ preset: PermissionPreset, asker: Asker) -> ToolContext {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        return ToolContext(workspace: dir, policy: PermissionPolicy(preset: preset, workspaceRoot: dir),
                           client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []),
                           requestPermission: { _, _, detail in asker.ask(detail) })
    }

    // MARK: Specs

    func testEveryToolIsThereWithAValidSpec() throws {
        let tools = DeviceTools.all(hub: FakeDevicePrograms().hub(), grants: DeviceGrants())
        XCTAssertEqual(tools.map { $0.name }, DeviceTools.names)
        for tool in tools {
            XCTAssertEqual(tool.spec.name, tool.name)
            let schema = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(tool.spec.parameters.utf8)) as? [String: Any], tool.name)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any], tool.name)
            let required = try XCTUnwrap(schema["required"] as? [String], tool.name)
            for name in required { XCTAssertNotNil(properties[name], "\(tool.name) requires \(name)") }
            let picksADevice = !["device_list", "device_start"].contains(tool.name)
            XCTAssertEqual(properties["device"] != nil, picksADevice, tool.name)
        }
        XCTAssertTrue(DeviceTools.isDeviceTool("device_tap"))
        XCTAssertFalse(DeviceTools.isDeviceTool("mouse"))
    }

    func testTheToolsTakeTheArgumentsTheirDescriptionsName() throws {
        func properties(_ spec: ToolSpec) throws -> Set<String> {
            let schema = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(spec.parameters.utf8)) as? [String: Any])
            return Set((schema["properties"] as? [String: Any] ?? [:]).keys)
        }
        XCTAssertEqual(try properties(DeviceTapTool.spec), ["ref", "x", "y", "long_press", "device"])
        XCTAssertEqual(try properties(DeviceSwipeTool.spec), ["scroll", "x1", "y1", "x2", "y2", "duration_ms", "device"])
        XCTAssertEqual(try properties(DeviceLaunchTool.spec), ["app_id", "activity", "restart", "device"])
        XCTAssertEqual(try properties(DeviceLogsTool.spec), ["app_id", "since", "level", "lines", "device"])
        XCTAssertEqual(try properties(DeviceInstallTool.spec), ["path", "uninstall_first", "device"])
        XCTAssertEqual(try properties(DeviceStartTool.spec), ["name", "headless"])
        XCTAssertTrue(DeviceTypeTool.spec.description.contains(#"A \n in the text presses Enter"#))
    }

    // MARK: What is asked

    private let phone = DeviceInfo(id: "R58M123ABC", name: "Pixel 7", platform: .android, kind: .phone, state: "device")

    func testAPhoneIsAskedForOnceUnlessTheChatHasFullAccess() {
        let asks = DeviceTools.questions(phone, acts: false, usesWindow: false, preset: .workspaceWrite)
        XCTAssertEqual(asks.map { $0.key }, ["R58M123ABC"])
        XCTAssertTrue(asks[0].detail.contains("What it shows is sent to the model"), asks[0].detail)
        XCTAssertTrue(DeviceTools.questions(phone, acts: true, usesWindow: false, preset: .fullAccess).isEmpty)
        XCTAssertEqual(DeviceTools.questions(phone, acts: true, usesWindow: false, preset: .plan).map { $0.key }, ["R58M123ABC"])
    }

    func testAnEmulatorIsTheAgentsOwnExceptToActInPlanMode() {
        XCTAssertTrue(DeviceTools.questions(.testEmulator, acts: true, usesWindow: false, preset: .workspaceWrite).isEmpty)
        XCTAssertTrue(DeviceTools.questions(.testEmulator, acts: false, usesWindow: false, preset: .plan).isEmpty, "looking is fine")
        XCTAssertEqual(DeviceTools.questions(.testEmulator, acts: true, usesWindow: false, preset: .plan).map { $0.key }, ["act:emulator-5554"])
    }

    func testTheSimulatorWindowAsksBeforeTheMouseMoves() {
        let asks = DeviceTools.questions(.testSimulator, acts: true, usesWindow: true, preset: .workspaceWrite)
        XCTAssertEqual(asks.map { $0.key }, ["mouse"])
        XCTAssertTrue(asks[0].detail.contains("mouse and keyboard"), asks[0].detail)
        XCTAssertTrue(DeviceTools.questions(.testSimulator, acts: true, usesWindow: true, preset: .fullAccess).isEmpty)
    }

    private func phoneHub() -> FakeDevicePrograms {
        let fake = FakeDevicePrograms()
        fake.answer("adb devices -l", text: "List of devices attached\nR58M123ABC device usb:1-1 product:panther model:Pixel_7 device:panther transport_id:3\n")
        fake.answer("adb -s R58M123ABC shell getprop ro.build.version.release; getprop ro.build.version.sdk", text: "14\n34\n")
        fake.answer("adb -s R58M123ABC exec-out screencap -p", DeviceCommandResult(status: 0, output: FakeDevicePrograms.pngHeader(width: 1080, height: 2400)))
        return fake
    }

    func testAPhonesScreenIsSeenOnlyOnceTheUserAllows() async {
        let fake = phoneHub()
        let hub = fake.hub()
        let grants = DeviceGrants()
        let tool = DeviceScreenshotTool(hub: hub, grants: grants)

        let refuser = Asker(allow: false)
        let refused = await tool.execute(args: "{}", in: context(.workspaceWrite, asker: refuser))
        XCTAssertEqual(refused.output, "Error: the user did not allow it")
        XCTAssertTrue(refused.images.isEmpty)
        XCTAssertFalse(fake.commands.contains { $0.contains("screencap") }, "nothing was taken")

        let allower = Asker(allow: true)
        let shown = await tool.execute(args: "{}", in: context(.workspaceWrite, asker: allower))
        XCTAssertEqual(shown.images.count, 1, shown.output)
        XCTAssertEqual(shown.images.first?.name, "device-Pixel-7.png")
        XCTAssertTrue(shown.output.hasPrefix("Screenshot of Pixel 7, 540×1200 pixels (the screen is 1080×2400; one pixel here is 2×2 of it)."), shown.output)
        _ = await tool.execute(args: "{}", in: context(.workspaceWrite, asker: allower))
        XCTAssertEqual(allower.questions.count, 1, "asked once in this chat")
        XCTAssertTrue(grants.has("R58M123ABC"))
    }

    func testPlanModeAsksBeforeStartingOrStopping() async {
        let fake = FakeDevicePrograms()
        fake.answer("adb devices -l", text: "List of devices attached\nemulator-5554 device product:sdk model:sdk device:emu64a transport_id:1\n")
        fake.answer("adb -s emulator-5554 emu avd name", text: "Pixel_8_API_35\r\nOK\r\n")
        fake.answer("adb -s emulator-5554 shell getprop ro.build.version.release; getprop ro.build.version.sdk", text: "15\n35\n")
        let hub = fake.hub(emulator: true)
        let grants = DeviceGrants()

        let refuser = Asker(allow: false)
        let start = await DeviceStartTool(hub: hub, grants: grants).execute(args: #"{"name":"Tablet_API_34"}"#, in: context(.plan, asker: refuser))
        XCTAssertEqual(start.output, "Error: the user did not allow it")
        XCTAssertTrue(refuser.questions.first?.contains("Start the simulator or emulator Tablet_API_34.") == true, "\(refuser.questions)")
        XCTAssertFalse(fake.commands.contains { $0.hasPrefix("emulator") }, "nothing was started")

        // The user started this emulator: stopping it asks, outside Plan mode too.
        let stop = await DeviceStopTool(hub: hub, grants: grants).execute(args: "{}", in: context(.workspaceWrite, asker: refuser))
        XCTAssertEqual(stop.output, "Error: the user did not allow it.")
        XCTAssertTrue(refuser.questions.last?.contains("which Vision didn't start") == true, "\(refuser.questions)")
        XCTAssertFalse(fake.commands.contains { $0.contains("emu kill") })
    }

    func testArgumentsAreCheckedBeforeADeviceIsUsed() async {
        let fake = FakeDevicePrograms()
        let hub = fake.hub()
        let grants = DeviceGrants()
        let ctx = context(.workspaceWrite, asker: Asker(allow: true))

        let tap = await DeviceTapTool(hub: hub, grants: grants).execute(args: "{}", in: ctx)
        XCTAssertEqual(tap.output, "Error: give ref (an element number from device_ui), or x and y (screenshot pixels).")
        let swipe = await DeviceSwipeTool(hub: hub, grants: grants).execute(args: #"{"scroll":"sideways"}"#, in: ctx)
        XCTAssertEqual(swipe.output, "Error: scroll is down, up, left or right.")
        let half = await DeviceSwipeTool(hub: hub, grants: grants).execute(args: #"{"x1":1,"y1":2}"#, in: ctx)
        XCTAssertTrue(half.output.hasPrefix("Error: give scroll"), half.output)
        let type = await DeviceTypeTool(hub: hub, grants: grants).execute(args: "{}", in: ctx)
        XCTAssertEqual(type.output, "Error: text is required.")
        let launch = await DeviceLaunchTool(hub: hub, grants: grants).execute(args: #"{"app_id":"  "}"#, in: ctx)
        XCTAssertTrue(launch.output.hasPrefix("Error: app_id is required"), launch.output)
        let install = await DeviceInstallTool(hub: hub, grants: grants).execute(args: "{}", in: ctx)
        XCTAssertTrue(install.output.hasPrefix("Error: path is required"), install.output)
        let key = await DeviceKeyTool(hub: hub, grants: grants).execute(args: #"{"key":""}"#, in: ctx)
        XCTAssertTrue(key.output.hasPrefix("Error: key is required"), key.output)
        XCTAssertTrue(fake.commands.isEmpty, "no device was looked for: \(fake.commands)")
    }

    func testARefCanBeANumberOrText() {
        XCTAssertEqual(DeviceTools.ref(#"{"ref":5}"#), 5)
        XCTAssertEqual(DeviceTools.ref(#"{"ref":"7"}"#), 7)
        XCTAssertEqual(DeviceTools.ref(#"{"ref":"[ref=12]"}"#), 12)
        XCTAssertNil(DeviceTools.ref(#"{"ref":"the button"}"#))
        XCTAssertNil(DeviceTools.ref("{}"))
    }

    // MARK: The prompt

    func testThePromptNamesOnlyToolsThatExist() {
        let words = DeviceRules.steps.components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "_")).inverted)
        let named = Set(words.filter { $0.hasPrefix("device_") })
        XCTAssertFalse(named.isEmpty)
        for name in named { XCTAssertTrue(DeviceTools.names.contains(name), name) }
    }
}
