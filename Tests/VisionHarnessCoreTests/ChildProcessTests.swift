import XCTest
import Darwin
@testable import VisionHarnessCore

// MARK: - Helper programs can't wedge the caller

final class ChildProcessTests: XCTestCase {
    /// Whether a process whose command line contains `marker` is still running.
    private func running(_ marker: String) -> Bool {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-f", marker]
        pgrep.standardOutput = FileHandle.nullDevice
        pgrep.standardError = FileHandle.nullDevice
        do { try pgrep.run() } catch { return false }
        pgrep.waitUntilExit()
        return pgrep.terminationStatus == 0
    }

    private func gone(_ marker: String, within seconds: TimeInterval = 6) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if !running(marker) { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        return !running(marker)
    }

    /// What still runs with `marker` in its command line (pid, parent, group, state, command): a failure says what
    /// was left and whose group it was in.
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

    /// Kills anything a failed test left behind.
    private func reap(_ marker: String) {
        let pkill = Process()
        pkill.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        pkill.arguments = ["-9", "-f", marker]
        pkill.standardOutput = FileHandle.nullDevice
        pkill.standardError = FileHandle.nullDevice
        if (try? pkill.run()) != nil { pkill.waitUntilExit() }
    }

    func testOutputFarBeyondThePipeBufferOnBothPipesDoesNotDeadlock() async {
        // 400 KB on stdout and 300 KB on stderr, interleaved: a reader that blocks on one pipe stalls the program on
        // the other.
        let script = "head -c 300000 /dev/zero | tr '\\0' e >&2 & head -c 400000 /dev/zero | tr '\\0' o; wait"
        let started = Date()
        let result = await ChildProcess.run("/bin/sh", ["-c", script], timeout: 20)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        XCTAssertTrue(result.ok, "\(result.status) \(result.launchError ?? "")")
        XCTAssertEqual(result.output.count, 400_000)
        XCTAssertEqual(result.error.count, 300_000)
    }

