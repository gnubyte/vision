import XCTest
@testable import VisionHarnessCore

/// Voice input's text work: merging the recognizer's results, spacing at the caret, the spoken "send it", and markdown
/// made speakable for read-aloud.
final class DictationTextTests: XCTestCase {
    // MARK: Merging results

    func testPartialResultsReplaceEachOtherWithinATask() {
        var transcript = DictationTranscript()
        transcript.apply("fix the", generation: 1, isFinal: false)
        transcript.apply("fix the bug", generation: 1, isFinal: false)
        transcript.apply("Fix the bug in the parser", generation: 1, isFinal: false)
        XCTAssertEqual(transcript.text, "Fix the bug in the parser")
    }

    func testRevisionsKeepOnlyTheLatestWording() {
        var transcript = DictationTranscript()
        transcript.apply("I want to", generation: 1, isFinal: false)
        transcript.apply("I wanted two", generation: 1, isFinal: false)
        transcript.apply("I wanted to", generation: 1, isFinal: true)
        XCTAssertEqual(transcript.text, "I wanted to")
    }

    func testTasksJoinInOrderEvenWhenAFinalArrivesLate() {
        var transcript = DictationTranscript()
        transcript.apply("first part", generation: 1, isFinal: false)
        // The server's minute ran out: task 2 starts and reports before task 1's final result lands.
        transcript.apply("second", generation: 2, isFinal: false)
        transcript.apply("First part of it.", generation: 1, isFinal: true)
        transcript.apply("Second part.", generation: 2, isFinal: false)
        XCTAssertEqual(transcript.text, "First part of it. Second part.")
    }

    func testAFinishedTaskIgnoresStrayResults() {
        var transcript = DictationTranscript()
        transcript.apply("Done here.", generation: 1, isFinal: true)
        transcript.apply("", generation: 1, isFinal: false)
        XCTAssertEqual(transcript.text, "Done here.")
    }

    func testATaskThatStartsOverAfterAPauseKeepsWhatItHad() {
        var transcript = DictationTranscript()
        transcript.apply("Open the settings file and look at the timeout", generation: 1, isFinal: false)
        transcript.apply("Then", generation: 1, isFinal: false)
        transcript.apply("Then raise it", generation: 1, isFinal: false)
        XCTAssertEqual(transcript.text, "Open the settings file and look at the timeout Then raise it")
    }

    func testStartingOverNeedsAMuchShorterDifferentText() {
        XCTAssertFalse(DictationTranscript.startsOver(previous: "I want to go", next: "I wanted"))
        XCTAssertFalse(DictationTranscript.startsOver(previous: "hello there", next: "hello"))
        XCTAssertTrue(DictationTranscript.startsOver(previous: "a long sentence about many things", next: "Next"))
        XCTAssertFalse(DictationTranscript.startsOver(previous: "", next: "anything"))
        // A fresh start that happens to begin with the same word is still a fresh start.
        XCTAssertTrue(DictationTranscript.startsOver(previous: "I want to build an app that tracks habits.", next: "I also"))
        // A short text cut back to its first word is a revision.
        XCTAssertFalse(DictationTranscript.startsOver(previous: "Fix that", next: "Fix"))
    }

    func testAPauseThenTheSameFirstWordKeepsTheEarlierSentence() {
        var transcript = DictationTranscript()
        transcript.apply("I want to build an app that tracks habits.", generation: 1, isFinal: false)
        transcript.apply("I", generation: 1, isFinal: false)
        transcript.apply("I also want reminders", generation: 1, isFinal: false)
        XCTAssertEqual(transcript.text, "I want to build an app that tracks habits. I also want reminders")
    }

    func testEmptyResultsAddNothing() {
        var transcript = DictationTranscript()
        transcript.apply("  ", generation: 1, isFinal: false)
        XCTAssertTrue(transcript.isEmpty)
        transcript.apply("hello", generation: 2, isFinal: false)
        XCTAssertEqual(transcript.text, "hello")
    }

    // MARK: At the caret

