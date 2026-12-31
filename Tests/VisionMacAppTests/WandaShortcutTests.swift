import XCTest
import AppKit
@testable import VisionMacApp
@testable import VisionHarnessCore

@MainActor
final class WandaShortcutTests: XCTestCase {
    private func key(_ character: String, _ code: UInt16, down: Bool, flags: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: down ? .keyDown : .keyUp, location: .zero, modifierFlags: flags,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: character, charactersIgnoringModifiers: character,
                         isARepeat: false, keyCode: code)!
    }

    func testOptionSpaceStartsAndReleasesExactlyOneHold() {
        let controller = WandaShortcutController()
        var states: [Bool] = []
        controller.configure(hold: .defaultHoldToTalk, mute: .defaultMute,
                             onHoldChanged: { states.append($0) }, onMute: {})
        _ = controller.handle(key(" ", 49, down: true, flags: .option))
        _ = controller.handle(key(" ", 49, down: true, flags: .option)) // another physical press is harmless while held
        _ = controller.handle(key(" ", 49, down: false, flags: .option))
        XCTAssertEqual(states, [true, false])
        XCTAssertFalse(controller.isHoldingForTesting)
        controller.stop()
    }

    func testControlOptionMTogglesMuteAndDoesNotConflictWithMemoryShortcut() {
        let controller = WandaShortcutController()
        var mutes = 0
        controller.configure(hold: .defaultHoldToTalk, mute: .defaultMute,
                             onHoldChanged: { _ in }, onMute: { mutes += 1 })
        _ = controller.handle(key("m", 46, down: true, flags: [.control, .option]))
        _ = controller.handle(key("m", 46, down: true, flags: [.command, .shift]))
        XCTAssertEqual(mutes, 1)
        controller.stop()
    }
}
