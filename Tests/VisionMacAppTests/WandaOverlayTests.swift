import XCTest
@testable import VisionMacApp

/// The overlay's wording and lifecycle are pure state transitions: these tests need no screen, window, microphone, or
/// accessibility permission.
@MainActor
final class WandaOverlayTests: XCTestCase {
    private func presentation(_ state: WandaOverlayState,
                              file: StaticString = #filePath,
                              line: UInt = #line) throws -> WandaOverlayPresentation {
        var model = WandaOverlayModel()
        model.update(state)
        XCTAssertTrue(model.isVisible, file: file, line: line)
        return try XCTUnwrap(model.presentation, file: file, line: line)
    }

    func testInitiallyHiddenAndIdleIgnoresStaleActivity() {
        var model = WandaOverlayModel()
        XCTAssertFalse(model.isVisible)
        XCTAssertNil(model.presentation)

        model.update(WandaOverlayState(phase: .idle, action: "Mouse was running", toolName: "mouse"))
        XCTAssertEqual(model.state, .hidden)
        XCTAssertFalse(model.isVisible)
        XCTAssertNil(model.presentation)
    }

    func testListeningHasVisibleVoiceLabelAndStopControl() throws {
        let shown = try presentation(.listening())
        XCTAssertEqual(shown.phase, .listening)
        XCTAssertEqual(shown.title, "Wanda is listening")
        XCTAssertEqual(shown.detail, "Speak naturally · pause to send")
        XCTAssertEqual(shown.symbolName, "waveform")
        XCTAssertEqual(shown.control, .stopListening)
        XCTAssertEqual(shown.control.title, "Stop Listening")
        XCTAssertFalse(shown.isControlling)
    }

    func testSpeakingHasVisibleVoiceLabelAndInterruptControl() throws {
        let shown = try presentation(.speaking())
        XCTAssertEqual(shown.phase, .speaking)
        XCTAssertEqual(shown.title, "Wanda is speaking")
        XCTAssertEqual(shown.detail, "Interrupt to take back control")
        XCTAssertEqual(shown.symbolName, "speaker.wave.2.fill")
        XCTAssertEqual(shown.control, .interrupt)
        XCTAssertEqual(shown.control.title, "Interrupt")
        XCTAssertFalse(shown.isControlling)
    }

    func testVoicePhasesUseSuppliedStatusButNeverStaleToolIdentity() throws {
        let listening = try presentation(WandaOverlayState(phase: .listening,
                                                           action: "Listening on this Mac",
                                                           toolName: "mouse"))
        XCTAssertEqual(listening.detail, "Listening on this Mac")
        XCTAssertFalse(listening.isControlling)

        let speaking = try presentation(.speaking("Reading the reply aloud"))
        XCTAssertEqual(speaking.detail, "Reading the reply aloud")
        XCTAssertFalse(speaking.isControlling)
    }

    func testGeneralWorkIsVisibleWithoutClaimingComputerControl() throws {
        let shown = try presentation(.working(action: "Connecting to the model…"))
        XCTAssertEqual(shown.phase, .working)
        XCTAssertEqual(shown.title, "Wanda is working")
        XCTAssertEqual(shown.detail, "Connecting to the model…")
        XCTAssertEqual(shown.symbolName, "sparkles")
        XCTAssertEqual(shown.control, .stop)
        XCTAssertEqual(shown.control.title, "Stop")
        XCTAssertFalse(shown.isControlling)
    }

    func testToolWorkAnnouncesControlAndUsesTheTranscriptsToolVocabulary() throws {
        let shown = try presentation(.working(toolName: "mouse", action: "Clicking the Save button"))
        XCTAssertEqual(shown.title, "Wanda is controlling your Mac")
        XCTAssertEqual(shown.detail, "Mouse · Clicking the Save button")
        XCTAssertEqual(shown.symbolName, Theme.toolIcon("mouse"))
        XCTAssertEqual(shown.control, .stop)
        XCTAssertTrue(shown.isControlling)
        XCTAssertEqual(shown.accessibilityText,
                       "Wanda is controlling your Mac. Mouse · Clicking the Save button")
    }

    func testToolNameAloneStillIdentifiesTheCurrentAction() throws {
        let shown = try presentation(.working(toolName: "run_shell_command"))
        XCTAssertEqual(shown.title, "Wanda is controlling your Mac")
        XCTAssertEqual(shown.detail, "Run")
        XCTAssertEqual(shown.symbolName, "terminal")
        XCTAssertTrue(shown.isControlling)
    }

    func testUnknownToolNamesRemainVisibleRatherThanDisappearing() throws {
        let shown = try presentation(.working(toolName: "custom_computer_action"))
        XCTAssertEqual(shown.title, "Wanda is controlling your Mac")
        XCTAssertEqual(shown.detail, "custom_computer_action")
        XCTAssertEqual(shown.symbolName, "wrench.and.screwdriver")
    }

    func testBlankFieldsAreTrimmedAndCannotCreateAFalseControlState() throws {
        let blank = try presentation(.working(toolName: " \n ", action: "\t\n"))
        XCTAssertEqual(blank.title, "Wanda is working")
        XCTAssertEqual(blank.detail, "Working on your request…")
        XCTAssertFalse(blank.isControlling)

        let trimmed = try presentation(.working(toolName: "  keyboard\n", action: "  Typing a note  "))
        XCTAssertEqual(trimmed.title, "Wanda is controlling your Mac")
        XCTAssertEqual(trimmed.detail, "Keyboard · Typing a note")
    }

    func testHideIsAReducerTransitionAndALaterUpdateCanShowAgain() throws {
        var model = WandaOverlayModel()
        model.update(.working(toolName: "mouse", action: "Clicking"))
        XCTAssertTrue(model.isVisible)

        model.hide()
        XCTAssertEqual(model.state, .hidden)
        XCTAssertFalse(model.isVisible)
        XCTAssertNil(model.presentation)

        model.update(.speaking())
        XCTAssertTrue(model.isVisible)
        XCTAssertEqual(model.presentation?.title, "Wanda is speaking")
    }

    func testIdleUpdateHidesAnAlreadyVisiblePanel() {
        var model = WandaOverlayModel()
        model.update(.listening())
        XCTAssertTrue(model.isVisible)

        model.update(.hidden)
        XCTAssertFalse(model.isVisible)
        XCTAssertNil(model.presentation)
    }

    func testSuccessiveActivitySnapshotsReplaceRatherThanMergeDetails() throws {
        var model = WandaOverlayModel()
        model.update(.working(toolName: "mouse", action: "Clicking"))
        model.update(.working(toolName: "keyboard", action: "Typing"))
        let shown = try XCTUnwrap(model.presentation)
        XCTAssertEqual(shown.title, "Wanda is controlling your Mac")
        XCTAssertEqual(shown.detail, "Keyboard · Typing")
        XCTAssertFalse(shown.detail.contains("Mouse"))
        XCTAssertFalse(shown.detail.contains("Clicking"))
    }
}
