import Foundation
import CoreGraphics

// MARK: - iOS Simulator: xcrun simctl, plus idb or AXe (or the Simulator window) for the screen

extension DeviceHub {
    func iosDevices() async -> [DeviceInfo] {
        guard let xcrun = toolbox().xcrun else { return [] }
        let result = await run(xcrun, ["simctl", "list", "devices", "--json"], timeout: 30)
        guard result.ok else { return [] }
        return DeviceParsers.simulators(json: result.output)
    }

    func startSimulator(_ device: DeviceInfo, headless: Bool) async -> Result<String, DeviceError> {
        guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there: install Xcode")) }
        let boot = await run(xcrun, ["simctl", "boot", device.id], timeout: 180)
        if !boot.ok, !boot.problem.contains("current state: Booted") {
            return .failure(DeviceError("couldn't boot \(device.name): \(boot.problem)"))
        }
        var windowProblem: String?
        if !headless { windowProblem = await showSimulator(device.id) }
        // Waits until the device has finished booting (SpringBoard is up), not just until it started to. The first
        // boot of a new runtime can take minutes.
        let status = await run(xcrun, ["simctl", "bootstatus", device.id, "-b"], timeout: 600)
        forget(device.id)
        started.insert(device.id)
        current = device.id
        if status.timedOut {
            return .success("\(device.name) (device \(device.id)) is still booting after ten minutes. It carries on: call device_list in a while to see when it is running.")
        }
        let tools = toolbox()
        var text = "Started \(device.name) (\(device.os ?? "iOS"), device \(device.id))"
            + (headless ? " without a window (the Device pane shows its screen)." : " in its window.")
        if let windowProblem { text += " Its window didn't open (\(windowProblem)); the Device pane shows its screen." }
        // "Status=3 … Data Migration Failed" still ends in success: the device runs, but its data may be odd.
        if status.text.contains("Data Migration Failed") || status.error.contains("Data Migration Failed") {
            text += " Warning: simctl said its data migration failed; if apps misbehave, erase it (xcrun simctl erase \(device.id)) and start it again."
        }
        text += " It is the device in use now. Next: device_install the .app, then device_launch."
        if headless && tools.idb == nil && tools.axe == nil {
            text += " Without a window, taps and typing need idb or AXe (`brew install cameroncooke/axe/axe`); start it with headless false to tap through the Simulator window."
        }
        return .success(text)
    }

    func installOnSimulator(_ device: DeviceInfo, path: String, ipa: Bool, uninstallFirst: Bool) async -> Result<String, DeviceError> {
        guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there: install Xcode")) }
        var app = path
        var unpacked: URL?
        defer {
            if let unpacked { try? FileManager.default.removeItem(at: unpacked) }
        }
        if ipa {
            let folder = scratchFile("ipa", ext: "d")
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            unpacked = folder
            let unzip = await run("/usr/bin/ditto", ["-x", "-k", path, folder.path], timeout: 180)
            guard unzip.ok else { return .failure(DeviceError("couldn't unpack \(path): \(unzip.problem)")) }
            let payload = folder.appendingPathComponent("Payload", isDirectory: true)
            guard let name = (try? FileManager.default.contentsOfDirectory(atPath: payload.path))?
                    .first(where: { $0.hasSuffix(".app") }) else {
                return .failure(DeviceError("\(path) has no Payload/….app inside"))
            }
            app = payload.appendingPathComponent(name).path
        }
        let bundle = Self.bundleID(ofApp: app)
        var removed = ""
        if uninstallFirst, let bundle {
            let gone = await run(xcrun, ["simctl", "uninstall", device.id, bundle], timeout: 120)
            if gone.ok { removed = " (the old copy and its data were removed first)" }
        }
        let result = await run(xcrun, ["simctl", "install", device.id, app], timeout: 300)
        guard result.ok else {
            var why = result.problem
            if ipa { why += " — an .ipa is usually built for real iPhones; the Simulator needs a simulator build (the .app in Build/Products/Debug-iphonesimulator)" }
            return .failure(DeviceError("couldn't install on \(device.name): \(why)"))
        }
        let name = URL(fileURLWithPath: app).lastPathComponent
        return .success("Installed \(name)\(bundle.map { " (app id \($0))" } ?? "") on \(device.name)\(removed). Start it with device_launch {\"app_id\": \"\(bundle ?? "<bundle id>")\"}.")
    }

