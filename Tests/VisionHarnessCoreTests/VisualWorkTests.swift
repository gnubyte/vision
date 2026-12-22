import XCTest
@testable import VisionHarnessCore

/// Whether a finished goal has anything to look at, what the agent is asked to do about it, and which of its captures
/// are kept.
final class VisualWorkTests: XCTestCase {
    private func reason(_ goal: String = "do the thing", files: [String] = [], tools: [String] = [],
                        roots: [String] = ["/p"], contents: [String: String] = [:]) -> VisualWork.Reason? {
        VisualWork.reason(goal: goal, files: files, tools: tools, roots: roots) { contents[$0] }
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
        XCTAssertEqual(reason(files: ["/p/make.py"], contents: ["/p/make.py": "from pptx import Presentation"]),
                       .files(["make.py"]))
    }

    func testSlidesDocumentsVideosAndTemplatesAreSomethingToLookAt() {
        for name in ["deck.pptx", "report.pdf", "letter.docx", "cut.mp4", "raw.mov", "contact.php", "cart.liquid", "photo.avif",
                     "flow.mmd", "plan.drawio", "chair.obj"] {
            XCTAssertEqual(reason(files: ["/p/" + name]), .files([name]), name)
        }
        XCTAssertNil(reason(files: ["/p/graph.dot"]), "a Word template or a Graphviz graph")
    }

    func testAKeyFileIsKeynoteSlidesOrAPrivateKey() {
        XCTAssertEqual(reason(files: ["/p/talk.key"], contents: ["/p/talk.key": "PK\u{3}\u{4}\u{14}Index/Document.iwa"]),
                       .files(["talk.key"]))
        XCTAssertNil(reason(files: ["/p/server.key"], contents: ["/p/server.key": "-----BEGIN PRIVATE KEY-----"]))
    }

    func testTestsOfTheInterfaceAreNotTheInterface() {
        let text = "import SwiftUI"
        for path in ["/p/Tests/AppTests/LoginView.swift", "/p/LoginViewTests.swift", "/p/web/button.test.tsx",
                     "/p/web/__tests__/button.tsx", "/p/test_page.py", "/p/AppTests/Page.html", "/p/app/src/androidTest/a.html",
                     "/p/spec/page.html", "/p/ui-tests/page.html", "/p/web/__snapshots__/button.svg", "/p/page_test.html",
                     "/p/Button.spec.tsx", "/p/TESTS/page.html"] {
            XCTAssertNil(reason(files: [path], contents: [path: text]), path)
        }
        for path in ["/p/latest/index.html", "/p/contests/index.html", "/p/contest.html", "/p/latest.html", "/p/Contests/a.html"] {
            XCTAssertNotNil(reason(files: [path]), "only ends like one: \(path)")
        }
    }

    func testAProjectThatSitsInAFolderCalledTestIsNotATest() {
        let page = "/Users/sam/Desktop/test/index.html"
        XCTAssertEqual(reason(files: [page], roots: ["/Users/sam/Desktop/test"]), .files(["index.html"]))
        XCTAssertNil(reason(files: ["/Users/sam/Desktop/test/tests/index.html"], roots: ["/Users/sam/Desktop/test/"]),
                     "its own tests still are")
        XCTAssertNil(reason(files: [page], roots: ["/Users/sam/Desktop"]), "here it is a folder of the project")
        XCTAssertNotNil(reason(files: [page], roots: ["/Users/sam/Desktop", "/Users/sam/Desktop/test"]), "the closest one counts")
        // Outside every folder of the work, or with none known, the name alone says.
        XCTAssertNotNil(reason(files: [page], roots: ["/p"]))
        XCTAssertNotNil(reason(files: [page], roots: []))
        XCTAssertNil(reason(files: ["/Users/sam/Desktop/page.test.html"], roots: []))
        XCTAssertNotNil(reason(files: ["/tests-of-time/index.html"], roots: ["/tests"]), "not inside a folder it only starts like")
        // One folder under two names.
        XCTAssertNotNil(reason(files: ["/private/tmp/test/index.html"], roots: ["/tmp/test"]))
        XCTAssertNotNil(reason(files: ["/var/x/test/index.html"], roots: ["/private/var/x/test"]))
    }

