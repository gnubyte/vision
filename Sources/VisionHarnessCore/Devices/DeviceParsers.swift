import Foundation

// MARK: - Reading what the device programs print

public enum DeviceParsers {

    // MARK: simctl

    /// The available iOS simulators in `xcrun simctl list devices --json`, running ones first, then the newest iOS.
    /// (watchOS, tvOS and visionOS simulators are left out.)
    public static func simulators(json: Data) -> [DeviceInfo] {
        guard let root = jsonObject(json), let runtimes = root["devices"] as? [String: Any] else { return [] }
        var found: [(device: DeviceInfo, version: [Int])] = []
        for (runtime, value) in runtimes {
            guard let parsed = runtimeName(runtime), parsed.platform == "iOS",
                  let list = value as? [[String: Any]] else { continue }
            let version = parsed.version
            for entry in list {
                guard let udid = entry["udid"] as? String, let name = entry["name"] as? String else { continue }
                if let available = entry["isAvailable"] as? Bool, !available { continue }
                let state = entry["state"] as? String ?? "Shutdown"
                let numbers = version.split(separator: ".").compactMap { Int($0) }
                found.append((DeviceInfo(id: udid, name: name, platform: .ios, kind: .simulator, state: state,
                                         os: "iOS \(version)"), numbers))
            }
        }
        found.sort { a, b in
            if a.device.isRunning != b.device.isRunning { return a.device.isRunning }
            if a.version != b.version { return a.version.lexicographicallyPrecedes(b.version) == false }
            return a.device.name.localizedStandardCompare(b.device.name) == .orderedAscending
        }
        return found.map { $0.device }
    }