    /// Shows a simulator's window: Xcode's Simulator app (to Xcode 26), or Device Hub, which takes its place from
    /// Xcode 27 (never quit it: that shuts down every simulator). Nil, or what went wrong.
    func showSimulator(_ udid: String) async -> String? {
        if let developer = toolbox().developer {
            let app = developer + "/Applications/Simulator.app"
            if FileManager.default.fileExists(atPath: app) {
                let opened = await run("/usr/bin/open", ["-a", app, "--args", "-CurrentDeviceUDID", udid], timeout: 30)
                return opened.ok ? nil : "the Simulator app didn't open: \(opened.problem)"
            }
        }
        // Xcode 27 and later: Device Hub, by its link (two forms are in use), else by its bundle id.
        for link in ["devices://device/open?id=\(udid)", "devices:///manage/select?id=\(udid)"] {
            let opened = await run("/usr/bin/open", [link], timeout: 30)
            if opened.ok { return nil }
        }
        let hub = await run("/usr/bin/open", ["-b", "com.apple.dt.Devices"], timeout: 30)
        if hub.ok { return nil }
        let named = await run("/usr/bin/open", ["-a", "Simulator", "--args", "-CurrentDeviceUDID", udid], timeout: 30)
        return named.ok ? nil : "neither the Simulator app nor Device Hub opened: \(named.problem)"
    }