    func testWhatItWorkedWithCounts() {
        XCTAssertEqual(reason(tools: ["read_file", "screenshot", "mouse"]), .looked(.screen))
        XCTAssertEqual(reason(tools: ["screenshot", "browser_screenshot"]), .looked(.web), "the last thing it looked at")
        XCTAssertEqual(reason(tools: ["device_launch", "device_logs"]), .looked(.device))
        XCTAssertNil(reason(tools: ["browser_navigate", "browser_read", "web_fetch", "run_shell_command"]),
                     "looking something up on the web is not the result")
        XCTAssertNil(reason(tools: ["browser_navigate", "browser_snapshot", "browser_find", "browser_evaluate"]))
        XCTAssertEqual(reason(files: ["/p/a.css"], tools: ["screenshot"]), .files(["a.css"]), "the files say more")
    }

    func testActingOnAWebPageCountsAsWorkingWithIt() {
        for tool in ["browser_click", "browser_type", "browser_fill_form", "browser_select_option", "browser_press_key",
                     "browser_drag", "browser_file_upload", "browser_batch", "browser_screenshot"] {
            XCTAssertTrue(BrowserCatalog.names.contains(tool), "no such tool: \(tool)")
            XCTAssertEqual(reason("add three columns to my board", tools: ["browser_navigate", tool, "browser_snapshot"]),
                           .looked(.web), tool)
        }
    }

    func testTheGoalsOwnWordsAreTheLastResort() {
        for goal in ["Add dark mode", "make the GUI nicer", "Build a snake game", "fix the login page", "Center the button.",
                     "update the settings screen", "a chart of last month's sales", "The pop-up should close on Escape",
                     "Make a slide deck about our results", "turn the notes into a PDF", "cut a highlight video from the footage",
                     "Draw an architecture diagram", "Plot revenue by month", "a QR code for the guest wifi",
                     "resize the product images", "a bigger picture on the front"] {
            XCTAssertEqual(reason(goal), .described, goal)
        }
        for goal in ["increase the context window", "design the database schema", "page through the results",
                     "print the dependency graph", "this requires a rebuild", "write a style guide", "speed up the queue",
                     "shrink the Docker image", "rebuild the container images", "update the base image", "mount the disk image",
                     "boot the VM image", "sign the system image", "keep the big picture in mind"] {
            XCTAssertNil(reason(goal), goal)
        }
    }

    func testTheReasonReadsAsASentence() {
        XCTAssertEqual(VisualWork.Reason.files(["a.css"]).line, "This goal changed a.css.")
        XCTAssertEqual(VisualWork.Reason.files(["a.css", "b.html"]).line, "This goal changed a.css and b.html.")
        XCTAssertEqual(VisualWork.Reason.files(["a", "b", "c", "d"]).line, "This goal changed a and 3 other files that affect what you see.")
        XCTAssertEqual(VisualWork.Reason.looked(.web).line, "This goal worked with a web page.")
    }

    // MARK: Files a command made

