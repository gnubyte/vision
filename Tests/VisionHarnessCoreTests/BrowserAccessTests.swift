import XCTest
@testable import VisionHarnessCore

/// What the browser tools may do without asking, and the addresses they work with.
final class BrowserAccessTests: XCTestCase {

    func testReadingIsLookingAndActingAsTheUserIsActing() {
        for tool in [BrowserCatalog.navigate, BrowserCatalog.snapshot, BrowserCatalog.read, BrowserCatalog.find,
                     BrowserCatalog.screenshot, BrowserCatalog.scroll, BrowserCatalog.hover, BrowserCatalog.waitFor,
                     BrowserCatalog.console, BrowserCatalog.tabs] {
            XCTAssertEqual(BrowserAccess.of(tool), .look, tool)
        }
        for tool in [BrowserCatalog.click, BrowserCatalog.type, BrowserCatalog.fillForm, BrowserCatalog.selectOption,
                     BrowserCatalog.pressKey, BrowserCatalog.evaluate, BrowserCatalog.handleDialog, BrowserCatalog.fillLogin] {
            XCTAssertEqual(BrowserAccess.of(tool), .act, tool)
        }
        XCTAssertEqual(BrowserAccess.verb(BrowserCatalog.fillForm), "fill in a form")
    }

    func testWhatAsksUnderEachPreset() {
        func proceeds(_ access: BrowserAccess, _ url: String?, _ preset: PermissionPreset) -> Bool {
            if case .proceed = BrowserAccess.decision(access, url: url, preset: preset) { return true }
            return false
        }
        // Looking never asks.
        XCTAssertTrue(proceeds(.look, "https://bank.example", .plan))
        // Full access never asks.
        XCTAssertTrue(proceeds(.act, "https://bank.example", .fullAccess))
        // Workspace-write: the project's own pages go ahead, other sites ask.
        XCTAssertTrue(proceeds(.act, "http://localhost:3000/", .workspaceWrite))
        XCTAssertTrue(proceeds(.act, "file:///Users/ada/site/index.html", .workspaceWrite))
        XCTAssertTrue(proceeds(.act, "about:blank", .workspaceWrite))
        XCTAssertFalse(proceeds(.act, "https://github.com/", .workspaceWrite))
        XCTAssertFalse(proceeds(.act, nil, .workspaceWrite), "an unknown page is not the project's")
        // Plan mode asks every time, even on localhost.
        XCTAssertFalse(proceeds(.act, "http://localhost:3000/", .plan))
    }

    func testTheQuestionSaysWhereAndForHowLong() {
        let question = BrowserAccess.question(tool: BrowserCatalog.click, site: "github.com", preset: .workspaceWrite)
        XCTAssertTrue(question.contains("click on github.com"))
        XCTAssertTrue(question.hasSuffix("Allowing covers github.com for the rest of this chat."))
        XCTAssertTrue(BrowserAccess.question(tool: BrowserCatalog.type, site: "", preset: .plan)
            .hasSuffix("Plan mode asks before every action."))
    }

    // MARK: Addresses

    func testWhatIsTypedBecomesAnAddress() {
        XCTAssertEqual(BrowserURLs.fixup("example.com/docs"), "https://example.com/docs")
        XCTAssertEqual(BrowserURLs.fixup("localhost:3000"), "http://localhost:3000")
        XCTAssertEqual(BrowserURLs.fixup("192.168.1.20:8080/x"), "http://192.168.1.20:8080/x")
        XCTAssertEqual(BrowserURLs.fixup("https://example.com/a?b=c"), "https://example.com/a?b=c")
        XCTAssertEqual(BrowserURLs.fixup("about:blank"), "about:blank")
        XCTAssertEqual(BrowserURLs.fixup("swift concurrency"), "https://duckduckgo.com/?q=swift%20concurrency")
        XCTAssertEqual(BrowserURLs.fixup("javascript:alert(1)"), "https://duckduckgo.com/?q=javascript%3Aalert%281%29")
        XCTAssertNil(BrowserURLs.fixup("   "))
        XCTAssertNil(BrowserURLs.fixup(nil))
    }

    func testScriptURLsAndBrowserPagesAreBlocked() {
        XCTAssertTrue(BrowserURLs.isBlocked("javascript:alert(1)"))
        XCTAssertTrue(BrowserURLs.isBlocked(" Chrome://settings"))
        XCTAssertTrue(BrowserURLs.isBlocked("view-source:https://example.com"))
        XCTAssertFalse(BrowserURLs.isBlocked("https://example.com"))
        XCTAssertFalse(BrowserURLs.isBlocked("file:///tmp/a.html"))
    }

    func testLocalPagesAndSites() {
        XCTAssertTrue(BrowserURLs.isLocal("http://127.0.0.1:8000/"))
        XCTAssertTrue(BrowserURLs.isLocal("http://app.localhost/"))
        XCTAssertTrue(BrowserURLs.isLocal("http://[::1]:5173/"))
        XCTAssertTrue(BrowserURLs.isLocal("blob:http://localhost:3000/1234"))
        XCTAssertTrue(BrowserURLs.isLocal("data:text/html,hi"))
        XCTAssertFalse(BrowserURLs.isLocal("http://192.168.1.20/"), "another machine is not this one")
        XCTAssertFalse(BrowserURLs.isLocal("https://localhost.example.com/"))
        XCTAssertFalse(BrowserURLs.isLocal(""))

        XCTAssertEqual(BrowserURLs.site("https://www.GitHub.com/ada/vision"), "github.com")
        XCTAssertEqual(BrowserURLs.site("https://docs.example.com:8443/x"), "docs.example.com")
        XCTAssertEqual(BrowserURLs.site("http://localhost:3000/"), "")
        XCTAssertEqual(BrowserURLs.site(nil), "")
    }

    /// Where an agent's own work comes up: a picture of such a page may be one of it.
    func testPagesNearby() {
        for page in ["http://localhost:3000/cart", "localhost:3000", "127.0.0.1:8000", "http://192.168.1.20:8080/", "10.0.0.5",
                     "http://studio.local:5173", "file:///p/index.html"] {
            XCTAssertTrue(BrowserURLs.isNearby(page), page)
        }
        for page in ["https://developer.mozilla.org/docs", "example.com", "https://localhost.example.com/", "http://172.40.0.1/",
                     "about:blank", "browser_screenshot", "back", ""] {
            XCTAssertFalse(BrowserURLs.isNearby(page), page)
        }
    }
}