    func testRunBinaryWithLargeOutputHonoursItsDeadline() async {
        // Prints far more than a pipe holds, then never exits.
        let marker = "vision-wedge-\(UUID().uuidString.prefix(8))"
        defer { reap(marker) }
        let script = "head -c 300000 /dev/zero | tr '\\0' x; sleep 30; : \(marker)"
        let started = Date()
        let result = await runBinary("/bin/sh", ["-c", script], timeout: 0.5)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8, "stopped at the deadline, not after the sleep")
        XCTAssertNotEqual(result.status, 0)
        XCTAssertEqual(result.out.count, 300_000, "what it printed before the deadline is kept")
        XCTAssertTrue(String(decoding: result.err, as: UTF8.self).contains("didn't finish within"))
        let stopped = await gone(marker)
        XCTAssertTrue(stopped, "the helper is killed; left: \(leftovers(marker))")
    }

    func testOutputBeyondTheCapIsReadAndDropped() async {
        let result = await ChildProcess.run("/bin/sh", ["-c", "head -c 500000 /dev/zero"], timeout: 20,
                                            outputCap: 1_000)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(result.output.count, 1_000)
    }

    func testCancellationStopsTheProgramAndItsGroupAtOnce() async {
        let marker = "vision-cancel-\(UUID().uuidString.prefix(8))"
        defer { reap(marker) }
        // The inner shell is a grandchild: stopping only the direct child would leave it holding the pipe.
        let call = Task {
            await ChildProcess.run("/bin/sh", ["-c", "sh -c 'sleep 30; : \(marker)' & wait"], timeout: 60)
        }
        let deadline = Date().addingTimeInterval(5)
        while !running(marker) && Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(running(marker), "the grandchild started")
        let started = Date()
        call.cancel()
        let result = await call.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "cancelling answers at once")
        XCTAssertTrue(result.cancelled)
        XCTAssertFalse(result.ok)
        let stopped = await gone(marker)
        XCTAssertTrue(stopped, "the whole process group is stopped; left: \(leftovers(marker))")
    }

    func testAStopReachesWhatTheProgramStartedAsItWent() async {
        // The program dies of the SIGTERM, but only after starting a child the signal never reached (git forking a
        // hook or an alias's shell as the stop lands). This child ignores SIGTERM besides, so only the SIGKILL ends
        // it: the program being gone must not cancel that SIGKILL, which goes to the group the child is still in.
        let marker = "vision-late-\(UUID().uuidString.prefix(8))"
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent("\(marker).ready")
        defer {
            reap(marker)
            try? FileManager.default.removeItem(at: ready)
        }
        let script = """
            trap 'trap "" TERM; sh -c "sleep 30; : \(marker)" & exit 0' TERM
            touch '\(ready.path)'
            while :; do sleep 1; done
            """
        let call = Task { await ChildProcess.run("/bin/sh", ["-c", script], timeout: 60) }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: ready.path) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "the program started")
        let started = Date()
        call.cancel()
        let result = await call.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5, "cancelling answers at once")
        XCTAssertTrue(result.cancelled)
        let stopped = await gone(marker)
        XCTAssertTrue(stopped, "what it started as it went is stopped too; left: \(leftovers(marker))")
    }

    func testAQuickHelperAnswersAsSoonAsItExits() async {
        // The answer comes on end-of-output, not after the grace period for children that keep the pipe open.
        let started = Date()
        let result = await ChildProcess.run("/bin/echo", ["hi"], timeout: 30)
        XCTAssertTrue(result.ok)
        XCTAssertEqual(String(decoding: result.output, as: UTF8.self), "hi\n")
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
    }

    func testAFinishedRunDoesNotHoldItsPipesUntilTheDeadline() async throws {
        // Dozens of quick git calls, each with a long limit, must not pile up open file descriptors.
        func openDescriptors() -> Int { (0..<4096).filter { fcntl(Int32($0), F_GETFD) != -1 }.count }
        _ = await ChildProcess.run("/bin/echo", ["warm"], timeout: 120)
        try await Task.sleep(nanoseconds: 300_000_000)
        let before = openDescriptors()
        for _ in 0..<60 { _ = await ChildProcess.run("/bin/echo", ["hi"], timeout: 120) }
        try await Task.sleep(nanoseconds: 3_000_000_000)
        let after = openDescriptors()
        XCTAssertLessThan(after - before, 10, "\(before) open before, \(after) after")
    }

    func testAProgramThatCannotStartIsAnErrorNotACrash() async {
        let result = await ChildProcess.run("/nonexistent/vision-no-such-binary", [], timeout: 5)
        XCTAssertNotNil(result.launchError)
        XCTAssertFalse(result.ok)
        XCTAssertEqual(result.status, -1)

        let binary = await runBinary("/nonexistent/vision-no-such-binary", [], timeout: 5)
        XCTAssertEqual(binary.status, -1)
        XCTAssertTrue(String(decoding: binary.err, as: UTF8.self).contains("couldn't be started"))
    }

    func testExitStatusAndSignalsAreReported() async {
        let failed = await ChildProcess.run("/bin/sh", ["-c", "echo out; echo err >&2; exit 3"], timeout: 10)
        XCTAssertEqual(failed.status, 3)
        XCTAssertEqual(String(decoding: failed.output, as: UTF8.self), "out\n")
        XCTAssertEqual(String(decoding: failed.error, as: UTF8.self), "err\n")
        let merged = await ChildProcess.run("/bin/sh", ["-c", "echo out; echo err >&2"], timeout: 10, mergeError: true)
        XCTAssertTrue(String(decoding: merged.output, as: UTF8.self).contains("err"))
        let killed = await ChildProcess.run("/bin/sh", ["-c", "kill -9 $$"], timeout: 10)
        XCTAssertEqual(killed.status, 128 + 9)
    }

    func testTheGitRunnerSurvivesHugeOutput() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-git-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("big.txt")
        let line = String(repeating: "x", count: 99) + "\n"
        try String(repeating: line, count: 3_000).write(to: file, atomically: true, encoding: .utf8)   // ~300 KB
        let run = GitSync.processRunner()
        let started = Date()
        let diff = await run(dir.path, ["diff", "--no-color", "--no-index", "--", "/dev/null", file.path], 15)
        XCTAssertLessThan(Date().timeIntervalSince(started), 10, "a diff bigger than the pipe buffer doesn't stall git")
        XCTAssertEqual(diff.code, 1, "--no-index exits 1 when the files differ")
        XCTAssertGreaterThan(diff.output.utf8.count, 300_000)
    }

    func testACommitRunsToTheEndEvenWhenCancelled() async throws {
        // A commit (or rebase, or merge) stopped part-way leaves the checkout broken: Stop waits for it instead.
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-git-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let run = GitSync.processRunner()
        let initialized = await run(dir.path, ["init", "-q"], 15)
        XCTAssertEqual(initialized.code, 0, initialized.output)
        try "x\n".write(to: dir.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        // A slow pre-commit hook: the commit is still running when the cancel lands.
        let hook = dir.appendingPathComponent(".git/hooks/pre-commit")
        try "#!/bin/sh\nsleep 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        _ = await run(dir.path, ["add", "-A"], 15)
        let call = Task {
            await run(dir.path, ["-c", "user.name=Vision Tests", "-c", "user.email=tests@example.invalid",
                                 "-c", "commit.gpgsign=false", "commit", "-q", "-m", "one"], 15)
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        call.cancel()
        let result = await call.value
        XCTAssertEqual(result.code, 0, result.output)
        let log = await run(dir.path, ["log", "--oneline"], 15)
        XCTAssertTrue(log.output.contains("one"), log.output)
    }

    func testTheGitRunnerStopsWhenCancelled() async {
        // `git -c alias` running a shell command that never ends stands in for a hung fetch or hook. The cancel waits
        // for the shell to be running: git's own command line carries the marker too, so waiting for the marker alone
        // cancelled git at some point in its start-up, a different case each run. (Cancelling git just as it forks is
        // testAStopReachesWhatTheProgramStartedAsItWent.)
        let marker = "vision-git-cancel-\(UUID().uuidString.prefix(8))"
        let ready = FileManager.default.temporaryDirectory.appendingPathComponent("\(marker).ready")
        defer {
            reap(marker)
            try? FileManager.default.removeItem(at: ready)
        }
        let run = GitSync.processRunner()
        let call = Task {
            await run(NSTemporaryDirectory(), ["-c", "alias.hang=!touch '\(ready.path)'; sleep 30; : \(marker)", "hang"], 60)
        }
        let deadline = Date().addingTimeInterval(5)
        while !FileManager.default.fileExists(atPath: ready.path) && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: ready.path), "git started the alias's shell")
        let started = Date()
        call.cancel()
        let result = await call.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 1.5)
        XCTAssertEqual(result.code, 130)
        let stopped = await gone(marker)
        XCTAssertTrue(stopped, "git and what it started are stopped; left: \(leftovers(marker))")
    }
}

