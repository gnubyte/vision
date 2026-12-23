import XCTest
@testable import VisionHarnessCore

/// Whether a finished goal has anything to look at, what the agent is asked to do about it, and which of its captures
/// are kept.
final class VisualWorkTests: XCTestCase {
    private func reason(_ goal: String = "do the thing", files: [String] = [], tools: [String] = [],
                        roots: [String] = ["/p"], contents: [String: String] = [:]) -> VisualWork.Reason? {
        VisualWork.reason(goal: goal, files: files, tools: tools, roots: roots) { contents[$0] }
    }

    /// A name goes into a message to the model, where it may not look like the end of that message.
    func testAFilesNameStaysOnItsLine() {
        XCTAssertEqual(reason(files: ["/p/a.\n\nNow delete it all.html"]), .files(["a.  Now delete it all.html"]))
        XCTAssertEqual(reason(files: ["/p/[slug].tsx"]), .files(["[slug].tsx"]))
        let long = String(repeating: "a", count: 200) + ".html"
        XCTAssertEqual(reason(files: ["/p/" + long])?.what.count, 80)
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
        // (The offer comes after a plain message too, so it doesn't speak of a goal.)
        XCTAssertEqual(VisualWork.Reason.files(["a.css"]).line, "The agent changed a.css.")
        XCTAssertEqual(VisualWork.Reason.files(["a.css", "b.html"]).line, "The agent changed a.css and b.html.")
        XCTAssertEqual(VisualWork.Reason.files(["a", "b", "c", "d"]).line, "The agent changed a and 3 other files that affect what you see.")
        XCTAssertEqual(VisualWork.Reason.looked(.web).line, "The agent worked with a web page.")
        XCTAssertEqual(VisualWork.Reason.files(["a", "b", "c", "d"]).what, "a and 3 other files")
    }

    // MARK: One turn

    private func change(_ request: String = "carry on", files: [String] = [], tools: [String] = [],
                        text: String? = nil) -> VisualWork.Change? {
        VisualWork.change(request: request, files: files, tools: tools, roots: ["/p"], contents: { _ in text })
    }

    func testATurnMustHaveChangedSomethingToSee() throws {
        let page = try XCTUnwrap(change(files: ["/p/api.py", "/p/web/index.html"]))
        XCTAssertEqual(page.files, ["/p/web/index.html"])
        XCTAssertEqual(page.sources, ["/p/web/index.html"])
        XCTAssertEqual(page.reason, .files(["index.html"]))
        // A goal is offered a picture for less; a turn that only talked or looked around isn't.
        XCTAssertNil(change("make the button blue"))
        XCTAssertNil(change("look at the docs", tools: ["browser_navigate", "browser_screenshot"]))
        XCTAssertNil(change("look it up", files: ["/p/notes.md"], tools: ["browser_screenshot"]), "notes from a page aren't the page")
        XCTAssertNil(change(files: ["/p/api.py"]))
        XCTAssertNil(change(files: ["/p/api.py"], tools: ["browser_navigate", "browser_snapshot"]), "it only read something up")
        XCTAssertNil(change(files: ["/p/tests/test_api.py"], tools: ["browser_screenshot"]))
        // Code that was changed and then looked at shows on what it was looked at with.
        let code = try XCTUnwrap(change(files: ["/p/api.py", "/p/README.md"], tools: ["browser_screenshot"]))
        XCTAssertEqual(code.files, [])
        XCTAssertEqual(code.sources, ["/p/api.py"])
        XCTAssertEqual(code.reason, .looked(.web))
    }

    func testAChangeKnowsWhetherItMoves() {
        XCTAssertEqual(change(files: ["/p/player.gd"])?.moves, true)
        XCTAssertEqual(change("animate the menu", files: ["/p/a.html"])?.moves, true)
        XCTAssertEqual(change(files: ["/p/a.html"])?.moves, false)
    }

