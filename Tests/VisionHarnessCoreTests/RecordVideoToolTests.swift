import XCTest
@testable import VisionHarnessCore

/// `record_video` around the recording itself: what a call means, what it has to ask, and what the model and the user
/// each get of a clip. (Recording the screen needs a permission the test machine doesn't have.)
final class RecordVideoToolTests: XCTestCase {
    private var folder: URL!
    private var store: AttachmentStore!

    override func setUpWithError() throws {
        folder = TestClips.folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        store = AttachmentStore(root: folder.appendingPathComponent("kept", isDirectory: true))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private func context(keeping: Bool = true) -> ToolContext {
        var context = ToolContext(workspace: folder, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: folder),
                                  client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []))
        if keeping { context.attachments = store }
        return context
    }

    // MARK: The spec

    func testOnlyWhatTheChatCanRecordIsOffered() throws {
        func offered(_ spec: ToolSpec) throws -> Set<String> {
            let schema = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(spec.parameters.utf8)) as? [String: Any], spec.parameters)
            XCTAssertEqual(schema["type"] as? String, "object")
            return Set((schema["properties"] as? [String: Any] ?? [:]).keys)
        }
        let both = RecordVideoTool.describe(screen: true, devices: true)
        XCTAssertEqual(try offered(both), ["window", "area", "device", "file", "seconds", "actions", "question"])
        XCTAssertEqual(try offered(RecordVideoTool(screen: true).spec), ["window", "area", "file", "seconds", "actions", "question"])
        XCTAssertEqual(try offered(RecordVideoTool.describe(screen: false, devices: true)),
                       ["device", "file", "seconds", "actions", "question"])
        XCTAssertEqual(try offered(RecordVideoTool.describe(screen: false, devices: false)), ["file", "question"])
        XCTAssertTrue(both.description.contains("--write-movie"))
        // The example in it can be played.
        let example = try XCTUnwrap(both.description.range(of: #"\[\{.*?\}\]"#, options: .regularExpression))
        XCTAssertEqual(try ClipScript.parse(String(both.description[example])).get().items.count, 3)
    }

    // MARK: What a call means

    func testWhatACallRecords() {
        XCTAssertEqual(RecordVideoTool.source(#"{"window":"Godot","seconds":3}"#), .window("Godot"))
        XCTAssertEqual(RecordVideoTool.source(#"{"area":"0,0,800,600"}"#), .area("0,0,800,600"))
        XCTAssertEqual(RecordVideoTool.source(#"{"device":"current"}"#), .device(nil))
        XCTAssertEqual(RecordVideoTool.source(#"{"device":true}"#), .device(nil))
        XCTAssertEqual(RecordVideoTool.source(#"{"device":"iPhone 16"}"#), .device("iPhone 16"))
        XCTAssertEqual(RecordVideoTool.source(#"{"file_path":"out.mp4"}"#), .file("out.mp4"))
        XCTAssertEqual(RecordVideoTool.source(#"{"window":"","file":"out.mp4"}"#), .file("out.mp4"), "an empty one isn't meant")
        XCTAssertNil(RecordVideoTool.source("{}"))
        XCTAssertEqual(Engine.preview(of: ToolCall(id: "1", name: "record_video", arguments: #"{"window":"Godot","question":"Does it jump?"}"#)),
                       "Godot", "its card names the window")
    }

    func testHowLongItRecords() {
        func seconds(_ arguments: JSONString) -> Double {
            RecordVideoTool.seconds(arguments, script: (try? RecordVideoTool.script(arguments).get()) ?? ClipScript())
        }
        XCTAssertEqual(seconds("{}"), 5)
        XCTAssertEqual(seconds(#"{"seconds":"3 s"}"#), 3)
        XCTAssertEqual(seconds(#"{"seconds":60}"#), 20)
        XCTAssertEqual(seconds(#"{"seconds":0.1}"#), 1)
        XCTAssertEqual(seconds(#"{"seconds":2,"actions":[{"at":4,"key":"w","hold":2}]}"#), 6.5, "until the last action is over")
    }

    func testWhatItHasToAsk() {
        let policy = PermissionPolicy(preset: .workspaceWrite, workspaceRoot: folder)
        func access(_ arguments: String, tool: String = "record_video") -> ComputerAccess? {
            ComputerAccess.forCall(ToolCall(id: "1", name: tool, arguments: arguments), policy: policy)
        }
        XCTAssertEqual(access(#"{"window":"Godot"}"#), .observe, "like a screenshot")
        XCTAssertEqual(access(#"{"area":"0,0,8,8","actions":[]}"#), .observe)
        XCTAssertEqual(access(#"{"window":"Godot","actions":[{"key":"w"}]}"#), .control, "like the keyboard")
        XCTAssertEqual(access(#"{"window":"Godot","actions":"[{\"x\":1,\"y\":2}]"}"#), .control, "also when written as text")
        XCTAssertNil(access(#"{"device":"current","actions":[{"key":"home"}]}"#), "the device tools' own questions")
        XCTAssertNil(access(#"{"file":"out.mp4"}"#), "a file in the project")
        XCTAssertEqual(access(#"{"file":"/Users/someone/Movies/private.mp4"}"#), .observe)
        XCTAssertEqual(access(#"{"file":"../private.mp4"}"#), .observe)
        // A picture in the project is a file like any other there too; one from elsewhere may show anything.
        XCTAssertNil(access(#"{"file_path":"art/icon.png"}"#, tool: "view_image"))
        XCTAssertEqual(access(#"{"file_path":"/Users/someone/Desktop/private.png"}"#, tool: "view_image"), .observe)
        XCTAssertEqual(access("{}", tool: "view_image"), .observe)
        XCTAssertEqual(access("{}", tool: "mouse"), .control)
        XCTAssertNil(access("{}", tool: "grep"))
    }

    func testMistakesAreSaidBeforeAnythingIsRecorded() async {
        let tool = RecordVideoTool(screen: false)
        let nothing = await tool.execute(args: "{}", in: context())
        XCTAssertTrue(nothing.output.hasPrefix("Error: say what to record"), nothing.output)
        let screen = await tool.execute(args: #"{"window":"Godot"}"#, in: context())
        XCTAssertTrue(screen.output.hasPrefix("Error: this chat can't record the Mac's screen"), screen.output)
        let device = await tool.execute(args: #"{"device":"current"}"#, in: context())
        XCTAssertEqual(device.output, "Error: this chat has no simulators, emulators or phones to record")
        let actions = await tool.execute(args: #"{"window":"Godot","actions":[{"at":1}]}"#, in: context())
        XCTAssertTrue(actions.output.hasPrefix("Error: action 1 needs a key"), actions.output)
        let window = await RecordVideoTool().execute(args: #"{"window":"no window is called this 7391"}"#, in: context())
        XCTAssertTrue(window.output.hasPrefix("Error: no window matching"), window.output)
        let area = await RecordVideoTool().execute(args: #"{"area":"left half"}"#, in: context())
        XCTAssertTrue(area.output.hasPrefix("Error: area must be"), area.output)
    }

    func testAClickMustBeInWhatIsRecorded() {
        let window = CGRect(x: 100, y: 100, width: 400, height: 300)
        let inside = RecordVideoTool.place(.init(x: 200, y: 150, space: .screen), inside: window, capture: nil)
        XCTAssertEqual(try inside.get(), CGPoint(x: 200, y: 150))
        guard case .failure(let problem) = RecordVideoTool.place(.init(x: 20, y: 20, space: .screen), inside: window, capture: nil) else {
            return XCTFail("a click in another app")
        }
        XCTAssertTrue(problem.message.contains("(20,20) is outside what is recorded (x 100–500, y 100–400"), problem.message)
    }

    // MARK: A file the work made

    func testAVideoTheWorkMadeIsShown() async throws {
        let file = try await TestClips.make(in: folder, name: "trailer.mp4")
        let result = await RecordVideoTool(screen: false).execute(args: #"{"file":"trailer.mp4"}"#, in: context())
        XCTAssertTrue(result.output.hasPrefix("Loaded trailer.mp4: 1.0 s, 320×200. The user can play it in the chat."), result.output)
        XCTAssertTrue(result.output.contains("Movement: every frame differs"), result.output)

        // The model gets one picture, never the video.
        XCTAssertEqual(result.images.map(\.kind), [.image])
        XCTAssertEqual(result.images.first?.name, "frames-trailer.jpg")
        XCTAssertNotNil(ImageSize.dimensions(of: try XCTUnwrap(result.images.first?.data)))
        XCTAssertTrue(result.originals.isEmpty)

        // The user gets the clip, in the chat's own folder; the project keeps its file.
        let clip = try XCTUnwrap(result.clips.first)
        XCTAssertTrue(clip.isWorkFile)
        XCTAssertEqual(clip.seconds, 1, accuracy: 0.05)
        XCTAssertEqual(clip.file.name, "trailer.mp4")
        XCTAssertTrue(clip.file.isClip)
        let kept = try XCTUnwrap(clip.file.url)
        XCTAssertEqual(kept.deletingLastPathComponent().lastPathComponent, "kept")
        XCTAssertTrue(FileManager.default.contentsEqual(atPath: kept.path, andPath: file.path))

        // The stored result finds it again.
        XCTAssertEqual(RecordVideoTool.keptClip(in: result.output)?.path, clip.file.path)
        XCTAssertEqual(RecordVideoTool.keptClip(in: result.output)?.name, "trailer.mp4")
        XCTAssertNil(RecordVideoTool.keptClip(in: "Error: nothing"))
        XCTAssertNil(RecordVideoTool.keptClip(in: "(Kept at /tmp/0123456789abcdef-notes.txt.)"))
    }

    func testARecordingIsMovedIntoTheChatAndTellsWhatWasPlayed() async throws {
        let file = try await TestClips.make(in: folder, name: "vision-clip-1.mp4", moving: false)
        let script = try ClipScript.parse(#"[{"at":0.5,"key":"w","hold":2}]"#).get()
        let taken = RecordVideoTool.Taken(file: file, label: "Godot — Level 1: Caves", isTemporary: true, notes: ["Note: something."])
        let result = await RecordVideoTool.deliver(taken, script: script, args: "{}", in: context())
        XCTAssertTrue(result.output.hasPrefix("Recorded Godot — Level 1: Caves: 1.0 s, 320×200."), result.output)
        XCTAssertTrue(result.output.contains("Played: w held 2 s at 0.5 s."), result.output)
        XCTAssertTrue(result.output.contains("Note: something."), result.output)
        XCTAssertTrue(result.output.contains("Movement: none."), result.output)
        XCTAssertEqual(result.clips.first?.file.name, "Godot — Level 1- Caves.mp4")
        XCTAssertEqual(result.clips.first?.isWorkFile, false)
        XCTAssertNotNil(result.clips.first?.file.url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path), "nothing is left in the temporary folder")
    }

    func testWithoutAStoreTheClipIsNotKeptAndThatIsSaid() async throws {
        try await TestClips.make(in: folder)
        let result = await RecordVideoTool(screen: false).execute(args: #"{"file":"clip.mp4"}"#, in: context(keeping: false))
        XCTAssertTrue(result.clips.isEmpty)
        XCTAssertEqual(result.images.count, 1)
        XCTAssertTrue(result.output.contains("The clip itself isn't kept"), result.output)
    }

    func testAGIFIsAPictureThatPlays() async throws {
        let data = TestClips.gif(pictures: 5)
        try data.write(to: folder.appendingPathComponent("walk.gif"))
        let result = await RecordVideoTool(screen: false).execute(args: #"{"file":"walk.gif"}"#, in: context())
        XCTAssertTrue(result.output.hasPrefix("Loaded walk.gif: 1.0 s, 320×200."), result.output)
        XCTAssertTrue(result.clips.isEmpty)
        XCTAssertEqual(result.images.map(\.name), ["frames-walk.gif.jpg"], "the model gets its frames")
        XCTAssertEqual(result.originals.map(\.data), [data], "the user gets the GIF")

        try TestClips.gif(pictures: 1).write(to: folder.appendingPathComponent("still.gif"))
        let still = await RecordVideoTool(screen: false).execute(args: #"{"file":"still.gif"}"#, in: context())
        XCTAssertTrue(still.output.contains("Use view_image"), still.output)
    }

    func testFilesThatCantBeShown() async throws {
        let policy = PermissionPolicy(preset: .workspaceWrite, workspaceRoot: folder)
        func problem(_ name: String, ffmpeg: String? = nil) async -> String {
            switch await RecordVideoTool.workFile(name, policy: policy, ffmpeg: ffmpeg) {
            case .success(let taken): return "loaded \(taken.label)"
            case .failure(let error): return error.message
            }
        }
        for name in ["movie.avi", "notes.txt", "clip.mov"] { try Data([1, 2, 3]).write(to: folder.appendingPathComponent(name)) }
        let missing = await problem("gone.mp4")
        XCTAssertTrue(missing.hasPrefix("there is no file"), missing)
        let text = await problem("notes.txt")
        XCTAssertTrue(text.contains("isn't a video this can show"), text)
        let avi = await problem("movie.avi")
        XCTAssertTrue(avi.contains("ffmpeg, which would convert it, isn't installed"), avi)
        let failed = await problem("movie.avi", ffmpeg: "/usr/bin/false")
        XCTAssertTrue(failed.hasPrefix("ffmpeg couldn't convert movie.avi"), failed)
        let clip = await problem("clip.mov")
        XCTAssertEqual(clip, "loaded clip.mov")
    }

    // MARK: In a run

    /// A `record_video` that has made its clip already.
    private struct MadeClip: ToolExecutor {
        static let name = "record_video"
        static let spec = ToolSpec(name: name, description: "fake", parameters: "{}")
        func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
            var result = ToolResult(output: context.attachments == nil ? "no store" : "Recorded it",
                                    images: [MessageAttachment(kind: .image, name: "frames.png", data: makeTestImage(width: 64, height: 48))])
            result.clips = [RecordedClip(file: AttachmentReference(name: "game.mp4", kind: .file, bytes: 9, path: "/tmp/game.mp4"), seconds: 2)]
            return result
        }
    }

    private func run(_ arguments: [String], vision: Bool = true, asked: LockedList = LockedList(), shown: LockedList) async throws -> RunResult {
        let calls = arguments.enumerated().map { ToolCall(id: "c\($0.offset)", name: "record_video", arguments: $0.element) }
        var turns: [ScriptedClient.Turn] = []
        for call in calls { turns.append(.init(text: "", calls: [call])) }
        turns.append(.init(text: "ok"))
        let client = ScriptedClient(turns: turns)
        var config = EngineConfig(maxIterations: 8, toolTimeout: 5, model: "m", visionEnabled: vision)
        config.attachmentStore = store
        let engine = Engine(client: client, registry: ToolRegistry(tools: [MadeClip()]), systemPrompt: "s", config: config,
                            workspace: folder, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: folder),
                            permissionGate: { _, _, detail in asked.add(detail); return true })
        return try await engine.run(messages: [], userText: "record it", sink: { event in
            if case .toolClips(let id, let clips) = event { shown.add("\(id) clip \(clips.map(\.file.name).joined())") }
            if case .toolImages(let id, _) = event { shown.add("\(id) picture") }
        })
    }

    func testTheUserIsShownTheClipAndTheModelTheFrames() async throws {
        let shown = LockedList()
        let result = try await run([#"{"file":"game.mp4"}"#], shown: shown)
        XCTAssertEqual(shown.items, ["c0 clip game.mp4"], "the clip, and not its frames as well")
        let told = result.messages.first { $0.role == .tool }?.content ?? ""
        XCTAssertTrue(told.hasPrefix("Recorded it"), "the chat's store reached the tool: \(told)")
        let sent = result.messages.compactMap(\.attachments).flatMap { $0 }
        XCTAssertEqual(sent.map(\.name), ["frames.png"], "no video in the request")
        XCTAssertEqual(sent.map(\.kind), [.image])
    }

    func testAModelWithoutVisionIsToldItSawNothing() async throws {
        let shown = LockedList()
        let result = try await run([#"{"file":"game.mp4"}"#], vision: false, shown: shown)
        XCTAssertEqual(shown.items, ["c0 clip game.mp4"])
        XCTAssertTrue(result.messages.compactMap(\.attachments).flatMap { $0 }.isEmpty)
        let told = result.messages.first { $0.role == .tool }?.content ?? ""
        XCTAssertTrue(told.contains("not shown to you"), told)
    }

    func testTheChatAsksOnceForEachKindOfAccess() async throws {
        let asked = LockedList()
        _ = try await run([#"{"file":"game.mp4"}"#, #"{"window":"Game"}"#, #"{"window":"Game"}"#,
                           #"{"window":"Game","actions":[{"key":"w"}]}"#], asked: asked, shown: LockedList())
        XCTAssertEqual(asked.items, [ComputerAccess.observe.prompt, ComputerAccess.control.prompt])
    }
}

/// Recording a simulator, an emulator or a phone, with stand-ins for simctl and adb.
final class DeviceRecordingTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = TestClips.folder()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: folder) }

    private let toolbox = DeviceToolbox(xcrun: "/usr/bin/xcrun", adb: "/sdk/platform-tools/adb", emulator: nil, idb: nil, axe: nil)

    func testASimulatorRecordsUntilItIsStopped() async throws {
        let commands = LockedList()
        let recorder: DeviceRecorder = { program, arguments, started in
            commands.add(([program] + arguments).joined(separator: " ") + " | " + started)
            return .success(DeviceRecording(finish: {
                commands.add("finish")
                try? Data([1, 2, 3]).write(to: URL(fileURLWithPath: arguments.last ?? ""))
                return .text("")
            }))
        }
        let hub = DeviceHub(runner: { _, _, _, _ in .text("") }, launcher: { _, _, _ in nil }, recorder: recorder,
                            toolbox: toolbox, crashReports: folder, scratch: folder)
        let file = folder.appendingPathComponent("clip." + DeviceHub.recordingExtension(.testSimulator))
        let problem = await hub.record(.testSimulator, seconds: 0.2, to: file) { _ in commands.add("play") }
        XCTAssertNil(problem)
        XCTAssertEqual(commands.items, [
            "/usr/bin/xcrun simctl io AAAA-1111 recordVideo --codec=h264 --force \(file.path) | Recording started", "play", "finish",
        ])
        XCTAssertEqual(file.pathExtension, "mov")
    }

    func testASimulatorThatWritesNothingIsAnError() async {
        let hub = DeviceHub(runner: { _, _, _, _ in .text("") }, launcher: { _, _, _ in nil },
                            recorder: { _, _, _ in .success(DeviceRecording(finish: { .text("", status: 1, error: "Unable to record") })) },
                            toolbox: toolbox, crashReports: folder, scratch: folder)
        let problem = await hub.record(.testSimulator, seconds: 0.1, to: folder.appendingPathComponent("a.mov")) { _ in }
        XCTAssertEqual(problem?.message, "couldn't record iPhone 14: Unable to record")

        let refused = DeviceHub(runner: { _, _, _, _ in .text("") }, launcher: { _, _, _ in nil },
                                recorder: { _, _, _ in .failure(DeviceError("no such device")) },
                                toolbox: toolbox, crashReports: folder, scratch: folder)
        let why = await refused.record(.testSimulator, seconds: 0.1, to: folder.appendingPathComponent("a.mov")) { _ in }
        XCTAssertEqual(why?.message, "couldn't record iPhone 14: no such device")
    }

    func testAnEmulatorRecordsForItsTimeAndTheFileIsFetchedAndRemoved() async throws {
        let commands = LockedList()
        let runner: DeviceCommandRunner = { program, arguments, _, _ in
            commands.add(([URL(fileURLWithPath: program).lastPathComponent] + arguments).joined(separator: " "))
            if arguments.contains("pull"), let path = arguments.last {
                try? Data([1, 2, 3]).write(to: URL(fileURLWithPath: path))
            }
            return .text("")
        }
        let hub = DeviceHub(runner: runner, launcher: { _, _, _ in nil }, toolbox: toolbox, crashReports: folder, scratch: folder)
        let file = folder.appendingPathComponent("clip." + DeviceHub.recordingExtension(.testEmulator))
        let problem = await hub.record(.testEmulator, seconds: 2.5, to: file) { _ in commands.add("play") }
        XCTAssertNil(problem)
        let remote = "/sdcard/clip.mp4"
        XCTAssertEqual(commands.items, [
            "adb -s emulator-5554 shell screenrecord --time-limit 4 --bit-rate 4000000 \(remote)", "play",
            "adb -s emulator-5554 pull \(remote) \(file.path)", "adb -s emulator-5554 shell rm -f \(remote)",
        ])
    }

    func testAnEmulatorThatRefusesSaysWhyAndIsLeftClean() async {
        let commands = LockedList()
        let runner: DeviceCommandRunner = { _, arguments, _, _ in
            commands.add(arguments.contains("rm") ? "removed" : "asked")
            return arguments.contains("screenrecord") ? .text("", status: 1, error: "Encoder failed") : .text("")
        }
        let hub = DeviceHub(runner: runner, launcher: { _, _, _ in nil }, toolbox: toolbox, crashReports: folder, scratch: folder)
        let problem = await hub.record(.testEmulator, seconds: 1, to: folder.appendingPathComponent("a.mp4")) { _ in }
        XCTAssertEqual(problem?.message, "couldn't record Pixel 8: Encoder failed")
        XCTAssertEqual(commands.items, ["asked", "removed"])
    }

    /// A real program: it is asked to finish with an interrupt, and gets to write its file first.
    func testARecordingProgramIsInterruptedNotKilled() async throws {
        let script = "trap 'echo written; exit 0' INT; echo Recording started; while :; do sleep 0.05; done"
        let recording = try await DeviceProcess.record("/bin/sh", ["-c", script], "Recording started").get()
        let result = await recording.finish()
        XCTAssertEqual(result.status, 0)
        XCTAssertTrue(result.error.contains("written"), result.error)
    }

    func testARecordingProgramThatGivesUpSaysWhy() async {
        let answer = await DeviceProcess.record("/bin/sh", ["-c", "echo No devices are booted; exit 3"], "Recording started")
        guard case .failure(let error) = answer else { return XCTFail("it isn't recording") }
        XCTAssertTrue(error.message.contains("No devices are booted"), error.message)
        let missing = await DeviceProcess.record("/no/such/program", [], "Recording started")
        guard case .failure = missing else { return XCTFail("it isn't there") }
    }
}
