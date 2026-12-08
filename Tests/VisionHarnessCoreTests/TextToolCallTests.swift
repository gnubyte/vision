import XCTest
@testable import VisionHarnessCore

/// Tool calls a model wrote as text because its server didn't parse them: Qwen's own `<tool_call>{json}</tool_call>`,
/// and values written as text typed by the tool's schema.
final class TextToolCallTests: XCTestCase {
    private let lt = String(UnicodeScalar(60)), gt = String(UnicodeScalar(62))

    private func tag(_ name: String, _ body: String) -> String { "\(lt)\(name)\(gt)\(body)\(lt)/\(name)\(gt)" }

    private func object(_ json: JSONString) -> [String: Any] {
        (try? JSONSerialization.jsonObject(with: Data(json.raw.utf8))) as? [String: Any] ?? [:]
    }

    private let mouse = ToolSpec(name: "mouse", description: "click", parameters: """
        {"type":"object","properties":{"x":{"type":"integer"},"y":{"type":"integer"},"button":{"type":"string"},"smooth":{"type":["boolean","null"]},"scale":{"type":"number"}},"required":["x","y"]}
        """)
    private let keyboard = ToolSpec(name: "keyboard", description: "type", parameters: """
        {"type":"object","properties":{"keys":{"type":"array","items":{"type":"string"}},"text":{"type":"string"}}}
        """)
    private let screenshot = ToolSpec(name: "screenshot", description: "look", parameters: #"{"type":"object","properties":{}}"#)

    func testQwensOwnToolCallBlockIsRead() {
        let text = "I'll click it.\n" + tag("tool_call", "\n{\"name\": \"mouse\", \"arguments\": {\"x\": 512, \"y\": 300}}\n")
        let parsed = XMLToolCalls.parse(text)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.name, "mouse")
        let args = object(parsed[0].argumentsJSON)
        XCTAssertEqual(args["x"] as? Int, 512, "typed as the model wrote it")
        XCTAssertEqual(args["y"] as? Int, 300)
        XCTAssertTrue(XMLToolCalls.containsBlock(text))
    }

    func testSeveralBlocksAndArgumentsSentAsAString() {
        let text = tag("tool_call", "{\"name\": \"screenshot\", \"arguments\": {}}") + "\n"
            + tag("tool_call", "{\"name\": \"keyboard\", \"arguments\": \"{\\\"text\\\": \\\"hi\\\"}\"}") + "\n"
            + tag("tool_call", "{\"name\": \"focus_app\", \"parameters\": {\"app\": \"Safari\"}}")
        let parsed = XMLToolCalls.parse(text)
        XCTAssertEqual(parsed.map(\.name), ["screenshot", "keyboard", "focus_app"])
        XCTAssertEqual(parsed[0].argumentsJSON.raw, "{}")
        XCTAssertEqual(object(parsed[1].argumentsJSON)["text"] as? String, "hi")
        XCTAssertEqual(object(parsed[2].argumentsJSON)["app"] as? String, "Safari")
    }

    func testACallTheModelOnlyThoughtAboutIsNotMade() {
        let call = tag("tool_call", "{\"name\": \"run_shell_command\", \"arguments\": {\"command\": \"rm -rf build\"}}")
        XCTAssertTrue(XMLToolCalls.parse(tag("think", "I could run \(call) but no.") + "\nNothing to do.").isEmpty)
        // A template that opens the thinking block itself leaves only its end in the reply.
        XCTAssertTrue(XMLToolCalls.parse("maybe \(call)\(lt)/think\(gt)\nNothing to do.").isEmpty)
        // After the thinking, a call is a call.
        XCTAssertEqual(XMLToolCalls.parse(tag("think", "plan") + "\n" + call).count, 1)
    }

