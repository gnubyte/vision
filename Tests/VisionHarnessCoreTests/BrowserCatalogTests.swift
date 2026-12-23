import XCTest
@testable import VisionHarnessCore

/// The browser tools as models see them: names and schemas (the same as Ludworks Browser's), arguments as models send
/// them, and keys and chords.
final class BrowserCatalogTests: XCTestCase {

    // MARK: Specs

    func testEveryToolHasAUniqueNameAndAValidSchema() throws {
        XCTAssertEqual(Set(BrowserCatalog.names).count, BrowserCatalog.names.count)
        for def in BrowserCatalog.all {
            XCTAssertTrue(def.name.hasPrefix("browser_"), def.name)
            XCTAssertFalse(def.description.isEmpty, def.name)
            let schema = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(def.spec.parameters.utf8)) as? [String: Any], def.name)
            XCTAssertEqual(schema["type"] as? String, "object", def.name)
            let properties = try XCTUnwrap(schema["properties"] as? [String: Any], def.name)
            for name in def.required { XCTAssertNotNil(properties[name], "\(def.name) requires \(name)") }
            XCTAssertEqual(def.spec.name, def.name)
        }
        // The names Ludworks Browser's agent tools have.
        for name in ["browser_navigate", "browser_snapshot", "browser_click", "browser_type", "browser_fill_form",
                     "browser_select_option", "browser_press_key", "browser_read", "browser_find", "browser_screenshot",
                     "browser_wait_for", "browser_tabs", "browser_evaluate", "browser_console_messages", "browser_batch"] {
            XCTAssertTrue(BrowserCatalog.isBrowserTool(name), name)
        }
        XCTAssertFalse(BrowserCatalog.isBrowserTool("web_fetch"))
    }

    func testTheShorthandNameFindsTheTool() {
        XCTAssertEqual(BrowserCatalog.canonical("navigate"), "browser_navigate")
        XCTAssertEqual(BrowserCatalog.canonical(" browser_click "), "browser_click")
        XCTAssertNil(BrowserCatalog.canonical("teleport"))
        XCTAssertNil(BrowserCatalog.canonical(nil))
    }

    // MARK: Arguments

    func testValuesSentAsTextBecomeTheirTypes() throws {
        let args = try BrowserCatalog.coerce(BrowserCatalog.click, [
            "x": "12.5", "y": 3, "double": "true", "button": "RIGHT", "modifiers": "Control+Shift", "ref": "",
            "something": "ignored",
        ])
        XCTAssertEqual(args.num("x"), 12.5)
        XCTAssertEqual(args.int("y"), 3)
        XCTAssertTrue(args.flag("double"))
        XCTAssertEqual(args.str("button"), "right")
        XCTAssertEqual(args.strings("modifiers"), ["Control", "Shift"])
        XCTAssertNil(args["ref"], "an empty string is not given")
        XCTAssertNil(args["something"], "unknown keys are left out")
    }

    func testIntegersAreCutAndBadValuesSaySo() throws {
        XCTAssertEqual(try BrowserCatalog.coerce(BrowserCatalog.snapshot, ["max_chars": 12.9]).int("max_chars"), 12)
        XCTAssertThrowsError(try BrowserCatalog.coerce(BrowserCatalog.snapshot, ["max_chars": "lots"])) { error in
            XCTAssertEqual((error as? BrowserArgError)?.message, "max_chars must be a number.")
        }
        XCTAssertThrowsError(try BrowserCatalog.coerce(BrowserCatalog.click, ["double": "maybe"])) { error in
            XCTAssertEqual((error as? BrowserArgError)?.message, "double must be true or false.")
        }
        XCTAssertThrowsError(try BrowserCatalog.coerce(BrowserCatalog.snapshot, ["filter": "pretty"])) { error in
            XCTAssertEqual((error as? BrowserArgError)?.message, "filter must be one of: all, interactive.")
        }
        XCTAssertThrowsError(try BrowserCatalog.coerce(BrowserCatalog.navigate, [:])) { error in
            XCTAssertEqual((error as? BrowserArgError)?.message, "url is required.")
        }
        XCTAssertThrowsError(try BrowserCatalog.coerce("browser_teleport", [:]))
    }

    func testListsAndObjectsMayComeAsText() throws {
        XCTAssertEqual(try BrowserCatalog.coerce(BrowserCatalog.selectOption, ["ref": "e1", "values": "Red, Blue"]).strings("values"),
                       ["Red", "Blue"])
        XCTAssertEqual(try BrowserCatalog.coerce(BrowserCatalog.selectOption, ["ref": "e1", "values": #"["Green"]"#]).strings("values"),
                       ["Green"])
        XCTAssertEqual(try BrowserCatalog.coerce(BrowserCatalog.selectOption, ["ref": "e1", "values": "Teal"]).strings("values"),
                       ["Teal"])

        let form = try BrowserCatalog.coerce(BrowserCatalog.fillForm, ["fields": #"[{"ref":"e3","value":true}]"#])
        XCTAssertEqual(form["fields"]?[0]?["ref"]?.string, "e3")
        XCTAssertEqual(form["fields"]?[0]?["value"]?.bool, true)
        XCTAssertThrowsError(try BrowserCatalog.coerce(BrowserCatalog.fillForm, ["fields": [["ref": "e3"]]])) { error in
            XCTAssertEqual((error as? BrowserArgError)?.message, "fields[0].value is required.")
        }

        let batch = try BrowserCatalog.coerce(BrowserCatalog.batch, [
            "actions": [["tool": "browser_click", "args": #"{"ref":"e2"}"#]],
        ])
        XCTAssertEqual(batch["actions"]?[0]?["tool"]?.string, "browser_click")
    }

    func testTheArgumentsGoToLudworksBrowserAsOneObject() throws {
        let args = try BrowserCatalog.coerce(BrowserCatalog.navigate, ["url": "example.com", "tab": "2"])
        XCTAssertEqual(args.json.serialized(), #"{"tab":2,"url":"example.com"}"#)
    }

    // MARK: Keys

    /// What a later picture is of depends on where the browser was taken, also in the middle of a batch.
    func testACallSaysWhichPageItOpens() {
        func preview(_ tool: String, _ arguments: String) -> String {
            Engine.preview(of: ToolCall(id: "1", name: tool, arguments: arguments))
        }
        XCTAssertEqual(preview("browser_navigate", #"{"url":"http://localhost:3000"}"#), "http://localhost:3000")
        let steps = #"[{"tool":"navigate","args":{"url":"http://localhost:3000"}},{"tool":"screenshot","args":{}}]"#
        XCTAssertEqual(preview("browser_batch", "{\"actions\":\(steps)}"), "http://localhost:3000")
        let two = #"[{"tool":"navigate","args":{"url":"http://localhost:3000"}},{"tool":"navigate","args":{"url":"https://example.com"}}]"#
        XCTAssertEqual(preview("browser_batch", "{\"actions\":\(two)}"), "https://example.com", "where it ended")
        XCTAssertEqual(preview("browser_batch", #"{"actions":[{"tool":"screenshot","args":{}}]}"#), "browser_batch")
        XCTAssertEqual(preview("browser_tabs", #"{"action":"new","url":"http://localhost:5173"}"#), "http://localhost:5173")
        XCTAssertEqual(preview("browser_tabs", #"{"action":"select","index":1}"#), "select")
    }

    func testNamedKeysAndCharacters() throws {
        let enter = try BrowserKeys.parse("Enter")
        XCTAssertEqual(enter, BrowserKey(key: "Enter", code: "Enter", keyCode: 13, text: nil, modifiers: []))
        XCTAssertNil(enter.json["text"])
        let a = try BrowserKeys.parse("a")
        XCTAssertEqual(a, BrowserKey(key: "a", code: "KeyA", keyCode: 65, text: "a", modifiers: []))
        XCTAssertEqual(a.json["text"]?.string, "a")
        XCTAssertEqual(try BrowserKeys.parse("Space").label, "Space")
        XCTAssertEqual(try BrowserKeys.parse("Space").text, " ")
        XCTAssertEqual(try BrowserKeys.parse("f5").key, "F5")
        XCTAssertEqual(try BrowserKeys.parse("f5").keyCode, 116)
        XCTAssertEqual(try BrowserKeys.parse("esc").key, "Escape")
        XCTAssertEqual(try BrowserKeys.parse("Shift"), BrowserKey(key: "Shift", code: "ShiftLeft", keyCode: 16, text: nil, modifiers: []))
    }

    func testChords() throws {
        let chord = try BrowserKeys.parse("shift+control+k")
        XCTAssertEqual(chord.key, "K")
        XCTAssertEqual(chord.code, "KeyK")
        XCTAssertNil(chord.text, "Control types nothing")
        XCTAssertEqual(chord.modifiers, ["Control", "Shift"])
        XCTAssertEqual(chord.label, "Control+Shift+K")
        XCTAssertEqual(try BrowserKeys.parse("Cmd+A").modifiers, ["Meta"])
        XCTAssertEqual(try BrowserKeys.parse("Cmd+A").key, "a")
        let plus = try BrowserKeys.parse("+")
        XCTAssertEqual(plus.key, "+")
        XCTAssertEqual(plus.text, "+")
        let shiftPlus = try BrowserKeys.parse("Shift++")
        XCTAssertEqual(shiftPlus.key, "+")
        XCTAssertEqual(shiftPlus.modifiers, ["Shift"])
    }

    func testKeysThatDontExistSaySo() {
        XCTAssertThrowsError(try BrowserKeys.parse("Hyper+K")) { error in
            XCTAssertTrue((error as? BrowserArgError)?.message.contains("is not a modifier") == true)
        }
        XCTAssertThrowsError(try BrowserKeys.parse("Banana")) { error in
            XCTAssertTrue((error as? BrowserArgError)?.message.hasPrefix("Unknown key \"Banana\"") == true)
        }
        XCTAssertThrowsError(try BrowserKeys.parse(""))
    }
}
