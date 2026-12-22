import XCTest
@testable import VisionHarnessCore

/// Whose file is whose: who may change what while several agents work in one folder, how long somebody waits for a
/// file, and what the tools say when they may not write.
final class WorkspaceClaimsTests: XCTestCase {
    private var root: FleetTestDirectory!
    private let ui = Claimant(id: "1", name: "UI", chat: "chat")
    private let api = Claimant(id: "2", name: "API layer", chat: "chat")
    private let main = Claimant(id: "chat:chat", name: "the main agent", chat: "chat", isSubagent: false)

    override func setUp() {
        super.setUp()
        root = FleetTestDirectory("vision-claims")
    }

    override func tearDown() {
        root.remove()
        super.tearDown()
    }

    private func path(_ relative: String) -> ClaimPath {
        ClaimPath(root.url.appendingPathComponent(relative), workspace: root.url)
    }

    private func reserved(_ text: String) throws -> ClaimPath {
        try XCTUnwrap(ClaimPath.reserving(text, policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root.url)), text)
    }

    /// Claims with the two subagents at work.
    private func atWork(patience: TimeInterval = 4) -> WorkspaceClaims {
        let claims = WorkspaceClaims(patience: patience)
        claims.begin(ui, in: root.url)
        claims.begin(api, in: root.url)
        return claims
    }

    private func context(_ claimant: Claimant, _ claims: WorkspaceClaims, ledger: FileLedger? = nil) -> ToolContext {
        ToolContext(workspace: root.url, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root.url),
                    client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []),
                    fileLedger: ledger, claims: claims, claimant: claimant)
    }

    private func text(_ relative: String) -> String? {
        try? String(contentsOf: root.url.appendingPathComponent(relative), encoding: .utf8)
    }

    // MARK: - Taking files

    func testAFileIsItsAgentsUntilTheAgentEnds() {
        let claims = atWork()
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: ui), [])
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: api).map(\.holder), [ui])
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: main).map(\.holder), [ui], "the chat's own agent has to ask too")
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: ui), [], "its own file is never in its way")
        XCTAssertEqual(claims.takeNow([path("b.swift")], for: api), [])

        claims.end(ui)
        claims.end(ui)
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: api), [])
        XCTAssertEqual(claims.atWork.map(\.claimant), [api])
        XCTAssertEqual(claims.atWork.first?.files, ["b.swift", "a.swift"])
    }

    func testTheChatsOwnAgentHoldsNothing() {
        let claims = atWork()
        claims.begin(main, in: root.url)
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: main), [])
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: ui), [])
    }

    func testSeveralFilesAreTakenTogetherOrNotAtAll() {
        let claims = atWork()
        claims.takeNow([path("a.swift")], for: ui)
        XCTAssertEqual(claims.takeNow([path("b.swift"), path("a.swift")], for: api).map(\.asked.shown), ["a.swift"])
        XCTAssertEqual(claims.takeNow([path("b.swift")], for: ui), [], "nothing was taken with the one that was refused")
    }

    /// A tool that was given up on may still be running when its agent is over.
    func testAnAgentThatEndedLeavesNothingBehind() async {
        let claims = atWork()
        claims.end(ui)
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: ui), [])
        let late = await claims.take([path("a.swift")], for: ui)
        XCTAssertEqual(late, [])
        XCTAssertEqual(claims.takeNow([path("a.swift")], for: api), [])
    }

    // MARK: - Waiting

    func testAskedAgainItWaitsUntilTheFileIsFree() async throws {
        let claims = atWork(), file = path("a.swift"), api = self.api
        claims.takeNow([file], for: ui)
        let first = try await fleetBounded(2) { await claims.take([file], for: api) }
        XCTAssertEqual(first.map(\.holder), [ui], "the first answer comes at once, so it can do something else")

        let second = FleetPending { await claims.take([file], for: api) }
        let waits = await fleetEventually { claims.waitingCount == 1 }
        XCTAssertTrue(waits)
        XCTAssertFalse(second.isDone)
        claims.end(ui)
        let answer = try await second.value()
        XCTAssertEqual(answer, [])
        XCTAssertEqual(claims.takeNow([file], for: main).map(\.holder), [api], "it has the file now")
        XCTAssertEqual(claims.waitingCount, 0)
    }

    func testItDoesntWaitForEver() async throws {
        let claims = atWork(patience: 0.05), file = path("a.swift"), api = self.api
        claims.takeNow([file], for: ui)
        let first = try await fleetBounded(4) { await claims.take([file], for: api) }
        let second = try await fleetBounded(4) { await claims.take([file], for: api) }
        XCTAssertEqual(first.map(\.holder), [ui])
        XCTAssertEqual(second.map(\.holder), [ui])
        XCTAssertEqual(claims.waitingCount, 0)
    }

    func testStopEndsTheWaitAtOnce() async throws {
        let claims = atWork(patience: 60), file = path("a.swift"), api = self.api
        claims.takeNow([file], for: ui)
        let waiting = FleetPending { await claims.take([file], for: api, waiting: .always) }
        let waits = await fleetEventually { claims.waitingCount == 1 }
        XCTAssertTrue(waits)
        waiting.cancel()
        let answer = try await waiting.value()
        XCTAssertEqual(answer.map(\.holder), [ui])
        XCTAssertEqual(claims.waitingCount, 0)
    }

    func testTwoAgentsNeverWaitForEachOther() async throws {
        let claims = atWork(patience: 60), a = path("a.swift"), b = path("b.swift"), ui = self.ui, api = self.api
        claims.takeNow([a], for: ui)
        claims.takeNow([b], for: api)
        let first = FleetPending { await claims.take([b], for: ui, waiting: .always) }
        let waits = await fleetEventually { claims.waitingCount == 1 }
        XCTAssertTrue(waits)
        // The one it waits for asks for its file: waiting too would leave both stuck.
        let second = try await fleetBounded(4) { await claims.take([a], for: api, waiting: .always) }
        XCTAssertEqual(second.map(\.holder), [ui])
        claims.end(api)
        let answer = try await first.value()
        XCTAssertEqual(answer, [])
    }

    func testNoAgentAtWorkWaitsForOneThatHasNoServer() async throws {
        // It may be the one with the slot that the other waits for.
        let claims = atWork(patience: 60), file = path("a.swift"), api = self.api
        claims.takeNow([file], for: ui)
        claims.waitsForServer(ui, true)
        for _ in 0..<2 {
            let answer = try await fleetBounded(4) { await claims.take([file], for: api) }
            XCTAssertEqual(answer.map(\.holder), [ui])
        }
        let told = await WriteFileTool().execute(args: #"{"file_path":"a.swift","content":"x"}"#, in: context(main, claims))
        XCTAssertTrue(told.output.contains("“UI” (it is waiting for a model server)"), told.output)

        // Once it is at work it is worth waiting for, until it loses its server.
        claims.waitsForServer(ui, false)
        let waiting = FleetPending { await claims.take([file], for: api) }
        let waits = await fleetEventually { claims.waitingCount == 1 }
        XCTAssertTrue(waits)
        claims.waitsForServer(ui, true)
        let answer = try await waiting.value()
        XCTAssertEqual(answer.map(\.holder), [ui])
        XCTAssertEqual(claims.waitingCount, 0)
    }

    // MARK: - Which paths are the same

    func testEverythingIsRecognisedHoweverItIsNamed() throws {
        for text in [".", "./", "/", "..", "*", "**", "**/*", "*.*", root.url.path] {
            XCTAssertTrue(try reserved(text).coversAll(of: root.url), text)
        }
        for text in ["src/", "src/**", "*.ts", "**/*.ts", "web/*", "a.txt"] {
            XCTAssertFalse(try reserved(text).coversAll(of: root.url), text)
        }
    }

    func testFoldersAndGlobsCoverWhatIsInThem() throws {
        _ = root.folder("Sources")
        let cases: [(String, String, Bool)] = [
            ("Sources/A.swift", "Sources/A.swift", true),
            ("Sources/A.swift", "Sources/B.swift", false),
            ("Sources", "Sources/A.swift", true),
            ("Sources", "SourcesOld/A.swift", false),
            ("docs/", "docs/new/page.md", true),
            ("Sources/*.swift", "Sources/A.swift", true),
            ("Sources/*.swift", "Sources/UI/A.swift", false),
            ("Sources/**", "Sources/UI/A.swift", true),
            ("Sources/**/*.swift", "Sources/A.swift", true),
            ("Sources/**/*.swift", "Sources/UI/A.md", false),
            ("*.css", "web/deep/main.css", true),
            ("*.css", "*.html", false),
            ("Sources/*View.swift", "Sources/Main*.swift", true),
            ("Sources/*View.swift", "Sources/*Model.swift", false),
            ("web/*", "web/js/app.js", true),
            ("src/api-?.ts", "src/api-1.ts", true),
            ("src/api-?.ts", "src/api-10.ts", false),
        ]
        for (one, other, meets) in cases {
            let a = try reserved(one), b = try reserved(other)
            XCTAssertEqual(a.overlaps(b), meets, "\(one) and \(other)")
            XCTAssertEqual(b.overlaps(a), meets, "\(other) and \(one)")
        }
    }

    func testOneFileIsTheSameUnderAllItsNames() throws {
        let file = try root.write("Sources/A.swift", "a")
        let link = root.url.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file.deletingLastPathComponent())
        let plain = path("Sources/A.swift")
        XCTAssertTrue(plain.overlaps(path("sources/a.SWIFT")))
        XCTAssertTrue(plain.overlaps(path("Sources/../Sources/A.swift")))
        XCTAssertTrue(plain.overlaps(path("link/A.swift")))
        XCTAssertTrue(path("Sources/New.swift").overlaps(path("link/New.swift")), "also a file that isn't there yet")
        XCTAssertTrue(plain.overlaps(try reserved("link/*.swift")))
    }

    func testWhatAModelNamesIsReadHoweverItSendsIt() throws {
        XCTAssertEqual(ClaimPath.names(from: ["a.ts", " b.ts "]), ["a.ts", "b.ts"])
        XCTAssertEqual(ClaimPath.names(from: "a.ts, b.ts\nc.ts"), ["a.ts", "b.ts", "c.ts"])
        XCTAssertEqual(ClaimPath.names(from: #"["a.ts","b.ts"]"#), ["a.ts", "b.ts"])
        XCTAssertEqual(ClaimPath.names(from: "`src/{a,b}.ts`"), ["src/a.ts", "src/b.ts"])
        XCTAssertEqual(ClaimPath.names(from: [["path": "a.ts"], 3] as [Any]), ["a.ts"])
        XCTAssertEqual(ClaimPath.names(from: nil), [])
        XCTAssertEqual(ClaimPath.names(from: ""), [])
        // Everything around the project means the project.
        XCTAssertEqual(try reserved("/").key, ClaimPath.key(root.url.path))
        XCTAssertEqual(try reserved("..").key, ClaimPath.key(root.url.path))
    }

    // MARK: - The tools

    func testWritingAFileAnotherAgentHasIsRefusedAndSaysWhoHasIt() async throws {
        try root.write("Sources/A.swift", "let a = 1")
        let claims = atWork()
        claims.takeNow([path("Sources/A.swift")], for: ui)

        let write = await WriteFileTool().execute(args: #"{"file_path":"Sources/A.swift","content":"gone"}"#, in: context(api, claims))
        XCTAssertTrue(write.output.hasPrefix("Error: Sources/A.swift is being changed by another agent, “UI”. Nothing was written."), write.output)
        XCTAssertEqual(write.refused.map(\.path), ["Sources/A.swift"])
        XCTAssertEqual(write.refused.map(\.holder), ["UI"])
        XCTAssertTrue(write.files.isEmpty)

        let edit = await EditTool().execute(args: #"{"file_path":"Sources/A.swift","old_string":"1","new_string":"2"}"#, in: context(main, claims))
        XCTAssertTrue(edit.output.hasPrefix("Error: Sources/A.swift is being changed by your agent, “UI”."), edit.output)
        XCTAssertTrue(edit.output.contains("agent_status"), edit.output)
        XCTAssertEqual(text("Sources/A.swift"), "let a = 1")

        let read = await ReadFileTool().execute(args: #"{"file_path":"Sources/A.swift"}"#, in: context(api, claims))
        XCTAssertTrue(read.output.contains("let a = 1"), "reading is always allowed: \(read.output)")

        let own = await EditTool().execute(args: #"{"file_path":"Sources/A.swift","old_string":"1","new_string":"2"}"#, in: context(ui, claims))
        XCTAssertFalse(own.output.hasPrefix("Error"), own.output)
        XCTAssertEqual(text("Sources/A.swift"), "let a = 2")
    }

    func testWritingAFileClaimsIt() async {
        let claims = atWork()
        let first = await WriteFileTool().execute(args: #"{"file_path":"new.txt","content":"mine"}"#, in: context(ui, claims))
        XCTAssertFalse(first.output.hasPrefix("Error"), first.output)
        let second = await WriteFileTool().execute(args: #"{"file_path":"new.txt","content":"no, mine"}"#, in: context(api, claims))
        XCTAssertTrue(second.output.hasPrefix("Error: new.txt is being changed"), second.output)
        XCTAssertEqual(text("new.txt"), "mine")
    }

    func testAFinishedAgentsWorkIsntWrittenOverUnseen() async {
        let claims = atWork()
        let made = await WriteFileTool().execute(args: #"{"file_path":"a.txt","content":"by UI"}"#, in: context(ui, claims))
        XCTAssertFalse(made.output.hasPrefix("Error"), made.output)
        claims.end(ui)

        let over: JSONString = #"{"file_path":"a.txt","content":"by API"}"#
        let subagent = context(api, claims, ledger: FileLedger()), chat = context(main, claims, ledger: FileLedger())
        for tools in [chat, subagent] {
            let refused = await WriteFileTool().execute(args: over, in: tools)
            XCTAssertTrue(refused.output.hasPrefix("Error: another agent, “UI”, worked on a.txt"), refused.output)
            XCTAssertEqual(text("a.txt"), "by UI")
        }
        _ = await ReadManyFilesTool().execute(args: #"{"paths":"a.txt"}"#, in: subagent)
        let written = await WriteFileTool().execute(args: over, in: subagent)
        XCTAssertFalse(written.output.hasPrefix("Error"), written.output)
        XCTAssertEqual(text("a.txt"), "by API")

        // What it makes with an edit it has seen, and what nobody worked on is nobody's.
        let edited = await EditTool().execute(args: #"{"file_path":"b.txt","old_string":"","new_string":"one"}"#, in: subagent)
        XCTAssertFalse(edited.output.hasPrefix("Error"), edited.output)
        claims.end(api)
        let again = await WriteFileTool().execute(args: #"{"file_path":"b.txt","content":"two"}"#, in: subagent)
        XCTAssertFalse(again.output.hasPrefix("Error"), again.output)
        try? Data("c".utf8).write(to: root.url.appendingPathComponent("c.txt"))
        let free = await WriteFileTool().execute(args: #"{"file_path":"c.txt","content":"d"}"#, in: chat)
        XCTAssertFalse(free.output.hasPrefix("Error"), free.output)
    }

    func testAnotherChatIsToldThatItIsAnotherChats() async {
        let claims = atWork()
        claims.takeNow([path("a.txt")], for: ui)
        let elsewhere = Claimant(id: "chat:b", name: "the main agent", chat: "b", isSubagent: false)
        let result = await WriteFileTool().execute(args: #"{"file_path":"a.txt","content":"x"}"#, in: context(elsewhere, claims))
        XCTAssertTrue(result.output.contains("an agent in another chat, “UI”"), result.output)
        XCTAssertFalse(result.output.contains("agent_stop"), "it can't stop another chat's agent: \(result.output)")
        XCTAssertNil(text("a.txt"))
    }

    /// (Refused before it runs, so no shell is started here.)
    func testACommandThatChangesAnothersFileIsRefusedBeforeItRuns() async throws {
        try root.write("old.css", "x")
        let claims = atWork(patience: 0.02)
        claims.takeNow([path("old.css")], for: ui)
        for command in ["rm old.css", "echo x > old.css", "cd . && mv old.css new.css", "git checkout -- old.css", "git rm old.css"] {
            let arguments = JSONString(#"{"command":"\#(command)"}"#)
            let result = await RunShellCommandTool().execute(args: arguments, in: context(api, claims))
            XCTAssertTrue(result.output.hasPrefix("Error: old.css is being changed by another agent, “UI”. The command was not run."), "\(command): \(result.output)")
            let started = await ProcessStartTool().execute(args: arguments, in: context(main, claims))
            XCTAssertTrue(started.output.hasPrefix("Error: old.css is being changed by your agent, “UI”."), "\(command): \(started.output)")
        }
        XCTAssertEqual(text("old.css"), "x")
        let reading = await context(api, claims).refusal(running: "cat old.css | grep x", in: root.url)
        XCTAssertNil(reading.refusal)
    }

    func testWhatACommandChangesIsClaimed() async throws {
        let claims = atWork()
        let answer = await context(ui, claims).refusal(running: "touch made.txt && sed -i '' 's/a/b/' page.html", in: root.url)
        XCTAssertNil(answer.refusal)
        XCTAssertNil(answer.note)
        let there = claims.atWork.first?.files ?? []
        XCTAssertEqual(Set(there), ["made.txt", "page.html"])
    }

    func testAPatchToAnothersFileIsRefused() async {
        let claims = atWork()
        claims.takeNow([path("a.txt")], for: ui)
        let tool = PluginTool(plugin: "patch", declaration: PluginToolSpec(name: "apply_patch", description: "", command: "true", requiresApproval: false))
        let patch = #"{"patch":"*** Begin Patch\n*** Update File: a.txt\n@@\n-x\n+y\n*** End Patch"}"#
        let result = await tool.execute(args: JSONString(patch), in: context(api, claims))
        XCTAssertTrue(result.output.hasPrefix("Error: a.txt is being changed by another agent"), result.output)
    }

    func testWithoutClaimsNothingChanges() async {
        let plain = ToolContext(workspace: root.url, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root.url),
                                client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []))
        let result = await WriteFileTool().execute(args: #"{"file_path":"a.txt","content":"x"}"#, in: plain)
        XCTAssertFalse(result.output.hasPrefix("Error"), result.output)
        let command = await plain.refusal(running: "git reset --hard", in: root.url)
        XCTAssertNil(command.refusal)
    }

    // MARK: - Git commands that change the whole folder

    func testASubagentLeavesTheFolderAloneWhileOthersWorkInIt() async throws {
        _ = root.folder(".git")
        _ = root.folder("Sources")
        let claims = atWork()
        for command in ["git stash", "git checkout main", "cd Sources && git add -A && git commit -m x", "git commit -am 'wip'", "git pull"] {
            let answer = await context(api, claims).refusal(running: command, in: root.url)
            let output = try XCTUnwrap(answer.refusal?.output, command)
            XCTAssertTrue(output.hasPrefix("Error: `git "), output)
            XCTAssertTrue(output.contains("“UI”"), output)
            XCTAssertTrue(output.contains("main agent"), output)
        }
        for command in ["git status", "git diff", "git log --oneline", "git add a.swift", "git commit -m x -- a.swift", "git stash list"] {
            let answer = await context(api, claims).refusal(running: command, in: root.url)
            XCTAssertNil(answer.refusal, command)
        }
        // Alone, it may.
        claims.end(ui)
        let alone = await context(api, claims).refusal(running: "git stash", in: root.url)
        XCTAssertNil(alone.refusal)
    }

    func testTheMainAgentIsRefusedOnlyWhatThrowsWorkAway() async throws {
        _ = root.folder(".git")
        let claims = atWork()
        claims.begin(main, in: root.url)
        for command in ["git reset --hard HEAD~1", "git stash", "git checkout -- .", "git restore .", "git clean -fd", "git checkout -f main"] {
            let answer = await context(main, claims).refusal(running: command, in: root.url)
            let output = try XCTUnwrap(answer.refusal?.output, command)
            XCTAssertTrue(output.contains("“UI”, “API layer”"), output)
            XCTAssertTrue(output.contains("The command was not run."), output)
        }
        let commit = await context(main, claims).refusal(running: "git commit -am done", in: root.url)
        XCTAssertNil(commit.refusal)
        XCTAssertTrue(commit.note?.contains("“UI”, “API layer”") ?? false, commit.note ?? "no note")
        claims.end(ui)
        claims.end(api)
        let alone = await context(main, claims).refusal(running: "git reset --hard", in: root.url)
        XCTAssertNil(alone.refusal)
        XCTAssertNil(alone.note)
    }

    func testAChatIsntToldToWaitForAnotherChatsAgents() async throws {
        _ = root.folder(".git")
        let elsewhere = Claimant(id: "chat:2", name: "the main agent", chat: "2", isSubagent: false)
        let answer = await context(elsewhere, atWork()).refusal(running: "git stash", in: root.url)
        let output = try XCTUnwrap(answer.refusal?.output)
        XCTAssertTrue(output.contains("“UI” (in another chat)"), output)
        XCTAssertFalse(output.contains("agent_stop"), "it can't reach them: \(output)")
        XCTAssertTrue(output.hasSuffix("or tell the user."), output)
    }

    func testAnAgentMayTakeBackItsOwnFileButNotAnothers() async throws {
        _ = root.folder(".git")
        for name in ["mine.swift", "theirs.swift"] { try root.write(name, "x") }
        let claims = atWork()
        claims.takeNow([path("theirs.swift")], for: ui)
        for command in ["git checkout -- mine.swift", "git restore mine.swift", "git checkout HEAD -- mine.swift"] {
            let answer = await context(api, claims).refusal(running: command, in: root.url)
            XCTAssertNil(answer.refusal, command)
        }
        let answer = await context(api, claims).refusal(running: "git checkout -- theirs.swift", in: root.url)
        let output = try XCTUnwrap(answer.refusal?.output)
        XCTAssertTrue(output.hasPrefix("Error: theirs.swift is being changed by another agent, “UI”"), output)
    }

    func testOnlyAgentsInTheSameWorkingTreeCount() async {
        _ = root.folder("one/.git")
        _ = root.folder("two/.git")
        let claims = WorkspaceClaims()
        claims.begin(ui, in: root.url.appendingPathComponent("one"))
        claims.begin(api, in: root.url.appendingPathComponent("two"))
        let tools = context(api, claims)
        let own = await tools.refusal(running: "git stash", in: root.url.appendingPathComponent("two"))
        XCTAssertNil(own.refusal)
        let others = await tools.refusal(running: "git -C ../one stash", in: root.url.appendingPathComponent("two"))
        XCTAssertNotNil(others.refusal)
    }

    /// The chat's own agent waits for a subagent it called, but works next to one in the background.
    func testTheMainAgentIsInTheWayOnlyWhenItWorksToo() async {
        let claims = WorkspaceClaims()
        claims.begin(main, in: root.url)
        claims.begin(ui, in: root.url)
        XCTAssertEqual(claims.others(besides: ui, workingIn: root.url.path), [])
        claims.begin(api, in: root.url, background: true)
        XCTAssertEqual(claims.others(besides: api, workingIn: root.url.path), [main, ui])
        XCTAssertEqual(claims.others(besides: main, workingIn: root.url.path), [ui, api])
    }
}
