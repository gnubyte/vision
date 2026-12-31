import XCTest
@testable import VisionHarnessCore

final class WandaInputTests: XCTestCase {
    func testWakePhrasesParseNormalizeAndDeduplicate() {
        XCTAssertEqual(WandaInput.parseWakePhrases(" Hey Wanda, JARVIS; okay wanda\nhey wanda, computer "),
                       ["hey wanda", "jarvis", "okay wanda", "computer"])
        XCTAssertEqual(WandaInput.parseWakePhrases(" , ; \n"), [])
    }

    func testWakePhraseMatchingUsesWholePrefixWordsAndPunctuation() {
        let phrases = ["hey wanda", "jarvis", "computer"]
        XCTAssertEqual(WandaInput.hasWakePhrase("Hey Wanda, open Safari", phrases: phrases), "hey wanda")
        XCTAssertEqual(WandaInput.hasWakePhrase("JARVIS: what can you see?", phrases: phrases), "jarvis")
        XCTAssertNil(WandaInput.hasWakePhrase("wander around", phrases: phrases))
        XCTAssertNil(WandaInput.hasWakePhrase("please open Safari", phrases: phrases))
        XCTAssertEqual(WandaInput.removeWakePhrase("Hey Wanda, open Safari", phrase: "hey wanda"), "open Safari")
        XCTAssertEqual(WandaInput.removeWakePhrase("JARVIS: what can you see?", phrase: "jarvis"), "what can you see?")
    }

    func testShortcutDisplayAndValidation() {
        XCTAssertEqual(WandaInput.Shortcut.defaultHoldToTalk.display, "⌥Space")
        XCTAssertEqual(WandaInput.Shortcut.defaultMute.display, "⌃⌥M")
        XCTAssertTrue(WandaInput.Shortcut.defaultHoldToTalk.isValid)
        XCTAssertTrue(WandaInput.Shortcut.defaultMute.isValid)
        XCTAssertFalse(WandaInput.Shortcut(key: "m").isValid)
        XCTAssertFalse(WandaInput.Shortcut(key: "m", command: true, shift: true).isValid,
                       "Memory & Skills' shortcut cannot be taken over by Wanda")
        XCTAssertTrue(WandaInput.Shortcut(key: "f6").isValid)
    }

    func testShortcutRoundTripKeepsEveryModifier() throws {
        let shortcut = WandaInput.Shortcut(key: "t", command: true, option: true, control: true, shift: true)
        let decoded = try JSONDecoder().decode(WandaInput.Shortcut.self, from: JSONEncoder().encode(shortcut))
        XCTAssertEqual(decoded, shortcut)
    }
}
