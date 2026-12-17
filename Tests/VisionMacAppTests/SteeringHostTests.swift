import XCTest
import AppKit
@testable import VisionMacApp
@testable import VisionHarnessCore

/// What the chat shows of messages sent while the agent works, the composer's history keys, the context meter, and
/// the remembered layout.
@MainActor
final class SteeringHostTests: XCTestCase {

    // MARK: Messages sent while the agent works

    func testAMessageSentWhileWorkingStaysUnderTheWorkUntilTheAgentReadsIt() {
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        vm.appendMessage(.user, "Add a totals row")
        vm.appendSteer(id: "m1", text: "Keep the old column order")
        XCTAssertEqual(vm.waitingSteers, 1)

        // The agent carries on with the step it was on: its rows go above the waiting message.
        vm.startTool(id: "t1", name: "read_file", preview: "report.py")
        vm.appendDelta("Reading the report")
        XCTAssertEqual(vm.entries.last?.id, "m1")
        XCTAssertEqual(vm.entries.last?.message?.steer, .waiting)
        XCTAssertNotEqual(vm.currentAnswerID, nil, "the reply in progress is not the waiting message")

        // Two messages read at once are one message, as the model got them.
        vm.appendSteer(id: "m2", text: "And the README")
        XCTAssertEqual(vm.waitingSteers, 2)
        XCTAssertEqual(vm.waitingSteerCount, 2, "kept as they come, for the status bar")
        XCTAssertEqual(vm.markSteersRead(ids: ["m1", "m2"]), "Keep the old column order\n\nAnd the README")
        XCTAssertEqual(vm.waitingSteers, 0)
        XCTAssertEqual(vm.waitingSteerCount, 0)
        XCTAssertEqual(vm.entries.filter { $0.message?.steer == .read }.map(\.id), ["m1"])
        XCTAssertFalse(vm.entries.contains { $0.id == "m2" })

        // What the agent says next comes under it.
        vm.endStreaming()
        vm.appendDelta("Keeping the columns")
        XCTAssertEqual(vm.entries.last?.message?.text, "Keeping the columns")
    }

    func testAStatusReplyGoesRightUnderTheQuestionAndTheWorkCarriesOnBelow() {
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        vm.appendMessage(.user, "Add a totals row")
        vm.startTool(id: "t1", name: "run_shell_command", preview: "swift test")
        vm.appendSteer(id: "q", text: "how's it going?")
        vm.appendSteer(id: "c", text: "and update the README")

        // Answered in full: the question is done and no longer waits for the agent.
        let reply = vm.answerSteer(id: "q", reply: "I'm running swift test, 2 min in.", relay: false)
        XCTAssertEqual(vm.entries.firstIndex { $0.id == reply }, vm.entries.firstIndex { $0.id == "q" }.map { $0 + 1 })
        XCTAssertEqual(vm.entries.first { $0.id == "q" }?.message?.steer, .answered)
        XCTAssertEqual(vm.waitingSteers, 1)

        // Acknowledged but still for the agent: it keeps waiting.
        vm.answerSteer(id: "c", reply: "I'll do that at my next step.", relay: true)
        XCTAssertEqual(vm.entries.first { $0.id == "c" }?.message?.steer, .waiting)
        XCTAssertEqual(vm.waitingSteers, 1)
        XCTAssertNil(vm.answerSteer(id: "gone", reply: "x", relay: false))
    }

    func testAMessageThatNeverReachedTheAgentIsTakenAway() {
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        vm.appendMessage(.user, "Add a totals row")
        vm.appendSteer(id: "m1", text: "one more thing")
        vm.note("Stopped.")
        vm.removeSteers(ids: ["m1"])
        XCTAssertEqual(vm.entries.compactMap { $0.message?.text }, ["Add a totals row", "Stopped."])
    }

