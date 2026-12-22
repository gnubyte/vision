import XCTest
@testable import VisionHarnessCore

/// Whether a finished goal has anything to look at, what the agent is asked to do about it, and which of its captures
/// are kept.
final class VisualWorkTests: XCTestCase {
    private func reason(_ goal: String = "do the thing", files: [String] = [], tools: [String] = [],
                        contents: [String: String] = [:]) -> VisualWork.Reason? {
        VisualWork.reason(goal: goal, files: files, tools: tools) { contents[$0] }
    }

    func testFilesPeopleSeeAreSomethingToLookAt() {
        XCTAssertEqual(reason(files: ["/p/site/index.html"]), .files(["index.html"]))
        XCTAssertEqual(reason(files: ["/p/src/App.tsx", "/p/README.md", "/p/src/app.css", "/p/src/App.tsx"]),
                       .files(["App.tsx", "app.css"]), "each file once, and only the ones that show")
        XCTAssertEqual(reason(files: ["/p/scenes/main.tscn"]), .files(["main.tscn"]))
        XCTAssertEqual(reason(files: ["/p/App/Assets.xcassets/AppIcon.appiconset/Contents.json"]), .files(["Contents.json"]))
        XCTAssertNil(reason(files: ["/p/server/main.go", "/p/schema.sql", "/p/Makefile"]))
        XCTAssertNil(reason())
    }

    func testASourceFileCountsWhenItDrawsSomething() {
        let view = "import SwiftUI\n\nstruct Login: View {}"
        XCTAssertEqual(reason(files: ["/p/Login.swift"], contents: ["/p/Login.swift": view]), .files(["Login.swift"]))
        XCTAssertNil(reason(files: ["/p/Parser.swift"], contents: ["/p/Parser.swift": "import Foundation"]))
        XCTAssertNil(reason(files: ["/p/Gone.swift"]), "a file that can't be read says nothing")
        XCTAssertEqual(reason(files: ["/p/plot.py"], contents: ["/p/plot.py": "import matplotlib.pyplot as plt"]),
                       .files(["plot.py"]))
        XCTAssertNil(reason(files: ["/p/job.py"], contents: ["/p/job.py": "import json"]))
    }

    func testTestsOfTheInterfaceAreNotTheInterface() {
        let text = "import SwiftUI"
        for path in ["/p/Tests/AppTests/LoginView.swift", "/p/LoginViewTests.swift", "/p/web/button.test.tsx",
                     "/p/web/__tests__/button.tsx", "/p/test_page.py"] {
            XCTAssertNil(reason(files: [path], contents: [path: text]), path)
        }
        XCTAssertNotNil(reason(files: ["/p/latest/index.html"]), "a folder that only ends like one")
    }

    func testWhatItWorkedWithCounts() {
        XCTAssertEqual(reason(tools: ["read_file", "screenshot", "mouse"]), .looked(.screen))
        XCTAssertEqual(reason(tools: ["screenshot", "browser_screenshot"]), .looked(.web), "the last thing it looked at")
        XCTAssertEqual(reason(tools: ["device_launch", "device_logs"]), .looked(.device))
        XCTAssertNil(reason(tools: ["browser_navigate", "browser_read", "web_fetch", "run_shell_command"]),
                     "looking something up on the web is not the result")
        XCTAssertEqual(reason(files: ["/p/a.css"], tools: ["screenshot"]), .files(["a.css"]), "the files say more")
    }

    func testTheGoalsOwnWordsAreTheLastResort() {
        for goal in ["Add dark mode", "make the GUI nicer", "Build a snake game", "fix the login page", "Center the button.",
                     "update the settings screen", "a chart of last month's sales", "The pop-up should close on Escape"] {
            XCTAssertEqual(reason(goal), .described, goal)
        }
        for goal in ["increase the context window", "design the database schema", "page through the results",
                     "print the dependency graph", "this requires a rebuild", "write a style guide", "speed up the queue"] {
            XCTAssertNil(reason(goal), goal)
        }
    }

