import Foundation

// MARK: - The device tools
//
// The iOS Simulator and Android emulators and phones: the agent starts one, installs the app it built, launches it,
// looks at it (a screenshot, or the screen's elements as text), taps and types on it, and reads its log — so a change to a
// phone app is checked on a device, not only by building it. Vision for Windows has the same tools under the same names
// (for Android), so the prompt and a model's habits carry over.
//
// When they ask (as on Windows): a simulator or an emulator is the agent's own test device, used freely — except to act
// on it in Plan mode, and to stop one the user started. A phone is the user's: the first use in a chat asks, screenshots
// included (they go to the model), unless the chat has full access. On a simulator without idb or AXe, taps and typing
// move the Mac's mouse and keyboard, which asks once per chat too.

/// What the user allowed in one chat. A class, so it outlives the engine being rebuilt between turns (like
/// `ComputerGrants`).
public final class DeviceGrants: @unchecked Sendable {
    private let lock = NSLock()
    private var granted: Set<String> = []

    public init() {}

    public func has(_ key: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return granted.contains(key)
    }

    public func grant(_ key: String) {
        lock.lock(); granted.insert(key); lock.unlock()
    }
}

public enum DeviceTools {
    public static let names = [
        "device_list", "device_start", "device_stop", "device_install", "device_launch", "device_stop_app", "device_open_url",
        "device_screenshot", "device_ui", "device_tap", "device_swipe", "device_type", "device_key", "device_logs",
    ]

    /// Every device tool, sharing one hub (the app's) and one chat's grants.
    public static func all(hub: DeviceHub, grants: DeviceGrants) -> [any ToolExecutor] {
        [DeviceListTool(hub: hub, grants: grants), DeviceStartTool(hub: hub, grants: grants),
         DeviceStopTool(hub: hub, grants: grants), DeviceInstallTool(hub: hub, grants: grants),
         DeviceLaunchTool(hub: hub, grants: grants), DeviceStopAppTool(hub: hub, grants: grants),
         DeviceOpenURLTool(hub: hub, grants: grants), DeviceScreenshotTool(hub: hub, grants: grants),
         DeviceUITool(hub: hub, grants: grants), DeviceTapTool(hub: hub, grants: grants),
         DeviceSwipeTool(hub: hub, grants: grants), DeviceTypeTool(hub: hub, grants: grants),
         DeviceKeyTool(hub: hub, grants: grants), DeviceLogsTool(hub: hub, grants: grants)]
    }

    public static func isDeviceTool(_ name: String) -> Bool { names.contains(name) }

    /// Tools that move the Mac's mouse or press its keys on a simulator without idb or AXe.
    static let inputTools: Set<String> = ["device_tap", "device_swipe", "device_type", "device_key"]

    /// The `device` property every tool that works on one device has.
    static let deviceProperty = #""device":{"type":"string","description":"Device id or name from device_list: a simulator's UDID, an adb serial, or the name (default: the device in use)"}"#

    /// A JSON schema with these properties (JSON text, comma-separated), `device` added.
    static func parameters(_ properties: String, required: [String] = [], device: Bool = true) -> String {
        var all = properties
        if device { all += (all.isEmpty ? "" : ",") + deviceProperty }
        let needed = required.map { "\"\($0)\"" }.joined(separator: ",")
        return "{\"type\":\"object\",\"properties\":{\(all)},\"required\":[\(needed)]}"
    }

    static func failure(_ error: DeviceError) -> ToolResult {
        ToolResult(output: "Error: " + error.message)
    }

    static func output(_ result: Result<String, DeviceError>) -> ToolResult {
        switch result {
        case .success(let text): return ToolResult(output: text)
        case .failure(let error): return failure(error)
        }
    }

