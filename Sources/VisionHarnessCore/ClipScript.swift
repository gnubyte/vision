import Foundation
import CoreGraphics

// MARK: - What record_video plays while it records
//
// A game that only moves when W is held can't be shown by watching it. So `record_video` takes a list of timed key
// presses, holds, clicks and drags. This reads that list (the way a model writes it, which is not always the way the
// tool describes it) and turns it into a timeline of single events: key down, key up, mouse down, move, mouse up. A
// timeline rather than a list of steps, because keys overlap: jumping while running is Space inside a held W.
//
// Nothing here presses anything (see `ClipPlayer`), and everything is read before the first key goes down: a list with
// one bad key in it plays none of them.

struct ClipScript: Sendable, Equatable {
    /// The longest clip, and so the latest anything in it can happen.
    static let longest = 20.0
    /// A moment before the first action, so the clip shows what it started from.
    static let lead = 0.5
    /// Between two actions when the list gives no times.
    static let gap = 0.3
    /// How long a key is down when no hold is given. (A game reads its keys once a frame: a press shorter than a frame
    /// can go by unseen.)
    static let tapHold = 0.08
    static let dragSeconds = 0.4

    /// A position, measured the way `mouse` measures them.
    struct Spot: Sendable, Equatable {
        var x: Double
        var y: Double
        var space: CaptureGeometry.Space
    }

    enum Button: String, Sendable, Equatable { case left, right, middle }

    enum What: Sendable, Equatable {
        /// Keys pressed together, as they were written ("w", "cmd+s", "shift").
        case keys([String])
        case click(Spot, Button, count: Int)
        case drag(from: Spot, to: Spot, Button)
    }

    struct Item: Sendable, Equatable {
        /// Seconds after the recording began.
        var at: Double
        /// How long the key or the button is held, or how long a drag takes.
        var hold: Double
        var what: What

        var end: Double { at + hold }
    }

    struct Problem: Error, Sendable, Equatable { var message: String }

    var items: [Item] = []

    var isEmpty: Bool { items.isEmpty }
    /// When the last action is over (0 without any).
    var end: Double { items.map(\.end).max() ?? 0 }
    var hasKeys: Bool { items.contains { if case .keys = $0.what { true } else { false } } }
    var hasMouse: Bool { items.contains { if case .keys = $0.what { false } else { true } } }

    // MARK: Reading it

    /// The `actions` argument. An array of objects is what the tool asks for; one object, a list of plain key names,
    /// and the same as text are read too.
    static func parse(_ raw: Any?) -> Result<ClipScript, Problem> {
        guard let raw, !(raw is NSNull) else { return .success(ClipScript()) }
        var list: [Any]
        if let array = raw as? [Any] {
            list = array
        } else if let one = raw as? [String: Any] {
            list = [one]
        } else if let text = (raw as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) {
            if text.isEmpty { return .success(ClipScript()) }
            if text.hasPrefix("[") || text.hasPrefix("{") {
                guard let data = text.data(using: .utf8), let inner = try? JSONSerialization.jsonObject(with: data) else {
                    return .failure(Problem(message: "can't read actions: \(form)"))
                }
                return parse(inner)
            }
            list = [text]
        } else {
            return .failure(Problem(message: "can't read actions: \(form)"))
        }

        var script = ClipScript()
        var next = lead
        for (index, entry) in list.enumerated() {
            switch item(entry, number: index + 1, next: next) {
            case .failure(let problem): return .failure(problem)
            case .success(let item):
                script.items.append(item)
                next = item.end + gap
            }
        }
        return .success(script)
    }

    static let form = #"give a list like [{"at":0.5,"key":"w","hold":2},{"at":1,"key":"space"},{"at":3,"x":400,"y":300}]"#

    private static func item(_ entry: Any, number: Int, next: Double) -> Result<Item, Problem> {
        let fields: [String: Any]
        if let object = entry as? [String: Any] {
            fields = object
        } else if let key = entry as? String {
            fields = ["key": key]
        } else {
            return .failure(Problem(message: "can't read action \(number): \(form)"))
        }

        let at = seconds(fields, ["at", "time", "t", "start"]) ?? next
        guard at.isFinite, at < longest else {
            return .failure(Problem(message: "action \(number) is at \(CaptureGeometry.number(min(at, 9_999), places: 1)) s, and a clip is at most \(Int(longest)) s long"))
        }
        let given = seconds(fields, ["hold", "duration", "hold_seconds", "seconds", "for"])
        let what: What
        var usual = tapHold
        if let names = keyNames(fields), !names.isEmpty {
            what = .keys(names)
        } else if let from = position(fields, x: "x", y: "y", whole: ["click", "position", "from"]) {
            guard let space = CaptureGeometry.Space(named: fields["coordinates"] as? String) else {
                return .failure(Problem(message: "action \(number): coordinates must be \"picture\", \"normalized\" or \"screen\""))
            }
            let button = Button(rawValue: ((fields["button"] as? String) ?? "left").lowercased()) ?? .left
            let start = Spot(x: from.0, y: from.1, space: space)
            if let to = position(fields, x: "to_x", y: "to_y", whole: ["to"]) {
                what = .drag(from: start, to: Spot(x: to.0, y: to.1, space: space), button)
                usual = dragSeconds
            } else {
                let count = min(2, max(1, amount(fields["clicks"]) ?? 1))
                what = .click(start, button, count: Int(count))
            }
        } else {
            return .failure(Problem(message: "action \(number) needs a key, or x and y: \(form)"))
        }
        let start = max(0, at)
        let hold = min(max(given ?? usual, 0.03), longest - start)
        return .success(Item(at: start, hold: hold, what: what))
    }