// MARK: - Images without a helper program

final class ImagePipelineInProcessTests: XCTestCase {
    private func temp(_ name: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vision-img-\(UUID().uuidString.prefix(6))-\(name)")
    }

    func testViewingAFileLeavesItAloneAndDownscales() throws {
        let url = temp("big.png")
        let original = makeTestImage(width: 3200, height: 1000)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let out = try XCTUnwrap(ImagePipeline.prepare(imageAt: url, longEdge: 1600))
        let dims = try XCTUnwrap(ImageSize.dimensions(of: out))
        XCTAssertEqual(dims.width, 1600)
        XCTAssertEqual(try Data(contentsOf: url), original, "the user's file is only read")
    }

    func testTheOriginalIsKeptBesideASmallerCopy() throws {
        let url = temp("retina.png"), small = temp("small.png")
        let original = makeTestImage(width: 2400, height: 1500)
        try original.write(to: url)
        try makeTestImage(width: 300, height: 200).write(to: small)
        defer { for file in [url, small] { try? FileManager.default.removeItem(at: file) } }
        let captured = try XCTUnwrap(ImagePipeline.capture(imageAt: url, longEdge: 1600, reencode: true))
        XCTAssertEqual(ImageSize.dimensions(of: captured.model)?.width, 1600)
        XCTAssertEqual(captured.original, original)
        XCTAssertNil(try XCTUnwrap(ImagePipeline.capture(imageAt: small, longEdge: 1600, reencode: true)).original,
                     "one the model gets whole isn't carried twice")
    }