    func testTheReasonReadsAsASentence() {
        XCTAssertEqual(VisualWork.Reason.files(["a.css"]).line, "This goal changed a.css.")
        XCTAssertEqual(VisualWork.Reason.files(["a.css", "b.html"]).line, "This goal changed a.css and b.html.")
        XCTAssertEqual(VisualWork.Reason.files(["a", "b", "c", "d"]).line, "This goal changed a and 3 other files that affect what you see.")
        XCTAssertEqual(VisualWork.Reason.looked(.web).line, "This goal worked with a web page.")
    }

    // MARK: The request

    func testTheRequestNamesOnlyTheToolsTheChatHas() {
        let all = GoalScreenshot.request(goal: "ship the page", means: .init(screen: true, browser: true, device: true))
        for word in ["FINISHED GOAL: ship the page", "`screenshot`", "`browser_screenshot`", "`device_screenshot`", "`view_image`",
                     "Change none of the work itself", "not through a subagent"] {
            XCTAssertTrue(all.contains(word), word)
        }
        let web = GoalScreenshot.request(goal: "g", means: .init(screen: false, browser: true, device: false))
        XCTAssertTrue(web.contains("`browser_screenshot`"))
        XCTAssertFalse(web.contains("`screenshot`"))
        XCTAssertFalse(web.contains("device_screenshot"))
        XCTAssertFalse(GoalScreenshot.Means(screen: false, browser: false, device: false).any)
    }

    // MARK: The captures

    private func shot(_ tool: String, _ target: String, _ byte: UInt8) -> GoalScreenshot.Capture {
        .init(tool: tool, target: target, picture: MessageAttachment(kind: .image, name: "\(byte).png", data: Data([byte])))
    }

    func testTheNewestCaptureOfEachViewIsKept() {
        // The first try at the window was blank; the settings window is a second view.
        let kept = GoalScreenshot.keep([shot("screenshot", "MyApp", 1), shot("screenshot", "MyApp", 2),
                                        shot("screenshot", "MyApp Settings", 3)])
        XCTAssertEqual(kept.map(\.name), ["2.png", "3.png"])
        XCTAssertTrue(GoalScreenshot.keep([]).isEmpty)
    }

    func testTheLastCaptureSaysWhetherPictureFilesAreTheResult() {
        XCTAssertEqual(GoalScreenshot.keep([shot("view_image", "mockup.png", 1), shot("browser_screenshot", "http://localhost", 2)])
            .map(\.name), ["2.png"], "a mock-up it compared with")
        XCTAssertEqual(GoalScreenshot.keep([shot("view_image", "icon.png", 1)]).map(\.name), ["1.png"])
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "Safari", 1), shot("view_image", "page.png", 2)]).map(\.name),
                       ["2.png"], "the window came out blank, so it drew the page to a file")
    }

    func testALookAtAPartOfTheScreenIsNotAView() {
        let crops = (1...5).map { shot("screenshot", "\($0), 0, 100, 40", UInt8($0)) }
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "MyApp", 9)] + crops).map(\.name), ["9.png"])
        XCTAssertEqual(GoalScreenshot.keep(crops).count, GoalScreenshot.limit, "unless there is nothing else")
        XCTAssertTrue(GoalScreenshot.isPartOfScreen("10,20,300.5,40"))
        XCTAssertFalse(GoalScreenshot.isPartOfScreen("Notes, Mail, Maps, Music"))
    }

    func testAtMostAFewPicturesAreKept() {
        let kept = GoalScreenshot.keep((1...7).map { shot("screenshot", "view \($0)", UInt8($0)) })
        XCTAssertEqual(kept.map(\.name), ["4.png", "5.png", "6.png", "7.png"], "the newest, in order")
        XCTAssertEqual(kept.count, GoalScreenshot.limit)
    }
}