    func testAWaitingMessageIsNeitherOnDiskNorSentAgainUntilRead() {
        let vm = SessionVM(id: "s", title: "Chat", cwd: nil)
        vm.appendMessage(.user, "Add a totals row")
        vm.appendMessage(.assistant, "On it.")
        vm.appendSteer(id: "m1", text: "Keep the old column order")
        XCTAssertEqual(AppTransport.logRows(for: vm.entries, sessionID: "s").map(\.kind), ["user", "assistant"])
        XCTAssertEqual(AppTransport.replayMessages(vm.entries).count, 2)

        vm.markSteersRead(ids: ["m1"])
        XCTAssertEqual(AppTransport.logRows(for: vm.entries, sessionID: "s").map(\.kind), ["user", "assistant", "user"])
        XCTAssertEqual(AppTransport.replayMessages(vm.entries).last?.content, "Keep the old column order")
    }

    // MARK: The composer's history keys

    func testTheHistoryKeysAreControlOrOptionCommandArrows() {
        func step(_ keyCode: UInt16, _ flags: NSEvent.ModifierFlags) -> Int? {
            let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                                         windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                                         isARepeat: false, keyCode: keyCode)
            return ComposerField.Coordinator.historyStep(event)
        }
        // (Arrow keys carry the function and numeric-pad flags of their own.)
        XCTAssertEqual(step(126, [.control, .function, .numericPad]), 1)
        XCTAssertEqual(step(125, [.control, .function, .numericPad]), -1)
        XCTAssertEqual(step(126, [.option, .command, .function, .numericPad]), 1)
        XCTAssertEqual(step(125, [.option, .command]), -1)
        XCTAssertNil(step(126, [.function, .numericPad]), "a plain arrow moves the caret")
        XCTAssertNil(step(126, [.command, .function]), "⌘↑ goes to the top")
        XCTAssertNil(step(126, [.control, .shift, .function]))
        XCTAssertNil(step(0, .control), "not an arrow")
        XCTAssertNil(ComposerField.Coordinator.historyStep(nil))
    }

    // MARK: The context meter

    func testTheContextMeterReadsTheWayWindowsAreNamed() {
        XCTAssertEqual(ContextGaugeView.short(262_144), "256K")
        XCTAssertEqual(ContextGaugeView.short(131_072), "128K")
        XCTAssertEqual(ContextGaugeView.short(41_984), "41K")
        XCTAssertEqual(ContextGaugeView.short(1_000_000), "1M")
        XCTAssertEqual(ContextGaugeView.short(1_048_576), "1M")
        XCTAssertEqual(ContextGaugeView.short(900), "900")
        XCTAssertEqual(ContextGaugeView.percent(used: 107_479, limit: 262_144), "41%")
        XCTAssertEqual(ContextGaugeView.percent(used: 100, limit: 262_144), "<1%")
        XCTAssertEqual(ContextGaugeView.percent(used: 0, limit: 262_144), "0%")
        XCTAssertEqual(ContextGaugeView.level(0.69), .roomy)
        XCTAssertEqual(ContextGaugeView.level(0.70), .filling)
        XCTAssertEqual(ContextGaugeView.level(0.89), .filling)
        XCTAssertEqual(ContextGaugeView.level(0.90), .full)
    }

    // MARK: The layout

    func testCodeModeOpensOnTheConversationAndTheLayoutIsRemembered() throws {
        let defaults = throwawayDefaults("SteeringHostTests").defaults
        let config = AppConfig(defaults: defaults, secrets: MemorySecretStore())
        XCTAssertEqual(config.windowLayout, .focus)
        XCTAssertEqual(config.editorPane, .hidden)
        XCTAssertFalse(CodeWorkspace().showTree)

        config.windowLayout = .vscode
        let again = AppConfig(defaults: defaults, secrets: MemorySecretStore())
        XCTAssertEqual(again.windowLayout, .vscode)
    }

    func testTheCaretIsCountedFromOne() {
        let text = "let a = 1\nlet b = 2\n"
        XCTAssertEqual(EditorBuffer.Caret.at(0, in: text), .init(line: 1, column: 1))
        XCTAssertEqual(EditorBuffer.Caret.at(4, in: text), .init(line: 1, column: 5))
        XCTAssertEqual(EditorBuffer.Caret.at(10, in: text), .init(line: 2, column: 1))
        XCTAssertEqual(EditorBuffer.Caret.at(14, in: text), .init(line: 2, column: 5))
        XCTAssertEqual(EditorBuffer.Caret.at(999, in: text), .init(line: 3, column: 1), "past the end is the end")
    }
}
