import XCTest
import Darwin
@testable import VisionHarnessCore

/// What a long day of 10-20 chats needs from the process layer: a program that exits by itself gives back its
/// pty and stops costing CPU, a child keeps none of the app's other descriptors, background processes belong to
/// the chat that started them, and nothing piles up past its limits.
final class ProcessHygieneTests: XCTestCase {
    private var tmp: URL { URL(fileURLWithPath: NSTemporaryDirectory()) }

    private func context(owner: String?) -> ToolContext {
        ToolContext(workspace: tmp,
                    policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: tmp),
                    client: ScriptedClient(turns: []),
                    registry: ToolRegistry(tools: []),
                    processOwner: owner)
    }

    /// How many descriptors this process has open.
    private func openDescriptors() -> Int {
        (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? -1
    }

    /// CPU time this process has used, in seconds.
    private func cpuSeconds() -> Double {
        var usage = rusage()
        getrusage(RUSAGE_SELF, &usage)
        return Double(usage.ru_utime.tv_sec) + Double(usage.ru_utime.tv_usec) / 1e6
            + Double(usage.ru_stime.tv_sec) + Double(usage.ru_stime.tv_usec) / 1e6
    }

    /// Waits until `condition` holds, for up to `timeout` seconds.
    private func eventually(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return condition()
    }

    /// Runs `tool` with `arguments`, waits for it and gives its exit status.
    @discardableResult
    private func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Whether a process whose command line contains `marker` is still running.
    private func running(_ marker: String) -> Bool { run("/usr/bin/pgrep", ["-f", marker]) == 0 }

    /// What still runs with `marker` in its command line (pid, parent, group, state, command), for a failure.
    private func leftovers(_ marker: String) -> String {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axww", "-o", "pid=,ppid=,pgid=,stat=,command="]
        let pipe = Pipe()
        ps.standardOutput = pipe
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return "" }
        let listing = pipe.fileHandleForReading.readDataToEndOfFile()
        ps.waitUntilExit()
        return String(decoding: listing, as: UTF8.self).split(separator: "\n")
            .filter { $0.contains(marker) }.joined(separator: "\n")
    }

    /// A marker for a test's processes, and a file the script touches once it is under way.
    private func marked(_ name: String) -> (marker: String, ready: URL) {
        let marker = "vision-\(name)-\(UUID().uuidString.prefix(8))"
        return (marker, tmp.appendingPathComponent("\(marker).ready"))
    }

    private func waitUntilReady(_ ready: URL) async -> Bool {
        await eventually { FileManager.default.fileExists(atPath: ready.path) }
    }

    /// Kills anything a failed test left behind, and its ready file.
    private func cleanUp(_ marker: String, _ ready: URL) {
        run("/usr/bin/pkill", ["-9", "-f", marker])
        try? FileManager.default.removeItem(at: ready)
    }

    // MARK: A program that exits by itself

    func testAProcessThatExitsByItselfClosesItsPtyAndStopsReading() async throws {
        let manager = ProcessManager()
        let before = openDescriptors()
        let start = await ProcessStartTool(manager: manager).execute(
            args: JSONString(#"{"command":"echo bye-now; exit 4"}"#), in: context(owner: "chat-a"))
        XCTAssertTrue(start.output.contains("exited with code 4"), start.output)
        let id = try XCTUnwrap(start.output.firstID())
        let process = try XCTUnwrap(manager.get(id))
        XCTAssertFalse(process.isRunning)

        // The master goes as soon as the pty reaches end of file, though the entry stays readable.
        let closed = await eventually { self.openDescriptors() <= before }
        XCTAssertTrue(closed, "the pty master leaked: \(before) descriptors before, \(openDescriptors()) after")

        // And nothing keeps firing on it: a read source left on an exited pty ran a core flat out.
        let cpu = cpuSeconds()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        XCTAssertLessThan(cpuSeconds() - cpu, 0.4, "something is spinning after the process exited")
        XCTAssertNotNil(manager.get(id), "an exited process stays listed for a while")
    }

    func testAShellThatExitsClosesItsPtyWithoutTerminate() async throws {
        let before = openDescriptors()
        let exited = expectation(description: "exit")
        let pty = PTY()
        XCTAssertTrue(pty.start(shell: "/bin/sh", arguments: ["-c", "echo done"], cwd: tmp, cols: 80, rows: 24,
                                onOutput: { _ in }, onExit: { _ in exited.fulfill() }))
        await fulfillment(of: [exited], timeout: 10)
        XCTAssertFalse(pty.isRunning)
        let closed = await eventually { self.openDescriptors() <= before }
        XCTAssertTrue(closed, "the master stayed open after the shell exited")
        pty.terminate()   // still safe afterwards
    }

    func testOneShotCommandsGiveBackTheirDescriptors() async {
        let before = openDescriptors()
        for index in 0..<5 {
            let result = await PTY.runCommand("echo run-\(index)", cwd: tmp, timeout: 10)
            XCTAssertEqual(result.exitStatus, 0)
        }
        let closed = await eventually { self.openDescriptors() <= before }
        XCTAssertTrue(closed, "\(before) descriptors before, \(openDescriptors()) after")
    }

    // MARK: What a child inherits

    /// A Foundation pipe isn't close-on-exec; a forked shell must still not get a copy of it.
    func testAChildDoesNotInheritAnUnrelatedDescriptor() async throws {
        let pipe = Pipe()
        let fd = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_DUPFD, 100)
        XCTAssertGreaterThanOrEqual(fd, 100)
        defer { close(fd) }
        XCTAssertEqual(fcntl(fd, F_GETFD) & FD_CLOEXEC, 0, "the test needs a descriptor that would be inherited")

        let check = "if [ -e /dev/fd/\(fd) ]; then echo INHERITED; else echo CLEAN; fi"
        let oneShot = await PTY.runCommand(check, cwd: tmp, timeout: 10)
        let text = String(decoding: oneShot.output, as: UTF8.self)
        XCTAssertTrue(text.contains("CLEAN"), "run_shell_command's child kept fd \(fd): \(text)")

        let manager = ProcessManager()
        let start = await ProcessStartTool(manager: manager).execute(
            args: JSONString(#"{"command":"\#(check)"}"#), in: context(owner: nil))
        XCTAssertTrue(start.output.contains("CLEAN"), "process_start's child kept fd \(fd): \(start.output)")
    }

    // MARK: Owners

    func testAChatSeesAndStopsOnlyItsOwnProcesses() async throws {
        let manager = ProcessManager()
        let chatA = context(owner: "chat-a")
        let chatB = context(owner: "chat-b")
        defer {
            manager.stopAll(owner: "chat-a")
            manager.stopAll(owner: "chat-b")
        }
        let start = await ProcessStartTool(manager: manager).execute(
            args: JSONString(#"{"command":"echo owned-by-a; sleep 30"}"#), in: chatA)
        let id = try XCTUnwrap(start.output.firstID())
        XCTAssertEqual(manager.get(id)?.owner, "chat-a")

        let listB = await ProcessListTool(manager: manager).execute(args: "{}", in: chatB)
        XCTAssertTrue(listB.output.contains("No background processes"), listB.output)
        let readB = await ProcessReadTool(manager: manager).execute(args: JSONString(#"{"id":"\#(id)","all":true}"#), in: chatB)
        XCTAssertTrue(readB.output.contains("no such process"), readB.output)
        XCTAssertFalse(readB.output.contains("owned-by-a"))
        let writeB = await ProcessWriteTool(manager: manager).execute(
            args: JSONString(#"{"id":"\#(id)","input":"x","wait":0}"#), in: chatB)
        XCTAssertTrue(writeB.output.contains("no such process"), writeB.output)
        let stopB = await ProcessStopTool(manager: manager).execute(args: JSONString(#"{"id":"\#(id)","force":true}"#), in: chatB)
        XCTAssertTrue(stopB.output.contains("no such process"), stopB.output)
        XCTAssertTrue(manager.get(id)?.isRunning ?? false, "another chat's stop must not reach it")

        let listA = await ProcessListTool(manager: manager).execute(args: "{}", in: chatA)
        XCTAssertTrue(listA.output.contains(id), listA.output)
        let stopA = await ProcessStopTool(manager: manager).execute(args: JSONString(#"{"id":"\#(id)","force":true}"#), in: chatA)
        XCTAssertTrue(stopA.output.contains("Stopped"), stopA.output)
        let gone = await eventually { manager.get(id)?.isRunning == false }
        XCTAssertTrue(gone)
    }

    func testReadCursorsAreKeptPerChat() {
        XCTAssertNotEqual(ProcessReadTool.reader(for: context(owner: "chat-a")),
                          ProcessReadTool.reader(for: context(owner: "chat-b")))
        XCTAssertEqual(ProcessReadTool.reader(for: context(owner: "chat-a")),
                       ProcessReadTool.reader(for: context(owner: "chat-a")),
                       "a subagent of the same chat shares its parent's cursor")
    }

    func testTheEngineHandsTheChatToItsTools() async throws {
        struct Recorder: ToolExecutor {
            static let name = "record_owner"
            static let spec = ToolSpec(name: name, description: "", parameters: "{}")
            let seen: LockedList
            func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
                seen.add(context.processOwner ?? "nil")
                return ToolResult(output: "ok")
            }
        }
        let seen = LockedList()
        let client = ScriptedClient(turns: [.init(text: "", calls: [ToolCall(id: "c1", name: Recorder.name, arguments: "{}")]),
                                            .init(text: "done")])
        var config = EngineConfig(model: "t")
        config.processOwner = "chat-root"
        let engine = Engine(client: client, registry: ToolRegistry(tools: [Recorder(seen: seen)]), systemPrompt: "s",
                            config: config, workspace: tmp,
                            policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: tmp),
                            permissionGate: { _, _, _ in true })
        _ = try await engine.run(messages: [], userText: "go", sink: { _ in })
        XCTAssertEqual(seen.items, ["chat-root"])
    }

    // MARK: Limits

    func testLimitsPerChatAndForTheAppGiveAClearError() async throws {
        let manager = ProcessManager(perOwnerLimit: 2, globalLimit: 3)
        let chatA = context(owner: "chat-a")
        let chatB = context(owner: "chat-b")
        defer {
            manager.stopAll(owner: "chat-a")
            manager.stopAll(owner: "chat-b")
        }
        let tool = ProcessStartTool(manager: manager)
        let sleeper = JSONString(#"{"command":"sleep 30"}"#)
        for _ in 0..<2 {
            let started = await tool.execute(args: sleeper, in: chatA)
            XCTAssertNotNil(started.output.firstID(), started.output)
        }
        let third = await tool.execute(args: sleeper, in: chatA)
        XCTAssertTrue(third.output.hasPrefix("Error:"), third.output)
        XCTAssertTrue(third.output.contains("this chat already has 2"), third.output)

        let inB = await tool.execute(args: sleeper, in: chatB)
        XCTAssertNotNil(inB.output.firstID(), inB.output)
        let overApp = await tool.execute(args: sleeper, in: chatB)
        XCTAssertTrue(overApp.output.contains("across all chats"), overApp.output)

        // Room again once one stops.
        manager.stopAll(owner: "chat-a")
        let after = await tool.execute(args: sleeper, in: chatB)
        XCTAssertNotNil(after.output.firstID(), after.output)
    }

    func testAChatKeepsOnlyItsNewestExitedProcessesListed() async throws {
        let manager = ProcessManager(exitedPerOwner: 3)
        let chat = context(owner: "chat-a")
        let other = context(owner: "chat-b")
        defer {
            manager.stopAll(owner: "chat-a")
            manager.stopAll(owner: "chat-b")
        }
        let tool = ProcessStartTool(manager: manager)
        let elsewhere = await tool.execute(args: JSONString(#"{"command":"true"}"#), in: other)
        var ids: [String] = []
        for index in 0..<5 {
            let started = await tool.execute(args: JSONString(#"{"command":"echo run-\#(index)"}"#), in: chat)
            ids.append(try XCTUnwrap(started.output.firstID(), started.output))
        }
        let listed = manager.all(owner: "chat-a").map(\.id)
        XCTAssertEqual(listed, Array(ids.suffix(3)), "the newest three, oldest first")
        XCTAssertEqual(manager.all(owner: "chat-b").map(\.id), [try XCTUnwrap(elsewhere.output.firstID())],
                       "another chat's allowance is its own")
    }

    func testExitedProcessesDoNotCountAgainstTheLimit() async throws {
        let manager = ProcessManager(perOwnerLimit: 1, globalLimit: 1)
        let chat = context(owner: "chat-a")
        defer { manager.stopAll(owner: "chat-a") }
        let first = await ProcessStartTool(manager: manager).execute(args: JSONString(#"{"command":"true"}"#), in: chat)
        XCTAssertTrue(first.output.contains("already exited"), first.output)
        let second = await ProcessStartTool(manager: manager).execute(args: JSONString(#"{"command":"true"}"#), in: chat)
        XCTAssertNotNil(second.output.firstID(), second.output)
    }

    func testExitedProcessesArePrunedByWhenTheyExited() async throws {
        let manager = ProcessManager(retention: 0.5)
        let process = try XCTUnwrap(manager.start(command: "true", cwd: tmp))
        let exited = await eventually { !process.isRunning }
        XCTAssertTrue(exited)
        XCTAssertNotNil(process.exitDate)
        XCTAssertEqual(manager.all().count, 1)
        try await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertTrue(manager.all().isEmpty, "gone once it has been exited longer than the retention")
    }

    // MARK: Stopping

    func testStopAllForAChatEndsItsProcessesAndLeavesTheOthers() async throws {
        let manager = ProcessManager()
        let a1 = try XCTUnwrap(manager.start(command: "sleep 30", cwd: tmp, owner: "chat-a"))
        let a2 = try XCTUnwrap(manager.start(command: "sleep 30", cwd: tmp, owner: "chat-a"))
        let b1 = try XCTUnwrap(manager.start(command: "sleep 30", cwd: tmp, owner: "chat-b"))
        defer { manager.stopAll(owner: "chat-b") }

        XCTAssertEqual(manager.stopAll(owner: "chat-a"), 2)
        XCTAssertTrue(manager.all(owner: "chat-a").isEmpty, "a deleted chat's processes leave the list")
        let ended = await eventually { !a1.isRunning && !a2.isRunning }
        XCTAssertTrue(ended, "chat-a's processes should be gone")
        XCTAssertTrue(b1.isRunning, "another chat's process is untouched")
        XCTAssertEqual(manager.all(owner: "chat-b").map(\.id), [b1.id])
    }

    /// A program that ignores SIGTERM and SIGHUP still goes: the SIGKILL 1.5 s later used to be skipped because
    /// it asked the already-closed pty whether the program was running.
    func testStopEscalatesToKillForAProgramThatIgnoresTerm() async throws {
        let manager = ProcessManager()
        let process = try XCTUnwrap(manager.start(
            command: "trap '' TERM HUP; while :; do sleep 0.2; done", cwd: tmp, owner: "chat-a"))
        try await Task.sleep(nanoseconds: 400_000_000)
        XCTAssertTrue(process.isRunning)
        process.stop(kill: false)
        let ended = await eventually(6) { !process.isRunning }
        XCTAssertTrue(ended, "the stubborn program survived process_stop")
        manager.stopAll(owner: "chat-a")
    }

    /// The program dies of the stop's SIGTERM, but only after starting a child the signal never reached (as when
    /// it lands while bash forks), and the child ignores SIGTERM and SIGHUP besides. Bash being gone must not
    /// cancel the SIGKILL: it goes to bash's session, which the child is still in.
    func testStopReachesWhatTheProgramStartedAsItWent() async throws {
        let (marker, ready) = marked("late-bg")
        defer { cleanUp(marker, ready) }
        let manager = ProcessManager()
        defer { manager.stopAll(owner: "chat-a") }
        let script = """
            trap 'trap "" TERM HUP; sh -c "sleep 30; : \(marker)" & exit 0' TERM HUP
            touch '\(ready.path)'
            while :; do sleep 1; done
            """
        let process = try XCTUnwrap(manager.start(command: script, cwd: tmp, owner: "chat-a"))
        let started = await waitUntilReady(ready)
        XCTAssertTrue(started, "the program started")
        process.stop(kill: false)
        let stopped = await eventually(6) { !self.running(marker) }
        XCTAssertTrue(stopped, "what it started as it went is stopped too; left: \(leftovers(marker))")
    }

    func testWaitingForOutputEndsPromptlyWhenTheTaskIsCancelled() async throws {
        let manager = ProcessManager()
        let chat = context(owner: "chat-a")
        defer { manager.stopAll(owner: "chat-a") }
        let start = await ProcessStartTool(manager: manager).execute(args: JSONString(#"{"command":"sleep 30"}"#), in: chat)
        let id = try XCTUnwrap(start.output.firstID())
        let began = Date()
        let wait = Task {
            await ProcessReadTool(manager: manager).execute(
                args: JSONString(#"{"id":"\#(id)","until":"NEVER-PRINTED","timeout":60}"#), in: chat)
        }
        try await Task.sleep(nanoseconds: 400_000_000)
        wait.cancel()
        let result = await wait.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 3, "the wait ignored the cancel")
        XCTAssertTrue(result.output.contains("Stopped waiting"), result.output)
    }

    func testUntilFindsAMatchSplitAcrossReads() async throws {
        let manager = ProcessManager()
        let chat = context(owner: "chat-a")
        defer { manager.stopAll(owner: "chat-a") }
        let start = await ProcessStartTool(manager: manager).execute(
            args: JSONString(#"{"command":"sleep 1; printf 'READY-'; sleep 0.6; printf 'SET\\n'; sleep 30"}"#), in: chat)
        let id = try XCTUnwrap(start.output.firstID())
        let read = await ProcessReadTool(manager: manager).execute(
            args: JSONString(#"{"id":"\#(id)","until":"READY-SET","timeout":10}"#), in: chat)
        XCTAssertTrue(read.output.contains("Matched \"READY-SET\""), read.output)
    }

    // MARK: One-shot commands: cancelling

    /// A command that put part of itself in a process group of its own (job control here; GNU `timeout` does the
    /// same) is still in the session its bash leads, and cancelling the command ends that part too: a kill sent to
    /// bash's group alone left it running, holding the terminal.
    func testCancellingACommandStopsEveryGroupInItsSession() async {
        let (marker, ready) = marked("session")
        defer { cleanUp(marker, ready) }
        let command = "set -m; sh -c 'sleep 30; : \(marker)' & touch '\(ready.path)'; wait"
        let dir = tmp
        let call = Task { await PTY.runCommandReport(command, cwd: dir, timeout: 60) }
        let started = await waitUntilReady(ready)
        XCTAssertTrue(started, "the command started")
        call.cancel()
        _ = await call.value
        let stopped = await eventually(6) { !self.running(marker) }
        XCTAssertTrue(stopped, "every group in the command's session is stopped; left: \(leftovers(marker))")
    }

    // MARK: One-shot commands: when silence means a prompt

    func testAQuietCommandWhoseLastLineEndedIsNotTakenForAPrompt() async {
        let result = await PTY.runCommand("echo working; sleep 2.5; echo finished", cwd: tmp, timeout: 10, idleLimit: 1)
        XCTAssertFalse(result.timedOut, String(decoding: result.output, as: UTF8.self))
        XCTAssertTrue(String(decoding: result.output, as: UTF8.self).contains("finished"))
    }

    func testAPromptWithoutANewlineIsStoppedOnTheIdleLimit() async {
        let began = Date()
        let result = await PTY.runCommand("printf 'Continue? [y/N] '; sleep 8", cwd: tmp, timeout: 10, idleLimit: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        XCTAssertTrue(String(decoding: result.output, as: UTF8.self).contains("Continue?"))
    }

    func testAPasswordPromptWithEchoOffIsStoppedOnTheIdleLimit() async {
        let began = Date()
        let result = await PTY.runCommand("stty -echo; echo 'Password:'; sleep 8", cwd: tmp, timeout: 10, idleLimit: 1)
        XCTAssertTrue(result.timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
    }

    func testAQuietCommandStillUsingCPUIsLeftToWork() async {
        // Prints without a newline (prompt-like), then computes for ~3 s without printing.
        let busy = "printf 'crunching'; end=$((SECONDS+3)); while [ $SECONDS -lt $end ]; do :; done; echo; echo finished"
        let result = await PTY.runCommand(busy, cwd: tmp, timeout: 15, idleLimit: 1)
        XCTAssertFalse(result.timedOut, "killed while it was working: \(String(decoding: result.output, as: UTF8.self))")
        XCTAssertTrue(String(decoding: result.output, as: UTF8.self).contains("finished"))
    }

    /// A command still printing when its time runs out is slow, not stuck at a prompt: telling the model it
    /// "appears to be waiting for interactive input" sends it looking for a prompt that isn't there.
    func testATimeoutWhileStillPrintingIsNotReportedAsAPrompt() async {
        let result = await RunShellCommandTool().execute(
            args: JSONString(#"{"command":"while :; do echo tick; sleep 0.5; done","timeout":5}"#), in: context(owner: nil))
        XCTAssertTrue(result.output.contains("timed out after 5s"), result.output)
        XCTAssertTrue(result.failed)
        XCTAssertFalse(result.output.contains("interactive input"), result.output)
        XCTAssertTrue(result.output.contains("tick"), result.output)
    }

    func testAnIdleStopAtAPromptSaysSo() async {
        let report = await PTY.runCommandReport("printf 'Continue? [y/N] '; sleep 8", cwd: tmp, timeout: 10, idleLimit: 1)
        XCTAssertTrue(report.timedOut)
        XCTAssertTrue(report.stoppedAtPrompt)
        let slow = await PTY.runCommandReport("echo start; sleep 8", cwd: tmp, timeout: 2, idleLimit: 1)
        XCTAssertTrue(slow.timedOut)
        XCTAssertFalse(slow.stoppedAtPrompt, "the full timeout ran out; no prompt was seen")
    }

    func testPromptHeuristic() {
        XCTAssertTrue(PTY.looksLikePrompt(tail: Data("Password: ".utf8), echoOff: false))
        XCTAssertTrue(PTY.looksLikePrompt(tail: Data("Compiling 50%\r".utf8), echoOff: false))
        XCTAssertFalse(PTY.looksLikePrompt(tail: Data("Linking App\r\n".utf8), echoOff: false))
        XCTAssertFalse(PTY.looksLikePrompt(tail: Data("Build step done\n\u{1B}[0m".utf8), echoOff: false),
                       "a colour reset after the newline doesn't make it a prompt")
        XCTAssertTrue(PTY.looksLikePrompt(tail: Data("Enter passphrase\n".utf8), echoOff: true))
        XCTAssertFalse(PTY.looksLikePrompt(tail: Data(), echoOff: false))
    }

    func testIdleLimitGrowsWithAnExplicitTimeout() {
        XCTAssertEqual(PTY.idleLimit(600), 45)
        XCTAssertEqual(PTY.idleLimit(600, explicitTimeout: false), 45)
        XCTAssertEqual(PTY.idleLimit(600, explicitTimeout: true), 150)
        XCTAssertEqual(PTY.idleLimit(120, explicitTimeout: true), 45)
        XCTAssertEqual(PTY.idleLimit(10, explicitTimeout: true), 9, accuracy: 0.001)
    }

    func testGroupCPUTimeIsReadForThisProcess() {
        XCTAssertNotNil(PTY.groupCPUTime(getpgrp()))
        XCTAssertNil(PTY.groupCPUTime(0))
    }

    // MARK: Launch settings

    func testFileLimitTarget() {
        let unlimited = rlim_t.max >> 1
        XCTAssertEqual(ProcessHygiene.fileLimitTarget(current: 256, hard: unlimited, perProcess: 61_440), 10_240)
        XCTAssertEqual(ProcessHygiene.fileLimitTarget(current: 256, hard: 1_024, perProcess: 61_440), 1_024)
        XCTAssertEqual(ProcessHygiene.fileLimitTarget(current: 256, hard: unlimited, perProcess: 4_096), 4_096)
        XCTAssertEqual(ProcessHygiene.fileLimitTarget(current: 256, hard: unlimited, perProcess: nil), 10_240)
        XCTAssertNil(ProcessHygiene.fileLimitTarget(current: 20_000, hard: unlimited, perProcess: 61_440),
                     "a bigger limit the app was launched with is kept")
    }

    /// The launch step really raises this process's soft limit (put back afterwards, so other tests see the
    /// limit they started with).
    func testRaisingTheFileLimitTakesEffectAndNeverLowersIt() throws {
        var original = rlimit()
        XCTAssertEqual(getrlimit(RLIMIT_NOFILE, &original), 0)
        defer { var restore = original; _ = setrlimit(RLIMIT_NOFILE, &restore) }

        var lowered = original
        lowered.rlim_cur = min(original.rlim_cur, 256)
        XCTAssertEqual(setrlimit(RLIMIT_NOFILE, &lowered), 0)
        let expected = try XCTUnwrap(ProcessHygiene.fileLimitTarget(current: lowered.rlim_cur, hard: original.rlim_max,
                                                                    perProcess: ProcessHygiene.maxFilesPerProcess()))
        XCTAssertEqual(ProcessHygiene.raiseFileLimit(), expected)
        var now = rlimit()
        getrlimit(RLIMIT_NOFILE, &now)
        XCTAssertEqual(now.rlim_cur, expected)
        XCTAssertEqual(ProcessHygiene.raiseFileLimit(), expected, "a second call changes nothing")
    }

    func testChildCloseBoundIsSane() {
        let bound = ProcessHygiene.childCloseBound()
        XCTAssertGreaterThanOrEqual(bound, 3)
        XCTAssertLessThanOrEqual(bound, 10_240)
    }

    // MARK: Device programs

    func testADeviceProgramIsStoppedWhenItsTaskIsCancelled() async {
        let began = Date()
        let run = Task { await DeviceProcess.run("/bin/sleep", ["30"], 60, nil) }
        try? await Task.sleep(nanoseconds: 300_000_000)
        run.cancel()
        let result = await run.value
        XCTAssertLessThan(Date().timeIntervalSince(began), 5)
        XCTAssertFalse(result.ok)
    }
}
