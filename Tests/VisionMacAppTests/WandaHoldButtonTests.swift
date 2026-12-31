import XCTest
import AppKit
@testable import VisionMacApp

@MainActor
final class WandaHoldButtonTests: XCTestCase {
    func testNativeMouseDownAndUpDriveOneHoldAndCancellationDoesNotDuplicate() {
        let button = WandaHoldNSButton()
        var states: [Bool] = []
        button.onChange = { states.append($0) }
        XCTAssertNil(button.target, "no default click action competes with hold events")
        button.mouseDown(with: NSEvent())
        XCTAssertEqual(states, [true])
        button.mouseUp(with: NSEvent())
        XCTAssertEqual(states, [true, false])
        button.mouseDown(with: NSEvent())
        button.cancelHold()
        button.cancelHold()
        XCTAssertEqual(states, [true, false, true, false])
    }
}