    /// The JSON object in a program's output, read from its first "{" (a warning line can come before it).
    static func jsonObject(_ data: Data) -> [String: Any]? {
        guard let start = data.firstIndex(of: UInt8(ascii: "{")) else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(data[start...]))) as? [String: Any]
    }

    /// "com.apple.CoreSimulator.SimRuntime.iOS-18-2" → ("iOS", "18.2"). A runtime made for one device
    /// ("…iOS-27-2-iPhone19-4") keeps only its version's numbers.
    static func runtimeName(_ identifier: String) -> (platform: String, version: String)? {
        guard let range = identifier.range(of: "SimRuntime.") else { return nil }
        let parts = identifier[range.upperBound...].split(separator: "-").map(String.init)
        let numbers = parts.dropFirst().prefix { Int($0) != nil }
        guard let platform = parts.first, !numbers.isEmpty else { return nil }
        return (platform, numbers.joined(separator: "."))
    }

    /// The pid in `simctl launch`'s "com.example.App: 12345".
    public static func launchedPID(_ text: String) -> Int? {
        for line in text.split(whereSeparator: \.isNewline) {
            if let colon = line.lastIndex(of: ":"),
               let pid = Int(line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)), pid > 0 {
                return pid
            }
        }
        return nil
    }

    /// The executable's name in `simctl appinfo` (an old-style property list), for filtering its log.
    public static func bundleExecutable(appInfo text: String) -> String? {
        if let data = text.data(using: .utf8),
           let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let name = plist["CFBundleExecutable"] as? String, !name.isEmpty {
            return name
        }
        for raw in text.split(whereSeparator: \.isNewline) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("CFBundleExecutable"), let equals = line.firstIndex(of: "=") else { continue }
            var value = line[line.index(after: equals)...].trimmingCharacters(in: .whitespaces)
            if value.hasSuffix(";") { value.removeLast() }
            value = value.trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
            if !value.isEmpty { return value }
        }
        return nil
    }

    // MARK: adb and the emulator

    private static let adbKeys = ["usb:", "product:", "model:", "device:", "transport_id:"]

    /// The devices in `adb devices -l`. The state can be several words ("no permissions (…)"), so everything between
    /// the serial and the first key:value is the state.
    public static func adbDevices(_ text: String) -> [DeviceInfo] {
        var devices: [DeviceInfo] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("*") || line.hasPrefix("List of devices") || line.hasPrefix("adb") { continue }
            let words = line.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
            guard words.count >= 2 else { continue }
            let serial = words[0]
            var state: [String] = []
            var props: [String: String] = [:]
            var inProps = false
            for word in words.dropFirst() {
                if let key = adbKeys.first(where: { word.hasPrefix($0) }) {
                    inProps = true
                    props[String(key.dropLast())] = String(word.dropFirst(key.count))
                } else if !inProps {
                    state.append(word)
                }
            }
            guard !state.isEmpty else { continue }
            let emulator = serial.hasPrefix("emulator-")
            let model = props["model"].map { $0.replacingOccurrences(of: "_", with: " ") }
            devices.append(DeviceInfo(id: serial, name: model ?? serial, platform: .android,
                                      kind: emulator ? .emulator : .phone, state: state.joined(separator: " ")))
        }
        return devices
    }

    /// The AVD names `emulator -list-avds` prints. Newer emulators can print notices too ("INFO | …"); an AVD name has
    /// no spaces, so those lines are left out.
    public static func avdNames(_ text: String) -> [String] {
        var names: [String] = []
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, line.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "._-".contains($0)) }),
                  !names.contains(line) else { continue }
            names.append(line)
        }
        return names
    }

    /// The AVD name in `adb emu avd name` ("Pixel_8_API_35" then "OK").
    public static func avdName(emuOutput text: String) -> String? {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty && $0 != "OK" && !$0.hasPrefix("KO") }
    }

    /// The package in `aapt dump badging` ("package: name='com.example.app' versionCode='1' …").
    public static func badgingPackage(_ text: String) -> String? {
        for raw in text.components(separatedBy: .newlines) where raw.hasPrefix("package:") {
            guard let start = raw.range(of: "name='") else { continue }
            let rest = raw[start.upperBound...]
            guard let end = rest.firstIndex(of: "'") else { continue }
            let name = String(rest[..<end])
            return name.isEmpty ? nil : name
        }
        return nil
    }

    /// "Physical size: 1080x2400" (and "Override size: …", which wins) from `wm size`.
    public static func wmSize(_ text: String) -> (width: Int, height: Int)? {
        var found: (Int, Int)?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            let isOverride = line.hasPrefix("Override size:")
            guard isOverride || line.hasPrefix("Physical size:"), let colon = line.firstIndex(of: ":") else { continue }
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            let numbers = value.split(separator: "x").compactMap { Int($0) }
            guard numbers.count == 2 else { continue }
            if found == nil || isOverride { found = (numbers[0], numbers[1]) }
        }
        return found.map { (width: $0.0, height: $0.1) }
    }

    /// The component `cmd package resolve-activity --brief` ends with ("com.example/.MainActivity"), or nil when it
    /// found none ("No activity found").
    public static func resolvedActivity(_ text: String) -> String? {
        let last = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .last { !$0.isEmpty }
        guard let last, last.contains("/"), !last.contains(" ") else { return nil }
        // Android's chooser ("…/com.android.internal.app.ResolverActivity"): the app has more than one way in, or
        // none that resolved; the caller starts it another way.
        if last.contains("ResolverActivity") { return nil }
        return last
    }

    /// What `am start -W` said. A warning ("Activity not started, its current task has been brought to the front") is
    /// not a failure: the app is in front, it was already running.
    public struct StartReport: Sendable, Equatable {
        public var ok: Bool
        public var launchState: String?
        public var totalMs: Int?
        public var error: String?
        public var warning: String?
    }

    public static func amStart(_ text: String) -> StartReport {
        var status: String?
        var state: String?
        var total: Int?
        var error: String?
        var warning: String?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            func value(after prefix: String) -> String { String(line.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces) }
            if line.hasPrefix("Status:") { status = value(after: "Status:") }
            else if line.hasPrefix("LaunchState:") { state = value(after: "LaunchState:") }
            else if line.hasPrefix("TotalTime:") { total = Int(value(after: "TotalTime:")) }
            else if line.hasPrefix("Warning:") { if warning == nil { warning = value(after: "Warning:") } }
            else if line.hasPrefix("Error type") { continue } // a number; the "Error:" line after it says what
            else if line.hasPrefix("Error") || line.hasPrefix("Exception") || line.hasPrefix("java.lang.")
                        || line.hasPrefix("Security exception") {
                if error == nil { error = line }
            }
        }
        var ok = error == nil && (status == nil || status == "ok")
        if !ok, error == nil { error = "Status: \(status ?? "?")" }
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { ok = false; error = "am start said nothing" }
        return StartReport(ok: ok, launchState: state, totalMs: total, error: error, warning: warning)
    }

    // MARK: Pictures

    /// Whether this is a whole PNG: the signature at its first byte and the IEND chunk at its end (a picture cut
    /// short, or with a warning printed before it, is neither).
    public static func isCompletePNG(_ data: Data) -> Bool {
        let end: [UInt8] = [0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        return pngSize(data) != nil && data.count >= 32 && [UInt8](data.suffix(8)) == end
    }

    /// A PNG's width and height, from its header.
    public static func pngSize(_ data: Data) -> (width: Int, height: Int)? {
        let bytes = [UInt8](data.prefix(24))
        guard bytes.count == 24, bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
              bytes[12] == 0x49, bytes[13] == 0x48, bytes[14] == 0x44, bytes[15] == 0x52 else { return nil }
        func number(_ at: Int) -> Int {
            var value = 0
            for byte in bytes[at..<(at + 4)] { value = value * 256 + Int(byte) }
            return value
        }
        let width = number(16), height = number(20)
        guard width > 0, height > 0 else { return nil }
        return (width, height)
    }

    // MARK: Android's UI (uiautomator dump)

    /// The elements worth showing: those with words (text, description, hint), those that do something (tap,
    /// long-press, scroll, check, type), and the focused one. Layout containers in between are left out; the
    /// indentation still shows what is inside what. Nil when the text isn't a dump at all.
    public static func uiautomator(_ xml: String) -> DeviceUISnapshot? {
        guard let start = xml.range(of: "<?xml")?.lowerBound ?? xml.range(of: "<hierarchy")?.lowerBound else { return nil }
        var body = String(xml[start...])
        if let end = body.range(of: "</hierarchy>", options: .backwards) {
            body = String(body[..<end.upperBound])
        }
        let reader = UIAutomatorReader()
        let parser = XMLParser(data: Data(body.utf8))
        parser.delegate = reader
        let parsed = parser.parse()
        // A dump cut short: what was read so far is still right.
        guard parsed || !reader.nodes.isEmpty else { return nil }
        return DeviceUISnapshot(nodes: reader.nodes, width: Double(reader.width), height: Double(reader.height),
                                packages: reader.packages, hasEmptyWebView: reader.emptyWebView)
    }

    /// uiautomator's "[left,top][right,bottom]".
    static func androidBounds(_ text: String?) -> DeviceRect? {
        guard let text, !text.isEmpty else { return nil }
        let numbers = text.split(whereSeparator: { "[],".contains($0) }).compactMap { Int($0) }
        guard numbers.count == 4 else { return nil }
        return DeviceRect(x: Double(numbers[0]), y: Double(numbers[1]),
                          width: Double(numbers[2] - numbers[0]), height: Double(numbers[3] - numbers[1]))
    }

    private final class UIAutomatorReader: NSObject, XMLParserDelegate {
        var nodes: [DeviceUINode] = []
        var packages: [String] = []
        var width = 0
        var height = 0
        var emptyWebView = false
        /// For each open <node>: whether it was kept, whether it is a WebView, and whether it had children.
        private var stack: [(kept: Bool, webView: Bool, hasChildren: Bool)] = []
        private var keptDepth = 0

        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?, attributes: [String: String] = [:]) {
            guard elementName == "node" else { return }
            if !stack.isEmpty { stack[stack.count - 1].hasChildren = true }
            let bounds = DeviceParsers.androidBounds(attributes["bounds"]) ?? DeviceRect(x: 0, y: 0, width: 0, height: 0)
            let package = attributes["package"] ?? ""
            if stack.isEmpty {
                // A window's root: the screen is as big as the biggest one.
                width = max(width, Int(bounds.x + bounds.width))
                height = max(height, Int(bounds.y + bounds.height))
            }
            if !package.isEmpty, !packages.contains(package) { packages.append(package) }
            let cls = attributes["class"] ?? ""
            let text = (attributes["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let detail = (attributes["content-desc"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let hint = (attributes["hint"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            func on(_ name: String) -> Bool { attributes[name] == "true" }
            var flags = Set<String>()
            if on("clickable") { flags.insert("clickable") }
            if on("long-clickable") { flags.insert("long-clickable") }
            if on("scrollable") { flags.insert("scrollable") }
            if on("checkable") { flags.insert(on("checked") ? "checked" : "unchecked") }
            if attributes["enabled"] == "false" { flags.insert("disabled") }
            if on("focused") { flags.insert("focused") }
            if on("selected") { flags.insert("selected") }
            if on("password") { flags.insert("password") }
            if cls.hasSuffix("EditText") || cls.hasSuffix("AutoCompleteTextView") { flags.insert("editable") }
            let isWebView = cls.hasSuffix("WebView")
            let acts = !flags.isDisjoint(with: ["clickable", "long-clickable", "scrollable", "checked", "unchecked",
                                                "editable", "focused"])
            let meaningful = !bounds.isEmpty && (!text.isEmpty || !detail.isEmpty || !hint.isEmpty || acts || isWebView)
            if meaningful {
                var identifier = attributes["resource-id"] ?? ""
                if let range = identifier.range(of: ":id/") { identifier = String(identifier[range.upperBound...]) }
                let kind = cls.split(separator: ".").last.map(String.init) ?? cls
                nodes.append(DeviceUINode(ref: nodes.count + 1, depth: keptDepth, kind: kind.isEmpty ? "View" : kind,
                                          text: text, detail: detail, hint: hint, identifier: identifier,
                                          frame: bounds, flags: flags))
            }
            stack.append((meaningful, isWebView, false))
            if meaningful { keptDepth += 1 }
        }

        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                    qualifiedName qName: String?) {
            guard elementName == "node", let closed = stack.popLast() else { return }
            if closed.kept { keptDepth -= 1 }
            if closed.webView && !closed.hasChildren { emptyWebView = true }
        }
    }

    // MARK: iOS's UI (idb ui describe-all, axe describe-ui)

    /// The accessibility elements idb or AXe reports — a flat list (idb) or a tree with "children" (AXe) — cut down
    /// like Android's. Frames are in points. Nil when it isn't that JSON.
    public static func iosElements(json: Data) -> DeviceUISnapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: json) else { return nil }
        let top: [[String: Any]]
        if let list = root as? [[String: Any]] {
            top = list
        } else if let single = root as? [String: Any] {
            top = [single]
        } else {
            return nil
        }
        var nodes: [DeviceUINode] = []
        var width = 0.0, height = 0.0

        func walk(_ element: [String: Any], depth: Int) {
            let frame = iosFrame(element)
            let role = (element["role"] as? String).map { $0.hasPrefix("AX") ? String($0.dropFirst(2)) : $0 }
            let kind = (element["type"] as? String) ?? role ?? "Element"
            if kind == "Application" || kind == "Window", let frame, !frame.isEmpty {
                width = max(width, frame.x + frame.width)
                height = max(height, frame.y + frame.height)
            }
            let label = text(element["AXLabel"]) ?? text(element["title"]) ?? ""
            let value = text(element["AXValue"]) ?? ""
            let hint = text(element["help"]) ?? ""
            let identifier = text(element["AXUniqueId"]) ?? text(element["identifier"]) ?? ""
            var flags = Set<String>()
            if let enabled = element["enabled"] as? Bool, !enabled { flags.insert("disabled") }
            switch kind {
            case "Button", "Link", "Cell", "Tab", "Key", "MenuItem", "Image" where !label.isEmpty:
                flags.insert("clickable")
            case "TextField", "SearchField", "TextView":
                flags.insert("editable")
            case "SecureTextField":
                flags.insert("editable")
                flags.insert("password")
            case "Switch", "Toggle":
                flags.insert(value == "1" ? "checked" : "unchecked")
            case "ScrollView", "Table", "CollectionView":
                flags.insert("scrollable")
            default:
                break
            }
            // The app and its windows are the frame, never something to tap; an unnamed group is only layout.
            let container = ["Application", "Window"].contains(kind)
                || (["Other", "Group"].contains(kind) && label.isEmpty && value.isEmpty)
            let meaningful = (frame.map { !$0.isEmpty } ?? false) && !container
                && (!label.isEmpty || !value.isEmpty || !hint.isEmpty || !flags.isEmpty)
            if meaningful, let frame {
                // Text fields keep their contents in value; for the rest, value is a detail (a slider's "50%").
                let editable = flags.contains("editable")
                nodes.append(DeviceUINode(ref: nodes.count + 1, depth: depth, kind: kind,
                                          text: editable ? (value.isEmpty ? "" : value) : label,
                                          detail: editable ? label : (value == label || flags.contains("checked") || flags.contains("unchecked") ? "" : value),
                                          hint: editable && value.isEmpty ? (text(element["placeholder"]) ?? hint) : hint,
                                          identifier: identifier, frame: frame, flags: flags))
            }
            if let children = element["children"] as? [[String: Any]] {
                for child in children { walk(child, depth: meaningful ? depth + 1 : depth) }
            }
        }

        for element in top { walk(element, depth: 0) }
        return DeviceUISnapshot(nodes: nodes, width: width, height: height)
    }

    /// A non-empty string, or nil (JSON nulls and numbers too).
    private static func text(_ value: Any?) -> String? {
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    /// "frame": {"x","y","width","height"}, or "AXFrame": "{{x, y}, {w, h}}".
    static func iosFrame(_ element: [String: Any]) -> DeviceRect? {
        if let frame = element["frame"] as? [String: Any] {
            func number(_ key: String) -> Double? {
                if let n = frame[key] as? NSNumber { return n.doubleValue }
                if let s = frame[key] as? String { return Double(s) }
                return nil
            }
            if let x = number("x"), let y = number("y"), let w = number("width"), let h = number("height") {
                return DeviceRect(x: x, y: y, width: w, height: h)
            }
        }
        if let text = element["AXFrame"] as? String {
            let numbers = text.split(whereSeparator: { "{}, ".contains($0) }).compactMap { Double($0) }
            if numbers.count == 4 { return DeviceRect(x: numbers[0], y: numbers[1], width: numbers[2], height: numbers[3]) }
        }
        return nil
    }
}