    /// `made` in `root`, as paths inside it. The files' ages are in seconds, against a start one minute ago.
    private func made(_ files: [(path: String, age: TimeInterval)], in root: FleetTestDirectory,
                      limit: Int = 50) throws -> [String] {
        for file in files {
            let url = try root.write(file.path, "x")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -file.age)],
                                                  ofItemAtPath: url.path)
        }
        let base = root.url.standardizedFileURL.path + "/"
        return VisualWork.made(since: Date(timeIntervalSinceNow: -60), in: root.url, limit: limit).map {
            XCTAssertTrue($0.hasPrefix(base), $0)
            return String($0.dropFirst(base.count))
        }
    }

    func testWhatACommandMadeIsFoundOldestFirst() throws {
        let root = FleetTestDirectory("vision-made")
        defer { root.remove() }
        let files: [(path: String, age: TimeInterval)] = [
            ("before.png", 3_600), ("report.pdf", 10), ("renders/2026/turntable.mp4", 20), ("chart.PNG", 30),
            // Source files (a pull from git writes those too), and files that aren't there to be looked at.
            ("src/app.css", 5), ("src/App.tsx", 5), ("data.json", 5),
            // Folders that hold no results, hidden ones and tests.
            ("node_modules/lib/logo.png", 5), ("Build/icon.png", 5), ("web/dist/index.html", 5), (".cache/thumb.png", 5),
            ("tests/expected.png", 5), ("AppTests/shot.png", 5), ("page.test.html", 5),
        ]
        XCTAssertEqual(try made(files, in: root), ["chart.PNG", "renders/2026/turntable.mp4", "report.pdf"])
        XCTAssertEqual(try made([], in: root, limit: 2), ["renders/2026/turntable.mp4", "report.pdf"], "the newest ones")
        XCTAssertEqual(try made([], in: root, limit: 0), [])
        XCTAssertEqual(VisualWork.made(since: Date(timeIntervalSinceNow: 3_600), in: root.url), [])
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: root.url.appendingPathComponent("nowhere")), [])
    }

    func testTheLookAroundEndsAfterSoManyEntries() throws {
        let root = FleetTestDirectory("vision-made")
        defer { root.remove() }
        for number in 0..<10 { try root.write("shot\(number).png", "x") }
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: root.url).count, 10)
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: root.url, entries: 3).count, 3)
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: root.url, entries: 0), [])
    }

    func testAFolderCalledTestIsLookedThroughWhenTheWorkIsInIt() throws {
        let root = FleetTestDirectory("vision-made")
        defer { root.remove() }
        try root.write("test/index.html", "x")
        let folder = root.folder("test")
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: folder), [folder.standardizedFileURL.path + "/index.html"])
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: root.url), [])
        // Through a link to the folder, under the name the chat knows it by.
        let link = root.url.appendingPathComponent("site")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertEqual(VisualWork.made(since: .distantPast, in: link), [link.standardizedFileURL.path + "/index.html"])
    }

    func testTheHomeFolderAndTheDiskAreNotWalked() {
        for path in ["/", "/Users", "/Users/sam", "/users/Sam", ""] {
            XCTAssertFalse(VisualWork.mayWalk(path, home: "/Users/sam"), path)
        }
        for path in ["/Users/sam/Desktop/site", "/Users/sammy/site", "/Volumes/Work/site", "/private/tmp/site"] {
            XCTAssertTrue(VisualWork.mayWalk(path, home: "/Users/sam"), path)
        }
        XCTAssertFalse(VisualWork.mayWalk("/private/var", home: "/var/home"), "above it, under its other name")
        // The system's own folders, the one all disks are in, and the libraries, where other apps keep their files.
        for path in ["/private", "/Volumes", "/Applications", "/Library", "/Library/Fonts", "/System", "/System/Library/Fonts",
                     "/Users/sam/Library", "/users/sam/library/Mail", "/Users/sam/Library/Containers/com.apple.Notes/Data",
                     "/Users/sam/Library/Application Support", "/Users/sam/Library/Mobile Documents",
                     "/Users/sam/Library/Mobile Documents/com~apple~Pages/Documents"] {
            XCTAssertFalse(VisualWork.mayWalk(path, home: "/Users/sam"), path)
        }
        for path in ["/Volumes/Work", "/Users/sam/Library/Application Support/Vision/chats/1",
                     "/Users/sam/Library/Mobile Documents/com~apple~CloudDocs/site", "/Users/sam/Code/Library", "/Users/sam/Library2"] {
            XCTAssertTrue(VisualWork.mayWalk(path, home: "/Users/sam"), path)
        }
        for path in ["/", "/Users", NSHomeDirectory()] {
            XCTAssertEqual(VisualWork.made(since: .distantPast, in: URL(fileURLWithPath: path)), [], path)
        }
    }

    func testEverythingACommandCanMakeIsWorthAPicture() {
        // (Keynote's extension is a private key's too: that one is told by what is in it.)
        for ext in VisualWork.finishedExtensions.subtracting(["key"]) {
            XCTAssertNotNil(reason(files: ["/p/result." + ext]), ext)
        }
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

    func testTheWholeScreenIsLeftOutBesideAWindow() {
        // First a look at whether the app came up, then its window.
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "screenshot", 1), shot("screenshot", "MyApp", 2)]).map(\.name), ["2.png"])
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "MyApp", 1), shot("screen_watch", "screen_watch", 2)]).map(\.name),
                       ["1.png"])
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "screenshot", 1)]).map(\.name), ["1.png"], "unless there is nothing else")
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "screenshot", 1), shot("screenshot", "0, 0, 50, 50", 2)]).map(\.name),
                       ["1.png"], "a part of the screen is not a window")
        XCTAssertEqual(GoalScreenshot.keep([shot("browser_screenshot", "http://localhost", 1), shot("screenshot", "screenshot", 2)])
            .map(\.name), ["1.png", "2.png"])
    }

    func testAtMostAFewPicturesAreKept() {
        let kept = GoalScreenshot.keep((1...7).map { shot("screenshot", "view \($0)", UInt8($0)) })
        XCTAssertEqual(kept.map(\.name), ["4.png", "5.png", "6.png", "7.png"], "the newest, in order")
        XCTAssertEqual(kept.count, GoalScreenshot.limit)
    }
}
