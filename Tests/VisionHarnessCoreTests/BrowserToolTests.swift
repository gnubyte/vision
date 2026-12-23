import XCTest
@testable import VisionHarnessCore

/// The browser_* tools as the engine runs them: which tools a browser gets, what asks the user first, the vault rule,
/// and browser_batch. A fake browser stands in for the pane and Ludworks Browser.
final class BrowserToolTests: XCTestCase {

    /// Records the calls it gets and answers each with a canned result.
    final class FakeBrowser: BrowserBackend, @unchecked Sendable {
        private let lock = NSLock()
        private var made: [String] = []
        private let answers: [String: BrowserResult]
        let url: String?
        let name = "the fake browser"
        let tools: Set<String>

        init(url: String? = "https://example.com/", tools: Set<String> = Set(BrowserCatalog.names),
             answers: [String: BrowserResult] = [:]) {
            self.url = url
            self.tools = tools
            self.answers = answers
        }

        /// The tools called, in order.
        var calls: [String] {
            lock.withLock { made }
        }

        func call(_ call: BrowserCall) async -> BrowserResult {
            lock.withLock { made.append(call.tool) }
            return answers[call.tool] ?? .ok("did \(call.tool)")
        }

        func pageURL(chat: BrowserChat, tab: Int?) async throws -> String? { url }
    }

    /// Counts the questions put to the user, and answers them.
    final class Asker: @unchecked Sendable {
        private let lock = NSLock()
        private var asked: [String] = []
        let allow: Bool

        init(allow: Bool) { self.allow = allow }

        var questions: [String] {
            lock.withLock { asked }
        }

        func ask(_ detail: String) -> Bool {
            lock.withLock { asked.append(detail) }
            return allow
        }
    }

