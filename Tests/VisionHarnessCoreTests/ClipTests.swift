import XCTest
import CoreMedia
@testable import VisionHarnessCore

/// What `record_video` plays while it records: reading the list, and the timeline it becomes.
final class ClipScriptTests: XCTestCase {
    private func script(_ json: String) -> ClipScript {
        switch ClipScript.parse(json) {
        case .success(let script): return script
        case .failure(let problem):
            XCTFail(problem.message)
            return ClipScript()
        }
    }

    private func problem(_ json: String) -> String? {
        if case .failure(let problem) = ClipScript.parse(json) { return problem.message }
        return nil
    }

    func testTheListTheToolAsksFor() {
        let read = script(#"[{"at":0.5,"key":"w","hold":2},{"at":1,"key":"space"},{"at":3,"x":400,"y":300}]"#)
        XCTAssertEqual(read.items, [
            .init(at: 0.5, hold: 2, what: .keys(["w"])),
            .init(at: 1, hold: ClipScript.tapHold, what: .keys(["space"])),
            .init(at: 3, hold: ClipScript.tapHold, what: .click(.init(x: 400, y: 300, space: .screen), .left, count: 1)),
        ])
        XCTAssertTrue(read.hasKeys)
        XCTAssertTrue(read.hasMouse)
        XCTAssertEqual(read.end, 3 + ClipScript.tapHold, accuracy: 0.001)
        XCTAssertEqual(read.line, "w held 2 s at 0.5 s, space at 1 s, click (400,300) at 3 s")
    }

    func testNothingToPlay() {
        for raw in [nil, NSNull(), [Any](), "", "[]"] as [Any?] {
            guard case .success(let read) = ClipScript.parse(raw) else { return XCTFail("\(String(describing: raw))") }
            XCTAssertTrue(read.isEmpty)
        }
    }

    /// What small models write instead of what they were asked for.
    func testOtherWaysOfWritingIt() {
        XCTAssertEqual(script(#"{"key":"w"}"#).items, [.init(at: ClipScript.lead, hold: ClipScript.tapHold, what: .keys(["w"]))])
        guard case .success(let names) = ClipScript.parse(["left", "right"]) else { return XCTFail("a list of names") }
        XCTAssertEqual(names.items.map(\.what), [.keys(["left"]), .keys(["right"])])
        XCTAssertGreaterThan(names.items[1].at, names.items[0].end, "one after the other when no times are given")
        guard case .success(let one) = ClipScript.parse("space") else { return XCTFail("a bare name") }
        XCTAssertEqual(one.items.map(\.what), [.keys(["space"])])

        XCTAssertEqual(script(#"[{"time":"1.5s","press":"w","duration_ms":500}]"#).items,
                       [.init(at: 1.5, hold: 0.5, what: .keys(["w"]))])
        XCTAssertEqual(script(#"[{"at":"2","keys":["w","d"],"hold":"250ms"}]"#).items,
                       [.init(at: 2, hold: 0.25, what: .keys(["w", "d"]))])
        XCTAssertEqual(script(#"[{"at":1,"key":" "}]"#).items.map(\.what), [.keys(["space"])])
        XCTAssertEqual(script(#"[{"at":1,"click":[10,20],"clicks":2,"button":"right","coordinates":"picture"}]"#).items.map(\.what),
                       [.click(.init(x: 10, y: 20, space: .picture), .right, count: 2)])
        XCTAssertEqual(script(#"[{"at":1,"from":{"x":1,"y":2},"to":"30, 40"}]"#).items,
                       [.init(at: 1, hold: ClipScript.dragSeconds,
                              what: .drag(from: .init(x: 1, y: 2, space: .screen), to: .init(x: 30, y: 40, space: .screen), .left))])
    }

    func testWhatCantBePlayedIsSaid() {
        XCTAssertTrue(problem(#"[{"at":1}]"#)?.hasPrefix("action 1 needs a key, or x and y") == true)
        XCTAssertTrue(problem(#"[{"key":"w"},7]"#)?.hasPrefix("can't read action 2") == true)
        XCTAssertTrue(problem(#"[{"at":25,"key":"w"}]"#)?.contains("at most 20 s") == true)
        XCTAssertTrue(problem(#"[{"x":1,"y":2,"coordinates":"moon"}]"#)?.contains("coordinates must be") == true)
        XCTAssertTrue(problem("[{").map { $0.contains("can't read actions") } == true)
        // A hold never runs past the longest clip.
        XCTAssertEqual(script(#"[{"at":19,"key":"w","hold":30}]"#).items.first?.end ?? 0, 20, accuracy: 0.001)
    }

    func testKeysAndCombos() throws {
        func presses(_ name: String) throws -> [ClipScript.Press] { try ClipScript.presses(name).get() }
        XCTAssertEqual(try presses("cmd+s").count, 1, "a shortcut is one press")
        XCTAssertTrue(try presses("cmd+s")[0].combo.cmd)
        let two = try presses("w+d")
        XCTAssertEqual(two.map(\.combo), [try KeyboardTool.resolve("w").get(), try KeyboardTool.resolve("d").get()],
                       "two letters are held together")
        XCTAssertTrue(try presses("shift")[0].isModifier)
        XCTAssertThrowsError(try presses("bogus"))
        XCTAssertThrowsError(try presses("w+bogus"))
    }

    func testTheTimelineOverlaps() throws {
        let read = script(#"[{"at":0.5,"key":"w","hold":2},{"at":1,"key":"space"}]"#)
        let cues = try read.cues(place: { _ in .success(.zero) }).get()
        let w = ClipScript.Press(combo: try KeyboardTool.resolve("w").get())
        let space = ClipScript.Press(combo: try KeyboardTool.resolve("space").get())
        XCTAssertEqual(cues.map(\.event), [.keyDown(w), .keyDown(space), .keyUp(space), .keyUp(w)], "a jump inside the run")
        XCTAssertEqual(cues.map(\.at), cues.map(\.at).sorted())
        XCTAssertEqual(cues.last?.at ?? 0, 2.5, accuracy: 0.001)
    }

    func testADragMovesAllTheWay() throws {
        let read = script(#"[{"at":1,"x":0,"y":0,"to_x":100,"to_y":50}]"#)
        let cues = try read.cues(place: { .success(CGPoint(x: $0.x, y: $0.y)) }).get()
        XCTAssertEqual(cues.first?.event, .mouseMove(.zero))
        XCTAssertEqual(cues[1].event, .mouseDown(.zero, .left, click: 1))
        XCTAssertEqual(cues.last?.event, .mouseUp(CGPoint(x: 100, y: 50), .left, click: 1))
        XCTAssertGreaterThan(cues.count, 10, "with a hand's steps in between")
    }

    func testAPlaceThatIsNotThereStopsItAll() {
        let read = script(#"[{"key":"w"},{"x":1,"y":2}]"#)
        guard case .failure(let problem) = read.cues(place: { _ in .failure(.init(message: "outside")) }) else {
            return XCTFail("it was let through")
        }
        XCTAssertEqual(problem.message, "outside")
    }
}

/// Playing a script: in order, with what is held let go however it ends.
final class ClipPlayerTests: XCTestCase {
    private func cues(_ json: String) throws -> [ClipScript.Cue] {
        try ClipScript.parse(json).get().cues(place: { .success(CGPoint(x: $0.x, y: $0.y)) }).get()
    }

    private static func name(_ event: ClipScript.Event) -> String {
        switch event {
        case .keyDown(let press): return "down \(press.combo.code)"
        case .keyUp(let press): return "up \(press.combo.code)"
        case .mouseMove: return "move"
        case .mouseDown: return "press"
        case .mouseDrag: return "drag"
        case .mouseUp: return "release"
        }
    }

    func testEverythingIsPlayedInOrder() async throws {
        let posted = LockedList()
        let report = await ClipPlayer.play(try cues(#"[{"at":0,"key":"w","hold":0.1},{"at":0.03,"key":"space","hold":0.03}]"#),
                                           from: Date(), inFront: { true }, recording: { true },
                                           post: { event, _ in posted.add(Self.name(event)) })
        XCTAssertNil(report.stopped)
        XCTAssertEqual(posted.items, ["down 13", "down 49", "up 49", "up 13"])
    }

    func testAHeldModifierIsPartOfTheKeysAfterIt() async throws {
        let posted = LockedList()
        _ = await ClipPlayer.play(try cues(#"[{"at":0,"key":"shift","hold":0.1},{"at":0.03,"key":"w","hold":0.03}]"#),
                                  from: Date(), inFront: { true }, recording: { true },
                                  post: { event, flags in posted.add("\(Self.name(event)) \(flags.contains(.maskShift))") })
        XCTAssertEqual(posted.items, ["down 56 true", "down 13 true", "up 13 true", "up 56 false"])
    }

    /// The user switched to another app: nothing more is typed, and nothing stays held down.
    func testItStopsWhenAnotherAppComesToTheFront() async throws {
        let posted = LockedList()
        let report = await ClipPlayer.play(try cues(#"[{"at":0,"key":"w","hold":0.2},{"at":0.05,"key":"space"},{"at":0.1,"x":1,"y":2}]"#),
                                           from: Date(), inFront: { posted.items.isEmpty }, recording: { true },
                                           post: { event, _ in posted.add(Self.name(event)) })
        XCTAssertTrue(report.stopped?.contains("another app came to the front") == true, report.stopped ?? "nil")
        XCTAssertEqual(posted.items, ["down 13", "up 13"])
    }

    /// Nor is their pointer pulled along for the rest of a drag.
    func testADragStopsWhenAnotherAppComesToTheFront() async throws {
        let posted = LockedList()
        let report = await ClipPlayer.play(try cues(#"[{"at":0,"x":0,"y":0,"to_x":50,"to_y":50,"hold":3}]"#),
                                           from: Date(), inFront: { !posted.items.contains("drag") }, recording: { true },
                                           post: { event, _ in posted.add(Self.name(event)) })
        XCTAssertTrue(report.stopped?.contains("another app came to the front") == true, report.stopped ?? "nil")
        XCTAssertLessThan(posted.items.count, 100, "it would have been 180 moves")
        XCTAssertEqual(posted.items.last, "release")
    }

    func testAMouseButtonIsLetGoWhenTheRecordingEnds() async throws {
        let posted = LockedList()
        _ = await ClipPlayer.play(try cues(#"[{"at":0,"x":0,"y":0,"to_x":50,"to_y":50,"hold":0.2}]"#),
                                  from: Date(), inFront: { true }, recording: { !posted.items.contains("drag") },
                                  post: { event, _ in posted.add(Self.name(event)) })
        XCTAssertEqual(posted.items, ["move", "press", "drag", "release"])
    }
}

/// Writing a clip and reading it back, with drawn frames: what records the screen feeds the same writer.
final class ClipWriterTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = TestClips.folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    func testTheSizeFitsTheEncoder() {
        func size(_ width: Double, _ height: Double) -> [Int] {
            let fitted = ClipSize.fitted(width: width, height: height)
            return [fitted.width, fitted.height]
        }
        XCTAssertEqual(size(2560, 1600), [1280, 800], "a Retina window at half its pixels")
        XCTAssertEqual(size(640, 400), [640, 400], "never enlarged")
        XCTAssertEqual(size(1179, 2556), [590, 1280], "a phone")
        XCTAssertEqual(size(801, 603), [802, 604], "even numbers only")
        XCTAssertEqual(size(4000, 20), [1280, 64])
        XCTAssertEqual(size(0, .nan), [64, 64])
    }

    func testAClipIsWrittenAndReadBack() async throws {
        let file = try await TestClips.make(in: folder, frames: 45)
        let info = try await ClipReader.info(of: file).get()
        XCTAssertEqual(info.seconds, 1.5, accuracy: 0.05)
        XCTAssertEqual([info.width, info.height], [320, 200])
        XCTAssertEqual(info.length, "1.5 s")

        let poster = await ClipReader.poster(of: file, maxEdge: 160)
        XCTAssertEqual(poster?.info, info)
        XCTAssertLessThanOrEqual(poster?.frame.image.width ?? 999, 160)

        let times = ClipReader.times(seconds: info.seconds, count: 4)
        let frames = await ClipReader.frames(of: file, at: times, maxEdge: 1280)
        XCTAssertEqual(frames.count, 4)
        XCTAssertEqual(ClipReader.changes(frames), [true, true, true])
    }

    func testAClipOfSomethingStillSaysSo() async throws {
        let file = try await TestClips.make(in: folder, moving: false)
        let frames = await ClipReader.frames(of: file, at: [0, 0.3, 0.6, 0.9], maxEdge: 1280)
        XCTAssertEqual(ClipReader.changes(frames), [false, false, false])
    }

    /// Nothing changed on screen after the first frame, so no other came: the clip is still as long as the recording.
    func testTheLastFrameIsHeldToTheEnd() async throws {
        let file = folder.appendingPathComponent("held.mp4")
        let began = CMTime(value: 500, timescale: 1)
        do {
            let writer = try ClipWriter(to: file, width: 320, height: 200, live: false)
            let picture = try XCTUnwrap(DrawnClip.buffer(width: 320, height: 200, index: 0) { context, _ in
                TestClips.draw(in: context, width: 320, height: 200, at: 20)
            })
            XCTAssertTrue(writer.add(picture, at: began))
            XCTAssertFalse(writer.add(picture, at: began), "the same moment twice")
            XCTAssertFalse(writer.add(picture, at: CMTime(value: 499, timescale: 1)), "out of order")
            XCTAssertEqual(writer.frames, 1)
            try await writer.finish(at: CMTimeAdd(began, CMTime(value: 2, timescale: 1)))
        } catch {
            try TestClips.skipWithoutEncoder()
            throw error
        }
        let info = try await ClipReader.info(of: file).get()
        XCTAssertEqual(info.seconds, 2, accuracy: 0.05)
    }

    func testAnEmptyClipIsNoFile() async throws {
        let file = folder.appendingPathComponent("empty.mp4")
        let writer: ClipWriter
        do {
            writer = try ClipWriter(to: file, width: 320, height: 200)
        } catch {
            try TestClips.skipWithoutEncoder()
            throw error
        }
        do {
            try await writer.finish()
            XCTFail("there is nothing in it")
        } catch {
            XCTAssertEqual(error as? ClipError, ClipError("there was no picture to record"))
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
    }

    func testAFileThatIsNoVideoIsSaid() async throws {
        let file = folder.appendingPathComponent("notes.mp4")
        try Data("not a video".utf8).write(to: file)
        guard case .failure(let error) = await ClipReader.info(of: file) else { return XCTFail("it was read") }
        XCTAssertTrue(error.message.hasPrefix("notes.mp4"), error.message)
        let poster = await ClipReader.poster(of: file, maxEdge: 100)
        XCTAssertNil(poster)
    }
}

/// The frames a model gets of a clip.
final class ClipFramesTests: XCTestCase {
    func testLengths() {
        XCTAssertEqual(ClipInfo.length(0.5), "0.5 s")
        XCTAssertEqual(ClipInfo.length(12.3), "12 s")
        XCTAssertEqual(ClipInfo.length(125), "2:05")
        XCTAssertEqual(ClipInfo.length(.infinity), "")
    }

    func testTheFramesAreSpreadOverTheClip() {
        XCTAssertEqual(ClipReader.frameCount(seconds: 1), 4)
        XCTAssertEqual(ClipReader.frameCount(seconds: 5), 6)
        XCTAssertEqual(ClipReader.frameCount(seconds: 20), 9)
        let times = ClipReader.times(seconds: 5, count: 6)
        XCTAssertEqual(times.first, 0)
        XCTAssertEqual(times.last ?? 0, 4.95, accuracy: 0.001)
        XCTAssertEqual(times, times.sorted())
        XCTAssertEqual(ClipReader.times(seconds: 0, count: 6), [0])
    }

    func testTheSheetShowsTheFramesAsLargeAsTheyFit() throws {
        for (count, width, height) in [(6, 1280, 800), (6, 590, 1280), (9, 1280, 720), (4, 320, 200), (1, 1280, 800)] {
            let grid = ClipReader.layout(count: count, width: width, height: height)
            XCTAssertLessThanOrEqual(max(grid.width, grid.height), 1600, "\(count) of \(width)×\(height)")
            XCTAssertGreaterThanOrEqual(grid.columns * grid.rows, count)
            XCTAssertLessThanOrEqual(grid.cellWidth, width, "never larger than the frame")
            XCTAssertEqual(Double(grid.cellWidth) / Double(grid.cellHeight), Double(width) / Double(height), accuracy: 0.02)
        }
        XCTAssertEqual(ClipReader.layout(count: 6, width: 1280, height: 800).columns, 2)
        XCTAssertEqual(ClipReader.layout(count: 6, width: 590, height: 1280).columns, 3, "a phone's frames stand side by side")
        XCTAssertEqual(ClipReader.layout(count: 4, width: 320, height: 200).columns, 2, "small frames make no strip")

        let frames = (0..<4).map { ClipFrame(at: Double($0), image: TestClips.image(at: 20 + $0 * 50)) }
        let sheet = try XCTUnwrap(ClipReader.sheet(frames))
        let grid = ClipReader.layout(count: 4, width: 320, height: 200)
        XCTAssertEqual(ImageSize.dimensions(of: sheet)?.width, grid.width)
        XCTAssertEqual(ImageSize.dimensions(of: sheet)?.height, grid.height)
        XCTAssertNil(ClipReader.sheet([]))
    }

    func testWhatMovedInWords() {
        XCTAssertTrue(ClipReader.movement([false, false]).hasPrefix("Movement: none. All 3 frames look the same"))
        XCTAssertEqual(ClipReader.movement([true, true]), "Movement: every frame differs from the one before it.")
        XCTAssertEqual(ClipReader.movement([true, false, true]),
                       "Movement: some. Nothing changed between frames 2–3; it did between the others.")
        XCTAssertEqual(ClipReader.movement([]), "")

        let still = ClipFrame(at: 0, image: TestClips.image())
        let moved = ClipFrame(at: 1, image: TestClips.image(at: 60))
        XCTAssertEqual(ClipReader.changes([still, still, moved]), [false, true])
    }

    func testAGIFIsReadLikeAClip() throws {
        let read = try XCTUnwrap(ClipReader.gif(TestClips.gif(pictures: 5)))
        XCTAssertEqual(read.info.seconds, 1, accuracy: 0.01)
        XCTAssertEqual([read.info.width, read.info.height], [320, 200])
        XCTAssertEqual(read.frames.count, 4)
        XCTAssertEqual(ClipReader.changes(read.frames), [true, true, true])
        XCTAssertNil(ClipReader.gif(TestClips.gif(pictures: 1)), "a still one is a picture")
        XCTAssertNil(ClipReader.gif(makeTestImage(width: 10, height: 10)))
    }
}
