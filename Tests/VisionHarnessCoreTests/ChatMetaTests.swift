import XCTest
@testable import VisionHarnessCore

/// The transcript's metadata: reply footers (`GenerationMeter`), the files a chat changed (`FileEdits`), and the
/// times under each message (`TranscriptStamp`).
final class ChatMetaTests: XCTestCase {

    // MARK: GenerationMeter

    func testRateUsesReportedTokensOverTheStreamedStretch() throws {
        let t0 = Date(timeIntervalSince1970: 1_000)
        var meter = GenerationMeter(start: t0)
        meter.callStarted(at: t0.addingTimeInterval(0.5))
        meter.streamed("Hello", at: t0.addingTimeInterval(1.5))      // first token 1s after the request
        meter.streamed(" world", at: t0.addingTimeInterval(2.5))
        meter.callFinished(usage: LLMUsage(promptTokens: 100, completionTokens: 41), at: t0.addingTimeInterval(3.5))
        let stats = try XCTUnwrap(meter.stats(end: t0.addingTimeInterval(4)))
        XCTAssertEqual(stats.outputTokens, 41)
        XCTAssertTrue(stats.tokensReported)
        XCTAssertEqual(stats.timeToFirstToken ?? 0, 1, accuracy: 0.001)
        // 40 tokens after the first, over the 2 seconds from first token to the end of the stream.
        XCTAssertEqual(stats.tokensPerSecond ?? 0, 20, accuracy: 0.001)
        XCTAssertEqual(stats.duration, 4, accuracy: 0.001)
    }

    func testToolTimeBetweenCallsDoesNotCountAndUnstreamedCallsSkipTheRate() throws {
        let t0 = Date(timeIntervalSince1970: 0)
        var meter = GenerationMeter(start: t0)
        // A call that only asked for a tool: nothing streamed.
        meter.callStarted(at: t0)
        meter.callFinished(usage: LLMUsage(promptTokens: 10, completionTokens: 30), at: t0.addingTimeInterval(1))
        // Ten seconds of tool work, then the answer.
        meter.callStarted(at: t0.addingTimeInterval(11))
        meter.streamed("a", at: t0.addingTimeInterval(12))
        meter.callFinished(usage: LLMUsage(promptTokens: 10, completionTokens: 11), at: t0.addingTimeInterval(13))
        let stats = try XCTUnwrap(meter.stats(end: t0.addingTimeInterval(13)))
        XCTAssertEqual(stats.outputTokens, 41)
        XCTAssertEqual(stats.tokensPerSecond ?? 0, 10, accuracy: 0.001)
        XCTAssertEqual(stats.timeToFirstToken ?? 0, 1, accuracy: 0.001)   // the call that streamed
        XCTAssertEqual(stats.duration, 13, accuracy: 0.001)
    }

    func testWithoutUsageTheCountIsEstimatedAndSaysSo() throws {
        let t0 = Date(timeIntervalSince1970: 0)
        var meter = GenerationMeter(start: t0)
        meter.callStarted(at: t0)
        meter.streamed(String(repeating: "x", count: 400), at: t0.addingTimeInterval(0.2))
        meter.callFinished(usage: nil, extraCharacters: 40, at: t0.addingTimeInterval(1.2))
        let stats = try XCTUnwrap(meter.stats(end: t0.addingTimeInterval(1.2)))
        XCTAssertEqual(stats.outputTokens, 110)
        XCTAssertFalse(stats.tokensReported)
        XCTAssertTrue(stats.summary.hasPrefix("~110 tokens"))
    }

    func testAFailedAttemptIsForgottenAndABurstHasNoRate() throws {
        let t0 = Date(timeIntervalSince1970: 0)
        var meter = GenerationMeter(start: t0)
        meter.callStarted(at: t0)
        meter.streamed("partial", at: t0.addingTimeInterval(5))
        meter.callFailed()
        XCTAssertNil(meter.stats(end: t0))
        // The retry arrives all at once.
        meter.callStarted(at: t0.addingTimeInterval(6))
        meter.streamed("whole answer", at: t0.addingTimeInterval(7))
        meter.callFinished(usage: LLMUsage(promptTokens: 1, completionTokens: 3), at: t0.addingTimeInterval(7.01))
        let stats = try XCTUnwrap(meter.stats(end: t0.addingTimeInterval(8)))
        XCTAssertNil(stats.tokensPerSecond)
        XCTAssertEqual(stats.timeToFirstToken ?? 0, 1, accuracy: 0.001)
    }

