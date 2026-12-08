import XCTest
@testable import VisionHarnessCore

/// Page snapshots: the pane's tree of a page as the outline Ludworks Browser writes, refs that never outlive their
/// document, and the cuts, filters and searches the tools make of it.
final class BrowserSnapshotTests: XCTestCase {

    /// A sign-in page as the pane's script reports it.
    static let page = #"""
    {"r":"RootWebArea","n":"Sign in","c":[
      {"r":"heading","n":"Sign in","id":1,"p":{"level":1}},
      {"r":"generic","c":[
        {"r":"textbox","n":"Email","id":2,"v":"ada@example.com","p":{"required":true}},
        {"r":"textbox","n":"Password","id":3,"v":"hunter2","p":{"password":true}}
      ]},
      {"r":"button","n":"Continue","id":4},
      {"r":"link","n":"Forgot password?","id":5,"p":{"url":"https://example.com/reset"}},
      {"r":"paragraph","c":[{"r":"StaticText","n":"New here?"},{"r":"strong","c":[{"r":"StaticText","n":"Sign up"}]}]},
      {"r":"checkbox","n":"Remember me","id":6,"p":{"checked":true}}
    ]}
    """#

    private func outline(doc: String = "d1", refs: inout BrowserRefMap) throws -> [BrowserSnapshotLine] {
        let root = BrowserAXNode(json: try XCTUnwrap(JSONValue(parsing: Self.page)))
        return BrowserSnapshot.build(root, doc: doc, pageURL: "https://example.com/login", refs: &refs)
    }

    func testThePageBecomesTheOutline() throws {
        var refs = BrowserRefMap()
        let lines = try outline(refs: &refs)
        XCTAssertEqual(lines.map(\.text), [
            #"- heading "Sign in" [level=1] [ref=e1]"#,
            #"- textbox "Email" [required] [ref=e2] value="ada@example.com""#,
            #"- textbox "Password" [ref=e3] value="••••••""#,
            #"- button "Continue" [ref=e4]"#,
            #"- link "Forgot password?" [ref=e5] → /reset"#,
            #"- paragraph: New here? Sign up"#,
            #"- checkbox "Remember me" [checked] [ref=e6]"#,
        ])
        XCTAssertEqual(refs.target("e4"), BrowserRefMap.Target(doc: "d1", nid: 4))
        XCTAssertTrue(lines[1].interactive)
        XCTAssertFalse(lines[0].interactive)
        XCTAssertTrue(lines[0].heading)
    }

    func testRefsStayForTheDocumentAndAreNeverReused() throws {
        var refs = BrowserRefMap()
        _ = try outline(refs: &refs)
        let again = try outline(refs: &refs)
        XCTAssertEqual(again[3].ref, "e4", "the same element keeps its ref")
        let next = try outline(doc: "d2", refs: &refs)
        XCTAssertEqual(next[3].ref, "e10", "a new document numbers on")
        XCTAssertEqual(refs.target("e4")?.doc, "d1", "an old ref still names its old document, so it fails as stale")
        refs.reset()
        XCTAssertNil(refs.target("e10"))
    }

    func testFiltersCutsAndOneElement() throws {
        var refs = BrowserRefMap()
        let lines = try outline(refs: &refs)
        let interactive = BrowserSnapshot.format(lines, filter: "interactive")
        XCTAssertEqual(interactive.total, 6, "the controls and the heading")
        XCTAssertFalse(interactive.text.contains("paragraph"))

        let cut = BrowserSnapshot.format(lines, maxChars: 60)
        XCTAssertEqual(cut.to, 1)
        XCTAssertTrue(cut.more)
        let rest = BrowserSnapshot.format(lines, maxChars: 100_000, offset: cut.to)
        XCTAssertEqual(rest.from, 1)
        XCTAssertFalse(rest.more)

        let one = BrowserSnapshot.format(lines, ref: "e4")
        XCTAssertEqual(one.text, #"- button "Continue" [ref=e4]"#)
        XCTAssertTrue(BrowserSnapshot.format(lines, ref: "e99").missing)
    }

    func testFindMatchesEveryWordOrItsSynonym() throws {
        var refs = BrowserRefMap()
        let lines = try outline(refs: &refs)
        XCTAssertEqual(BrowserSnapshot.find(lines, query: "continue button").map(\.ref), ["e4"])
        XCTAssertEqual(BrowserSnapshot.find(lines, query: "email field").map(\.ref), ["e2"])
        XCTAssertEqual(BrowserSnapshot.find(lines, query: "sign up").count, 1, "text inside an element is found too")
        XCTAssertTrue(BrowserSnapshot.find(lines, query: "  ").isEmpty)
    }

    func testDescribeAndQuote() throws {
        var refs = BrowserRefMap()
        let lines = try outline(refs: &refs)
        XCTAssertEqual(BrowserSnapshot.describe(lines[3]), #"button "Continue""#)
        XCTAssertEqual(BrowserSnapshot.describe(lines[6]), #"checkbox "Remember me""#)
        XCTAssertEqual(BrowserSnapshot.describe(nil), "")
        XCTAssertEqual(BrowserSnapshot.quote("say \"hi\"\n\tnow"), #""say \"hi\"\n\tnow""#)
    }
}
