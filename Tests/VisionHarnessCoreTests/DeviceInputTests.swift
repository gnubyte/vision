import XCTest
@testable import VisionHarnessCore

/// Typing and keys as each device takes them.
final class DeviceInputTests: XCTestCase {

    // MARK: Android typing

    func testSpacesAreTypedAsPercentS() {
        let plan = DeviceInput.androidTyping("hi there")
        XCTAssertEqual(plan.commands, ["input text 'hi%sthere'"])
        XCTAssertEqual(plan.typed, "hi there")
        XCTAssertNil(plan.replaced)
        XCTAssertNil(plan.dropped)
    }

    func testAQuoteStaysInsideTheShellWord() {
        XCTAssertEqual(DeviceInput.androidTyping("it's").commands, [#"input text 'it'\''s'"#])
        XCTAssertEqual(DeviceInput.shellQuote("a'b"), #"'a'\''b'"#)
        XCTAssertEqual(DeviceInput.shellQuote("$(rm -rf /) `x` ; | &"), "'$(rm -rf /) `x` ; | &'")
    }

    func testALiteralPercentSIsSplitSoItIsntASpace() {
        XCTAssertEqual(DeviceInput.androidTyping("100%s off").commands, ["input text '100%'", "input text 's%soff'"])
        XCTAssertEqual(DeviceInput.androidTyping("50% off").commands, ["input text '50%%soff'"])
    }

    func testLineBreaksAndTabsAreKeys() {
        XCTAssertEqual(DeviceInput.androidTyping("a\nb\tc").commands,
                       ["input text 'a'", "input keyevent KEYCODE_ENTER", "input text 'b'", "input keyevent KEYCODE_TAB", "input text 'c'"])
        XCTAssertEqual(DeviceInput.androidTyping("x\r\ny").commands, ["input text 'x'", "input keyevent KEYCODE_ENTER", "input text 'y'"])
    }

    func testOtherCharactersBecomeTheirNearestASCIIOrAreLeftOut() {
        let plan = DeviceInput.androidTyping("café 🎉")
        XCTAssertEqual(plan.commands, ["input text 'cafe%s'"])
        XCTAssertEqual(plan.replaced, "é→e")
        XCTAssertEqual(plan.dropped, "🎉")

        let quotes = DeviceInput.plainASCII("“Hi” — Straße…")
        XCTAssertEqual(quotes.text, "\"Hi\" - Strasse...")
        XCTAssertEqual(quotes.replaced, "“→\", ”→\", —→-, ß→ss, …→...")
        XCTAssertNil(quotes.dropped)
        XCTAssertEqual(DeviceInput.plainASCII("ＡＢＣ").text, "ABC", "full-width letters")
        XCTAssertEqual(DeviceInput.plainASCII("日本").dropped, "日本")
    }

    // MARK: Android keys

    func testAndroidKeyNames() {
        XCTAssertEqual(DeviceInput.androidKeyCode("back"), "KEYCODE_BACK")
        XCTAssertEqual(DeviceInput.androidKeyCode("Volume Up"), "KEYCODE_VOLUME_UP")
        XCTAssertEqual(DeviceInput.androidKeyCode("app-switch"), "KEYCODE_APP_SWITCH")
        XCTAssertEqual(DeviceInput.androidKeyCode("KEYCODE_TAB"), "KEYCODE_TAB")
        XCTAssertEqual(DeviceInput.androidKeyCode("keycode_media_play"), "KEYCODE_MEDIA_PLAY")
        XCTAssertEqual(DeviceInput.androidKeyCode("66"), "66", "a number is a raw key code")
        XCTAssertEqual(DeviceInput.androidKeyCode("7"), "KEYCODE_7", "one digit is that digit's key")
        XCTAssertEqual(DeviceInput.androidKeyCode("a"), "KEYCODE_A")
        XCTAssertNil(DeviceInput.androidKeyCode("KEYCODE_A; reboot"))
        XCTAssertNil(DeviceInput.androidKeyCode("0x42"))
        XCTAssertNil(DeviceInput.androidKeyCode("2000"))
        XCTAssertNil(DeviceInput.androidKeyCode("hyperspace"))
        XCTAssertNil(DeviceInput.androidKeyCode(""))
    }

    func testAndroidKeyCommands() {
        XCTAssertEqual(DeviceInput.androidKeyCommand("home"), "input keyevent KEYCODE_HOME")
        XCTAssertEqual(DeviceInput.androidKeyCommand("power", longPress: true), "input keyevent --longpress KEYCODE_POWER")
        XCTAssertEqual(DeviceInput.androidKeyCommand("ctrl+a"), "input keycombination KEYCODE_CTRL_LEFT KEYCODE_A")
        XCTAssertEqual(DeviceInput.androidKeyCommand("ctrl + shift + z"),
                       "input keycombination KEYCODE_CTRL_LEFT KEYCODE_SHIFT_LEFT KEYCODE_Z")
        XCTAssertNil(DeviceInput.androidKeyCommand("ctrl+nothing"))
        XCTAssertNil(DeviceInput.androidKeyCommand("+"))
    }

    // MARK: iOS keys

    func testIOSKeys() {
        XCTAssertEqual(DeviceInput.iosKey("home"), .button("HOME"))
        XCTAssertEqual(DeviceInput.iosKey("Lock"), .button("LOCK"))
        XCTAssertEqual(DeviceInput.iosKey("side button"), .button("SIDE_BUTTON"))
        XCTAssertEqual(DeviceInput.iosKey("return"), .hid(40))
        XCTAssertEqual(DeviceInput.iosKey("backspace"), .hid(42))
        XCTAssertEqual(DeviceInput.iosKey("up"), .hid(82))
        XCTAssertEqual(DeviceInput.iosKey("a"), .hid(4))
        XCTAssertEqual(DeviceInput.iosKey("Z"), .hid(29))
        XCTAssertEqual(DeviceInput.iosKey("1"), .hid(30))
        XCTAssertEqual(DeviceInput.iosKey("0"), .hid(39))
        XCTAssertEqual(DeviceInput.iosKey("40"), .hid(40), "a longer number is a raw usage code")
        XCTAssertNil(DeviceInput.iosKey("back"), "iOS has no back key")
        XCTAssertNil(DeviceInput.iosKey("hyperspace"))
        XCTAssertEqual(DeviceInput.axeButton("SIDE_BUTTON"), "side-button")
        XCTAssertEqual(DeviceInput.axeButton("HOME"), "home")
    }

    // MARK: The Simulator window, with the Mac's keyboard

    func testTextAsMacKeys() {
        let typed = DeviceInput.macKeys(for: "Hi!\n")
        XCTAssertEqual(typed.keys.count, 4)
        XCTAssertEqual(typed.keys[0], DeviceInput.MacKey(code: KeyboardTool.keyCodes["h"]!, shift: true))
        XCTAssertEqual(typed.keys[1], DeviceInput.MacKey(code: KeyboardTool.keyCodes["i"]!))
        XCTAssertEqual(typed.keys[2], DeviceInput.MacKey(code: KeyboardTool.keyCodes["1"]!, shift: true))
        XCTAssertEqual(typed.keys[3], DeviceInput.MacKey(code: KeyboardTool.keyCodes["return"]!))
        XCTAssertEqual(typed.dropped, "")

        let accents = DeviceInput.macKeys(for: "é🎉")
        XCTAssertEqual(accents.keys, [DeviceInput.MacKey(code: KeyboardTool.keyCodes["e"]!)])
        XCTAssertEqual(accents.dropped, "🎉")
    }

    func testIOSKeysAsMacKeys() {
        XCTAssertEqual(DeviceInput.macKey(for: .button("HOME")),
                       DeviceInput.MacKey(code: KeyboardTool.keyCodes["h"]!, shift: true, command: true))
        XCTAssertEqual(DeviceInput.macKey(for: .button("LOCK")), DeviceInput.MacKey(code: KeyboardTool.keyCodes["l"]!, command: true))
        XCTAssertNil(DeviceInput.macKey(for: .button("SIRI")))
        XCTAssertEqual(DeviceInput.macKey(for: .hid(40)), DeviceInput.MacKey(code: KeyboardTool.keyCodes["return"]!))
        XCTAssertEqual(DeviceInput.macKey(for: .hid(4)), DeviceInput.MacKey(code: KeyboardTool.keyCodes["a"]!))
        XCTAssertEqual(DeviceInput.macKey(for: .hid(30)), DeviceInput.MacKey(code: KeyboardTool.keyCodes["1"]!))
        XCTAssertEqual(DeviceInput.macKey(for: .hid(39)), DeviceInput.MacKey(code: KeyboardTool.keyCodes["0"]!))
        XCTAssertNil(DeviceInput.macKey(for: .hid(200)))
    }
}