    private func context(_ preset: PermissionPreset, asker: Asker) -> ToolContext {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
        return ToolContext(workspace: dir, policy: PermissionPolicy(preset: preset, workspaceRoot: dir),
                           client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []),
                           requestPermission: { _, _, detail in asker.ask(detail) })
    }

    private func tool(_ name: String, _ browser: FakeBrowser, chat: BrowserChat = BrowserChat(id: "chat-1")) throws -> any ToolExecutor {
        try XCTUnwrap(BrowserTool.all(backend: browser, chat: chat).first { $0.name == name }, name)
    }

    // MARK: Which tools

    func testABrowserGetsTheToolsItCarriesOutPlusBatch() {
        let browser = FakeBrowser(tools: [BrowserCatalog.navigate, BrowserCatalog.click])
        XCTAssertEqual(BrowserTool.all(backend: browser, chat: BrowserChat(id: "c")).map { $0.name },
                       [BrowserCatalog.navigate, BrowserCatalog.click, BrowserCatalog.batch])
        XCTAssertEqual(ToolRegistry.browserTools(backend: browser, chat: BrowserChat(id: "c")).count, 3)
    }

    // MARK: Asking first

    func testLookingNeverAsks() async throws {
        let browser = FakeBrowser()
        let asker = Asker(allow: false)
        let result = try await tool(BrowserCatalog.snapshot, browser).execute(args: "{}", in: context(.plan, asker: asker))
        XCTAssertEqual(result.output, "did browser_snapshot")
        XCTAssertTrue(asker.questions.isEmpty)
    }

    func testActingOnASiteAsksOnceAndTheAnswerHoldsForTheChat() async throws {
        let browser = FakeBrowser(url: "https://www.github.com/ada")
        let asker = Asker(allow: true)
        let click = try tool(BrowserCatalog.click, browser)
        let first = await click.execute(args: #"{"ref":"e4"}"#, in: context(.workspaceWrite, asker: asker))
        let second = await click.execute(args: #"{"ref":"e5"}"#, in: context(.workspaceWrite, asker: asker))
        XCTAssertEqual(first.output, "did browser_click")
        XCTAssertEqual(second.output, "did browser_click")
        XCTAssertEqual(asker.questions.count, 1)
        XCTAssertTrue(asker.questions[0].contains("click on github.com"))
        XCTAssertEqual(browser.calls, [BrowserCatalog.click, BrowserCatalog.click])
    }

    func testTheProjectsOwnPagesDontAskAndFullAccessNeverDoes() async throws {
        let asker = Asker(allow: false)
        let local = FakeBrowser(url: "http://localhost:5173/")
        let typed = try await tool(BrowserCatalog.type, local).execute(args: #"{"text":"hello"}"#, in: context(.workspaceWrite, asker: asker))
        XCTAssertEqual(typed.output, "did browser_type")
        let remote = FakeBrowser(url: "https://bank.example/")
        let clicked = try await tool(BrowserCatalog.click, remote).execute(args: #"{"ref":"e1"}"#, in: context(.fullAccess, asker: asker))
        XCTAssertEqual(clicked.output, "did browser_click")
        XCTAssertTrue(asker.questions.isEmpty)
    }

    func testPlanModeAsksEveryTime() async throws {
        let browser = FakeBrowser()
        let asker = Asker(allow: true)
        let click = try tool(BrowserCatalog.click, browser)
        _ = await click.execute(args: #"{"ref":"e1"}"#, in: context(.plan, asker: asker))
        _ = await click.execute(args: #"{"ref":"e1"}"#, in: context(.plan, asker: asker))
        XCTAssertEqual(asker.questions.count, 2)
    }

    func testANoStopsTheCallBeforeTheBrowserSeesIt() async throws {
        let browser = FakeBrowser()
        let result = try await tool(BrowserCatalog.click, browser).execute(args: #"{"ref":"e1"}"#,
                                                                         in: context(.workspaceWrite, asker: Asker(allow: false)))
        XCTAssertTrue(result.output.hasPrefix("Permission denied: the user did not let you click on example.com."), result.output)
        XCTAssertTrue(browser.calls.isEmpty)
    }

    // MARK: What never reaches the browser

    func testAVaultPlaceholderIsNeverTypedIntoAPage() async throws {
        let browser = FakeBrowser()
        let asker = Asker(allow: true)
        let result = try await tool(BrowserCatalog.type, browser).execute(args: #"{"ref":"e2","text":"{{vault:GITHUB_TOKEN}}"}"#,
                                                                        in: context(.fullAccess, asker: asker))
        XCTAssertEqual(result.output, BrowserTool.vaultRefusal)
        XCTAssertTrue(browser.calls.isEmpty)
    }

    func testArgumentsTheToolCantUseFailFirst() async throws {
        let browser = FakeBrowser()
        let context = context(.fullAccess, asker: Asker(allow: true))
        let bad = try await tool(BrowserCatalog.click, browser).execute(args: #"{"x":"left a bit"}"#, in: context)
        XCTAssertEqual(bad.output, "Error: browser_click: x must be a number.")
        let notAnObject = try await tool(BrowserCatalog.click, browser).execute(args: "[1, 2]", in: context)
        XCTAssertEqual(notAnObject.output, "Error: browser_click: the arguments are not a JSON object.")
        XCTAssertTrue(browser.calls.isEmpty)
    }

    // MARK: Results

    func testFailuresSayErrorAndPicturesTravelAsImages() {
        let failed = BrowserTool.toolResult(.fail("There is no tab 9."))
        XCTAssertEqual(failed.output, "Error: There is no tab 9.")
        let picture = BrowserResult(content: [BrowserPart("Screenshot of tab 1"), BrowserPart(image: Data([1, 2, 3]), mimeType: "image/jpeg")],
                                    isError: false)
        let shown = BrowserTool.toolResult(picture)
        XCTAssertEqual(shown.output, "Screenshot of tab 1")
        XCTAssertEqual(shown.images.map(\.name), ["browser-1.jpg"])
        XCTAssertEqual(BrowserTool.toolResult(.ok([nil, "", "Done here."])).output, "Done here.")
        XCTAssertEqual(BrowserTool.toolResult(.ok([])).output, "Done.")
    }

    /// A click or a redirect may have led away from the page the agent opened: the picture says which one it is of.
    func testAPictureSaysWhichPageItIsOf() async throws {
        let shot = BrowserResult(content: [BrowserPart("Screenshot of tab 1"), BrowserPart(image: Data([1, 2, 3]), mimeType: "image/png")],
                                 isError: false)
        let browser = FakeBrowser(url: "https://accounts.example.com/login", answers: [BrowserCatalog.screenshot: shot])
        let context = context(.fullAccess, asker: Asker(allow: true))
        let one = try await tool(BrowserCatalog.screenshot, browser).execute(args: "{}", in: context)
        XCTAssertEqual(one.images.map(\.page), ["https://accounts.example.com/login"])
        let steps = #"{"actions":[{"tool":"navigate","args":{"url":"localhost:3000"}},{"tool":"screenshot","args":{}}]}"#
        let batch = try await tool(BrowserCatalog.batch, browser).execute(args: JSONString(steps), in: context)
        XCTAssertEqual(batch.images.map(\.page), ["https://accounts.example.com/login"])
    }

    // MARK: Batches

    func testABatchRunsItsStepsInOrderAndStopsAtTheFirstError() async throws {
        let browser = FakeBrowser(answers: [BrowserCatalog.click: .fail("e9 is covered by div.cookie-banner.")])
        let args = #"{"actions":[{"tool":"navigate","args":{"url":"example.com"}},{"tool":"browser_click","args":"{\"ref\":\"e9\"}"},{"tool":"browser_snapshot"}]}"#
        let result = try await tool(BrowserCatalog.batch, browser).execute(args: JSONString(args), in: context(.fullAccess, asker: Asker(allow: true)))
        XCTAssertEqual(browser.calls, [BrowserCatalog.navigate, BrowserCatalog.click])
        XCTAssertTrue(result.output.hasPrefix("Error: [1] browser_navigate\ndid browser_navigate"), result.output)
        XCTAssertTrue(result.output.contains("[2] browser_click — ERROR\ne9 is covered by div.cookie-banner."))
        XCTAssertTrue(result.output.hasSuffix("Stopped: 1 later step(s) not run."))
    }

    func testABatchCanGoOnAfterAnErrorButNeverAfterANo() async throws {
        let browser = FakeBrowser(answers: [BrowserCatalog.snapshot: .fail("The page crashed.")])
        let args = #"{"continue_on_error":true,"actions":[{"tool":"browser_snapshot"},{"tool":"browser_teleport"},{"tool":"browser_read"}]}"#
        let result = try await tool(BrowserCatalog.batch, browser).execute(args: JSONString(args), in: context(.fullAccess, asker: Asker(allow: true)))
        XCTAssertEqual(browser.calls, [BrowserCatalog.snapshot, BrowserCatalog.read])
        XCTAssertTrue(result.output.contains("[2] browser_teleport: not a tool that can run in a batch."))
        XCTAssertTrue(result.output.contains("[3] browser_read\ndid browser_read"))

        let refusing = FakeBrowser()
        let denied = #"{"continue_on_error":true,"actions":[{"tool":"browser_click","args":{"ref":"e1"}},{"tool":"browser_read"}]}"#
        let stopped = try await tool(BrowserCatalog.batch, refusing).execute(args: JSONString(denied),
                                                                           in: context(.workspaceWrite, asker: Asker(allow: false)))
        XCTAssertTrue(refusing.calls.isEmpty)
        XCTAssertTrue(stopped.output.contains("Permission denied"))
        XCTAssertTrue(stopped.output.hasSuffix("Stopped: 1 later step(s) not run."))
    }
}