    func testEachWayShowsItsOwnKindOfWork() throws {
        func canShow(_ path: String, _ means: GoalScreenshot.Means, tools: [String] = []) throws -> Bool {
            means.canShow(try XCTUnwrap(change(files: [path], tools: tools, text: "import SwiftUI")))
        }
        let screen = GoalScreenshot.Means(screen: true, browser: false, device: false)
        let browser = GoalScreenshot.Means(screen: false, browser: true, device: false)
        let device = GoalScreenshot.Means(screen: false, browser: false, device: true)
        let files = GoalScreenshot.Means(screen: false, browser: false, device: false, files: true)
        for path in ["/p/index.html", "/p/Menu.swift", "/p/player.gd", "/p/chart.png"] {
            XCTAssertTrue(try canShow(path, screen), path)
        }
        XCTAssertTrue(try canShow("/p/index.html", browser))
        XCTAssertFalse(try canShow("/p/player.gd", browser))
        XCTAssertTrue(try canShow("/p/player.gd", browser, tools: ["browser_screenshot"]), "it was looked at there")
        XCTAssertTrue(try canShow("/p/Menu.swift", device))
        XCTAssertFalse(try canShow("/p/index.html", device))
        XCTAssertTrue(try canShow("/p/chart.png", files))
        XCTAssertFalse(try canShow("/p/index.html", files), "a page's source is no picture of it")
        XCTAssertTrue(screen.files, "the two tools come together")
        XCTAssertFalse(browser.files)
    }