    /// The device a call is about, once the user has allowed what the tool does with it.
    static func device(_ args: JSONString, tool: String, acts: Bool, hub: DeviceHub, grants: DeviceGrants,
                       in context: ToolContext) async -> Result<DeviceInfo, DeviceError> {
        let device: DeviceInfo
        switch await hub.resolve(JSONArgs.string(args, "device")) {
        case .success(let found): device = found
        case .failure(let error): return .failure(error)
        }
        var window = false
        if acts, inputTools.contains(tool) { window = await hub.usesSimulatorWindow(device) }
        if let refused = await allow(device, tool: tool, acts: acts, usesWindow: window, grants: grants, in: context) {
            return .failure(refused)
        }
        return .success(device)
    }

    /// The questions this use of a device needs answered (each once per chat), in order: nil when allowed.
    static func questions(_ device: DeviceInfo, acts: Bool, usesWindow: Bool,
                          preset: PermissionPreset) -> [(key: String, detail: String)] {
        guard preset != .fullAccess else { return [] }
        var asks: [(key: String, detail: String)] = []
        if device.kind == .phone {
            asks.append((device.id, "Use your phone \(device.name) (\(device.id)): see its screen and log, tap and type on it, and install and start apps. What it shows is sent to the model. Allowing covers the rest of this chat."))
        } else if preset == .plan && acts {
            asks.append(("act:" + device.id, "Act on the \(device.kind == .simulator ? "simulator" : "emulator") \(device.name) (\(device.id)) in Plan mode: tap and type, and install and start apps. Allowing covers the rest of this chat."))
        }
        if usesWindow {
            asks.append(("mouse", "Tap and type on the iOS Simulator with your Mac's mouse and keyboard: Vision brings the Simulator window to the front and clicks and types in it, so leave the Mac alone meanwhile. (AXe — `brew install cameroncooke/axe/axe` — does it without the mouse.) Allowing covers the rest of this chat."))
        }
        return asks
    }

    static func allow(_ device: DeviceInfo, tool: String, acts: Bool, usesWindow: Bool, grants: DeviceGrants,
                      in context: ToolContext) async -> DeviceError? {
        for ask in questions(device, acts: acts, usesWindow: usesWindow, preset: context.policy.preset)
        where !grants.has(ask.key) {
            guard await context.requestPermission("device-\(UUID().uuidString)", tool, ask.detail) else {
                return DeviceError("the user did not allow it")
            }
            grants.grant(ask.key)
        }
        return nil
    }

    /// Asks before something Plan mode doesn't do unasked (starting or stopping a simulator or an emulator).
    static func allowInPlan(tool: String, detail: String, in context: ToolContext) async -> DeviceError? {
        guard context.policy.preset == .plan else { return nil }
        return await context.requestPermission("device-\(UUID().uuidString)", tool, detail)
            ? nil : DeviceError("the user did not allow it")
    }

    /// The ref as a number, also when a model writes it as text ("5", "ref=5", "[ref=5]").
    static func ref(_ args: JSONString) -> Int? {
        let number = JSONArgs.int(args, "ref", default: -1)
        if number >= 0 { return number }
        guard let text = JSONArgs.string(args, "ref") else { return nil }
        let digits = text.drop { !("0"..."9").contains($0) }.prefix { ("0"..."9").contains($0) }
        return Int(digits)
    }
}

extension ToolRegistry {
    /// The device tools (iOS Simulator, Android emulators and phones), sharing the app's hub and one chat's grants.
    public static func deviceTools(hub: DeviceHub, grants: DeviceGrants) -> [any ToolExecutor] {
        DeviceTools.all(hub: hub, grants: grants)
    }
}

// MARK: - device_list