    func testACutOffOrBrokenBlockIsNotRun() {
        XCTAssertTrue(XMLToolCalls.parse("\(lt)tool_call\(gt)\n{\"name\": \"mouse\", \"arguments\": {\"x\": 5").isEmpty)
        XCTAssertTrue(XMLToolCalls.parse(tag("tool_call", "{\"name\": \"mouse\", \"arguments\": {\"x\": 5,}")).isEmpty)
        XCTAssertTrue(XMLToolCalls.parse(tag("tool_call", "{\"arguments\": {}}")).isEmpty, "no name, no call")
    }

    func testQwenCoderBlocksInsideToolCallTagsAreReadOnce() {
        let text = """
        \(lt)tool_call\(gt)
        \(lt)function=mouse\(gt)
        \(lt)parameter=x\(gt)
        512
        \(lt)/parameter\(gt)
        \(lt)/function\(gt)
        \(lt)/tool_call\(gt)
        """
        let parsed = XMLToolCalls.parse(text)
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed.first?.arguments["x"], "512")
    }

    func testValuesWrittenAsTextAreTypedByTheToolsSchema() {
        let text = """
        \(lt)function=mouse\(gt)
        \(lt)parameter=x\(gt)512\(lt)/parameter\(gt)
        \(lt)parameter=y\(gt)300.0\(lt)/parameter\(gt)
        \(lt)parameter=button\(gt)left\(lt)/parameter\(gt)
        \(lt)parameter=smooth\(gt)true\(lt)/parameter\(gt)
        \(lt)parameter=scale\(gt)1.5\(lt)/parameter\(gt)
        \(lt)/function\(gt)
        \(lt)function=keyboard\(gt)
        \(lt)parameter=keys\(gt)["cmd+s", "return"]\(lt)/parameter\(gt)
        \(lt)parameter=text\(gt){"not": "an object to the tool"}\(lt)/parameter\(gt)
        \(lt)/function\(gt)
        """
        let calls = XMLToolCalls.calls(in: text, tools: [mouse, keyboard])
        XCTAssertEqual(calls.map(\.name), ["mouse", "keyboard"])
        let click = object(calls[0].arguments)
        XCTAssertEqual(click["x"] as? Int, 512)
        XCTAssertEqual(click["y"] as? Int, 300)
        XCTAssertEqual(click["button"] as? String, "left")
        XCTAssertEqual(click["smooth"] as? Bool, true)
        XCTAssertEqual(click["scale"] as? Double, 1.5)
        let typing = object(calls[1].arguments)
        XCTAssertEqual(typing["keys"] as? [String], ["cmd+s", "return"])
        XCTAssertEqual(typing["text"] as? String, "{\"not\": \"an object to the tool\"}", "a string parameter stays text")
    }

    func testTextThatIsNotTheSchemasTypeStaysText() {
        let typed = object(XMLToolCalls.typedArguments(["x": "left edge", "keys": "cmd+s"], schema: mouse.parameters))
        XCTAssertEqual(typed["x"] as? String, "left edge")
        XCTAssertEqual(object(XMLToolCalls.typedArguments(["keys": "cmd+s"], schema: keyboard.parameters))["keys"] as? String,
                       "cmd+s")
        // No schema (an unknown tool): everything stays as written.
        XCTAssertEqual(object(XMLToolCalls.typedArguments(["x": "5"], schema: nil))["x"] as? String, "5")
    }

    func testAReplyThatIsOnlyAJSONCallCountsForAKnownTool() {
        let reply = "{\"name\": \"screenshot\", \"arguments\": {}}"
        XCTAssertEqual(XMLToolCalls.calls(in: reply, tools: [screenshot]).map(\.name), ["screenshot"])
        XCTAssertTrue(XMLToolCalls.calls(in: reply, tools: [mouse]).isEmpty, "not one of the tools: just JSON")
        XCTAssertTrue(XMLToolCalls.calls(in: "```json\n\(reply)\n```", tools: [screenshot]).isEmpty, "shown, not called")
        XCTAssertTrue(XMLToolCalls.calls(in: "Here it is: \(reply)", tools: [screenshot]).isEmpty)
    }
}