    /// Brings the simulator's window to the front for the Mac's mouse and keyboard: opens it only when no window is
    /// showing, then makes the app frontmost and checks that it is (through the accessibility API).
    func frontWindow(_ device: DeviceInfo) async -> Bool {
        if SimulatorWindow.simulatorPID() == nil {
            guard await showSimulator(device.id) == nil else { return false }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return await SimulatorWindow.bringToFront()
    }

    /// CFBundleIdentifier from an .app's Info.plist (binary or XML).
    static func bundleID(ofApp path: String) -> String? {
        let plist = URL(fileURLWithPath: path).appendingPathComponent("Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let values = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return values["CFBundleIdentifier"] as? String
    }

    func launchOnSimulator(_ device: DeviceInfo, bundleID: String, restart: Bool) async -> Result<String, DeviceError> {
        guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there: install Xcode")) }
        let launchedAt = Date()
        var arguments = ["simctl", "launch"]
        if restart { arguments.append("--terminate-running-process") }
        arguments += [device.id, bundleID]
        let result = await run(xcrun, arguments, timeout: 90)
        guard result.ok else {
            var why = result.problem
            if why.contains("FBSOpenApplicationServiceErrorDomain") || why.lowercased().contains("not installed")
                || why.lowercased().contains("not found") {
                why += " — is it installed? (device_install the .app first; the bundle id is CFBundleIdentifier in its Info.plist)"
            }
            return .failure(DeviceError("couldn't launch \(bundleID) on \(device.name): \(why)"))
        }
        launches[device.id] = LaunchRecord(app: bundleID, at: launchedAt, deviceEpoch: nil)
        // A crash on start shows in a moment or two. A simulator's app is a process on this Mac: when it is gone, its
        // report can still be being written, so look a few more times.
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        let since = launchedAt.addingTimeInterval(-2)
        var crashes = iosCrashes(udid: device.id, bundleID: bundleID, since: since)
        if crashes.isEmpty, let launched = DeviceParsers.launchedPID(result.text), Self.processIsGone(launched) {
            for _ in 0..<4 where crashes.isEmpty {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                crashes = iosCrashes(udid: device.id, bundleID: bundleID, since: since)
            }
            if crashes.isEmpty {
                return .success("Launched \(bundleID) on \(device.name), but it quit within seconds and left no crash report yet. Read device_logs to see why, and look with device_screenshot.")
            }
        }
        if !crashes.isEmpty {
            return .success("Launched \(bundleID) on \(device.name), and it crashed:\n"
                            + crashes.map(\.report).joined(separator: "\n\n")
                            + "\n\nFix this first: it doesn't work, whatever the build said.")
        }
        let pid = DeviceParsers.launchedPID(result.text)
        return .success("Launched \(bundleID) on \(device.name)\(pid.map { " (pid \($0))" } ?? ""); no crash in the first seconds. Look with device_screenshot or device_ui, and read device_logs after you act.")
    }

    /// Whether a process has ended (ESRCH; one this app may not signal is still running).
    static func processIsGone(_ pid: Int) -> Bool {
        guard pid > 0, pid < Int(Int32.max) else { return false }
        return kill(pid_t(pid), 0) != 0 && errno == ESRCH
    }

    // MARK: Screen

    func iosUI(_ device: DeviceInfo) async -> Result<DeviceUIRead, DeviceError> {
        let tools = toolbox()
        var problems: [String] = []
        if let idb = tools.idb {
            let result = await run(idb, ["ui", "describe-all", "--udid", device.id], timeout: 60)
            if result.ok, let snapshot = DeviceParsers.iosElements(json: result.output) {
                return .success(await pointSnapshot(device, snapshot, source: "idb"))
            }
            problems.append("idb: \(result.problem)")
        }
        if let axe = tools.axe {
            let result = await run(axe, ["describe-ui", "--udid", device.id], timeout: 60)
            if result.ok, let snapshot = DeviceParsers.iosElements(json: result.output) {
                return .success(await pointSnapshot(device, snapshot, source: "AXe"))
            }
            problems.append("AXe: \(result.problem)")
        }
        // The Simulator window's own accessibility elements, when it has them; positions in device pixels.
        if case .success(let geometry) = await currentGeometry(device), geometry.deviceHeight > 0,
           case .success(let placement) = SimulatorWindow.locate(deviceName: device.name,
                                                                 aspect: Double(geometry.deviceWidth) / Double(geometry.deviceHeight),
                                                                 prompt: false),
           let snapshot = SimulatorWindow.elements(placement: placement, pointWidth: Double(geometry.deviceWidth)) {
            return .success((snapshot, 1, "the Simulator window's accessibility; may be incomplete"))
        }
        let tried = problems.isEmpty ? "" : " (\(problems.joined(separator: "; ")))"
        return .failure(DeviceError("can't read the elements on the iOS screen\(tried). Install AXe (`brew install cameroncooke/axe/axe`) or idb for device_ui; meanwhile use device_screenshot and tap by x and y."))
    }

    /// A snapshot in points: learn the screen's size in points from it, and how many device pixels a point is.
    func pointSnapshot(_ device: DeviceInfo, _ snapshot: DeviceUISnapshot, source: String) async -> DeviceUIRead {
        let long = max(snapshot.width, snapshot.height)
        if long > 0 { pointWidths[device.id] = long }
        return (snapshot, await pixelsPerPoint(device), source)
    }

    /// Device pixels per point: the screenshot's long edge over the screen's in points, once known; else the usual
    /// scale for the device (2× for iPads and small iPhones, 3× for the rest).
    func pixelsPerPoint(_ device: DeviceInfo) async -> Double {
        guard case .success(let geometry) = await currentGeometry(device) else { return 3 }
        let longPixels = Double(max(geometry.deviceWidth, geometry.deviceHeight))
        if let longPoints = pointWidths[device.id], longPoints > 0 { return longPixels / longPoints }
        return Self.usualScale(name: device.name, shortPixels: min(geometry.deviceWidth, geometry.deviceHeight))
    }

    static func usualScale(name: String, shortPixels: Int) -> Double {
        if name.contains("iPad") { return 2 }
        return shortPixels >= 1080 ? 3 : 2
    }

    static func coordinate(_ value: Double) -> String { value.isFinite ? String(Int(value.rounded())) : "0" }
    static func duration(_ value: Double) -> String { String(format: "%.2f", value) }

    func iosDrag(_ device: DeviceInfo, from: (Double, Double), to: (Double, Double), seconds: Double) async -> Result<String, DeviceError> {
        let tools = toolbox()
        let isTap = from.0 == to.0 && from.1 == to.1
        if tools.idb != nil || tools.axe != nil {
            let scale = await pixelsPerPoint(device)
            let x1 = Self.coordinate(from.0 / scale), y1 = Self.coordinate(from.1 / scale)
            let x2 = Self.coordinate(to.0 / scale), y2 = Self.coordinate(to.1 / scale)
            var problems: [String] = []
            if let idb = tools.idb {
                var args: [String]
                if isTap {
                    args = ["ui", "tap", x1, y1]
                    if seconds > 0.05 { args += ["--duration", Self.duration(seconds)] }
                } else {
                    args = ["ui", "swipe", x1, y1, x2, y2, "--duration", Self.duration(seconds)]
                }
                args += ["--udid", device.id]
                let result = await run(idb, args, timeout: 30)
                if result.ok { return .success(" (idb, at \(x1),\(y1) points)") }
                problems.append("idb: \(result.problem)")
            }
            if let axe = tools.axe {
                // A long press is a touch held down for a while (AXe refuses a swipe that doesn't move).
                let args: [String]
                if isTap && seconds <= 0.05 {
                    args = ["tap", "-x", x1, "-y", y1, "--udid", device.id]
                } else if isTap {
                    args = ["touch", "-x", x1, "-y", y1, "--down", "--up", "--delay", Self.duration(seconds), "--udid", device.id]
                } else {
                    args = ["swipe", "--start-x", x1, "--start-y", y1, "--end-x", x2, "--end-y", y2,
                            "--duration", Self.duration(max(seconds, 0.1)), "--udid", device.id]
                }
                let result = await run(axe, args, timeout: 30)
                if result.ok { return .success(" (AXe, at \(x1),\(y1) points)") }
                problems.append("AXe: \(result.problem)")
            }
            return .failure(DeviceError("couldn't \(isTap ? "tap" : "swipe") on \(device.name): \(problems.joined(separator: "; "))"))
        }
        // No helper: click in the Simulator window.
        let geometry: DeviceScreenGeometry
        switch await currentGeometry(device) {
        case .success(let known): geometry = known
        case .failure(let error): return .failure(error)
        }
        guard geometry.deviceWidth > 0, geometry.deviceHeight > 0 else { return .failure(DeviceError("no screen size for \(device.name)")) }
        guard await frontWindow(device) else {
            return .failure(DeviceError("the Simulator app didn't come to the front, so nothing was clicked. (AXe — `brew install cameroncooke/axe/axe` — taps without the window.)"))
        }
        let placement: SimulatorWindow.Placement
        switch SimulatorWindow.locate(deviceName: device.name, aspect: Double(geometry.deviceWidth) / Double(geometry.deviceHeight)) {
        case .success(let found): placement = found
        case .failure(let error): return .failure(error)
        }
        let width = Double(geometry.deviceWidth), height = Double(geometry.deviceHeight)
        let start = SimulatorWindow.point(placement, fractionX: from.0 / width, fractionY: from.1 / height)
        let end = SimulatorWindow.point(placement, fractionX: to.0 / width, fractionY: to.1 / height)
        guard await SimulatorWindow.drag(from: start, to: end, seconds: seconds) else {
            return .failure(DeviceError("couldn't post the click (is Vision allowed under Accessibility in System Settings?)"))
        }
        var how = " (with the mouse in the Simulator window"
        if !placement.exact { how += "; the screen's place in it was estimated, so check the result" }
        if !usedWindowPath { how += ". AXe — `brew install cameroncooke/axe/axe` — would tap without moving the mouse" }
        usedWindowPath = true
        return .success(how + ")")
    }

    /// Whether taps and typing on this simulator go through its window with the Mac's mouse and keyboard (no idb or
    /// AXe to do it directly).
    public func usesSimulatorWindow(_ device: DeviceInfo) -> Bool {
        let tools = toolbox()
        return device.platform == .ios && tools.idb == nil && tools.axe == nil
    }

    func iosType(_ device: DeviceInfo, text: String, clear: Bool) async -> Result<String, DeviceError> {
        var notes: [String] = []
        var how = ""
        if clear {
            switch await iosClear(device) {
            case .failure(let error): return .failure(error)
            case .success(let used): how = used
            }
        }
        let plain = DeviceInput.plainASCII(text)
        if let replaced = plain.replaced { notes.append("Typed as plain ASCII: \(replaced).") }
        if let dropped = plain.dropped { notes.append("Left out (no key types them): \(dropped).") }
        let lines = plain.text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            if !line.isEmpty {
                switch await iosTypeLine(device, line) {
                case .failure(let error): return .failure(error)
                case .success(let used): how = used
                }
            }
            if index < lines.count - 1 {
                if case .failure(let error) = await iosKey(device, key: "return", longPress: false) { return .failure(error) }
            }
        }
        var what = "Cleared the focused field"
        if !text.isEmpty {
            what = (clear ? "Cleared the field and typed" : "Typed") + " \"" + DeviceUINode.clip(plain.text) + "\""
        }
        return .success("\(what) on \(device.name)\(how.isEmpty ? "" : " (\(how))").\(notes.isEmpty ? "" : " " + notes.joined(separator: " ")) Look again to check it went into the right field.")
    }

    /// Type one line (no line breaks), saying what typed it.
    func iosTypeLine(_ device: DeviceInfo, _ line: String) async -> Result<String, DeviceError> {
        let tools = toolbox()
        var problems: [String] = []
        if let idb = tools.idb {
            let result = await run(idb, ["ui", "text", "--udid", device.id, "--", line], timeout: 60)
            if result.ok { return .success("idb") }
            problems.append("idb: \(result.problem)")
        }
        if let axe = tools.axe {
            let result = await run(axe, ["type", "--stdin", "--udid", device.id], timeout: 60, input: Data(line.utf8))
            if result.ok { return .success("AXe") }
            problems.append("AXe: \(result.problem)")
        }
        if !problems.isEmpty {
            return .failure(DeviceError("typing on \(device.name) failed: \(problems.joined(separator: "; "))"))
        }
        let plan = DeviceInput.macKeys(for: line)
        guard await frontWindow(device) else {
            return .failure(DeviceError("the Simulator app didn't come to the front, so nothing was typed"))
        }
        guard await SimulatorWindow.press(plan.keys) else {
            return .failure(DeviceError("couldn't post key presses (is Vision allowed under Accessibility in System Settings?)"))
        }
        return .success("the Mac keyboard into the Simulator window")
    }

    /// Empty the focused field: forward-delete and backspace from where the cursor is (a field takes the cursor at its
    /// end when tapped), or ⌘A and delete through the Simulator window.
    func iosClear(_ device: DeviceInfo) async -> Result<String, DeviceError> {
        let tools = toolbox()
        let codes = Array(repeating: "76", count: 40) + Array(repeating: "42", count: 60)
        var problems: [String] = []
        if let idb = tools.idb {
            let result = await run(idb, ["ui", "key-sequence"] + codes + ["--udid", device.id], timeout: 60)
            if result.ok { return .success("idb") }
            problems.append("idb: \(result.problem)")
        }
        if let axe = tools.axe {
            // 20 ms apart: at AXe's own 0.1 s the hundred keys would take ten seconds.
            let result = await run(axe, ["key-sequence", "--keycodes", codes.joined(separator: ","), "--delay", "0.02",
                                         "--udid", device.id], timeout: 60)
            if result.ok { return .success("AXe") }
            problems.append("AXe: \(result.problem)")
        }
        if !problems.isEmpty {
            return .failure(DeviceError("couldn't clear the field on \(device.name): \(problems.joined(separator: "; ")). Select its text instead (long-press it, then Select All) and type over it."))
        }
        guard let a = KeyboardTool.keyCodes["a"], let delete = KeyboardTool.keyCodes["delete"] else {
            return .failure(DeviceError("no key codes for ⌘A"))
        }
        guard await frontWindow(device) else {
            return .failure(DeviceError("the Simulator app didn't come to the front, so nothing was cleared"))
        }
        guard await SimulatorWindow.press([DeviceInput.MacKey(code: a, command: true), DeviceInput.MacKey(code: delete)]) else {
            return .failure(DeviceError("couldn't post key presses (is Vision allowed under Accessibility in System Settings?)"))
        }
        return .success("the Mac keyboard into the Simulator window")
    }

    func iosKey(_ device: DeviceInfo, key: String, longPress: Bool) async -> Result<String, DeviceError> {
        guard let parsed = DeviceInput.iosKey(key) else {
            if key.lowercased().trimmingCharacters(in: .whitespaces) == "back" {
                return .failure(DeviceError("iOS has no back key: tap the app's back button (device_ui shows it), or swipe right from the screen's left edge"))
            }
            return .failure(DeviceError("unknown key \"\(key)\". iOS keys: \(DeviceInput.iosKnownKeys)"))
        }
        let tools = toolbox()
        var problems: [String] = []
        let hold = longPress ? ["--duration", "1.0"] : []
        if let idb = tools.idb {
            let base: [String]
            switch parsed {
            case .button(let name): base = ["ui", "button", name]
            case .hid(let code): base = ["ui", "key", String(code)]
            }
            var result = await run(idb, base + hold + ["--udid", device.id], timeout: 30)
            var note = ""
            if !result.ok, longPress {
                result = await run(idb, base + ["--udid", device.id], timeout: 30)
                note = " (it couldn't be held, so it was pressed once)"
            }
            if result.ok { return .success("Pressed \(key) on \(device.name) (idb)\(note). Look again to see what it did.") }
            problems.append("idb: \(result.problem)")
        }
        if let axe = tools.axe {
            let base: [String]
            switch parsed {
            case .button(let name): base = ["button", DeviceInput.axeButton(name)]
            case .hid(let code): base = ["key", String(code)]
            }
            var result = await run(axe, base + hold + ["--udid", device.id], timeout: 30)
            var note = ""
            if !result.ok, longPress {
                result = await run(axe, base + ["--udid", device.id], timeout: 30)
                note = " (it couldn't be held, so it was pressed once)"
            }
            if result.ok { return .success("Pressed \(key) on \(device.name) (AXe)\(note). Look again to see what it did.") }
            problems.append("AXe: \(result.problem)")
        }
        guard let mac = DeviceInput.macKey(for: parsed) else {
            let tried = problems.isEmpty ? "" : " (\(problems.joined(separator: "; ")))"
            return .failure(DeviceError("\(key) needs idb or AXe on the Simulator\(tried)"))
        }
        if !problems.isEmpty {
            return .failure(DeviceError("couldn't press \(key) on \(device.name): \(problems.joined(separator: "; "))"))
        }
        guard await frontWindow(device) else {
            return .failure(DeviceError("the Simulator app didn't come to the front, so no key was pressed"))
        }
        guard await SimulatorWindow.press([mac]) else {
            return .failure(DeviceError("couldn't post the key press (is Vision allowed under Accessibility in System Settings?)"))
        }
        return .success("Pressed \(key) on \(device.name) (through the Simulator window). Look again to see what it did.")
    }

    // MARK: Logs and crashes

    func iosLogs(_ device: DeviceInfo, bundleID: String?, level: String?, lines: Int, window: LogWindow) async -> Result<String, DeviceError> {
        guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there: install Xcode")) }
        var executable: String?
        if let bundleID {
            let info = await run(xcrun, ["simctl", "appinfo", device.id, bundleID], timeout: 20)
            if info.ok { executable = DeviceParsers.bundleExecutable(appInfo: info.text) }
        }
        let launch = lastLaunch(on: device.id, of: bundleID)
        let minutes: Int
        let since: Date
        let span: String
        switch window {
        case .launch:
            if let launch {
                minutes = min(Int((Date().timeIntervalSince(launch.at) / 60).rounded(.up)) + 1, 24 * 60)
                since = launch.at.addingTimeInterval(-2)
                span = "since \(launch.app) was launched"
            } else {
                minutes = 10
                since = Date().addingTimeInterval(-1800)
                span = "last 10 min"
            }
        case .seconds(let seconds):
            minutes = min(max(1, (seconds + 59) / 60), 24 * 60)
            since = Date().addingTimeInterval(-Double(seconds))
            span = "last \(minutes) min"
        case .all:
            minutes = 24 * 60
            since = Date().addingTimeInterval(-86_400)
            span = "last 24 h"
        }
        let args = ["simctl", "spawn", device.id]
            + DeviceCrashes.iosLogArguments(executable: executable, bundleID: bundleID, level: level, minutes: minutes)
        let result = await run(xcrun, args, timeout: 120)
        let crashes = iosCrashes(udid: device.id, bundleID: bundleID, since: since)

        var parts: [String] = []
        if crashes.isEmpty {
            parts.append("No crash \(launch != nil && window == .launch ? "since the launch" : "in that time").")
        } else {
            parts.append(crashes.map(\.report).joined(separator: "\n\n"))
        }
        let scope = bundleID.map { "\($0)'s log" } ?? "the device's log"
        if result.ok {
            let body = Self.tail(result.text, lines: lines)
            parts.append("\(scope) (\(span)\(level.map { ", \($0) and up" } ?? ""), at most \(lines) lines):\n" + (body.isEmpty ? "(nothing logged)" : body))
        } else {
            parts.append("\(scope) couldn't be read: \(result.problem)")
        }
        return .success(parts.joined(separator: "\n\n"))
    }

    /// Crash reports macOS wrote for this simulator's apps since `since`, oldest first.
    func iosCrashes(udid: String, bundleID: String?, since: Date) -> [DeviceCrash] {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: crashReports, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return [] }
        var found: [(at: Date, crash: DeviceCrash)] = []
        for file in files where file.pathExtension == "ips" {
            guard let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
                  modified >= since,
                  let text = try? String(contentsOf: file, encoding: .utf8),
                  let crash = DeviceCrashes.ips(text, file: file.path, udid: udid) else { continue }
            if let bundleID, crash.app != bundleID { continue }
            found.append((modified, crash))
        }
        return found.sorted { $0.at < $1.at }.map { $0.crash }
    }
}