public struct DeviceListTool: ToolExecutor {
    public static let name = "device_list"
    public static let spec = ToolSpec(
        name: name,
        description: "List the iOS simulators, Android emulators and Android phones on this Mac (id, name, OS, state) and which is in use, and what the device tools work with here. device_start starts a simulator or an emulator.",
        parameters: DeviceTools.parameters("", device: false))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let devices = await hub.list()
        let inUse = await hub.activeDeviceID()
        var lines: [String] = []
        if devices.isEmpty {
            lines.append("No simulator, emulator or phone was found.")
        } else {
            lines.append("Devices (running first):")
            for device in devices {
                var line = "- " + device.line
                if device.id == inUse, device.isRunning { line += " — in use" }
                if await hub.wasStarted(device.id) { line += " — started by Vision" }
                lines.append(line)
            }
        }
        lines.append(await hub.toolbox().summary)
        return ToolResult(output: lines.joined(separator: "\n"))
    }
}

// MARK: - device_start

public struct DeviceStartTool: ToolExecutor {
    public static let name = "device_start"
    public static let spec = ToolSpec(
        name: name,
        description: "Start an iOS simulator or an Android emulator and wait until it has booted (up to a few minutes). name: its name, AVD or id from device_list (default: an iPhone simulator, else the first emulator). It runs without a window of its own when nothing needs one (the Device pane shows its screen); headless:false gives it its own window. One that is already running is used as it is.",
        parameters: DeviceTools.parameters(#""name":{"type":"string","description":"Simulator or emulator (AVD) name, or id, from device_list"},"headless":{"type":"boolean","description":"No window of its own (default: true when nothing needs one)"}"#, device: false))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        // "avd" is what the Windows version calls it.
        let name = JSONArgs.string(args, "name") ?? JSONArgs.string(args, "avd")
        let headless: Bool? = JSONArgs.dictionary(args)["headless"] == nil ? nil : JSONArgs.bool(args, "headless", default: true)
        let named = name.map { " \($0)" } ?? ""
        if let refused = await DeviceTools.allowInPlan(tool: Self.name, detail: "Start the simulator or emulator\(named).", in: context) {
            return DeviceTools.failure(refused)
        }
        return DeviceTools.output(await hub.start(name: name, headless: headless))
    }
}

// MARK: - device_stop

public struct DeviceStopTool: ToolExecutor {
    public static let name = "device_stop"
    public static let spec = ToolSpec(
        name: name,
        description: "Shut down a simulator or an emulator. A phone can't be stopped from here.",
        parameters: DeviceTools.parameters(""))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let device: DeviceInfo
        switch await hub.resolve(JSONArgs.string(args, "device")) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        guard device.kind != .phone else {
            return ToolResult(output: "Error: \(device.name) is a phone: only simulators and emulators can be stopped from here.")
        }
        // One the user started may be in use: ask, unless the chat has full access.
        if !(await hub.wasStarted(device.id)), context.policy.preset != .fullAccess {
            let what = device.kind == .simulator ? "simulator" : "emulator"
            guard await context.requestPermission("device-\(UUID().uuidString)", Self.name,
                                                  "Shut down the \(what) \(device.name) (\(device.id)), which Vision didn't start.") else {
                return ToolResult(output: "Error: the user did not allow it.")
            }
        }
        return DeviceTools.output(await hub.stop(device))
    }
}

// MARK: - device_install

