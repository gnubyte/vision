import AppKit
import SwiftUI
import VisionHarnessCore

/// Native press/release handling for Wanda's hold-to-talk and mute bindings. The app monitor always works while Vision
/// is focused. A global monitor supplements it where macOS permits event taps; losing either app focus or the monitor
/// ends a hold, so the microphone can never be left held accidentally.
@MainActor
final class WandaShortcutController {
    static let shared = WandaShortcutController()
    init() {}

    @ObservationIgnored private var shortcut: WandaInput.Shortcut = .defaultHoldToTalk
    @ObservationIgnored private var muteShortcut: WandaInput.Shortcut = .defaultMute
    @ObservationIgnored private var onHoldChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored private var onMute: (@MainActor () -> Void)?
    @ObservationIgnored private var local: Any?
    @ObservationIgnored private var global: Any?
    @ObservationIgnored private var held = false
    var isHoldingForTesting: Bool { held }
    @ObservationIgnored private var lastFlags = NSEvent.modifierFlags

    func configure(hold: WandaInput.Shortcut, mute: WandaInput.Shortcut,
                   onHoldChanged: @escaping @MainActor (Bool) -> Void,
                   onMute: @escaping @MainActor () -> Void) {
        shortcut = hold
        muteShortcut = mute
        self.onHoldChanged = onHoldChanged
        self.onMute = onMute
        if local == nil {
            local = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                guard let self else { return event }
                return self.handle(event) ? nil : event
            }
        }
        if global == nil {
            global = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { [weak self] event in
                self?.handle(event)
            }
        }
    }

    func endHold() {
        guard held else { return }
        held = false
        onHoldChanged?(false)
    }

    func stop() {
        endHold()
        if let local { NSEvent.removeMonitor(local) }
        if let global { NSEvent.removeMonitor(global) }
        local = nil
        global = nil
    }

    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        if event.type == .flagsChanged {
            // Modifier-only holds (e.g. Option) have no keyDown. Match them here, but do not interfere with unrelated flags.
            let matched = matches(shortcut, event: event, modifierOnly: true)
            let ownModifierChanged = (event.keyCode == 58 || event.keyCode == 61) && shortcut.option
                || (event.keyCode == 55 || event.keyCode == 54) && shortcut.command
                || (event.keyCode == 59 || event.keyCode == 62) && shortcut.control
                || (event.keyCode == 56 || event.keyCode == 60) && shortcut.shift
            if held, !matched { endHold() }
            else if matched, !held, ownModifierChanged {
                held = true
                onHoldChanged?(true)
            }
            lastFlags = event.modifierFlags
            return false
        }
        let key = Self.keyName(event)
        if event.type == .keyDown, key == muteShortcut.key, matches(muteShortcut, event: event), !event.isARepeat {
            onMute?()
            return true
        }
        if event.type == .keyDown, key == shortcut.key, matches(shortcut, event: event), !event.isARepeat {
            if !held { held = true; onHoldChanged?(true) }
            return true
        }
        if event.type == .keyUp, key == shortcut.key {
            let wasHeld = held
            endHold()
            return wasHeld
        }
        return false
    }

    private func matches(_ binding: WandaInput.Shortcut, event: NSEvent, modifierOnly: Bool = false) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let command = flags.contains(.command)
        let option = flags.contains(.option)
        let control = flags.contains(.control)
        let shift = flags.contains(.shift)
        if modifierOnly && Self.keyName(event) != binding.key { return false }
        return command == binding.command && option == binding.option && control == binding.control && shift == binding.shift
    }

    private static func keyName(_ event: NSEvent) -> String {
        if let name = event.charactersIgnoringModifiers?.lowercased(), !name.isEmpty {
            switch name {
            case " ": return "space"
            case "\r", "\n": return "return"
            case "\t": return "tab"
            case "\u{1b}": return "escape"
            default:
                if let character = name.first, character.isLetter || character.isNumber { return name }
            }
        }
        if let name = event.characters?.lowercased(), name == " " { return "space" }
        let functionKeys: [UInt16: String] = [122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6",
                                               98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
                                               126: "up", 125: "down", 123: "left", 124: "right"]
        return functionKeys[event.keyCode] ?? ""
    }
}

/// A small AppKit control for capturing a shortcut without putting literal characters into a text field.
final class WandaShortcutRecorder: NSView {
    var onChange: (@MainActor (WandaInput.Shortcut) -> Void)?
    private(set) var value: WandaInput.Shortcut
    private let field = NSTextField(labelWithString: "")
    private let button = NSButton(title: "Record", target: nil, action: nil)
    private var recording = false

    init(value: WandaInput.Shortcut) {
        self.value = value
        super.init(frame: NSRect(x: 0, y: 0, width: 180, height: 25))
        field.stringValue = value.display
        field.alignment = .center
        field.isBezeled = true
        field.isEditable = false
        field.translatesAutoresizingMaskIntoConstraints = false
        button.target = self
        button.action = #selector(toggle)
        button.bezelStyle = .rounded
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(field)
        addSubview(button)
        NSLayoutConstraint.activate([
            field.leadingAnchor.constraint(equalTo: leadingAnchor),
            field.topAnchor.constraint(equalTo: topAnchor),
            field.bottomAnchor.constraint(equalTo: bottomAnchor),
            field.widthAnchor.constraint(equalToConstant: 88),
            button.leadingAnchor.constraint(equalTo: field.trailingAnchor, constant: 7),
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    required init?(coder: NSCoder) { nil }

    @objc private func toggle() {
        recording.toggle()
        button.title = recording ? "Press keys" : "Record"
        if recording { window?.makeFirstResponder(self) }
        else { field.stringValue = value.display }
    }

    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        guard recording else { super.keyDown(with: event); return }
        guard let key = keyName(event) else { NSSound.beep(); return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let binding = WandaInput.Shortcut(key: key,
                                         command: flags.contains(.command), option: flags.contains(.option),
                                         control: flags.contains(.control), shift: flags.contains(.shift))
        guard binding.isValid else { NSSound.beep(); return }
        value = binding
        field.stringValue = binding.display
        onChange?(binding)
        recording = false
        button.title = "Record"
    }

    private func keyName(_ event: NSEvent) -> String? {
        guard let raw = event.charactersIgnoringModifiers?.lowercased(), !raw.isEmpty else { return nil }
        if raw == " " { return "space" }
        if raw == "\r" || raw == "\n" { return "return" }
        if raw == "\t" { return "tab" }
        if raw == "\u{1b}" { return "escape" }
        if raw.first?.isLetter == true || raw.first?.isNumber == true { return raw }
        return nil
    }
}

struct WandaShortcutField: NSViewRepresentable {
    let value: WandaInput.Shortcut
    let onChange: @MainActor (WandaInput.Shortcut) -> Void

    func makeNSView(context: Context) -> WandaShortcutRecorder {
        let recorder = WandaShortcutRecorder(value: value)
        recorder.onChange = onChange
        return recorder
    }

    func updateNSView(_ recorder: WandaShortcutRecorder, context: Context) {
        recorder.onChange = onChange
    }
}
