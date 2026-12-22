import Foundation
import CoreGraphics

// MARK: - The devices, for the tools and the Device pane
//
// One hub for the app: it finds the programs once, knows which device was used last (the one a tool means when it
// names none), and keeps each device's last screenshot size and UI read, so the agent's coordinates (the picture's
// pixels) and refs ([ref=N] from device_ui) map back to the device. iOS goes through `xcrun simctl`, and idb or AXe
// when installed; Android through adb and the emulator.
//
// The tools resolve the device a call means first (`resolve`), check what the user allows for it, then act on that
// device. The Device pane uses the same actions on the device it shows, without changing which device the agent uses.

/// A screenshot ready for the model: the picture (shrunk by a whole number), and how it maps to the device.
public struct DeviceShot: Sendable {
    public var device: DeviceInfo
    public var png: Data
    public var geometry: DeviceScreenGeometry
    /// The whole picture, when `png` was shrunk.
    public var original: Data? = nil
}

/// Where a tap goes.
public enum DeviceTarget: Sendable, Equatable {
    /// An element from the last device_ui.
    case ref(Int)
    /// A position in the last screenshot's pixels.
    case picture(x: Double, y: Double)
    /// A position in the device's own pixels (the Device pane).
    case devicePixel(x: Double, y: Double)
}

/// One read of a screen's elements: the snapshot, the device pixels per unit of it (1 for Android and the Simulator
/// window, pixels per point for idb's and AXe's points), and what read it.
typealias DeviceUIRead = (snapshot: DeviceUISnapshot, pixelsPerUnit: Double, source: String)

