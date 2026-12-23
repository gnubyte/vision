import Foundation
import CoreGraphics
import ApplicationServices

// MARK: - The Simulator's window, for taps and typing without idb or AXe
//
// Without a helper that talks to the simulator directly, a tap is a click on the Simulator app's window: the window is
// found through the accessibility API (titles need no Screen Recording permission there), the device's screen inside it
// is located, and the device position is scaled into it. The mouse really moves, so the Simulator is brought to the
// front first, the click is refused if it isn't, and the pointer goes back to where it was.

public enum SimulatorWindow {
    /// Where a device's screen is on the Mac's screen.
    public struct Placement: Sendable, Equatable {
        /// The window, in global screen points (top-left origin, like CGEvent).
        public var window: CGRect
        /// The device's screen inside it.
        public var screen: CGRect
        /// Found as an element of that size (exact), or worked out from the window's shape (close, not exact).
        public var exact: Bool
    }

    /// The Simulator app's process, from the window list.
    static func simulatorPID() -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        for entry in list where (entry[kCGWindowOwnerName as String] as? String) == "Simulator" {
            if let pid = entry[kCGWindowOwnerPID as String] as? Int32 { return pid }
            if let pid = entry[kCGWindowOwnerPID as String] as? Int { return pid_t(pid) }
        }
        return nil
    }

    /// Find the window that shows `deviceName` and where its screen is. `aspect` is the device screen's width over its
    /// height (from a screenshot). Nil with the reason when it can't be found. `prompt`: whether macOS may ask the user for
    /// Accessibility when it is missing; not for only reading what is there.
    public static func locate(deviceName: String, aspect: Double, prompt: Bool = true) -> Result<Placement, DeviceError> {
        guard trusted(prompt: prompt) else {
            return .failure(DeviceError("Vision needs Accessibility permission to tap on the Simulator: System Settings → Privacy & Security → Accessibility → Vision. (Or install AXe — `brew install cameroncooke/axe/axe` — which taps without the mouse.)"))
        }
        guard let pid = simulatorPID() else {
            return .failure(DeviceError("the Simulator app isn't showing a window: start the device with device_start (headless false)"))
        }
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 2)
        let windows = elements(app, kAXWindowsAttribute)
        guard !windows.isEmpty else { return .failure(DeviceError("the Simulator app has no windows")) }
        let titled = windows.map { (window: $0, title: string($0, kAXTitleAttribute) ?? "") }
        let matches = titled.filter { titleShows($0.title, deviceName: deviceName) }
        guard matches.count < 2 else {
            return .failure(DeviceError("more than one Simulator window shows \(deviceName): close the others"))
        }
        guard let match = matches.first else {
            let titles = titled.map { $0.title }.joined(separator: ", ")
            return .failure(DeviceError("no Simulator window shows \(deviceName) (windows: \(titles))"))
        }
        _ = AXUIElementPerformAction(match.window, kAXRaiseAction as CFString)
        guard let window = frame(match.window), window.width > 40, window.height > 40 else {
            return .failure(DeviceError("couldn't read where the Simulator window is"))
        }
        if let screen = screenElement(in: match.window, window: window, aspect: aspect) {
            return .success(Placement(window: window, screen: screen, exact: true))
        }
        return .success(Placement(window: window, screen: fitted(window: window, aspect: aspect), exact: false))
    }

    /// Whether a window's title is this device's: its name alone, or "name – runtime" (an en dash). "iPhone 16" is
    /// not "iPhone 16 Pro – iOS 18".
    static func titleShows(_ title: String, deviceName: String) -> Bool {
        let title = title.lowercased(), name = deviceName.lowercased()
        return title == name || title.hasPrefix(name + " \u{2013} ") || title.hasPrefix(name + " - ")
    }

    /// Whether this app may use the accessibility API; `prompt` asks the user once (System Settings opens).
    static func trusted(prompt: Bool) -> Bool {
        if AXIsProcessTrusted() { return true }
        guard prompt else { return false }
        // The option's name as a literal: the kAXTrustedCheckOptionPrompt global isn't concurrency-safe in Swift 6.
        return AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    /// Whether this app may post mouse and keyboard events (asked for once).
    static func mayPostEvents() -> Bool {
        CGPreflightPostEventAccess() || CGRequestPostEventAccess()
    }

    /// The device's screen worked out from the window: as wide as the window and at its bottom (below the title bar),
    /// or as tall as it fits, centred. Right when the Simulator shows no device bezels.
    static func fitted(window: CGRect, aspect: Double) -> CGRect {
        guard aspect > 0 else { return window }
        let titleBar: CGFloat = 28
        var width = window.width
        var height = width / CGFloat(aspect)
        if height > window.height - titleBar {
            height = window.height - titleBar
            width = height * CGFloat(aspect)
        }
        return CGRect(x: window.midX - width / 2, y: window.maxY - height, width: width, height: height)
    }

    /// The largest element in the window with the screen's shape (the view the simulator draws the device's display
    /// in), if the window exposes one.
    static func screenElement(in windowElement: AXUIElement, window: CGRect, aspect: Double) -> CGRect? {
        guard aspect > 0 else { return nil }
        var best: CGRect?
        var visited = 0
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= 6, visited < 400 else { return }
            for child in elements(element, kAXChildrenAttribute) {
                visited += 1
                if let rect = frame(child), rect.width > 60, rect.height > 60,
                   rect.width * rect.height < window.width * window.height * 0.98,
                   window.insetBy(dx: -2, dy: -2).contains(rect),
                   abs(Double(rect.width / rect.height) / aspect - 1) < 0.025,
                   rect.width * rect.height > (best.map { $0.width * $0.height } ?? 0) {
                    best = rect
                }
                walk(child, depth: depth + 1)
            }
        }
        walk(windowElement, depth: 0)
        return best
    }

    /// A position on the device's screen (as fractions of its width and height) on the Mac's screen.
    public static func point(_ placement: Placement, fractionX: Double, fractionY: Double) -> CGPoint {
        CGPoint(x: placement.screen.minX + placement.screen.width * CGFloat(min(max(fractionX, 0), 1)),
                y: placement.screen.minY + placement.screen.height * CGFloat(min(max(fractionY, 0), 1)))
    }

    // MARK: Bringing it to the front

    /// Bring the Simulator app forward and say whether it is now the frontmost app (nothing is clicked otherwise).
    /// Through the accessibility API: no AppleScript, so no Automation consent to wait on.
    public static func bringToFront() async -> Bool {
        guard trusted(prompt: true), let pid = simulatorPID() else { return false }
        return await bringToFront(pid: pid)
    }

    /// The same for any app. It never asks: without Accessibility the answer is no.
    static func bringToFront(pid: pid_t) async -> Bool {
        guard pid > 0, trusted(prompt: false) else { return false }
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 2)
        if isFrontmost(app) { return true }
        _ = AXUIElementSetAttributeValue(app, "AXFrontmost" as CFString, NSNumber(value: true))
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 150_000_000)
            if isFrontmost(app) { return true }
        }
        return false
    }

    static func isFrontmost(_ app: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, "AXFrontmost" as CFString, &value) == .success else { return false }
        return (value as? Bool) == true
    }

    // MARK: Events

    /// Click (or press, hold and drag) on the Mac's screen, then put the pointer back.
    public static func drag(from start: CGPoint, to end: CGPoint, seconds: Double) async -> Bool {
        guard mayPostEvents(), let source = CGEventSource(stateID: .hidSystemState) else { return false }
        let previous = CGEvent(source: nil)?.location
        func post(_ type: CGEventType, _ at: CGPoint) {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: .left)?
                .post(tap: .cghidEventTap)
        }
        post(.mouseMoved, start)
        try? await Task.sleep(nanoseconds: 40_000_000)
        post(.leftMouseDown, start)
        let moving = start != end
        if moving {
            let steps = max(4, min(30, Int(seconds * 60)))
            let pause = UInt64(max(0.005, seconds / Double(steps)) * 1_000_000_000)
            for step in 1...steps {
                let t = CGFloat(step) / CGFloat(steps)
                post(.leftMouseDragged, CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t))
                try? await Task.sleep(nanoseconds: pause)
            }
        } else if seconds > 0.05 {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
        post(.leftMouseUp, end)
        if let previous {
            try? await Task.sleep(nanoseconds: 40_000_000)
            CGWarpMouseCursorPosition(previous)
        }
        return true
    }

    /// Press keys in the frontmost app (the Simulator, checked by the caller).
    public static func press(_ keys: [DeviceInput.MacKey]) async -> Bool {
        guard mayPostEvents(), let source = CGEventSource(stateID: .hidSystemState) else { return false }
        for key in keys {
            var flags = CGEventFlags(rawValue: 0)
            if key.shift { flags.insert(.maskShift) }
            if key.command { flags.insert(.maskCommand) }
            for down in [true, false] {
                if let event = CGEvent(keyboardEventSource: source, virtualKey: key.code, keyDown: down) {
                    event.flags = flags
                    event.post(tap: .cghidEventTap)
                }
            }
            // About 20 ms apart, or the Simulator drops some.
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return true
    }

    // MARK: The window's own accessibility elements (what is on the device's screen, when the window has them)

    /// The elements on the device's screen as the Simulator window reports them, in device points (`pointWidth` across).
    /// Empty when the window exposes nothing but its own controls.
    public static func elements(placement: Placement, pointWidth: Double) -> DeviceUISnapshot? {
        guard AXIsProcessTrusted(), let pid = simulatorPID(), placement.screen.width > 0 else { return nil }
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 2)
        let scale = pointWidth / Double(placement.screen.width)
        var nodes: [DeviceUINode] = []
        var visited = 0
        func walk(_ element: AXUIElement, depth: Int) {
            guard depth <= 14, visited < 1500 else { return }
            for child in elements(element, kAXChildrenAttribute) {
                visited += 1
                var kept = false
                if let rect = frame(child), placement.screen.insetBy(dx: -1, dy: -1).contains(rect),
                   rect.width * rect.height < placement.screen.width * placement.screen.height * 0.95 {
                    let role = (string(child, kAXRoleAttribute) ?? "AXUnknown").replacingOccurrences(of: "AX", with: "")
                    let label = string(child, kAXDescriptionAttribute) ?? string(child, kAXTitleAttribute) ?? ""
                    let value = string(child, kAXValueAttribute) ?? ""
                    if !label.isEmpty || !value.isEmpty || ["Button", "TextField", "Link", "CheckBox"].contains(role) {
                        var flags = Set<String>()
                        if ["Button", "Link", "CheckBox", "MenuItem"].contains(role) { flags.insert("clickable") }
                        if ["TextField", "TextArea", "SearchField"].contains(role) { flags.insert("editable") }
                        let local = DeviceRect(x: Double(rect.minX - placement.screen.minX) * scale,
                                               y: Double(rect.minY - placement.screen.minY) * scale,
                                               width: Double(rect.width) * scale, height: Double(rect.height) * scale)
                        nodes.append(DeviceUINode(ref: nodes.count + 1, depth: depth, kind: role,
                                                  text: flags.contains("editable") ? value : label,
                                                  detail: flags.contains("editable") ? label : (value == label ? "" : value),
                                                  frame: local, flags: flags))
                        kept = true
                    }
                }
                walk(child, depth: kept ? depth + 1 : depth)
            }
        }
        for window in elements(app, kAXWindowsAttribute) { walk(window, depth: 0) }
        guard !nodes.isEmpty else { return nil }
        return DeviceUISnapshot(nodes: nodes, width: pointWidth,
                                height: pointWidth * Double(placement.screen.height / placement.screen.width))
    }

    // MARK: Accessibility helpers

    static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let list = value as? [AXUIElement] else { return [] }
        return list
    }

    static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        if let text = value as? String {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        if let number = value as? NSNumber { return number.stringValue }
        return nil
    }

    static func frame(_ element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, let sizeValue,
              CFGetTypeID(positionValue) == AXValueGetTypeID(), CFGetTypeID(sizeValue) == AXValueGetTypeID() else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        // swiftlint:disable:next force_cast
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &point),
              // swiftlint:disable:next force_cast
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
}

/// A device action that didn't work, with what to do about it.
public struct DeviceError: Error, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
}