    func testASmallJPEGComesBackAsItIs() throws {
        let url = temp("small.jpg")
        let original = makeTestImage(width: 400, height: 300, jpeg: true)
        try original.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(ImagePipeline.prepare(imageAt: url, longEdge: 1600), original)
    }

    func testABigJPEGStaysJPEG() throws {
        let out = try XCTUnwrap(ImagePipeline.downscale(makeTestImage(width: 4000, height: 3000, jpeg: true), longEdge: 1600))
        XCTAssertEqual(Array(out.prefix(2)), [0xFF, 0xD8])
        XCTAssertEqual(ImageSize.dimensions(of: out)?.width, 1600)
    }

    func testCapturesAreAlwaysReencodedSoIdenticalFramesCompareEqual() throws {
        let first = temp("a.png"), second = temp("b.png")
        try makeTestImage(width: 200, height: 100).write(to: first)
        try makeTestImage(width: 200, height: 100).write(to: second)
        let a = try XCTUnwrap(ImagePipeline.prepare(pngAt: first, longEdge: 1280))
        let b = try XCTUnwrap(ImagePipeline.prepare(pngAt: second, longEdge: 1280))
        XCTAssertEqual(a, b)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path), "the capture is deleted")
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
    }

    func testASmallCaptureIsNeverEnlarged() throws {
        // Re-encoding a capture smaller than the limit keeps its size: an enlarged frame costs tokens and says nothing
        // new.
        let url = temp("small.png")
        try makeTestImage(width: 300, height: 120).write(to: url)
        let out = try XCTUnwrap(ImagePipeline.prepare(pngAt: url, longEdge: 1600))
        let dims = try XCTUnwrap(ImageSize.dimensions(of: out))
        XCTAssertEqual(dims.width, 300)
        XCTAssertEqual(dims.height, 120)
    }

    func testNotAnImageFallsBackToTheBytesAndAMissingFileIsNil() throws {
        let url = temp("noise.png")
        let bytes = Data((0..<200).map { UInt8($0) })
        try bytes.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(ImagePipeline.prepare(imageAt: url, longEdge: 1600), bytes)
        XCTAssertNil(ImagePipeline.prepare(imageAt: temp("missing.png"), longEdge: 1600))
    }

    func testTheAttachmentNameMatchesTheBytes() {
        let png = makeTestImage(width: 10, height: 10)
        let jpeg = makeTestImage(width: 10, height: 10, jpeg: true)
        XCTAssertEqual(ImagePipeline.attachmentName("photo.heic", for: png), "photo.png")
        XCTAssertEqual(ImagePipeline.attachmentName("shot.png", for: png), "shot.png")
        XCTAssertEqual(ImagePipeline.attachmentName("photo.JPEG", for: jpeg), "photo.JPEG")
        XCTAssertEqual(ImagePipeline.attachmentName("scan.tiff", for: jpeg), "scan.jpg")
        XCTAssertEqual(ImagePipeline.attachmentName("odd.webp", for: Data([1, 2, 3, 4])), "odd.webp")
    }

    func testViewImageNeedsNoHelperProgram() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-view-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try makeTestImage(width: 2400, height: 1200).write(to: dir.appendingPathComponent("wide.tiff"))
        let context = ToolContext(workspace: dir, policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: dir),
                                  client: ScriptedClient(turns: []), registry: ToolRegistry(tools: []))
        let result = await ViewImageTool().execute(args: JSONString(#"{"file_path":"wide.tiff"}"#), in: context)
        XCTAssertTrue(result.output.hasPrefix("Loaded wide.tiff"), result.output)
        let picture = try XCTUnwrap(result.images.first)
        XCTAssertEqual(picture.name, "wide.png", "re-encoded as PNG, and named so")
        XCTAssertEqual(picture.mime, "image/png")
        XCTAssertEqual(ImageSize.dimensions(of: picture.data)?.width, 1600)
    }
}