    private static func keyNames(_ fields: [String: Any]) -> [String]? {
        for name in ["key", "keys", "press"] {
            if let one = fields[name] as? String {
                // (A lone space is the space bar, not nothing.)
                return one == " " ? ["space"] : one.trimmingCharacters(in: .whitespaces).isEmpty ? nil : [one]
            }
            if let several = fields[name] as? [Any] {
                return several.compactMap { $0 as? String }.map { $0 == " " ? "space" : $0 }
                    .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            }
        }
        return nil
    }

    /// A position given as two fields, or as one ({"x":1,"y":2}, [1, 2] or "1,2").
    private static func position(_ fields: [String: Any], x: String, y: String, whole: [String]) -> (Double, Double)? {
        func onScreen(_ value: Double) -> Bool { value >= 0 && value < 100_000 }
        if let px = amount(fields[x]), let py = amount(fields[y]), onScreen(px), onScreen(py) { return (px, py) }
        for name in whole {
            var pair: [Double] = []
            if let object = fields[name] as? [String: Any], let px = amount(object["x"]), let py = amount(object["y"]) {
                pair = [px, py]
            } else if let list = fields[name] as? [Any] {
                pair = list.compactMap { amount($0) }
            } else if let text = fields[name] as? String {
                pair = text.split(separator: ",").compactMap { amount(String($0)) }
            }
            if pair.count == 2, onScreen(pair[0]), onScreen(pair[1]) { return (pair[0], pair[1]) }
        }
        return nil
    }

    /// The first of these fields that holds a time, in seconds ("1.5", "1.5s" and 1.5 are the same). A name with _ms
    /// after it is in milliseconds.
    private static func seconds(_ fields: [String: Any], _ names: [String]) -> Double? {
        for name in names {
            if let value = amount(fields[name]) { return value }
            if let value = amount(fields[name + "_ms"]) { return value / 1000 }
        }
        return nil
    }

