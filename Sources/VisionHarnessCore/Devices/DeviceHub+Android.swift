import Foundation

// MARK: - Android: adb and the emulator

extension DeviceHub {
    func androidDevices() async -> [DeviceInfo] {
        let tools = toolbox()
        var devices: [DeviceInfo] = []
        var runningAVDs = Set<String>()
        if let adb = tools.adb {
            let result = await run(adb, ["devices", "-l"], timeout: 30)
            for var device in DeviceParsers.adbDevices(result.text) {
                if device.kind == .emulator, device.isRunning {
                    // The emulator's own property first: `emu avd name` says nothing when its console needs a token
                    // (and on recent emulators), and a running AVD would then look stopped.
                    let property = await run(adb, ["-s", device.id, "shell", "getprop", "ro.boot.qemu.avd_name"], timeout: 5)
                    var name = property.ok ? Self.avdProperty(property.text) : nil
                    if name == nil {
                        let named = await run(adb, ["-s", device.id, "emu", "avd", "name"], timeout: 5)
                        name = DeviceParsers.avdName(emuOutput: named.text)
                    }
                    if let avd = name {
                        device.avd = avd
                        device.name = avd.replacingOccurrences(of: "_", with: " ")
                        runningAVDs.insert(avd)
                    }
                }
                if device.isRunning {
                    // One shell for both: the Android version, and its API level.
                    let props = await run(adb, ["-s", device.id, "shell",
                                                "getprop ro.build.version.release; getprop ro.build.version.sdk"], timeout: 5)
                    let lines = props.text.components(separatedBy: .newlines)
                        .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                    if props.ok, let release = lines.first, release.count < 12 { device.os = "Android \(release)" }
                    if props.ok, lines.count > 1 { device.api = Int(lines[1]) }
                }
                devices.append(device)
            }
        }
        if let emulator = tools.emulator {
            let result = await run(emulator, ["-list-avds"], timeout: 30)
            for avd in DeviceParsers.avdNames(result.text) where !runningAVDs.contains(avd) {
                devices.append(DeviceInfo(id: "avd:\(avd)", name: avd.replacingOccurrences(of: "_", with: " "),
                                          platform: .android, kind: .emulator, state: "stopped", avd: avd))
            }
        }
        return devices
    }