    func testASpaceSeparatesDictationFromTypedWords() {
        XCTAssertEqual(DictationInsertion.spaced("then run it", after: "s"), " then run it")
        XCTAssertEqual(DictationInsertion.spaced("then run it", after: " "), "then run it")
        XCTAssertEqual(DictationInsertion.spaced("then run it", after: "\n"), "then run it")
        XCTAssertEqual(DictationInsertion.spaced("then run it", after: nil), "then run it")
        XCTAssertEqual(DictationInsertion.spaced(", please", after: "s"), ", please")
        XCTAssertEqual(DictationInsertion.spaced("quoted", after: "("), "quoted")
        XCTAssertEqual(DictationInsertion.spaced("", after: "s"), "")
    }

    func testTheRemainderAfterAnEditIsWhatWasntWrittenYet() {
        XCTAssertEqual(DictationInsertion.remainder(of: "one two three", after: ""), "one two three")
        XCTAssertEqual(DictationInsertion.remainder(of: "one two three", after: "one two"), "three")
        // The recognizer revised the last word already written: carry on after what still agrees.
        XCTAssertEqual(DictationInsertion.remainder(of: "one too three", after: "one two"), "too three")
        XCTAssertEqual(DictationInsertion.remainder(of: "one two, three", after: "one two."), ", three")
        XCTAssertEqual(DictationInsertion.remainder(of: "one two", after: "one two"), "")
    }

    // MARK: "Send it"

    func testSendPhrasesAtTheEndAreStripped() {
        XCTAssertEqual(VoiceCommand.strippingSend(from: "Fix the parser. Send it."), "Fix the parser.")
        XCTAssertEqual(VoiceCommand.strippingSend(from: "fix the parser send it"), "fix the parser")
        XCTAssertEqual(VoiceCommand.strippingSend(from: "Run the tests, send it now!"), "Run the tests")
        XCTAssertEqual(VoiceCommand.strippingSend(from: "Write a summary and send"), "Write a summary")
        XCTAssertEqual(VoiceCommand.strippingSend(from: "Explain this. Send."), "Explain this.")
        XCTAssertEqual(VoiceCommand.strippingSend(from: "Send it"), "")
        XCTAssertEqual(VoiceCommand.strippingSend(from: "send"), "")
    }

    func testOrdinaryEndingsArentCommands() {
        XCTAssertNil(VoiceCommand.strippingSend(from: "Draft an email to send"))
        XCTAssertNil(VoiceCommand.strippingSend(from: "Please resend"))
        XCTAssertNil(VoiceCommand.strippingSend(from: "Send it to Sam tomorrow"))
        XCTAssertNil(VoiceCommand.strippingSend(from: "What does godsend mean"))
        XCTAssertNil(VoiceCommand.strippingSend(from: ""))
    }

    // MARK: Speaking markdown

    func testCodeBlocksAreNotReadOut() {
        let reply = """
        Here's the fix:

        ```swift
        let x = 1
        print(x)
        ```

        That's it.
        """
        XCTAssertEqual(SpeechText.plain(fromMarkdown: reply), "Here's the fix:\n\n\(SpeechText.codeBlockNote)\n\nThat's it.")
    }

    func testAnUnfinishedFenceDropsTheRest() {
        XCTAssertEqual(SpeechText.plain(fromMarkdown: "Start\n```\ncode never closed"), "Start\n\(SpeechText.codeBlockNote)")
    }

    func testInlineMarkupIsReadAsWords() {
        XCTAssertEqual(SpeechText.plain(fromMarkdown: "Use **bold** and *care* with `make test`."),
                       "Use bold and care with make test.")
        XCTAssertEqual(SpeechText.plain(fromMarkdown: "See [the docs](https://example.com/docs) or https://example.com."),
                       "See the docs or link.")
        XCTAssertEqual(SpeechText.plain(fromMarkdown: "![diagram](a.png) shows it"), "diagram shows it")
        XCTAssertEqual(SpeechText.plain(fromMarkdown: "Keep snake_case_names and 2*3*4 as they are"),
                       "Keep snake_case_names and 2*3*4 as they are")
        XCTAssertEqual(SpeechText.plain(fromMarkdown: "~~old~~ new <br> line"), "old new line")
    }

    func testStructureBecomesSentences() {
        let reply = """
        ## Summary
        - first point
        - [x] done item
        1. numbered
        > quoted

        ---
        | Name | Size |
        |------|------|
        | a.txt | 3 KB |
        """
        XCTAssertEqual(SpeechText.plain(fromMarkdown: reply), """
        Summary.
        first point
        done item
        numbered
        quoted

        Name, Size.
        a.txt, 3 KB.
        """)
    }
}