public struct DeviceInstallTool: ToolExecutor {
    public static let name = "device_install"
    public static let spec = ToolSpec(
        name: name,
        description: "Install a build on the device, replacing an older install of the same app, and say its app id. path, relative to the workspace: for iOS a simulator build's .app (Build/Products/Debug-iphonesimulator) or an .ipa; for Android an .apk; or the folder the build wrote it to. uninstall_first:true removes the old one first (needed when it was signed with another key; deletes the app's data on the device).",
        parameters: DeviceTools.parameters(#""path":{"type":"string","description":"The .app, .ipa or .apk (or the folder it is in)"},"uninstall_first":{"type":"boolean","description":"Remove the installed app first (default false)"}"#, required: ["path"]))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let raw = JSONArgs.string(args, "path"), !raw.trimmingCharacters(in: .whitespaces).isEmpty else {
            return ToolResult(output: "Error: path is required (the .app, .ipa or .apk the build wrote).")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        let path = context.policy.expand(raw)
        return DeviceTools.output(await hub.install(device, path: path,
                                                    uninstallFirst: JSONArgs.bool(args, "uninstall_first", default: false)))
    }
}

// MARK: - device_launch

public struct DeviceLaunchTool: ToolExecutor {
    public static let name = "device_launch"
    public static let spec = ToolSpec(
        name: name,
        description: "Start an app on the device by its app id (the iOS bundle id or the Android package, e.g. com.example.todo), fresh: a running copy is stopped first (restart:false brings it to the front instead). Says whether it is running a moment later, or the crash if it crashed. Then look at it (device_screenshot or device_ui) and read device_logs.",
        parameters: DeviceTools.parameters(#""app_id":{"type":"string","description":"Bundle id (iOS) or package name (Android)"},"activity":{"type":"string","description":"Android: the activity to start (default: the app's launcher activity)"},"restart":{"type":"boolean","description":"Stop a running copy first (default true)"}"#, required: ["app_id"]))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let app = JSONArgs.string(args, "app_id"), !app.trimmingCharacters(in: .whitespaces).isEmpty else {
            return ToolResult(output: "Error: app_id is required (the bundle id or package name, e.g. com.example.todo).")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.launch(device, appID: app, activity: JSONArgs.string(args, "activity"),
                                                   restart: JSONArgs.bool(args, "restart", default: true)))
    }
}

// MARK: - device_stop_app

public struct DeviceStopAppTool: ToolExecutor {
    public static let name = "device_stop_app"
    public static let spec = ToolSpec(
        name: name,
        description: "Stop (force-stop) an app on the device.",
        parameters: DeviceTools.parameters(#""app_id":{"type":"string","description":"Bundle id (iOS) or package name (Android)"}"#, required: ["app_id"]))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let app = JSONArgs.string(args, "app_id"), !app.trimmingCharacters(in: .whitespaces).isEmpty else {
            return ToolResult(output: "Error: app_id is required.")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.stopApp(device, appID: app))
    }
}

// MARK: - device_open_url

public struct DeviceOpenURLTool: ToolExecutor {
    public static let name = "device_open_url"
    public static let spec = ToolSpec(
        name: name,
        description: "Open a URL on the device: a web page in its browser, or a deep link (myapp://…) in the app that handles it. A localhost URL reaches this Mac (on Android its port is forwarded here), so a dev server running here can be opened.",
        parameters: DeviceTools.parameters(#""url":{"type":"string"}"#, required: ["url"]))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let url = JSONArgs.string(args, "url"), !url.trimmingCharacters(in: .whitespaces).isEmpty else {
            return ToolResult(output: "Error: url is required.")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.openURL(device, url: url))
    }
}

// MARK: - device_screenshot

public struct DeviceScreenshotTool: ToolExecutor {
    public static let name = "device_screenshot"
    public static let spec = ToolSpec(
        name: name,
        description: "Take a screenshot of the device's screen and show it to you. Its pixels are the coordinates device_tap and device_swipe take. For exact text, or a model that can't see pictures, use device_ui.",
        parameters: DeviceTools.parameters(""))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: false, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        let shot: DeviceShot
        switch await hub.screenshot(of: device) {
        case .success(let taken): shot = taken
        case .failure(let error): return DeviceTools.failure(error)
        }
        let geometry = shot.geometry
        var text = "Screenshot of \(device.name), \(geometry.shotWidth)×\(geometry.shotHeight) pixels"
        if geometry.shotWidth != geometry.deviceWidth {
            text += " (the screen is \(geometry.deviceWidth)×\(geometry.deviceHeight); one pixel here is \(Int(geometry.factorX.rounded()))×\(Int(geometry.factorY.rounded())) of it)"
        }
        text += ". Positions in it are what device_tap and device_swipe take. It is shown below; describe what you see before deciding the next step."
        let safeName = device.name.replacingOccurrences(of: " ", with: "-").replacingOccurrences(of: "/", with: "-")
        let picture = MessageAttachment(kind: .image, name: "device-\(safeName.prefix(40)).png", data: shot.png)
        return ToolResult(output: text, images: [picture],
                          originals: shot.original.map { [MessageAttachment(kind: .image, name: picture.name, data: $0)] } ?? [])
    }
}

