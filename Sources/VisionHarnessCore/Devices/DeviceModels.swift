import Foundation

// MARK: - Devices: what there is, and what is on a screen

public enum DevicePlatform: String, Sendable, Codable, Equatable {
    case ios
    case android

    public var label: String { self == .ios ? "iOS" : "Android" }
}

/// One iOS Simulator, Android emulator or Android phone. `id` is what the tools take as `device`: a simulator's UDID,
/// adb's serial for a running emulator or a phone, and "avd:NAME" for an emulator that isn't running.
public struct DeviceInfo: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        case simulator, emulator, phone
    }

    public var id: String
    public var name: String
    public var platform: DevicePlatform
    public var kind: Kind
    /// "Booted"/"Shutdown" (simctl), "device"/"offline"/"unauthorized" (adb), "stopped" (an AVD not running).
    public var state: String
    /// "iOS 18.2", "Android 15"… when known.
    public var os: String?
    /// The emulator's AVD name (running or not).
    public var avd: String?
    /// Android's API level, when known (key combinations need 33).
    public var api: Int?

    public init(id: String, name: String, platform: DevicePlatform, kind: Kind, state: String, os: String? = nil,
                avd: String? = nil, api: Int? = nil) {
        self.id = id
        self.name = name
        self.platform = platform
        self.kind = kind
        self.state = state
        self.os = os
        self.avd = avd
        self.api = api
    }

    /// Running and usable: a booted simulator, or a device adb can talk to.
    public var isRunning: Bool {
        switch platform {
        case .ios: return state == "Booted"
        case .android: return state == "device"
        }
    }

    /// One line for device_list.
    public var line: String {
        var parts = ["\(name) — \(platform.label) \(kind.rawValue)"]
        if let os { parts.append(os) }
        parts.append(isRunning ? "running" : stateHelp ?? state.lowercased())
        return "\(id): " + parts.joined(separator: ", ")
    }

    /// What the user (not the agent) must do about an Android state that isn't usable, or nil.
    public var stateHelp: String? {
        guard platform == .android else { return nil }
        switch state {
        case "device", "stopped": return nil
        case "unauthorized": return "waiting for \"Allow USB debugging\" to be accepted on the phone"
        case "offline": return kind == .emulator ? "offline (still starting, or stuck: stop it and start it again)" : "offline (unplug it and plug it in again)"
        case "authorizing", "connecting": return "connecting"
        default: return state
        }
    }
}

/// A rectangle on a device's screen, in the units of what it came from (device pixels for Android, points for iOS).
public struct DeviceRect: Sendable, Equatable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isEmpty: Bool { width <= 0 || height <= 0 }
    public var midX: Double { x + width / 2 }
    public var midY: Double { y + height / 2 }

    public func scaled(_ factor: Double) -> DeviceRect {
        DeviceRect(x: x * factor, y: y * factor, width: width * factor, height: height * factor)
    }

    /// "[l,t][r,b]", rounded.
    public var formatted: String {
        "[\(Int((x).rounded())),\(Int((y).rounded()))][\(Int((x + width).rounded())),\(Int((y + height).rounded()))]"
    }
}

/// One element worth showing the agent, numbered so it can be tapped by its ref.
public struct DeviceUINode: Sendable, Equatable {
    public var ref: Int
    public var depth: Int
    /// "Button", "EditText", "StaticText"… (Android's class without its package).
    public var kind: String
    public var text: String
    public var detail: String
    public var hint: String
    public var identifier: String
    /// In the snapshot's units (device pixels for Android, points for iOS).
    public var frame: DeviceRect
    public var flags: Set<String>

    public init(ref: Int, depth: Int, kind: String, text: String = "", detail: String = "", hint: String = "",
                identifier: String = "", frame: DeviceRect, flags: Set<String> = []) {
        self.ref = ref
        self.depth = depth
        self.kind = kind
        self.text = text
        self.detail = detail
        self.hint = hint
        self.identifier = identifier
        self.frame = frame
        self.flags = flags
    }

    /// What it says: its text, else its description, else its hint.
    public var label: String { !text.isEmpty ? text : !detail.isEmpty ? detail : hint }

    /// The order flags are written in.
    static let flagOrder = ["editable", "checked", "unchecked", "selected", "focused", "password", "scrollable",
                            "clickable", "long-clickable", "disabled"]

    /// One line: `[ref=N] Kind "text" desc="…" id=… flags [l,t][r,b]`, the bounds multiplied by `scale` (into the
    /// screenshot's pixels).
    public func line(scale: Double) -> String {
        var line = "[ref=\(ref)] \(kind)"
        if !text.isEmpty { line += " \"\(Self.clip(text))\"" }
        if !detail.isEmpty, detail != text { line += " desc=\"\(Self.clip(detail))\"" }
        if !hint.isEmpty, text.isEmpty { line += " hint=\"\(Self.clip(hint))\"" }
        if !identifier.isEmpty { line += " id=\(identifier)" }
        for flag in Self.flagOrder where flags.contains(flag) {
            if flag == "long-clickable", flags.contains("clickable") { continue }
            line += " \(flag)"
        }
        line += " " + frame.scaled(scale).formatted
        return line
    }

