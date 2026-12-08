import XCTest
import JavaScriptCore
@testable import VisionHarnessCore

/// The scripts the browser pane runs inside pages compile, and the agent script answers in its JSON protocol. (The pane
/// runs them in WebKit; JavaScriptCore is the same engine without a page.)
final class BrowserScriptsTests: XCTestCase {

    /// Compiles `body` as the body of a function taking `payload` (async when asked); the error, or nil.
    private func compileError(_ body: String, async: Bool) -> String? {
        guard let context = JSContext() else { return "no JavaScript context" }
        context.setObject(body, forKeyedSubscript: "__body" as NSString)
        let constructor = async ? "(async function () {}).constructor" : "Function"
        context.evaluateScript("var __compiled = new (\(constructor))('payload', __body);")
        return context.exception?.toString()
    }

    func testTheScriptsCompile() {
        XCTAssertNil(compileError(BrowserScripts.agent, async: true))
        XCTAssertNil(compileError(BrowserScripts.pageHook, async: false))
        XCTAssertNil(compileError(BrowserScripts.evaluate("() => document.title"), async: true))
        XCTAssertNil(compileError(BrowserScripts.evaluate("1 + 2"), async: true))
        XCTAssertNotNil(compileError(BrowserScripts.evaluate("(("), async: true), "a broken script fails to compile")
    }

    func testTheAgentAnswersUnknownOperationsWithItsDocument() throws {
        let context = try XCTUnwrap(JSContext())
        context.setObject(BrowserScripts.agent, forKeyedSubscript: "__body" as NSString)
        context.evaluateScript("""
            var __answer = null;
            var __run = new ((async function () {}).constructor)('payload', __body);
            __run(JSON.stringify({ op: 'teleport', args: {} })).then(function (text) { __answer = text; });
            """)
        XCTAssertNil(context.exception?.toString())
        // The promise settles in the same turn: there is nothing to wait for without a page.
        let text = try XCTUnwrap(context.objectForKeyedSubscript("__answer")?.toString())
        let answer = try XCTUnwrap(JSONValue(parsing: text))
        XCTAssertEqual(answer["error"]?.string, "unknown operation teleport")
        XCTAssertFalse((answer["doc"]?.string ?? "").isEmpty)
    }

    func testTheNamesTheAppUsesAreTheOnesInTheScripts() {
        XCTAssertTrue(BrowserScripts.pageHook.contains("messageHandlers.\(BrowserScripts.messageHandler)"))
        XCTAssertTrue(BrowserScripts.evaluate("x").contains("data-vision-eval"))
        XCTAssertTrue(BrowserScripts.agent.contains("data-vision-eval"))
    }
}