    /// An AVD name as `getprop ro.boot.qemu.avd_name` prints it, or nil when it printed none.
    static func avdProperty(_ text: String) -> String? {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty, value.count < 200,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "." || $0 == "-") }) else { return nil }
        return value
    }

    /// The console port for a new emulator: even, from 5554 to 5584, with it and the next one not used by a running
    /// emulator. Its serial is then emulator-PORT.
    static func freeEmulatorPort(running serials: [String]) -> Int? {
        var used = Set<Int>()
        for serial in serials where serial.hasPrefix("emulator-") {
            if let port = Int(serial.dropFirst("emulator-".count)) {
                used.insert(port)
                used.insert(port + 1)
            }
        }
        return stride(from: 5554, through: 5584, by: 2).first { !used.contains($0) && !used.contains($0 + 1) }
    }

    /// What in an emulator's output means it won't come up. Some errors it prints are only warnings, so an ERROR
    /// line counts once it has had a while to show up in adb.
    static func emulatorFailure(_ log: String, after seconds: TimeInterval) -> Bool {
        let fatal = ["PANIC", "FATAL", "Unknown AVD name", "Running multiple emulators"]
        if fatal.contains(where: { log.contains($0) }) { return true }
        return seconds > 20 && log.contains("ERROR")
    }

    /// A package name as Android writes them (com.example.app). Checked because adb runs its arguments through the
    /// device's shell.
    static func isPackageName(_ name: String) -> Bool {
        !name.isEmpty && name.count < 256 && name.contains(".") && !name.hasPrefix(".") && !name.hasSuffix(".")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_") }
    }

    /// An activity as `am start -n` takes it: ".MainActivity", "com.example.app.MainActivity" or a whole component
    /// ("com.example.app/.MainActivity"). Nothing the device's shell would read.
    static func isActivityName(_ name: String) -> Bool {
        !name.isEmpty && name.count < 300
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "/") }
    }

    func startEmulator(_ device: DeviceInfo, headless: Bool) async -> Result<String, DeviceError> {
        let tools = toolbox()
        guard let emulator = tools.emulator, let adb = tools.adb, let avd = device.avd else {
            return .failure(DeviceError("starting an emulator needs the Android SDK's emulator and adb. " + tools.summary))
        }
        // An emulator needs room for its data and snapshots.
        let home = URL(fileURLWithPath: NSHomeDirectory())
        if let free = (try? home.resourceValues(forKeys: [.volumeAvailableCapacityKey]))?.volumeAvailableCapacity,
           free < 5_000_000_000 {
            return .failure(DeviceError("there is only \(free / 1_000_000_000) GB free on this Mac's disk: an emulator needs at least 5 GB. Free some space first."))
        }
        let running = DeviceParsers.adbDevices(await run(adb, ["devices"], timeout: 15).text).map(\.id)
        guard let port = Self.freeEmulatorPort(running: running) else {
            return .failure(DeviceError("sixteen emulators are running already: stop one first (device_stop)"))
        }
        // A fixed console port gives a known serial, whatever other emulators start meanwhile.
        let serial = "emulator-\(port)"
        let log = scratchFile("emulator-\(avd)", ext: "log")
        var arguments = ["-avd", avd, "-port", String(port), "-no-snapshot-save"]
        if headless { arguments += ["-no-window", "-no-audio", "-no-boot-anim"] }
        if let problem = launcher(emulator, arguments, log) {
            return .failure(DeviceError("the emulator didn't start: \(problem)"))
        }
        listedAt = nil
        started.insert(serial)
        // It shows up in adb within seconds, and finishes booting within a minute or two.
        let began = Date()
        let deadline = began.addingTimeInterval(240)
        var seen = false
        while Date() < deadline {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !seen, let text = try? String(contentsOf: log, encoding: .utf8),
               Self.emulatorFailure(text, after: Date().timeIntervalSince(began)) {
                started.remove(serial)
                return .failure(DeviceError("the emulator stopped while starting:\n" + Self.tail(text, lines: 8)
                                            + "\n(Its whole output: \(log.path))"))
            }
            let booted = await run(adb, ["-s", serial, "shell", "getprop", "sys.boot_completed"], timeout: 10)
            if booted.ok { seen = true }
            if booted.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1" {
                // Awake, unlocked and kept awake, so screenshots and taps meet the app, not a dark lock screen.
                _ = await run(adb, ["-s", serial, "shell", "input", "keyevent", "224"], timeout: 10)
                _ = await run(adb, ["-s", serial, "shell", "wm", "dismiss-keyguard"], timeout: 10)
                _ = await run(adb, ["-s", serial, "shell", "svc", "power", "stayon", "true"], timeout: 10)
                forget(serial)
                current = serial
                let seconds = Int(Date().timeIntervalSince(began))
                return .success("Started the emulator \(device.name) (device \(serial)) in \(seconds) s\(headless ? " without a window (the Device pane shows its screen)" : ""). It is the device in use now. Next: device_install the APK, then device_launch.")
            }
        }
        if seen {
            current = serial
            return .success("\(device.name) (\(serial)) is still booting after four minutes. It carries on: call device_list in a while to see when it is ready (its state becomes device).")
        }
        started.remove(serial)
        return .failure(DeviceError("\(device.name) didn't show up in adb in four minutes (its output: \(log.path))"))
    }

    func installOnAndroid(_ device: DeviceInfo, path: String, uninstallFirst: Bool) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        let name = URL(fileURLWithPath: path).lastPathComponent
        var appID = await apkPackage(path)
        var removed = ""
        if uninstallFirst, let appID {
            let gone = await run(adb, ["-s", device.id, "uninstall", appID], timeout: 120)
            if gone.ok, gone.text.contains("Success") { removed = " (the old copy and its data were removed first)" }
        }
        var result = await run(adb, ["-s", device.id, "install", "-r", "-t", path], timeout: 600)
        var said = result.text + "\n" + result.error
        if !(result.ok && said.contains("Success")), uninstallFirst, removed.isEmpty,
           let line = Self.failureLine(said), line.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE"),
           let installed = Self.packageNamed(in: line) {
            // Signed with another key: the old copy has to go (and its data with it), which uninstall_first allows.
            _ = await run(adb, ["-s", device.id, "uninstall", installed], timeout: 120)
            removed = " (the old copy, signed with another key, and its data were removed first)"
            if appID == nil { appID = installed }
            result = await run(adb, ["-s", device.id, "install", "-r", "-t", path], timeout: 600)
            said = result.text + "\n" + result.error
        }
        guard result.ok, said.contains("Success") else {
            let line = Self.failureLine(said) ?? result.problem
            var why = line
            if line.contains("INSTALL_FAILED_UPDATE_INCOMPATIBLE") {
                why += " — the app on the device was signed with another key (another machine's build, or a release build). Install with uninstall_first: true, which deletes the app's data on the device — ask the user first if it may matter"
            } else if line.contains("INSTALL_FAILED_NO_MATCHING_ABIS") {
                why += " — the APK's native code is for another processor than the device's (an emulator on Apple silicon is arm64-v8a)"
            } else if line.contains("INSTALL_FAILED_OLDER_SDK") {
                why += " — the app needs a newer Android than the device has\(device.api.map { " (API \($0))" } ?? ""): lower minSdk, or use a newer emulator"
            } else if line.contains("INSTALL_FAILED_INSUFFICIENT_STORAGE") {
                why += " — the device is out of space"
            } else if line.contains("INSTALL_FAILED_TEST_ONLY") {
                why += " — a test-only APK"
            }
            return .failure(DeviceError("couldn't install \(name) on \(device.name): \(why)"))
        }
        let id = appID.map { "app id \($0)" } ?? "app id: the applicationId in build.gradle"
        return .success("Installed \(name) on \(device.name) (\(id))\(removed). Start it with device_launch {\"app_id\": \"\(appID ?? "<applicationId>")\"}.")
    }

    /// The line of adb's answer that says why an install failed.
    static func failureLine(_ text: String) -> String? {
        text.components(separatedBy: .newlines)
            .first { $0.contains("Failure") || $0.contains("INSTALL_") }?
            .trimmingCharacters(in: .whitespaces)
    }

    /// The package an install failure names ("Package com.example.app signatures do not match…").
    static func packageNamed(in line: String) -> String? {
        let words = line.split(whereSeparator: { $0 == " " || $0 == ":" || $0 == "[" || $0 == "]" }).map(String.init)
        for (index, word) in words.enumerated() where word.lowercased() == "package" && index + 1 < words.count {
            let candidate = words[index + 1].trimmingCharacters(in: CharacterSet(charactersIn: ";,."))
            if isPackageName(candidate) { return candidate }
        }
        return nil
    }

    /// The package an APK installs as, read by the SDK's aapt2 (or aapt) when it is there.
    func apkPackage(_ path: String) async -> String? {
        guard let sdk = toolbox().androidSDK else { return nil }
        let buildTools = URL(fileURLWithPath: sdk).appendingPathComponent("build-tools", isDirectory: true)
        guard let versions = try? FileManager.default.contentsOfDirectory(atPath: buildTools.path) else { return nil }
        let newestFirst = versions.sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for version in newestFirst {
            let folder = buildTools.appendingPathComponent(version, isDirectory: true)
            let aapt2 = folder.appendingPathComponent("aapt2").path
            if FileManager.default.isExecutableFile(atPath: aapt2) {
                let result = await run(aapt2, ["dump", "packagename", path], timeout: 30)
                let name = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                return result.ok && Self.isPackageName(name) ? name : nil
            }
            let aapt = folder.appendingPathComponent("aapt").path
            if FileManager.default.isExecutableFile(atPath: aapt) {
                let result = await run(aapt, ["dump", "badging", path], timeout: 30)
                return result.ok ? DeviceParsers.badgingPackage(result.text) : nil
            }
        }
        return nil
    }

    func launchOnAndroid(_ device: DeviceInfo, package: String, activity: String?, restart: Bool) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        guard Self.isPackageName(package) else {
            return .failure(DeviceError("\"\(package)\" isn't a package name (com.example.app)"))
        }
        let epoch = await run(adb, ["-s", device.id, "shell", "date", "+%s"], timeout: 10)
        let deviceEpoch = Int(epoch.text.trimmingCharacters(in: .whitespacesAndNewlines)).map(String.init)
        var component: String?
        if let activity = activity?.trimmingCharacters(in: .whitespaces), !activity.isEmpty {
            guard Self.isActivityName(activity) else {
                return .failure(DeviceError("\"\(activity)\" isn't an activity name (.MainActivity, or com.example.app.MainActivity)"))
            }
            component = activity.contains("/") ? activity : "\(package)/\(activity)"
        } else {
            let resolved = await run(adb, ["-s", device.id, "shell", "cmd", "package", "resolve-activity", "--brief",
                                           "-c", "android.intent.category.LAUNCHER", package], timeout: 20)
            component = DeviceParsers.resolvedActivity(resolved.text)
        }
        var report = DeviceParsers.StartReport(ok: true, launchState: nil, totalMs: nil, error: nil, warning: nil)
        if let component {
            var arguments = ["-s", device.id, "shell", "am", "start", "-W"]
            if restart { arguments.append("-S") }
            arguments += ["-n", component]
            let start = await run(adb, arguments, timeout: 60)
            report = DeviceParsers.amStart(start.text + "\n" + start.error)
        } else {
            if restart { _ = await run(adb, ["-s", device.id, "shell", "am", "force-stop", package], timeout: 30) }
            let monkey = await run(adb, ["-s", device.id, "shell", "monkey", "-p", package,
                                         "-c", "android.intent.category.LAUNCHER", "1"], timeout: 30)
            if !monkey.ok || monkey.text.contains("No activities found") || monkey.text.contains("aborted") {
                return .failure(DeviceError("\(package) has no launcher activity on \(device.name) — is it installed? (device_install the APK; app_id is the applicationId)"))
            }
        }
        guard report.ok else {
            return .failure(DeviceError("couldn't launch \(package) on \(device.name): \(report.error ?? "it didn't say why")"))
        }
        launches[device.id] = LaunchRecord(app: package, at: Date(), deviceEpoch: deviceEpoch)
        // A crash on start shows within a moment or two.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        let crashes = await androidCrashes(device, package: package)
        let what = component ?? package
        if !crashes.isEmpty {
            return .success("Launched \(what) on \(device.name), and it crashed:\n"
                            + crashes.map(\.report).joined(separator: "\n\n")
                            + "\n\nFix this first: it doesn't work, whatever the build said.")
        }
        let pid = await run(adb, ["-s", device.id, "shell", "pidof", package], timeout: 10)
            .text.trimmingCharacters(in: .whitespacesAndNewlines)
        var text = "Launched \(what) on \(device.name)"
        if let total = report.totalMs { text += " in \(total) ms" }
        if let warning = report.warning { text += " (\(warning))" }
        text += pid.isEmpty
            ? ", but a moment later it isn't running (it closed itself, or died without a crash report) — read device_logs to see why."
            : "; it is running (pid \(pid.split(separator: " ").first.map(String.init) ?? pid)). Look with device_screenshot or device_ui, and read device_logs after you act."
        return .success(text)
    }

    // MARK: Screen

    func androidUI(_ device: DeviceInfo) async -> Result<DeviceUIRead, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        let file = "/data/local/tmp/vision-ui.xml"
        var problem = ""
        for attempt in 0..<2 {
            // An old dump left behind must not pass for this one.
            _ = await run(adb, ["-s", device.id, "shell", "rm", "-f", file], timeout: 15)
            let dump = await run(adb, ["-s", device.id, "shell", "uiautomator", "dump", file], timeout: 45)
            let said = dump.text + dump.error
            // "UI hierchary dumped to: …" (Android's spelling) is the only sign it worked.
            if dump.ok, said.contains("dumped to"), !said.contains("ERROR") {
                let read = await run(adb, ["-s", device.id, "exec-out", "cat", file], timeout: 20)
                if let snapshot = DeviceParsers.uiautomator(read.text) { return .success((snapshot, 1, "uiautomator")) }
                problem = "the dump couldn't be read"
            } else {
                problem = said.contains("idle state") ? "the screen never settled (an animation keeps running)" : dump.problem
            }
            if attempt == 0 { try? await Task.sleep(nanoseconds: 1_000_000_000) }
        }
        return .failure(DeviceError("couldn't read the elements on \(device.name)'s screen: \(problem). Use device_screenshot."))
    }

    func androidTap(_ device: DeviceInfo, x: Double, y: Double, holdSeconds: Double) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        let xs = Self.coordinate(x), ys = Self.coordinate(y)
        let arguments = holdSeconds > 0.3
            ? ["-s", device.id, "shell", "input", "swipe", xs, ys, xs, ys, String(Int(min(holdSeconds, 10) * 1000))]
            : ["-s", device.id, "shell", "input", "tap", xs, ys]
        let result = await run(adb, arguments, timeout: 30)
        guard result.ok else { return .failure(DeviceError("couldn't tap on \(device.name): \(result.problem)")) }
        return .success("")
    }

    func androidSwipe(_ device: DeviceInfo, from: (Double, Double), to: (Double, Double), seconds: Double) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        let result = await run(adb, ["-s", device.id, "shell", "input", "swipe",
                                     Self.coordinate(from.0), Self.coordinate(from.1),
                                     Self.coordinate(to.0), Self.coordinate(to.1),
                                     String(Int(seconds * 1000))], timeout: 30)
        guard result.ok else { return .failure(DeviceError("couldn't swipe on \(device.name): \(result.problem)")) }
        return .success("")
    }

    /// The command that empties the focused field: select all and delete (key combinations need Android 13), before
    /// that from the end, one character at a time.
    static func androidClearCommand(api: Int?) -> String {
        if let api, api >= 33 {
            return "input keycombination KEYCODE_CTRL_LEFT KEYCODE_A && input keyevent KEYCODE_DEL"
        }
        return "input keyevent KEYCODE_MOVE_END && input keyevent " + Array(repeating: "KEYCODE_DEL", count: 120).joined(separator: " ")
    }

    func androidType(_ device: DeviceInfo, text: String, clear: Bool) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        if clear {
            let result = await run(adb, ["-s", device.id, "shell", Self.androidClearCommand(api: device.api)], timeout: 30)
            guard result.ok, !result.text.contains("Exception") else {
                return .failure(DeviceError("clearing the field on \(device.name) failed: \(result.problem)"))
            }
        }
        if text.isEmpty { return .success("Cleared the focused field on \(device.name).") }
        let plan = DeviceInput.androidTyping(text)
        for command in plan.commands {
            let result = await run(adb, ["-s", device.id, "shell", command], timeout: 30)
            guard result.ok, !result.text.contains("Exception") else {
                return .failure(DeviceError("typing stopped on \(device.name): \(result.problem)"))
            }
        }
        let shown = DeviceUINode.clip(plan.typed)
        var said = "\(clear ? "Cleared the field and typed" : "Typed") \"\(shown)\" on \(device.name)."
        if let replaced = plan.replaced { said += " Typed as plain ASCII: \(replaced)." }
        if let dropped = plan.dropped { said += " Left out (no way to type them): \(dropped)." }
        return .success(said + " Look again to check it went into the right field.")
    }

    func androidKey(_ device: DeviceInfo, key: String, longPress: Bool) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        guard let command = DeviceInput.androidKeyCommand(key, longPress: longPress) else {
            return .failure(DeviceError("\"\(key)\" isn't a key. Android keys: \(DeviceInput.androidKnownKeys), a letter or digit, KEYCODE_… or a number; combinations with +"))
        }
        if command.hasPrefix("input keycombination"), let api = device.api, api < DeviceInput.keyCombinationAPI {
            return .failure(DeviceError("key combinations need Android 12 (API 31) or later; \(device.name) has API \(api). Press the keys one at a time, or use device_type."))
        }
        let result = await run(adb, ["-s", device.id, "shell", command], timeout: 30)
        guard result.ok, !result.text.contains("Exception") else {
            return .failure(DeviceError("couldn't press \(key) on \(device.name): \(result.problem)"))
        }
        return .success("Pressed \(key) on \(device.name). Look again to see what it did.")
    }

    // MARK: Logs and crashes

    func androidLogs(_ device: DeviceInfo, package: String?, level: String?, lines: Int, window: LogWindow) async -> Result<String, DeviceError> {
        guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
        if let package, !Self.isPackageName(package) {
            return .failure(DeviceError("\"\(package)\" isn't a package name (com.example.app)"))
        }
        let launch = lastLaunch(on: device.id, of: package)
        var arguments = ["-s", device.id, "logcat", "-d", "-v", "threadtime"]
        let span: String
        switch window {
        case .launch:
            if let epoch = launch?.deviceEpoch {
                arguments += ["-T", "\(epoch).000"]
                span = "since \(launch?.app ?? "the app") was launched"
            } else {
                arguments += ["-t", String(lines)]
                span = "latest"
            }
        case .seconds(let seconds):
            let now = await run(adb, ["-s", device.id, "shell", "date", "+%s"], timeout: 10)
            if let epoch = Int(now.text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                arguments += ["-T", "\(epoch - seconds).000"]
                span = "last \(seconds) s"
            } else {
                arguments += ["-t", String(lines)]
                span = "latest"
            }
        case .all:
            span = "whole buffer"
        }
        var scope = "the device's log"
        if let package {
            let pids = await run(adb, ["-s", device.id, "shell", "pidof", package], timeout: 10)
                .text.split(whereSeparator: \.isWhitespace).compactMap { Int($0) }
            if let pid = pids.first {
                arguments.append("--pid=\(pid)")
                scope = "\(package)'s log (pid \(pid))"
            } else {
                scope = "the device's log (\(package) isn't running)"
            }
        }
        arguments.append("*:\(DeviceCrashes.logcatPriority(level))")
        let result = await run(adb, arguments, timeout: 60)
        let crashes = await androidCrashes(device, package: package)
        var parts: [String] = []
        if crashes.isEmpty {
            parts.append(launch != nil ? "No crash since \(launch?.app ?? "the app") was launched." : "No crash in the crash log.")
        } else {
            parts.append(crashes.map(\.report).joined(separator: "\n\n"))
        }
        if result.ok {
            let body = Self.tail(result.text, lines: lines)
            parts.append("\(scope) (\(span)\(level.map { ", \($0) and up" } ?? ""), at most \(lines) lines):\n" + (body.isEmpty ? "(nothing logged)" : body))
        } else {
            parts.append("\(scope) couldn't be read: \(result.problem)")
        }
        return .success(parts.joined(separator: "\n\n"))
    }

    /// Crashes in logcat's crash buffer, and apps not responding, since the last launch when there was one.
    func androidCrashes(_ device: DeviceInfo, package: String?) async -> [DeviceCrash] {
        guard let adb = toolbox().adb else { return [] }
        let launch = lastLaunch(on: device.id, of: package)
        let window: [String] = launch?.deviceEpoch.map { ["-T", "\($0).000"] } ?? ["-t", "400"]
        let crashBuffer = await run(adb, ["-s", device.id, "logcat", "-d", "-v", "threadtime", "-b", "crash"] + window, timeout: 30)
        var crashes = DeviceCrashes.logcat(crashBuffer.text, package: package)
        // Apps not responding are in the system's log (ActivityManager), only looked at since a launch.
        if let epoch = launch?.deviceEpoch {
            let anr = await run(adb, ["-s", device.id, "logcat", "-d", "-v", "threadtime", "-T", "\(epoch).000",
                                      "-s", "ActivityManager:E"], timeout: 30)
            crashes += DeviceCrashes.logcat(anr.text, package: package)
        }
        return crashes
    }
}