    /// A number, also when it was written as text.
    static func amount(_ value: Any?) -> Double? {
        if let number = value as? Double, number.isFinite { return number }
        if let number = value as? Int { return Double(number) }
        guard var text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return nil }
        if text.hasSuffix("ms"), let number = Double(text.dropLast(2).trimmingCharacters(in: .whitespaces)) {
            return number / 1000
        }
        if text.hasSuffix("s") { text = String(text.dropLast()).trimmingCharacters(in: .whitespaces) }
        guard let number = Double(text), number.isFinite else { return nil }
        return number
    }

    // MARK: Keys

    /// One key as it is pressed: its code, and the modifiers that go down with it.
    struct Press: Sendable, Equatable {
        var combo: KeyboardTool.ResolvedCombo
        /// The key is itself a modifier (Shift held to run).
        var isModifier = false
    }

    /// The keys that are modifiers when pressed on their own: kVK_Command, kVK_Shift, kVK_Option, kVK_Control.
    static func modifier(_ name: String) -> Press? {
        var combo: KeyboardTool.ResolvedCombo
        switch name.trimmingCharacters(in: .whitespaces).lowercased() {
        case "cmd", "command", "⌘":
            combo = .init(code: 0x37)
            combo.cmd = true
        case "shift", "⇧":
            combo = .init(code: 0x38)
            combo.shift = true
        case "alt", "option", "opt", "⌥":
            combo = .init(code: 0x3A)
            combo.alt = true
        case "ctrl", "control", "⌃":
            combo = .init(code: 0x3B)
            combo.ctrl = true
        default: return nil
        }
        return Press(combo: combo, isModifier: true)
    }

    /// The keys a name stands for: one key ("w", "cmd+s", "shift"), or several held together ("w+d", "shift+w+space").
    static func presses(_ name: String) -> Result<[Press], Problem> {
        if let alone = modifier(name) { return .success([alone]) }
        let whole = KeyboardTool.resolve(name)
        if case .success(let combo) = whole { return .success([Press(combo: combo)]) }
        // "w+d" is no shortcut: two keys at once.
        let parts = name.split(separator: "+").map(String.init)
        if parts.count > 1 {
            var several: [Press] = []
            for part in parts {
                if let held = modifier(part) {
                    several.append(held)
                } else if case .success(let combo) = KeyboardTool.resolve(part) {
                    several.append(Press(combo: combo))
                } else {
                    several = []
                    break
                }
            }
            if !several.isEmpty { return .success(several) }
        }
        if case .failure(let error) = whole { return .failure(Problem(message: error.message)) }
        return .failure(Problem(message: "unknown key '\(name)'"))
    }

    // MARK: The timeline

    /// One thing that happens at one moment.
    enum Event: Sendable, Equatable {
        case keyDown(Press)
        case keyUp(Press)
        case mouseMove(CGPoint)
        case mouseDown(CGPoint, Button, click: Int)
        case mouseDrag(CGPoint, Button)
        case mouseUp(CGPoint, Button, click: Int)
    }

    struct Cue: Sendable, Equatable {
        var at: Double
        var event: Event
    }

    /// Every event of the script in the order it happens. `place` says where on the screen a position is.
    func cues(place: (Spot) -> Result<CGPoint, Problem>) -> Result<[Cue], Problem> {
        var cues: [Cue] = []
        for item in items {
            switch item.what {
            case .keys(let names):
                var pressed: [Press] = []
                for name in names {
                    switch Self.presses(name) {
                    case .failure(let problem): return .failure(problem)
                    case .success(let keys): pressed += keys
                    }
                }
                cues += pressed.map { Cue(at: item.at, event: .keyDown($0)) }
                cues += pressed.reversed().map { Cue(at: item.end, event: .keyUp($0)) }
            case .click(let spot, let button, let count):
                let point: CGPoint
                switch place(spot) {
                case .failure(let problem): return .failure(problem)
                case .success(let found): point = found
                }
                var at = item.at
                cues.append(Cue(at: at, event: .mouseMove(point)))
                for click in 1...max(1, count) {
                    at += 0.03
                    cues.append(Cue(at: at, event: .mouseDown(point, button, click: click)))
                    // (Only the last click of a double click can be held.)
                    at += click == count ? item.hold : 0.05
                    cues.append(Cue(at: at, event: .mouseUp(point, button, click: click)))
                }
            case .drag(let from, let to, let button):
                let start: CGPoint, end: CGPoint
                switch place(from) {
                case .failure(let problem): return .failure(problem)
                case .success(let found): start = found
                }
                switch place(to) {
                case .failure(let problem): return .failure(problem)
                case .success(let found): end = found
                }
                cues.append(Cue(at: item.at, event: .mouseMove(start)))
                cues.append(Cue(at: item.at + 0.03, event: .mouseDown(start, button, click: 1)))
                // Sixty moves a second, as a hand's drag arrives.
                let steps = max(4, Int(item.hold * 60))
                for step in 1...steps {
                    let part = Double(step) / Double(steps)
                    let x = Double(start.x) + (Double(end.x) - Double(start.x)) * part
                    let y = Double(start.y) + (Double(end.y) - Double(start.y)) * part
                    cues.append(Cue(at: item.at + 0.03 + item.hold * part, event: .mouseDrag(CGPoint(x: x, y: y), button)))
                }
                cues.append(Cue(at: item.at + 0.05 + item.hold, event: .mouseUp(end, button, click: 1)))
            }
        }
        // In order of time, and as written where two are at the same moment.
        let ordered = cues.enumerated().sorted { a, b in
            a.element.at != b.element.at ? a.element.at < b.element.at : a.offset < b.offset
        }
        return .success(ordered.map(\.element))
    }

    /// The script as one line for the result: "w held 2 s at 0.5 s, space at 1 s, click (400,300) at 3 s".
    var line: String {
        items.map { item in
            let at = "at \(CaptureGeometry.number(item.at, places: 1)) s"
            switch item.what {
            case .keys(let names):
                let keys = names.joined(separator: " and ")
                return item.hold > 0.25 ? "\(keys) held \(CaptureGeometry.number(item.hold, places: 1)) s \(at)" : "\(keys) \(at)"
            case .click(let spot, _, let count):
                return "\(count > 1 ? "double-click" : "click") (\(CaptureGeometry.number(spot.x)),\(CaptureGeometry.number(spot.y))) \(at)"
            case .drag(let from, let to, _):
                return "drag (\(CaptureGeometry.number(from.x)),\(CaptureGeometry.number(from.y))) → (\(CaptureGeometry.number(to.x)),\(CaptureGeometry.number(to.y))) \(at)"
            }
        }.joined(separator: ", ")
    }
}