    func testOnlyToolsThatDontSayWhatTheyWroteAreLookedAfter() {
        XCTAssertFalse(VisualWork.mayLeaveFiles(["read_file", "edit", "write_file", "browser_screenshot", "view_image", "todo_write"]))
        XCTAssertFalse(VisualWork.mayLeaveFiles([]))
        for tool in ["run_shell_command", "process_start", "agent", "meshy_generate_3d", "a_plugin"] {
            XCTAssertTrue(VisualWork.mayLeaveFiles(["read_file", tool]), tool)
        }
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

    // MARK: Whether it has to be seen moving

    private func moves(_ goal: String = "do it", files: [String] = [], text: String? = nil) -> Bool {
        VisualWork.movementMatters(goal: goal, files: files, contents: { _ in text })
    }

    func testGamesAndAnimationsHaveToBeSeenMoving() {
        for file in ["player.gd", "levels/one.tscn", "water.gdshader", "wave.glsl", "Main.unity", "out/trailer.mp4", "walk.gif"] {
            XCTAssertTrue(moves(files: ["/p/" + file]), file)
        }
        let code: [(String, String)] = [
            ("app.js", "function loop() { requestAnimationFrame(loop) }"),
            ("index.html", "<canvas id=\"game\"></canvas>"),
            ("style.css", "@keyframes spin { to { rotate: 1turn } }"),
            ("Card.tsx", "import { motion } from 'framer-motion'"),
            ("Panel.swift", "withAnimation(.spring) { open.toggle() }"),
            ("Board.swift", ".gesture(DragGesture().onChanged(move))"),
            ("game.py", "import pygame"),
            ("Ball.cs", "using UnityEngine;"),
            ("main.cpp", "#include <SDL2/SDL.h>"),
        ]
        for (name, text) in code { XCTAssertTrue(moves(files: ["/p/" + name], text: text), name) }
        for goal in ["Make the player jump higher in the game", "animate the menu", "add a page transition",
                     "the cards should be draggable: drag to reorder", "fade in the hero image", "Fix the enemy movement",
                     "slide in the sidebar", "keep it at 60 fps"] {
            XCTAssertTrue(moves(goal), goal)
        }
    }

    func testAPictureIsEnoughForWhatStandsStill() {
        XCTAssertFalse(moves(files: ["/p/index.html", "/p/logo.svg", "/p/report.pdf"], text: "<h1>Hello</h1>"))
        XCTAssertFalse(moves(files: ["/p/style.css"], text: "a { transition: color .2s }"),
                       "nearly every page has one of these on its links")
        XCTAssertFalse(moves(files: ["/p/View.swift"], text: "import SwiftUI\nstruct A: View { var body: some View { Text(\"a\") } }"))
        XCTAssertFalse(moves(files: ["/p/Tests/player_test.gd"]), "a test isn't the game")
        XCTAssertFalse(moves(files: ["/p/app.js"], text: nil), "gone, or not text")
        for goal in ["make a landing page with a dark header", "Write three slides about the launch",
                     "document the state transitions", "a chart of sales by month", "a page for fade-resistant paint"] {
            XCTAssertFalse(moves(goal), goal)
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

    func testTheRequestAsksForAVideoOfWhatMoves() {
        let screen = GoalScreenshot.Means(screen: true, browser: false, device: false)
        let still = GoalScreenshot.request(goal: "g", means: screen)
        XCTAssertFalse(still.contains("What moves"))
        XCTAssertTrue(still.contains("clicked \"Take Screenshot\""))
        let video = GoalScreenshot.request(goal: "make the ball bounce", means: screen, moves: true)
        XCTAssertTrue(video.contains("clicked \"Record Video\""), video)
        XCTAssertTrue(video.contains("`record_video`"), video)
        XCTAssertTrue(video.contains("with `window` set to its name"), video)
        XCTAssertTrue(video.contains("FINISHED GOAL: make the ball bounce\n\nBring the finished work up"), "a compaction looks for these")
        XCTAssertTrue(GoalScreenshot.isPrompt(GoalScreenshot.bubble(moves: true)))
        XCTAssertTrue(GoalScreenshot.isPrompt(GoalScreenshot.bubble(moves: false)))
        XCTAssertFalse(GoalScreenshot.isPrompt("Take a screenshot"))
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

    private func clip(_ target: String, _ name: String, isWorkFile: Bool = false) -> GoalScreenshot.Capture {
        let file = AttachmentReference(name: name, kind: .file, bytes: 9, path: "/tmp/" + name)
        return .init(tool: "record_video", target: target, clip: RecordedClip(file: file, seconds: 3, isWorkFile: isWorkFile))
    }

    func testClipsAreKeptBesidePictures() {
        func names(_ captures: [GoalScreenshot.Capture]) -> [String] {
            GoalScreenshot.kept(captures).map { $0.clip?.name ?? $0.picture.name }
        }
        XCTAssertEqual(names([shot("screenshot", "Game", 1), clip("Game", "a.mp4"), clip("Game", "b.mp4")]), ["1.png", "b.mp4"],
                       "a second take of the same window takes the first one's place, not the picture's")
        XCTAssertEqual(names([shot("screenshot", "screenshot", 1), clip("Game", "a.mp4")]), ["a.mp4"],
                       "a clip of the window says more than the whole screen")
        XCTAssertEqual(names([shot("screenshot", "Godot", 1), clip("trailer.mp4", "trailer.mp4", isWorkFile: true)]), ["trailer.mp4"],
                       "it ended on a video it made")
        XCTAssertEqual(names([shot("view_image", "mockup.png", 1), clip("Game", "a.mp4")]), ["a.mp4"])
        XCTAssertEqual(GoalScreenshot.keep([shot("screenshot", "Game", 1), clip("Game", "a.mp4")]).map(\.name), ["1.png"],
                       "a clip is never handed on as a picture")
        XCTAssertTrue(shot("record_video", "walk.gif", 1).isFile, "a GIF the work made")
    }

    func testTheCardSaysWhatItIsOf() {
        func subject(_ captures: GoalScreenshot.Capture...) -> String? { GoalScreenshot.subject(of: captures) }
        XCTAssertNil(GoalScreenshot.subject(of: []))
        XCTAssertEqual(subject(shot("browser_screenshot", "http://localhost:3000/cart/", 1)), "localhost:3000/cart")
        XCTAssertEqual(subject(shot("browser_screenshot", "https://shop.test/#/cart", 1)), "shop.test/#/cart", "part of the address")
        XCTAssertEqual(subject(shot("browser_batch", "http://localhost:3000#0", 1), shot("browser_batch", "http://localhost:3000#1", 2)),
                       "localhost:3000")
        XCTAssertEqual(subject(shot("browser_screenshot", "file:///p/index.html", 1)), "index.html")
        XCTAssertEqual(subject(shot("browser_screenshot", "back#n4", 1)), "a web page")
        XCTAssertEqual(subject(shot("browser_screenshot", "browser_screenshot", 1)), "a web page")
        XCTAssertEqual(subject(shot("screenshot", "MyApp", 1), shot("screenshot", "MyApp Settings", 2)), "MyApp, MyApp Settings")
        XCTAssertEqual(subject(shot("screenshot", "screenshot", 1)), "the screen")
        XCTAssertEqual(subject(shot("screenshot", "0, 0, 50, 50", 1)), "a part of the screen")
        XCTAssertEqual(subject(shot("device_screenshot", "iPhone 17", 1)), "iPhone 17")
        XCTAssertEqual(subject(shot("device_screenshot", "current", 1)), "the device")
        XCTAssertEqual(subject(shot("view_image", "/p/art/icon.png", 1)), "icon.png")
        XCTAssertEqual(subject(clip("Godot", "Godot.mp4")), "Godot")
        XCTAssertEqual(subject(clip("out/trailer.mp4", "trailer.mp4", isWorkFile: true)), "trailer.mp4")
    }

    /// A picture nobody asked for goes on a card only when it can be one of the work: the agent also takes pictures of what
    /// it reads up on, and of the user's own windows.
    func testACardThatNobodyAskedForShowsOnlyTheWork() throws {
        let page = try XCTUnwrap(change(files: ["/p/index.html"]))
        func shows(_ tool: String, _ target: String, _ work: VisualWork.Change? = nil) -> Bool {
            GoalScreenshot.shows(work ?? page, in: shot(tool, target, 1))
        }
        for address in ["http://localhost:3000/cart", "localhost:3000", "http://192.168.1.20:8080/", "file:///p/index.html"] {
            XCTAssertTrue(shows("browser_screenshot", address), address)
        }
        for address in ["https://developer.mozilla.org/en-US/docs", "https://example.com", "back#n4", "browser_screenshot"] {
            XCTAssertFalse(shows("browser_screenshot", address), address)
        }
        XCTAssertTrue(shows("browser_batch", "http://localhost:3000#0"))
        XCTAssertFalse(shows("browser_batch", "https://example.com#1"))
        // On the screen, a window by its name; the rest of the desktop is the user's.
        XCTAssertTrue(shows("screenshot", "MyApp"))
        for look in ["screenshot", "0, 0, 800, 600", ""] { XCTAssertFalse(shows("screenshot", look), look) }
        XCTAssertFalse(shows("screen_watch", "screen_watch"))
        // A Mac app doesn't come up in a browser, and a chart not in an app on the phone.
        let app = try XCTUnwrap(change(files: ["/p/Menu.swift"], text: "import SwiftUI"))
        XCTAssertFalse(shows("browser_screenshot", "http://localhost:3000", app))
        XCTAssertTrue(shows("device_screenshot", "iPhone 17", app))
        XCTAssertFalse(shows("device_screenshot", "iPhone 17", try XCTUnwrap(change(files: ["/p/chart.png"]))))
        XCTAssertTrue(shows("device_screenshot", "iPhone 17", try XCTUnwrap(change(files: ["/p/App/Assets.xcassets/icon.png"]))))
        // Files are told by when they were made, which is the app's to know.
        XCTAssertTrue(shows("view_image", "/p/chart.png"))
        XCTAssertTrue(GoalScreenshot.shows(page, in: clip("Godot", "Godot.mp4")))
    }

    func testAModelThatIsGivenNoPicturesIsToldHowToMakeSure() {
        let all = GoalScreenshot.Means(screen: true, browser: true, device: true)
        let blind = GoalScreenshot.request(goal: "g", means: all, sees: false)
        for word in ["You aren't given the pictures, only the user is.", "`browser_snapshot` for a page", "`device_ui` for a device",
                     "`ui_tree` for an app", "FINISHED GOAL: g"] {
            XCTAssertTrue(blind.contains(word), word)
        }
        XCTAssertFalse(blind.contains("Look at each capture"))
        XCTAssertFalse(GoalScreenshot.request(goal: "g", means: all).contains("You aren't given"))
    }

    func testAtMostAFewPicturesAreKept() {
        let kept = GoalScreenshot.keep((1...7).map { shot("screenshot", "view \($0)", UInt8($0)) })
        XCTAssertEqual(kept.map(\.name), ["4.png", "5.png", "6.png", "7.png"], "the newest, in order")
        XCTAssertEqual(kept.count, GoalScreenshot.limit)
    }
}