// MARK: - device_ui

public struct DeviceUITool: ToolExecutor {
    public static let name = "device_ui"
    public static let spec = ToolSpec(
        name: name,
        description: "List the elements on the device's screen, one per line: kind, text, description, id, state and bounds [left,top][right,bottom] in screenshot pixels, each with a [ref=N] that device_tap takes. Exact text, and cheaper than a screenshot. find: only elements whose text, description or id contains it.",
        parameters: DeviceTools.parameters(#""find":{"type":"string","description":"Only elements containing this text"}"#))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: false, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.ui(device, find: JSONArgs.string(args, "find")))
    }
}

// MARK: - device_tap

public struct DeviceTapTool: ToolExecutor {
    public static let name = "device_tap"
    public static let spec = ToolSpec(
        name: name,
        description: "Tap the device's screen: an element by ref (from the last device_ui), or the point x,y in screenshot pixels. long_press:true holds it down.",
        parameters: DeviceTools.parameters(#""ref":{"type":"integer","description":"Element number from device_ui"},"x":{"type":"integer"},"y":{"type":"integer"},"long_press":{"type":"boolean","description":"Hold instead of tap (default false)"}"#))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let reference = DeviceTools.ref(args)
        let x = JSONArgs.int(args, "x", default: -1)
        let y = JSONArgs.int(args, "y", default: -1)
        guard reference != nil || (x >= 0 && y >= 0) else {
            return ToolResult(output: "Error: give ref (an element number from device_ui), or x and y (screenshot pixels).")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        let target: DeviceTarget
        if let reference {
            target = .ref(reference)
        } else {
            target = .picture(x: Double(x), y: Double(y))
        }
        let hold = JSONArgs.bool(args, "long_press", default: false) ? 1.0 : 0
        return DeviceTools.output(await hub.tap(device, target: target, holdSeconds: hold))
    }
}

// MARK: - device_swipe

public struct DeviceSwipeTool: ToolExecutor {
    public static let name = "device_swipe"
    public static let spec = ToolSpec(
        name: name,
        description: "Swipe on the device's screen. scroll: down, up, left or right moves the content to show what is further that way (scroll down = the finger moves up). Or from x1,y1 to x2,y2 in screenshot pixels, over duration_ms (default 300).",
        parameters: DeviceTools.parameters(#""scroll":{"type":"string","enum":["down","up","left","right"]},"x1":{"type":"integer"},"y1":{"type":"integer"},"x2":{"type":"integer"},"y2":{"type":"integer"},"duration_ms":{"type":"integer"}"#))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let scroll = JSONArgs.string(args, "scroll")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let x1 = JSONArgs.int(args, "x1", default: -1), y1 = JSONArgs.int(args, "y1", default: -1)
        let x2 = JSONArgs.int(args, "x2", default: -1), y2 = JSONArgs.int(args, "y2", default: -1)
        if scroll.isEmpty, x1 < 0 || y1 < 0 || x2 < 0 || y2 < 0 {
            return ToolResult(output: "Error: give scroll (down, up, left or right), or x1, y1, x2 and y2 (screenshot pixels).")
        }
        if !scroll.isEmpty, !["down", "up", "left", "right"].contains(scroll) {
            return ToolResult(output: "Error: scroll is down, up, left or right.")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        let seconds = Double(min(max(JSONArgs.int(args, "duration_ms", default: 300), 50), 5000)) / 1000
        if !scroll.isEmpty {
            switch await hub.scrollTargets(device, scroll: scroll) {
            case .failure(let error): return DeviceTools.failure(error)
            case .success(let points):
                return DeviceTools.output(await hub.swipe(device, from: points.0, to: points.1, seconds: seconds,
                                                          what: "Scrolled \(scroll)"))
            }
        }
        return DeviceTools.output(await hub.swipe(device, from: .picture(x: Double(x1), y: Double(y1)),
                                                  to: .picture(x: Double(x2), y: Double(y2)), seconds: seconds))
    }
}

// MARK: - device_type

public struct DeviceTypeTool: ToolExecutor {
    public static let name = "device_type"
    public static let spec = ToolSpec(
        name: name,
        description: "Type text into the field that has focus on the device (tap the field first). A \\n in the text presses Enter. clear:true deletes what the field holds first. Only plain ASCII can be typed: other letters become their nearest ASCII (é becomes e), and the result says so.",
        parameters: DeviceTools.parameters(#""text":{"type":"string"},"clear":{"type":"boolean","description":"Empty the field first (default false)"}"#, required: ["text"]))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let text = JSONArgs.string(args, "text") ?? ""
        let clear = JSONArgs.bool(args, "clear", default: false)
        guard !text.isEmpty || clear else { return ToolResult(output: "Error: text is required.") }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.type(device, text: text, clear: clear))
    }
}

// MARK: - device_key

public struct DeviceKeyTool: ToolExecutor {
    public static let name = "device_key"
    public static let spec = ToolSpec(
        name: name,
        description: "Press a key on the device. Android: \(DeviceInput.androidKnownKeys); a combination like ctrl+a; or any Android KEYCODE_ name. iOS: \(DeviceInput.iosKnownKeys) (iOS has no back key: tap the app's back button). long_press:true holds it.",
        parameters: DeviceTools.parameters(#""key":{"type":"string"},"long_press":{"type":"boolean"}"#, required: ["key"]))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let key = JSONArgs.string(args, "key")?.trimmingCharacters(in: .whitespaces), !key.isEmpty else {
            return ToolResult(output: "Error: key is required (home, enter, back on Android, …).")
        }
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: true, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.key(device, key: key, longPress: JSONArgs.bool(args, "long_press", default: false)))
    }
}

// MARK: - device_logs

public struct DeviceLogsTool: ToolExecutor {
    public static let name = "device_logs"
    public static let spec = ToolSpec(
        name: name,
        description: "Read the device's log for an app (iOS: the simulator's log and the crash reports macOS keeps; Android: logcat): crashes with their stack trace and apps not responding first, then its latest lines. app_id: default the app last launched. since: launch (default after device_launch), a time like 30s, 5m or 2h, or all. level: verbose, debug, info (default), warn or error. lines: how many (default 80).",
        parameters: DeviceTools.parameters(#""app_id":{"type":"string","description":"Bundle id or package name (default: the app last launched)"},"since":{"type":"string"},"level":{"type":"string","enum":["verbose","debug","info","warn","error"]},"lines":{"type":"integer"}"#))

    let hub: DeviceHub
    let grants: DeviceGrants

    public init(hub: DeviceHub, grants: DeviceGrants) {
        self.hub = hub
        self.grants = grants
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let device: DeviceInfo
        switch await DeviceTools.device(args, tool: Self.name, acts: false, hub: hub, grants: grants, in: context) {
        case .success(let found): device = found
        case .failure(let error): return DeviceTools.failure(error)
        }
        return DeviceTools.output(await hub.logs(device, appID: JSONArgs.string(args, "app_id"),
                                                 level: JSONArgs.string(args, "level"),
                                                 lines: JSONArgs.int(args, "lines", default: 80),
                                                 since: JSONArgs.string(args, "since")))
    }
}