public actor DeviceHub {
    let runner: DeviceCommandRunner
    let launcher: DeviceLauncher
    let recorder: DeviceRecorder
    let crashReports: URL
    let scratch: URL
    var box: DeviceToolbox?
    /// The device the last action used: the one a tool means when it names none.
    var current: String?
    /// The last list, by id, in its order, and when it was made.
    var known: [String: DeviceInfo] = [:]
    var lastList: [DeviceInfo] = []
    var listedAt: Date?
    /// Each device's last screenshot geometry.
    var geometry: [String: DeviceScreenGeometry] = [:]

    /// A device's last UI read. Its refs keep their meaning until the next device_ui; after an action it is stale, and
    /// a tap by ref finds the element again where it is now.
    struct StoredUI: Sendable {
        var snapshot: DeviceUISnapshot
        var pixelsPerUnit: Double
        var stale = false
    }
    var snapshots: [String: StoredUI] = [:]
    /// An iOS simulator's screen's long edge in points, once known (from the UI tree's root).
    var pointWidths: [String: Double] = [:]
    /// The last app launched on a device and when — crashes since then are the ones that matter. `deviceEpoch` is the
    /// device's own clock then (Android's logcat reads from it).
    struct LaunchRecord: Sendable, Equatable {
        var app: String
        var at: Date
        var deviceEpoch: String?
    }
    var launches: [String: LaunchRecord] = [:]

    /// The last launch on a device, when it was of `app` (any app when nil).
    func lastLaunch(on id: String, of app: String?) -> LaunchRecord? {
        guard let record = launches[id] else { return nil }
        if let app, record.app != app { return nil }
        return record
    }
    /// Simulators and emulators Vision started (stopping one the user started asks first).
    var started: Set<String> = []
    /// Whether the Simulator window path has been used in this app run (the tools say once that the mouse moves).
    var usedWindowPath = false

    public init(runner: @escaping DeviceCommandRunner = DeviceProcess.run,
                launcher: @escaping DeviceLauncher = DeviceProcess.launch,
                recorder: @escaping DeviceRecorder = DeviceProcess.record,
                toolbox: DeviceToolbox? = nil,
                crashReports: URL = FileManager.default.homeDirectoryForCurrentUser
                    .appendingPathComponent("Library/Logs/DiagnosticReports", isDirectory: true),
                scratch: URL = FileManager.default.temporaryDirectory.appendingPathComponent("vision-devices", isDirectory: true)) {
        self.runner = runner
        self.launcher = launcher
        self.recorder = recorder
        self.box = toolbox
        self.crashReports = crashReports
        self.scratch = scratch
    }

    /// The programs, found on first use.
    public func toolbox() -> DeviceToolbox {
        if let box { return box }
        let found = DeviceToolbox.find()
        box = found
        return found
    }

    /// Look for the programs again (after installing one).
    public func refreshToolbox() -> DeviceToolbox {
        box = nil
        return toolbox()
    }

    func run(_ program: String, _ arguments: [String], timeout: TimeInterval = 30, input: Data? = nil) async -> DeviceCommandResult {
        await runner(program, arguments, timeout, input)
    }

    // MARK: Which devices

    /// Every simulator, emulator and phone: running ones first.
    public func list() async -> [DeviceInfo] {
        let ios = await iosDevices()
        let android = await androidDevices()
        let all = ios + android
        let sorted = all.filter(\.isRunning) + all.filter { !$0.isRunning }
        known = Dictionary(sorted.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        lastList = sorted
        listedAt = Date()
        return sorted
    }

    /// The list from a moment ago, or a fresh one: every tool call resolves its device, and listing runs several
    /// programs.
    func recentDevices() async -> [DeviceInfo] {
        if let listedAt, Date().timeIntervalSince(listedAt) < 4, !lastList.isEmpty { return lastList }
        return await list()
    }

    /// The device the agent used last, if any (the Device pane follows it).
    public func activeDeviceID() -> String? { current }

    /// A device by its id, from a recent list (the Device pane's picker).
    public func device(id: String) async -> DeviceInfo? {
        if let found = known[id], let listedAt, Date().timeIntervalSince(listedAt) < 4 { return found }
        return await list().first { $0.id == id }
    }

    /// Whether Vision started this simulator or emulator in this app run.
    public func wasStarted(_ id: String) -> Bool { started.contains(id) }

    /// The device a call means: the one it names (id, name or AVD), else the one used last if it still runs, else the
    /// only one running. It becomes the device in use.
    public func resolve(_ requested: String?) async -> Result<DeviceInfo, DeviceError> {
        let devices = await recentDevices()
        let wanted = requested?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !wanted.isEmpty {
            guard let device = Self.match(wanted, in: devices) else {
                return .failure(DeviceError("there is no device \"\(wanted)\". Devices: " + Self.names(devices)))
            }
            guard device.isRunning else {
                if device.platform == .android, device.kind == .phone {
                    return .failure(DeviceError("\(device.name) is \(device.stateHelp ?? device.state) — ask the user to fix that on the phone"))
                }
                return .failure(DeviceError("\(device.name) isn't running — start it with device_start {\"name\": \"\(device.avd ?? device.name)\"}"))
            }
            current = device.id
            return .success(device)
        }
        let running = devices.filter(\.isRunning)
        if let current, let device = running.first(where: { $0.id == current }) { return .success(device) }
        if running.count == 1 {
            current = running[0].id
            return .success(running[0])
        }
        if running.isEmpty {
            return .failure(DeviceError("no device is running. Start one with device_start (device_list shows what there is)."))
        }
        return .failure(DeviceError("several devices are running — say which with device: " + running.map { "\($0.id) (\($0.name))" }.joined(separator: ", ")))
    }

    /// A device by id ("avd:NAME" too), exact name (any case), or a name that contains it.
    static func match(_ wanted: String, in devices: [DeviceInfo]) -> DeviceInfo? {
        let lowered = wanted.lowercased()
        let avd = lowered.hasPrefix("avd:") ? String(lowered.dropFirst(4)) : nil
        let candidates: [(DeviceInfo) -> Bool] = [
            { $0.id == wanted },
            { $0.id.lowercased() == lowered },
            { avd != nil && $0.avd?.lowercased() == avd },
            { $0.avd?.lowercased() == lowered },
            { $0.name.lowercased() == lowered },
            { $0.name.lowercased().contains(lowered) || ($0.avd?.lowercased().contains(lowered) ?? false) },
        ]
        for test in candidates {
            // Running ones first, so "iPhone 16" finds the one that is on.
            if let found = devices.first(where: { test($0) && $0.isRunning }) ?? devices.first(where: test) { return found }
        }
        return nil
    }

    static func names(_ devices: [DeviceInfo]) -> String {
        devices.isEmpty ? "none (install Xcode for the iOS Simulator, or Android Studio for emulators)"
            : devices.prefix(12).map { "\($0.name) (\($0.id))" }.joined(separator: ", ") + (devices.count > 12 ? ", …" : "")
    }

    // MARK: Starting and stopping

    /// Start a simulator or an emulator (by name, AVD or id; else an iPhone simulator, else the first emulator) and
    /// wait until it has booted. `headless` nil: without a window when nothing needs one (an iOS simulator needs its
    /// window for taps when there is no idb or AXe).
    public func start(name: String?, headless: Bool?) async -> Result<String, DeviceError> {
        let devices = await list()
        let wanted = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let tools = toolbox()
        let device: DeviceInfo
        if !wanted.isEmpty {
            guard let found = Self.match(wanted, in: devices) else {
                return .failure(DeviceError("there is no simulator or emulator named \"\(wanted)\". Devices: " + Self.names(devices)))
            }
            device = found
        } else {
            let iphones = devices.filter { $0.platform == .ios && $0.name.hasPrefix("iPhone") }
            let avds = devices.filter { $0.platform == .android && $0.kind == .emulator }
            guard let pick = (tools.xcrun != nil ? iphones.first : nil) ?? avds.first ?? devices.first(where: { $0.kind != .phone }) else {
                return .failure(DeviceError("there is no simulator or emulator to start. " + tools.summary))
            }
            device = pick
        }
        if device.isRunning {
            current = device.id
            return .success("\(device.name) is already running (device \(device.id)). It is the device in use now.")
        }
        switch device.platform {
        case .ios:
            let windowless = headless ?? (tools.idb != nil || tools.axe != nil)
            return await startSimulator(device, headless: windowless)
        case .android:
            guard device.kind == .emulator else {
                return .failure(DeviceError("\(device.name) is a phone: it can't be started from here (\(device.stateHelp ?? device.state))"))
            }
            return await startEmulator(device, headless: headless ?? true)
        }
    }

    public func stop(_ device: DeviceInfo) async -> Result<String, DeviceError> {
        switch device.platform {
        case .ios:
            guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there")) }
            let result = await run(xcrun, ["simctl", "shutdown", device.id], timeout: 60)
            // 149: it was already shut down. 148 "Invalid device": the list is out of date.
            if result.status == 148 { listedAt = nil }
            guard result.ok || result.status == 149 || result.problem.contains("current state: Shutdown") else {
                return .failure(DeviceError("couldn't shut down \(device.name): \(result.problem)"))
            }
            forget(device.id)
            started.remove(device.id)
            return .success("Shut down \(device.name).")
        case .android:
            guard device.kind == .emulator else {
                return .failure(DeviceError("\(device.name) is a phone: it can't be turned off from here"))
            }
            guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
            let result = await run(adb, ["-s", device.id, "emu", "kill"], timeout: 30)
            guard result.ok else { return .failure(DeviceError("couldn't stop \(device.name): \(result.problem)")) }
            forget(device.id)
            started.remove(device.id)
            return .success("Stopped the emulator \(device.name).")
        }
    }

    func forget(_ id: String) {
        listedAt = nil
        geometry[id] = nil
        snapshots[id] = nil
        launches[id] = nil
        if current == id { current = nil }
    }

    /// The screen changed (a tap, typing, a launch): the last UI read's refs still name its elements, but where they
    /// are has to be looked up again.
    func touched(_ id: String) {
        snapshots[id]?.stale = true
    }

    // MARK: Apps

    /// Install a build: an .app or .ipa on a simulator, an .apk on Android. `path` may also be the folder the build
    /// wrote it to (the newest one inside is used).
    public func install(_ device: DeviceInfo, path: String, uninstallFirst: Bool = false) async -> Result<String, DeviceError> {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isFolder) else {
            return .failure(DeviceError("\(path) isn't there — build the app first, and give its path"))
        }
        var file = path
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if isFolder.boolValue, ext != "app" {
            let wanted = device.platform == .ios ? "app" : "apk"
            guard let found = Self.newestBuild(in: URL(fileURLWithPath: path, isDirectory: true), ext: wanted) else {
                return .failure(DeviceError("there is no .\(wanted) in \(path) — build it first, or give the file's path"))
            }
            file = found.path
        }
        let kind = URL(fileURLWithPath: file).pathExtension.lowercased()
        let result: Result<String, DeviceError>
        switch device.platform {
        case .ios:
            guard kind == "app" || kind == "ipa" else {
                return .failure(DeviceError("the iOS Simulator installs a .app (a simulator build, e.g. from `xcodebuild -sdk iphonesimulator` in DerivedData/…/Debug-iphonesimulator) or an .ipa"))
            }
            result = await installOnSimulator(device, path: file, ipa: kind == "ipa", uninstallFirst: uninstallFirst)
        case .android:
            if kind == "aab" {
                return .failure(DeviceError("an .aab can't be installed directly: build an APK (`./gradlew assembleDebug` → app/build/outputs/apk/debug/app-debug.apk)"))
            }
            guard kind == "apk" else { return .failure(DeviceError("Android installs an .apk")) }
            result = await installOnAndroid(device, path: file, uninstallFirst: uninstallFirst)
        }
        if case .success = result { touched(device.id) }
        return result
    }

    /// The newest file (or bundle) with this extension under `folder`, a few levels down: what a build just wrote.
    static func newestBuild(in folder: URL, ext: String) -> URL? {
        guard let walker = FileManager.default.enumerator(
            at: folder, includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]) else { return nil }
        var best: (url: URL, at: Date)?
        let base = folder.pathComponents.count
        for case let url as URL in walker {
            if url.pathComponents.count - base > 8 { walker.skipDescendants(); continue }
            guard url.pathExtension.lowercased() == ext else { continue }
            // An .app is a folder: it is the build, not a place to look further.
            if ext == "app" { walker.skipDescendants() }
            // A test runner's bundle isn't the app.
            if url.lastPathComponent.hasSuffix("Tests-Runner.app") || url.lastPathComponent.contains("-androidTest") { continue }
            let at = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if best == nil || at > best!.at { best = (url, at) }
        }
        return best?.url
    }

    /// A bundle id or package as the platforms write them (com.example.app). Checked because adb runs its arguments
    /// through the device's shell.
    static func isAppID(_ name: String) -> Bool {
        !name.isEmpty && name.count < 256 && name.contains(".") && !name.hasPrefix(".") && !name.hasSuffix(".")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
    }

    /// Start an app fresh (a running copy is stopped first; `restart` false brings it to the front instead), then say
    /// whether it crashed on the way up.
    public func launch(_ device: DeviceInfo, appID: String, activity: String? = nil, restart: Bool = true) async -> Result<String, DeviceError> {
        let app = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isAppID(app) else {
            return .failure(DeviceError("app_id is the bundle id (iOS, e.g. com.example.MyApp) or the package (Android, e.g. com.example.app)"))
        }
        touched(device.id)
        switch device.platform {
        case .ios: return await launchOnSimulator(device, bundleID: app, restart: restart)
        case .android: return await launchOnAndroid(device, package: app, activity: activity, restart: restart)
        }
    }

    public func stopApp(_ device: DeviceInfo, appID: String) async -> Result<String, DeviceError> {
        let app = appID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isAppID(app) else {
            return .failure(DeviceError("\"\(app)\" isn't a bundle id or package name (com.example.app)"))
        }
        switch device.platform {
        case .ios:
            guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there")) }
            let result = await run(xcrun, ["simctl", "terminate", device.id, app], timeout: 30)
            let said = result.problem.lowercased()
            guard result.ok || said.contains("found nothing to terminate") || said.contains("not currently running") else {
                return .failure(DeviceError("couldn't stop \(app): \(result.problem)"))
            }
        case .android:
            guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
            let result = await run(adb, ["-s", device.id, "shell", "am", "force-stop", app], timeout: 30)
            guard result.ok else { return .failure(DeviceError("couldn't stop \(app): \(result.problem)")) }
        }
        touched(device.id)
        return .success("Stopped \(app) on \(device.name).")
    }

    /// Open a web page or a deep link. On Android a localhost URL's port is forwarded to this Mac first (on the iOS
    /// Simulator localhost already is this Mac).
    public func openURL(_ device: DeviceInfo, url: String) async -> Result<String, DeviceError> {
        let link = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: link), let scheme = parsed.scheme, !scheme.isEmpty else {
            return .failure(DeviceError("url must be a full link with its scheme (https://…, myapp://…)"))
        }
        if Self.isHostAndPort(link, scheme: scheme) {
            return .failure(DeviceError("\(link) has no scheme: write http://\(link) (url must be a full link with its scheme)"))
        }
        var note = ""
        switch device.platform {
        case .ios:
            guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there")) }
            let result = await run(xcrun, ["simctl", "openurl", device.id, link], timeout: 30)
            guard result.ok else { return .failure(DeviceError("couldn't open \(link): \(result.problem)")) }
        case .android:
            guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
            if let port = Self.localPort(parsed) {
                let reverse = await run(adb, ["-s", device.id, "reverse", "tcp:\(port)", "tcp:\(port)"], timeout: 15)
                note = reverse.ok ? " (port \(port) on the device is forwarded to this Mac)"
                    : " (forwarding port \(port) to this Mac failed: \(reverse.problem))"
            }
            let command = "am start -W -a android.intent.action.VIEW -d " + DeviceInput.shellQuote(link)
            let result = await run(adb, ["-s", device.id, "shell", command], timeout: 30)
            let report = DeviceParsers.amStart(result.text)
            guard result.ok, report.ok else {
                return .failure(DeviceError("couldn't open \(link): \(report.error ?? result.problem)"))
            }
        }
        touched(device.id)
        return .success("Opened \(link) on \(device.name)\(note). Look with device_screenshot.")
    }

    /// "localhost:3000" or "example.com:8080/app": a host and a port that read as a scheme and a path. (A custom scheme
    /// can have dots — com.example.app://callback — but what follows it is no port.)
    static func isHostAndPort(_ text: String, scheme: String) -> Bool {
        let port = text.dropFirst(scheme.count + 1).prefix { $0 != "/" }
        return (scheme.lowercased() == "localhost" || scheme.contains("."))
            && !port.isEmpty && port.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// The port of a link to this machine (localhost, 127.0.0.1), or nil.
    static func localPort(_ url: URL) -> Int? {
        guard let host = url.host?.lowercased(), ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host) else { return nil }
        if let port = url.port { return port }
        switch url.scheme?.lowercased() {
        case "http": return 80
        case "https": return 443
        default: return nil
        }
    }

    // MARK: Looking

    /// The device's screen at full size, as a PNG.
    func capture(_ device: DeviceInfo) async -> Result<Data, DeviceError> {
        switch device.platform {
        case .ios:
            guard let xcrun = toolbox().xcrun else { return .failure(DeviceError("xcrun isn't there")) }
            let file = scratchFile("shot", ext: "png")
            defer { try? FileManager.default.removeItem(at: file) }
            var result = await run(xcrun, ["simctl", "io", device.id, "screenshot", "--type=png", file.path], timeout: 30)
            if result.status == 60 {
                // 60: the screen wasn't ready to be read (it is just booting or rotating); once more is usually enough.
                try? await Task.sleep(nanoseconds: 500_000_000)
                result = await run(xcrun, ["simctl", "io", device.id, "screenshot", "--type=png", file.path], timeout: 30)
            }
            guard result.ok, let data = try? Data(contentsOf: file), DeviceParsers.pngSize(data) != nil else {
                return .failure(DeviceError("couldn't take a screenshot of \(device.name): \(result.problem)"))
            }
            return .success(data)
        case .android:
            guard let adb = toolbox().adb else { return .failure(DeviceError("adb isn't there")) }
            var result = await run(adb, ["-s", device.id, "exec-out", "screencap", "-p"], timeout: 30)
            if result.ok, !DeviceParsers.isCompletePNG(result.output) {
                // A warning the device printed can come before the picture: again, with its errors kept out.
                result = await run(adb, ["-s", device.id, "exec-out", "screencap -p 2>/dev/null"], timeout: 30)
            }
            guard result.ok, DeviceParsers.isCompletePNG(result.output) else {
                let why = result.ok ? "what came back isn't a whole picture" : result.problem
                return .failure(DeviceError("couldn't take a screenshot of \(device.name): \(why)"))
            }
            return .success(result.output)
        }
    }

    /// A screenshot for the model, shrunk by a whole number (its pixels are the coordinates the tools take).
    public func screenshot(of device: DeviceInfo, longEdge: Int = 1400) async -> Result<DeviceShot, DeviceError> {
        let full: Data
        switch await capture(device) {
        case .success(let data): full = data
        case .failure(let error): return .failure(error)
        }
        guard let size = DeviceParsers.pngSize(full) else {
            return .failure(DeviceError("the screenshot of \(device.name) isn't a picture"))
        }
        let divisor = DeviceScreenGeometry.divisor(width: size.width, height: size.height, longEdge: longEdge)
        var png = full
        var shot = size
        if divisor > 1, let smaller = await shrink(full, longEdge: max(size.width, size.height) / divisor),
           let smallerSize = DeviceParsers.pngSize(smaller) {
            png = smaller
            shot = smallerSize
        }
        let geometry = DeviceScreenGeometry(shotWidth: shot.width, shotHeight: shot.height,
                                            deviceWidth: size.width, deviceHeight: size.height)
        self.geometry[device.id] = geometry
        return .success(DeviceShot(device: device, png: png, geometry: geometry,
                                   original: shot.width < size.width ? full : nil))
    }

    /// The screen for the Device pane, at full size. It changes nothing the agent relies on.
    public func look(_ device: DeviceInfo) async -> Result<(png: Data, width: Int, height: Int), DeviceError> {
        switch await capture(device) {
        case .failure(let error): return .failure(error)
        case .success(let data):
            guard let size = DeviceParsers.pngSize(data) else {
                return .failure(DeviceError("the screenshot of \(device.name) isn't a picture"))
            }
            return .success((data, size.width, size.height))
        }
    }

    /// The picture at `longEdge` pixels on its long side (sips, which every Mac has).
    func shrink(_ png: Data, longEdge: Int) async -> Data? {
        let input = scratchFile("full", ext: "png")
        let output = scratchFile("small", ext: "png")
        defer {
            try? FileManager.default.removeItem(at: input)
            try? FileManager.default.removeItem(at: output)
        }
        guard (try? png.write(to: input)) != nil else { return nil }
        let result = await run("/usr/bin/sips", ["-Z", "\(longEdge)", input.path, "--out", output.path], timeout: 30)
        guard result.ok else { return nil }
        return try? Data(contentsOf: output)
    }

    func scratchFile(_ tag: String, ext: String) -> URL {
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        return scratch.appendingPathComponent("\(tag)-\(UUID().uuidString.prefix(8)).\(ext)")
    }

    /// The geometry to map picture positions with: the last screenshot's, or a fresh one.
    func currentGeometry(_ device: DeviceInfo) async -> Result<DeviceScreenGeometry, DeviceError> {
        if let known = geometry[device.id] { return .success(known) }
        switch await screenshot(of: device) {
        case .success(let shot): return .success(shot.geometry)
        case .failure(let error): return .failure(error)
        }
    }

    func readUI(_ device: DeviceInfo) async -> Result<DeviceUIRead, DeviceError> {
        switch device.platform {
        case .ios: return await iosUI(device)
        case .android: return await androidUI(device)
        }
    }

    /// What is on the screen as a compact tree with [ref=N], bounds in the screenshot's pixels.
    public func ui(_ device: DeviceInfo, find: String?) async -> Result<String, DeviceError> {
        let found: DeviceUIRead
        switch await readUI(device) {
        case .success(let read): found = read
        case .failure(let error): return .failure(error)
        }
        snapshots[device.id] = StoredUI(snapshot: found.snapshot, pixelsPerUnit: found.pixelsPerUnit)
        let geometry: DeviceScreenGeometry
        switch await currentGeometry(device) {
        case .success(let known): geometry = known
        case .failure(let error): return .failure(error)
        }
        let scale = found.pixelsPerUnit / geometry.factorX
        var text = "\(device.name): \(found.snapshot.nodes.count) elements (\(found.source)). Bounds are [left,top][right,bottom] in device_screenshot's pixels (\(geometry.shotWidth)×\(geometry.shotHeight)); tap one with device_tap {\"ref\": N}.\n"
        if let front = found.snapshot.packages.first { text += "App in front: \(front)\n" }
        text += found.snapshot.formatted(scale: scale, find: find)
        if found.snapshot.hasEmptyWebView {
            text += "\n(A web view is still empty — its page hasn't reached the accessibility tree yet: run device_ui again in a moment.)"
        }
        return .success(text)
    }

    // MARK: Acting

    /// The device pixel a target means, and what it was ("[ref=3] Button \"OK\"").
    func devicePixel(_ target: DeviceTarget, on device: DeviceInfo) async -> Result<(x: Double, y: Double, what: String), DeviceError> {
        switch target {
        case .devicePixel(let x, let y):
            return .success((x, y, "(\(Int(x)),\(Int(y))) device pixels"))
        case .picture(let x, let y):
            switch await currentGeometry(device) {
            case .failure(let error): return .failure(error)
            case .success(let geometry):
                guard x >= 0, y >= 0, x < Double(geometry.shotWidth) + 1, y < Double(geometry.shotHeight) + 1 else {
                    return .failure(DeviceError("(\(Int(x)),\(Int(y))) is off the screen, which is \(geometry.shotWidth)×\(geometry.shotHeight) in screenshot pixels"))
                }
                let point = geometry.devicePixel(x: x, y: y)
                return .success((point.x, point.y, "(\(Int(x)),\(Int(y)))"))
            }
        case .ref(let ref):
            guard let stored = snapshots[device.id] else {
                return .failure(DeviceError("there is no element list for \(device.name) yet: run device_ui first, or tap by x and y"))
            }
            guard let node = stored.snapshot.node(ref: ref) else {
                return .failure(DeviceError("there is no [ref=\(ref)] in the last device_ui list (it has \(stored.snapshot.nodes.count) elements); run device_ui again"))
            }
            let label = node.label.isEmpty ? "" : " \"\(DeviceUINode.clip(node.label))\""
            var what = "[ref=\(ref)] \(node.kind)\(label)"
            var target = node
            var scale = stored.pixelsPerUnit
            if stored.stale {
                // Something was done since that list: find the element where it is now (a list scrolls, a dialog opens).
                switch await readUI(device) {
                case .failure(let error): return .failure(error)
                case .success(let now):
                    guard let moved = now.snapshot.match(node) else {
                        return .failure(DeviceError("\(what) isn't on the screen anymore: run device_ui for what is there now"))
                    }
                    target = moved
                    scale = now.pixelsPerUnit
                }
            }
            if target.flags.contains("disabled") { what += " (it is disabled, so it may do nothing)" }
            return .success((target.frame.midX * scale, target.frame.midY * scale, what))
        }
    }

    public func tap(_ device: DeviceInfo, target: DeviceTarget, holdSeconds: Double = 0) async -> Result<String, DeviceError> {
        let point: (x: Double, y: Double, what: String)
        switch await devicePixel(target, on: device) {
        case .success(let found): point = found
        case .failure(let error): return .failure(error)
        }
        let done: Result<String, DeviceError>
        switch device.platform {
        case .ios: done = await iosDrag(device, from: (point.x, point.y), to: (point.x, point.y), seconds: holdSeconds)
        case .android: done = await androidTap(device, x: point.x, y: point.y, holdSeconds: holdSeconds)
        }
        switch done {
        case .failure(let error): return .failure(error)
        case .success(let how):
            touched(device.id)
            return .success("\(holdSeconds > 0.3 ? "Long-pressed" : "Tapped") \(point.what) on \(device.name)\(how). Look again (device_screenshot or device_ui) to see what it did.")
        }
    }

    public func swipe(_ device: DeviceInfo, from: DeviceTarget, to: DeviceTarget, seconds: Double,
                      what: String? = nil) async -> Result<String, DeviceError> {
        let start: (x: Double, y: Double, what: String)
        let end: (x: Double, y: Double, what: String)
        switch await devicePixel(from, on: device) {
        case .success(let found): start = found
        case .failure(let error): return .failure(error)
        }
        switch await devicePixel(to, on: device) {
        case .success(let found): end = found
        case .failure(let error): return .failure(error)
        }
        let duration = min(max(seconds, 0.05), 5)
        let done: Result<String, DeviceError>
        switch device.platform {
        case .ios: done = await iosDrag(device, from: (start.x, start.y), to: (end.x, end.y), seconds: duration)
        case .android: done = await androidSwipe(device, from: (start.x, start.y), to: (end.x, end.y), seconds: duration)
        }
        switch done {
        case .failure(let error): return .failure(error)
        case .success(let how):
            touched(device.id)
            let said = what ?? "Swiped from \(start.what) to \(end.what)"
            return .success("\(said) on \(device.name)\(how). Look again to see where it went.")
        }
    }

    /// The start and end of a swipe that scrolls the content to show what is further `scroll` (down, up, left,
    /// right): scrolling down, the finger moves up. From 70% to 30% of the screen, clear of the edges' gestures.
    public func scrollTargets(_ device: DeviceInfo, scroll: String) async -> Result<(DeviceTarget, DeviceTarget), DeviceError> {
        let geometry: DeviceScreenGeometry
        switch await currentGeometry(device) {
        case .success(let known): geometry = known
        case .failure(let error): return .failure(error)
        }
        guard let points = Self.scrollPoints(scroll, width: Double(geometry.deviceWidth), height: Double(geometry.deviceHeight)) else {
            return .failure(DeviceError("scroll is down, up, left or right"))
        }
        return .success((.devicePixel(x: points.x1, y: points.y1), .devicePixel(x: points.x2, y: points.y2)))
    }

    static func scrollPoints(_ scroll: String, width w: Double, height h: Double) -> (x1: Double, y1: Double, x2: Double, y2: Double)? {
        switch scroll.trimmingCharacters(in: .whitespaces).lowercased() {
        case "down": return (w / 2, h * 0.7, w / 2, h * 0.3)
        case "up": return (w / 2, h * 0.3, w / 2, h * 0.7)
        case "right": return (w * 0.8, h / 2, w * 0.2, h / 2)
        case "left": return (w * 0.2, h / 2, w * 0.8, h / 2)
        default: return nil
        }
    }

    /// Type into the focused field ("\n" presses Enter); `clear` empties it first.
    public func type(_ device: DeviceInfo, text: String, clear: Bool = false) async -> Result<String, DeviceError> {
        guard !text.isEmpty || clear else { return .failure(DeviceError("text is required")) }
        let done: Result<String, DeviceError>
        switch device.platform {
        case .ios: done = await iosType(device, text: text, clear: clear)
        case .android: done = await androidType(device, text: text, clear: clear)
        }
        touched(device.id)
        return done
    }

    public func key(_ device: DeviceInfo, key: String, longPress: Bool = false) async -> Result<String, DeviceError> {
        let done: Result<String, DeviceError>
        switch device.platform {
        case .ios: done = await iosKey(device, key: key, longPress: longPress)
        case .android: done = await androidKey(device, key: key, longPress: longPress)
        }
        touched(device.id)
        return done
    }

    // MARK: Logs and crashes

    /// The device's recent log (one app's, with app_id; by default the app launched last), crashes first. `since`:
    /// "launch" (the default after a launch), a time like 30s, 5m or 2h, or "all".
    public func logs(_ device: DeviceInfo, appID: String?, level: String?, lines: Int,
                     since: String? = nil) async -> Result<String, DeviceError> {
        let app = appID?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty ?? launches[device.id]?.app
        if let app, !Self.isAppID(app) {
            return .failure(DeviceError("\"\(app)\" isn't a bundle id or package name (com.example.app)"))
        }
        let count = min(max(lines, 10), 2000)
        let window: LogWindow
        switch Self.logWindow(since) {
        case .success(let parsed): window = parsed
        case .failure(let error): return .failure(error)
        }
        switch device.platform {
        case .ios: return await iosLogs(device, bundleID: app, level: level, lines: count, window: window)
        case .android: return await androidLogs(device, package: app, level: level, lines: count, window: window)
        }
    }

    /// How far back device_logs reads.
    enum LogWindow: Equatable {
        /// Since the app was launched, or the latest lines when it wasn't.
        case launch
        case seconds(Int)
        case all
    }

    static func logWindow(_ since: String?) -> Result<LogWindow, DeviceError> {
        let text = since?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        if text.isEmpty || text == "launch" { return .success(.launch) }
        if text == "all" { return .success(.all) }
        let units: [Character: Int] = ["s": 1, "m": 60, "h": 3600, "d": 86_400]
        if let unit = text.last, let factor = units[unit], let number = Int(text.dropLast()), number > 0, number < 100_000 {
            return .success(.seconds(number * factor))
        }
        if let number = Int(text), number > 0 { return .success(.seconds(number)) }
        return .failure(DeviceError("since is launch, a time like 30s, 5m or 2h, or all"))
    }

    /// Crashes on a device since the last launch (or in the last half hour), newest last: what the Device pane's
    /// banner shows.
    public func recentCrashes(_ deviceID: String) async -> [DeviceCrash] {
        guard let device = known[deviceID] else { return [] }
        switch device.platform {
        case .ios:
            let since = launches[device.id]?.at ?? Date().addingTimeInterval(-1800)
            return iosCrashes(udid: device.id, bundleID: launches[device.id]?.app, since: since)
        case .android:
            return await androidCrashes(device, package: launches[device.id]?.app)
        }
    }

    /// The last tail of text, at most `count` lines.
    static func tail(_ text: String, lines count: Int) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        let kept = lines.count > count ? lines.suffix(count) : lines[...]
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}