    func testSummaryReadsLikeTheFooter() {
        let stats = GenerationStats(outputTokens: 412, tokensReported: true, tokensPerSecond: 38.24,
                                    timeToFirstToken: 0.81, duration: 125)
        XCTAssertEqual(stats.summary, "412 tokens · 38.2 tok/s · first token 0.8s · 2m 05s")
    }

    func testStatsSurviveARoundTripThroughJSON() throws {
        let stats = GenerationStats(outputTokens: 5, tokensReported: false, tokensPerSecond: nil,
                                    timeToFirstToken: 0.3, duration: 2)
        let back = try JSONDecoder().decode(GenerationStats.self, from: JSONEncoder().encode(stats))
        XCTAssertEqual(back, stats)
    }

    func testTheEngineReportsGenerationStatsOnItsResult() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let client = MetaScriptedClient(replies: [
            (text: "", calls: [ToolCall(id: "c1", name: "missing_tool", arguments: "{}")], tokens: 9),
            (text: "All done here.", calls: [], tokens: 14),
        ])
        let engine = Engine(client: client, registry: ToolRegistry(tools: []), systemPrompt: "system",
                            config: .init(maxIterations: 5, toolTimeout: 5, model: "test"), workspace: root,
                            policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true })
        let result = try await engine.run(messages: [], userText: "go") { _ in }
        let stats = try XCTUnwrap(result.generation)
        XCTAssertEqual(stats.outputTokens, 23)
        XCTAssertTrue(stats.tokensReported)
        XCTAssertNotNil(stats.timeToFirstToken)
    }

    // MARK: FileEdits from tool calls

    func testEditCountsTheLinesThatChanged() {
        let args = JSONString(#"{"file_path":"a.swift","old_string":"one\ntwo\nthree","new_string":"one\nTWO\nthree\nfour"}"#)
        let url = URL(fileURLWithPath: "/repo/a.swift")
        let edits = FileEdits.edits(tool: "edit", arguments: args, output: "Edited a.swift: replaced 1 occurrence.",
                                    changes: [FileChange(url, .modified)], base: "/repo")
        XCTAssertEqual(edits, [FileEdit(path: "/repo/a.swift", operation: .modified, added: 2, removed: 1)])
    }

    func testReplaceAllMultipliesByTheOccurrences() {
        let args = JSONString(#"{"file_path":"a","old_string":"x","new_string":"y","replace_all":true}"#)
        let edits = FileEdits.edits(tool: "edit", arguments: args, output: "Edited a: replaced 3 occurrences.",
                                    changes: [FileChange(URL(fileURLWithPath: "/r/a"), .modified)], base: "/r")
        XCTAssertEqual(edits.first?.added, 3)
        XCTAssertEqual(edits.first?.removed, 3)
    }

    func testWriteFileKnowsNewFromOverwritten() {
        let args = JSONString(#"{"file_path":"n.txt","content":"a\nb\nc\n"}"#)
        let created = FileEdits.edits(tool: "write_file", arguments: args, output: "Wrote",
                                      changes: [FileChange(URL(fileURLWithPath: "/r/n.txt"), .created)], base: "/r")
        XCTAssertEqual(created, [FileEdit(path: "/r/n.txt", operation: .created, added: 3, removed: 0)])
        let overwritten = FileEdits.edits(tool: "write_file", arguments: args, output: "Wrote",
                                          changes: [FileChange(URL(fileURLWithPath: "/r/n.txt"), .modified)], base: "/r")
        XCTAssertEqual(overwritten, [FileEdit(path: "/r/n.txt", operation: .modified, added: 3, removed: nil)])
    }

    func testAFailedWriteChangesNothing() {
        let args = JSONString(#"{"file_path":"n.txt","content":"a"}"#)
        XCTAssertTrue(FileEdits.edits(tool: "write_file", arguments: args, output: "Error: no", changes: [], base: "/r").isEmpty)
    }

    func testShellCommandsThatChangeFiles() {
        let edits = FileEdits.shellEdits(
            #"cd src && rm -f old.swift "My File.txt" && mv a.txt b.txt; echo hi > out.log 2>/dev/null; sed -i '' 's/x/y/' conf.ini | tee -a notes.md"#,
            base: "/repo")
        XCTAssertEqual(edits.map(\.path), ["/repo/src/old.swift", "/repo/src/My File.txt", "/repo/src/a.txt",
                                           "/repo/src/b.txt", "/repo/src/out.log", "/repo/src/conf.ini",
                                           "/repo/src/notes.md"])
        XCTAssertEqual(edits.map(\.operation), [.deleted, .deleted, .deleted, .created, .modified, .modified, .modified])
    }

    func testShellCommandsThatOnlyReadChangeNothing() {
        XCTAssertTrue(FileEdits.shellEdits("ls -la && cat a.txt | grep x 2>&1 && git status > /dev/null", base: "/r").isEmpty)
        XCTAssertTrue(FileEdits.shellEdits("rm *.o $TMP/x", base: "/r").isEmpty)   // globs and variables: unknown
        XCTAssertTrue(FileEdits.shellEdits("sed 's/a/b/' file.txt", base: "/r").isEmpty)   // not in place
        XCTAssertTrue(FileEdits.shellEdits("echo 'rm a.txt'", base: "/r").isEmpty)
    }

    func testHeredocBodiesAndCommentsAreNotCommands() {
        let command = """
        cat > notes.md <<'EOF'
        rm the old section
        cd somewhere else
        EOF
        cat <<-END | tee log.txt
        \ttouch nothing
        \tEND
        touch real.txt # rm not-this.txt
        """
        let edits = FileEdits.shellEdits(command, base: "/r")
        XCTAssertEqual(edits, [FileEdit(path: "/r/notes.md", operation: .modified),
                               FileEdit(path: "/r/log.txt", operation: .modified),
                               FileEdit(path: "/r/real.txt", operation: .created)])
    }

    func testCopyWithLongOptionsStillNamesTheFile() {
        XCTAssertEqual(FileEdits.shellEdits("cp --preserve=mode a.txt b.txt", base: "/r"),
                       [FileEdit(path: "/r/b.txt", operation: .created)])
        XCTAssertTrue(FileEdits.shellEdits("cp --recursive src dst", base: "/r").isEmpty)
    }

    func testGitRmAndTouch() {
        let edits = FileEdits.shellEdits("git rm -q gone.txt && touch /tmp/new.txt", base: "/r")
        XCTAssertEqual(edits, [FileEdit(path: "/r/gone.txt", operation: .deleted),
                               FileEdit(path: "/tmp/new.txt", operation: .created)])
    }

    func testPatchesAreRead() {
        let patch = """
        *** Begin Patch
        *** Add File: new.txt
        +hello
        +world
        *** Update File: main.swift
        @@
        -let a = 1
        +let a = 2
        +let b = 3
        *** Delete File: dead.swift
        *** End Patch
        """
        let edits = FileEdits.patchEdits(patch, base: "/r")
        XCTAssertEqual(edits, [FileEdit(path: "/r/new.txt", operation: .created, added: 2, removed: 0),
                               FileEdit(path: "/r/main.swift", operation: .modified, added: 2, removed: 1),
                               FileEdit(path: "/r/dead.swift", operation: .deleted)])
    }

    func testOlderRowsFallBackToTheirPreview() {
        XCTAssertEqual(FileEdits.fallback(tool: "edit", preview: "Sources/a.swift", base: "/r"),
                       [FileEdit(path: "/r/Sources/a.swift", operation: .modified)])
        XCTAssertEqual(FileEdits.fallback(tool: "run_shell_command", preview: "rm x.txt", base: "/r"),
                       [FileEdit(path: "/r/x.txt", operation: .deleted)])
        XCTAssertTrue(FileEdits.fallback(tool: "read_file", preview: "a.swift", base: "/r").isEmpty)
    }

    func testDisplayPathIsRelativeToTheProject() {
        XCTAssertEqual(FileEdits.displayPath("/repo/Sources/a.swift", root: "/repo"), "Sources/a.swift")
        XCTAssertEqual(FileEdits.displayPath("/repository/a.swift", root: "/repo"), "/repository/a.swift")
    }

    // MARK: The panel's rows

    func testSummarizeMergesPerFileAndFiltersByPrompt() {
        let t = Date(timeIntervalSince1970: 0)
        let records = [
            FileEditRecord(edit: FileEdit(path: "/r/a", operation: .created, added: 10, removed: 0), promptID: "p1", at: t),
            FileEditRecord(edit: FileEdit(path: "/r/a", operation: .modified, added: 2, removed: 1), promptID: "p2", at: t.addingTimeInterval(5)),
            FileEditRecord(edit: FileEdit(path: "/r/b", operation: .modified), promptID: "p2", at: t.addingTimeInterval(6)),
            FileEditRecord(edit: FileEdit(path: "/r/c", operation: .modified, added: 1, removed: 1), promptID: "p1", at: t.addingTimeInterval(1)),
            FileEditRecord(edit: FileEdit(path: "/r/c", operation: .deleted), promptID: "p2", at: t.addingTimeInterval(7)),
        ]
        let whole = FileEdits.summarize(records, promptID: nil)
        XCTAssertEqual(whole.map(\.path), ["/r/c", "/r/b", "/r/a"])   // most recently touched first
        let a = whole.first { $0.path == "/r/a" }
        XCTAssertEqual(a?.operation, .created)        // new in this chat, edited since
        XCTAssertEqual(a?.added, 12)
        XCTAssertEqual(a?.removed, 1)
        XCTAssertEqual(a?.touches, 2)
        XCTAssertEqual(whole.first { $0.path == "/r/c" }?.operation, .deleted)
        XCTAssertNil(whole.first { $0.path == "/r/b" }?.added)

        let latest = FileEdits.summarize(records, promptID: "p2")
        XCTAssertEqual(Set(latest.map(\.path)), ["/r/a", "/r/b", "/r/c"])
        XCTAssertEqual(latest.first { $0.path == "/r/a" }?.operation, .modified)
        XCTAssertEqual(latest.first { $0.path == "/r/a" }?.added, 2)
        XCTAssertTrue(FileEdits.summarize(records, promptID: "p3").isEmpty)
    }

    func testLineDelta() {
        XCTAssertEqual(FileEdits.lineCount(""), 0)
        XCTAssertEqual(FileEdits.lineCount("a\n"), 1)
        XCTAssertEqual(FileEdits.lineCount("a\nb"), 2)
        let delta = FileEdits.lineDelta(old: "", new: "x\ny\n")
        XCTAssertEqual(delta.added, 2)
        XCTAssertEqual(delta.removed, 0)
    }

    // MARK: TranscriptStamp

    func testStampsAreLocalAndUnknownTimesShowNothing() {
        let date = Date(timeIntervalSince1970: 1_797_374_460)   // 2026-12-15 22:41:00 UTC
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let locale = Locale(identifier: "en_US")
        let short = TranscriptStamp.short(date, now: date, timeZone: la, locale: locale)
        // (Recent systems put a narrow no-break space before "PM".)
        XCTAssertEqual(short.replacingOccurrences(of: "\u{202F}", with: " "), "Dec 15, 2:41 PM")
        XCTAssertFalse(short.contains("2026"), short)
        let lastYear = TranscriptStamp.short(date, now: date.addingTimeInterval(400 * 86_400), timeZone: la, locale: locale)
        XCTAssertTrue(lastYear.contains("2026"), lastYear)
        let full = TranscriptStamp.full(date, timeZone: la, locale: locale)
        XCTAssertTrue(full.contains("2:41:00"), full)
        XCTAssertTrue(full.contains("December"), full)

        XCTAssertNil(TranscriptStamp.known(TranscriptStamp.unknown))
        XCTAssertNil(TranscriptStamp.known(nil))
        XCTAssertEqual(TranscriptStamp.known(date), date)
    }
}

/// Streams each reply a character at a time with a pause, then reports its usage.
private final class MetaScriptedClient: LLMClient, @unchecked Sendable {
    private let lock = NSLock()
    private var replies: [(text: String, calls: [ToolCall], tokens: Int)]

    init(replies: [(text: String, calls: [ToolCall], tokens: Int)]) { self.replies = replies }

    func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        lock.lock()
        let reply = replies.isEmpty ? (text: "done", calls: [ToolCall](), tokens: 1) : replies.removeFirst()
        lock.unlock()
        return AsyncThrowingStream { continuation in
            Task {
                for chunk in reply.text.map(String.init) {
                    continuation.yield(.text(chunk))
                    try? await Task.sleep(nanoseconds: 10_000_000)
                }
                continuation.yield(.done(calls: reply.calls, finish: "stop",
                                         usage: LLMUsage(promptTokens: 5, completionTokens: reply.tokens)))
                continuation.finish()
            }
        }
    }

    func listModels() async throws -> [String] { ["scripted"] }
}