    static func clip(_ text: String) -> String {
        let flat = text.replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return flat.count > 100 ? String(flat.prefix(99)) + "…" : flat
    }
}

/// One read of a screen's UI, cut down to the elements an agent can read or use.
public struct DeviceUISnapshot: Sendable, Equatable {
    public var nodes: [DeviceUINode]
    /// The screen's size in the snapshot's units, when the dump says (its first window or root element).
    public var width: Double
    public var height: Double
    /// Android: the packages whose windows are in the dump, the foreground one first.
    public var packages: [String]
    /// Android: a WebView with nothing inside it yet (the next dump usually has the page).
    public var hasEmptyWebView: Bool

    public init(nodes: [DeviceUINode], width: Double = 0, height: Double = 0, packages: [String] = [],
                hasEmptyWebView: Bool = false) {
        self.nodes = nodes
        self.width = width
        self.height = height
        self.packages = packages
        self.hasEmptyWebView = hasEmptyWebView
    }

    public func node(ref: Int) -> DeviceUINode? { nodes.first { $0.ref == ref } }

    /// The element in this (newer) read that is `old` from an earlier one: the same kind with the same words or id,
    /// the nearest to where it was (a list scrolled, a dialog opened); or, with nothing to tell it by, the same kind
    /// exactly where it was. Nil when it is gone.
    public func match(_ old: DeviceUINode) -> DeviceUINode? {
        func distance(_ node: DeviceUINode) -> Double {
            abs(node.frame.midX - old.frame.midX) + abs(node.frame.midY - old.frame.midY)
        }
        let same = nodes.filter { node in
            guard node.kind == old.kind else { return false }
            if !old.identifier.isEmpty, node.identifier == old.identifier,
               old.label.isEmpty || node.label == old.label { return true }
            if !old.label.isEmpty, node.label == old.label { return true }
            return old.label.isEmpty && old.identifier.isEmpty && node.frame == old.frame
        }
        return same.min { distance($0) < distance($1) }
    }

    /// The tree as indented lines with bounds in the screenshot's pixels (`scale` = screenshot pixels per snapshot
    /// unit). With `find`, only the elements whose words, id or kind contain it.
    public func formatted(scale: Double, find: String? = nil, max: Int = 250) -> String {
        let needle = find?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let shown = needle.isEmpty ? nodes : nodes.filter { node in
            [node.text, node.detail, node.hint, node.identifier, node.kind].contains { $0.lowercased().contains(needle) }
        }
        if shown.isEmpty {
            return needle.isEmpty
                ? "(no elements: the screen is blank, or the app draws everything itself, like a game — use device_screenshot)"
                : "(nothing matches \"\(find ?? "")\")"
        }
        var lines: [String] = []
        for node in shown.prefix(max) {
            let indent = needle.isEmpty ? String(repeating: "  ", count: min(node.depth, 12)) : ""
            lines.append(indent + node.line(scale: scale))
        }
        if shown.count > max {
            lines.append("… \(shown.count - max) more elements: narrow it down with find.")
        }
        return lines.joined(separator: "\n")
    }
}

/// The last screenshot of a device: its size and the device's, so coordinates in the picture map back.
public struct DeviceScreenGeometry: Sendable, Equatable {
    /// The picture the agent saw, in pixels.
    public var shotWidth: Int
    public var shotHeight: Int
    /// The device's screen in pixels (the full-size capture).
    public var deviceWidth: Int
    public var deviceHeight: Int

    public init(shotWidth: Int, shotHeight: Int, deviceWidth: Int, deviceHeight: Int) {
        self.shotWidth = shotWidth
        self.shotHeight = shotHeight
        self.deviceWidth = deviceWidth
        self.deviceHeight = deviceHeight
    }

    /// Device pixels per picture pixel, across and down.
    public var factorX: Double { shotWidth > 0 ? Double(deviceWidth) / Double(shotWidth) : 1 }
    public var factorY: Double { shotHeight > 0 ? Double(deviceHeight) / Double(shotHeight) : 1 }

    /// A point in the picture, in device pixels: a picture pixel stands for a block of the device's, so the middle of
    /// that block (inside the screen).
    public func devicePixel(x: Double, y: Double) -> (x: Double, y: Double) {
        let deviceX = min((x + 0.5) * factorX, Double(max(deviceWidth - 1, 0)))
        let deviceY = min((y + 0.5) * factorY, Double(max(deviceHeight - 1, 0)))
        return (deviceX.rounded(.down), deviceY.rounded(.down))
    }

    /// The whole number a screen is shrunk by for the agent: 1 up to `longEdge` pixels on the long edge, 2 up to twice
    /// that (most phones), and so on — so a picture's pixel maps back to a whole block of the device's.
    public static func divisor(width: Int, height: Int, longEdge: Int = 1400) -> Int {
        let long = max(width, height)
        guard long > 0, longEdge > 0 else { return 1 }
        return max(1, Int((Double(long) / Double(longEdge)).rounded(.up)))
    }
}
