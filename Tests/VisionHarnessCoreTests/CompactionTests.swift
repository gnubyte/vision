import XCTest
@testable import VisionHarnessCore

final class CompactionTests: XCTestCase {

    // MARK: - Plans

    /// A transcript of user/assistant pairs; `n` turns, each ~2k estimated
    /// tokens (~8k chars of content).
    private func transcript(turns: Int) -> [LLMMessage] {
        var out: [LLMMessage] = []
        for i in 0..<turns {
            out.append(.user("Question \(i) " + String(repeating: "a", count: 4_000)))
            out.append(.assistant("Answer \(i) " + String(repeating: "b", count: 4_000)))
        }
        return out
    }

    func testNoPlanUnderTrigger() {
        let msgs = transcript(turns: 2)   // ~8k tokens
        let plan = Compaction.plan(usedTokens: 8_000, limit: 262_144, transcript: msgs)
        XCTAssertNil(plan, "well under 75% of the window — no compaction")
    }

    func testPlanSplitsAtUserBoundary() {
        let msgs = transcript(turns: 60)  // 120 messages, ~120k estimated tokens
        let limit = 100_000               // trigger ≈ 75k → over budget
        let used = TokenEstimate.request(systemPrompt: "system", messages: msgs)
        guard let plan = Compaction.plan(usedTokens: used, limit: limit, transcript: msgs) else {
            return XCTFail("expected a plan for a near-full transcript (used \(used))")
        }
        // Every kept tail must start with a user message…
        XCTAssertEqual(plan.toKeep.first?.role, .user)
        // …and nothing is lost or duplicated.
        XCTAssertEqual(plan.toSummarize.count + plan.toKeep.count, msgs.count)
        // The split keeps a meaningful recent tail (≥ 25% of the window, or the
        // minimum floor), i.e. not the entire history and not zero.
        XCTAssertGreaterThanOrEqual(TokenEstimate.request(systemPrompt: "", messages: plan.toKeep),
                                    Compaction.minKeepTokens - 1)
        XCTAssertGreaterThanOrEqual(plan.toSummarize.count, Compaction.minSummarizable)
        XCTAssertLessThan(plan.toKeep.count, msgs.count)
    }

    func testPlanNeverOrphansToolResults() {
        // The cut must land before the last user message so the assistant's
        // tool call stays paired with its result in the kept tail.
        let call = ToolCall(id: "c1", name: "read_file", arguments: "{\"path\":\"a\"}")
        let msgs: [LLMMessage] = [
            .user("one" + String(repeating: "a", count: 8_000)),
            .assistant("two" + String(repeating: "b", count: 8_000)),
            .user("three" + String(repeating: "c", count: 8_000)),
            .assistant("four" + String(repeating: "d", count: 8_000)),
            .user("five" + String(repeating: "e", count: 8_000)),
            .assistant("", calls: [call]),
            .toolResult(id: "c1", name: "read_file", output: "result"),
        ]
        let limit = 2_000 // tiny window → everything is over budget
        guard let plan = Compaction.plan(usedTokens: 10_000, limit: limit, transcript: msgs) else {
            return XCTFail("expected a plan")
        }
        // Keep must begin at a user boundary: at "five" (index 4) or later, so
        // the tool call + result are kept together with their turn.
        XCTAssertEqual(plan.toKeep.first?.role, .user)
        if let cut = msgs.firstIndex(of: plan.toKeep[0]) {
            XCTAssertGreaterThanOrEqual(cut, 4, "must not cut between the assistant tool call and its result")
        }
        XCTAssertEqual(plan.toSummarize.count + plan.toKeep.count, msgs.count)
    }

    func testNoPlanWhenNothingOldEnoughToSummarize() {
        // Only two messages: the split would leave < minSummarizable to fold.
        let msgs = transcript(turns: 1)
        let plan = Compaction.plan(usedTokens: 100_000, limit: 2_000, transcript: msgs)
        XCTAssertNil(plan)
    }

    func testPlanHonoursLargeLimit() {
        // 1M window (YaRN): the trigger is ~750k, and a 400k transcript is fine.
        let msgs = transcript(turns: 50)  // ~400k tokens
        let plan = Compaction.plan(usedTokens: TokenEstimate.request(systemPrompt: "", messages: msgs),
                                   limit: 1_048_576, transcript: msgs)
        XCTAssertNil(plan, "400k used of a 1M window should not compact yet")
    }

    // MARK: - Estimation

    func testEstimateMessage() {
        let m = LLMMessage(role: .user, content: String(repeating: "x", count: 4_000))
        XCTAssertEqual(TokenEstimate.message(m), 1_000)
    }

    func testEstimateCountsToolCallsAndAttachments() {
        let call = ToolCall(id: "c", name: "grep", arguments: String(repeating: "p", count: 400))
        let data = Data(repeating: 0, count: 4_000) // base64 ≈ 5,333 chars
        let m = LLMMessage(role: .assistant, content: nil, toolCalls: [call],
                           attachments: [MessageAttachment(kind: .file, name: "f", data: data)])
        let est = TokenEstimate.message(m)
        XCTAssertGreaterThan(est, (400 + 4_000 * 4 / 3) / 4)
    }

    func testEstimateRequestIncludesSystemPrompt() {
        let sys = String(repeating: "s", count: 4_000)
        let req = TokenEstimate.request(systemPrompt: sys, messages: [LLMMessage.user("hi")])
        XCTAssertEqual(req, 1_000)
    }

    // MARK: - Summary prompt

    func testSummaryPromptHasStructureAndClips() {
        let huge = String(repeating: "z", count: 100_000)
        let msgs = [LLMMessage.user(huge), .assistant("short")]
        let prompt = Compaction.summaryPrompt(for: msgs, budgetTokens: 2_000)
        for section in ["Task:", "Decisions:", "Work done:", "Open items:", "State:"] {
            XCTAssertTrue(prompt.contains(section), "missing section \(section)")
        }
        // The 100k-char message must have been clipped, not included whole.
        XCTAssertFalse(prompt.contains(huge))
        XCTAssertTrue(prompt.contains(Compaction.gapMark))
        XCTAssertTrue(prompt.contains("<conversation>"))
    }

    func testClippingKeepsTheStartAndTheEnd() {
        let text = "START" + String(repeating: "x", count: 5_000) + "END"
        let clipped = Compaction.clip(text, 300)
        XCTAssertTrue(clipped.hasPrefix("START"))
        XCTAssertTrue(clipped.hasSuffix("END"))
        XCTAssertTrue(clipped.contains(Compaction.gapMark), "the gap is marked")
        XCTAssertEqual(clipped.count, 300)
        XCTAssertEqual(Compaction.clip(clipped, 300), clipped, "cut once, however often it is carried on")
        XCTAssertEqual(Compaction.clip("short", 300), "short")
    }

    func testTheUsersMessagesGetALargerShareOfTheSummary() {
        let asked = "ASK" + String(repeating: "u", count: 20_000)
        var msgs: [LLMMessage] = [.user(asked)]
        for i in 0..<20 {
            msgs.append(.assistant(String(repeating: "v", count: 20_000)))
            msgs.append(.toolResult(id: "c\(i)", name: "echo", output: String(repeating: "w", count: 20_000)))
        }
        // What the harness wrote is no message of the user's.
        msgs.append(LLMMessage(role: .user, content: String(repeating: "q", count: 20_000), imageSource: "follow-through"))
        let prompt = Compaction.summaryPrompt(for: msgs, budgetTokens: 11_250)   // 45 shares of 1,000 characters
        func longest(_ letter: Character) -> Int {
            prompt.split(whereSeparator: { $0 != letter }).map(\.count).max() ?? 0
        }
        XCTAssertGreaterThan(longest("u"), 2 * longest("v"))
        XCTAssertGreaterThan(longest("u"), 2 * longest("q"))
        XCTAssertGreaterThan(longest("v"), longest("w"))
        XCTAssertLessThan(prompt.count, 60_000, "still inside the budget it is given")
    }

    // MARK: - One long turn

    /// One request, then `rounds` steps that each call a tool.
    private func longTurn(_ request: String, rounds: Int, resultSize: Int = 4_000) -> [LLMMessage] {
        var out: [LLMMessage] = [.user(request)]
        for i in 0..<rounds {
            out.append(.assistant("", calls: [ToolCall(id: "c\(i)", name: "echo", arguments: "{}")]))
            out.append(.toolResult(id: "c\(i)", name: "echo", output: String(repeating: "r", count: resultSize)))
        }
        return out
    }

    /// What the engine adds after a step whose tools took a picture.
    private let picture = LLMMessage(role: .user, content: "[Automatic message: 1 image(s) captured by view_image.]",
                                     attachments: [MessageAttachment(kind: .image, name: "a.png", data: Data([1]))],
                                     imageSource: "view_image")

    /// Several big files read in the last step: they alone are more than the part that is kept.
    private func turnWithABigLastStep() -> [LLMMessage] {
        var msgs = longTurn("Port the parser.", rounds: 6)
        let calls = (0..<4).map { ToolCall(id: "big\($0)", name: "echo", arguments: "{}") }
        msgs.append(.assistant("", calls: calls))
        for call in calls {
            msgs.append(.toolResult(id: call.id, name: "echo", output: String(repeating: "f", count: 13_000)))
        }
        return msgs
    }

    func testAStepWhoseResultsFillTheWindowIsStillCompactedBefore() {
        // Also when the step ends on a picture: the results before it haven't been read yet.
        for msgs in [turnWithABigLastStep(), turnWithABigLastStep() + [picture]] {
            let used = TokenEstimate.request(systemPrompt: "", messages: msgs)
            for assistantToo in [false, true] {
                guard let plan = Compaction.plan(usedTokens: used, limit: 16_000, transcript: msgs,
                                                 allowAssistantBoundary: assistantToo) else {
                    XCTFail("the window is full and the older steps can go")
                    continue
                }
                XCTAssertEqual(plan.toKeep, Array(msgs.dropFirst(13)), "the last step, whole")
                XCTAssertEqual(plan.toKeep.first?.toolCalls?.count, 4)
                XCTAssertEqual(plan.toSummarize.count, 13)
                XCTAssertEqual(plan.request, "Port the parser.")
            }
        }
    }

    func testAStepsPictureIsNotCutOffFromTheStep() {
        var msgs: [LLMMessage] = [.user("Port the parser.")]
        for _ in 0..<40 {
            msgs += longTurn("", rounds: 1).dropFirst()
            msgs.append(picture)
        }
        guard let plan = planned(msgs) else { return XCTFail("expected a plan") }
        XCTAssertEqual(plan.toKeep.first?.role, .assistant, "not the picture, which is no message of the user's")
        XCTAssertEqual(plan.toSummarize.last, picture)
        XCTAssertEqual(plan.request, "Port the parser.")
    }

    // MARK: - The user's request, word for word

    /// The plan for a transcript that has filled a window of 32,000 tokens.
    private func planned(_ msgs: [LLMMessage]) -> Compaction.Plan? {
        Compaction.plan(usedTokens: 32_000, limit: 32_000, transcript: msgs)
    }

    func testARequestThatIsFoldedAwayIsCarriedWordForWord() async {
        let request = "Port the parser to Swift.\nKeep every test; don't touch `lexer.c`."
        guard let plan = planned(longTurn(request, rounds: 40)) else { return XCTFail("expected a plan") }
        XCTAssertEqual(plan.toKeep.first?.role, .assistant)
        XCTAssertEqual(plan.request, request)
        let note = "Task: a port.\n\nKey facts:\n- The project is a parser."
        let client = ScriptedClient(turns: [.init(text: note)])
        let summary = await Compaction.summarize(client: client, plan: plan)
        XCTAssertEqual(summary, "\(note)\n\n\(Compaction.requestHeader)\n\(request)")
        XCTAssertEqual(Compaction.keyFacts(from: summary ?? ""), ["The project is a parser."],
                       "the request is not a fact to remember")
    }

    func testARequestInTheKeptTailIsNotRepeated() {
        var msgs = longTurn("An older request.", rounds: 40)
        msgs += [.assistant("Done."), .user("Now the lexer."), .assistant("On it.")]
        guard let plan = planned(msgs) else { return XCTFail("expected a plan") }
        XCTAssertTrue(plan.toKeep.contains(.user("Now the lexer.")))
        XCTAssertNil(plan.request)
    }

    func testARequestIsCarriedThroughASecondCompaction() async {
        let request = "Port the parser to Swift."
        let earlier = "Half of it is done.\n\n\(Compaction.requestHeader)\n\(request)"
        var msgs: [LLMMessage] = [.system(Compaction.summaryHeader + earlier)]
        msgs += longTurn("", rounds: 40).dropFirst()
        guard let plan = planned(msgs) else { return XCTFail("expected a plan") }
        XCTAssertEqual(plan.request, request)
        let client = ScriptedClient(turns: [.init(text: "Nearly there.")])
        let summary = await Compaction.summarize(client: client, plan: plan)
        XCTAssertEqual(summary, "Nearly there.\n\n\(Compaction.requestHeader)\n\(request)",
                       "once, not once per compaction")
        let prompt = client.requests.first?.messages.first?.content ?? ""
        XCTAssertTrue(prompt.contains("Half of it is done."))
        XCTAssertFalse(prompt.contains(Compaction.requestHeader), "it is put back word for word anyway")
    }

    func testARequestReplacedByANewerOneIsStillShownToTheSummary() {
        let earlier = "Half of it is done.\n\n\(Compaction.requestHeader)\nPort the parser."
        let msgs: [LLMMessage] = [.system(Compaction.summaryHeader + earlier), .user("Now the lexer."), .assistant("ok")]
        let prompt = Compaction.summaryPrompt(for: msgs, budgetTokens: 1_000, request: "Now the lexer.")
        XCTAssertTrue(prompt.contains("User: Port the parser."), "nothing else would carry it")
    }

    func testARequestIsCarriedPastTheMessagesThatOnlySayToGoOn() {
        let request = "Port the parser to Swift."
        let steps = Array(longTurn("", rounds: 40).dropFirst())
        // Further up in the transcript.
        let asked = longTurn(request, rounds: 3) + [.assistant("Paused."), .user("Continue."), .assistant("Paused."), .user("yes")]
        let gone = planned(asked + steps)?.request
        XCTAssertEqual(gone, request + Compaction.goAheadMark + "Continue.\nyes", "a \u{201C}yes\u{201D} can change what was asked")
        // In an earlier compaction's summary.
        let earlier = "Half of it is done.\n\n\(Compaction.requestHeader)\n\(request)"
        let compacted: [LLMMessage] = [.system(Compaction.summaryHeader + earlier), .user("continue")]
        XCTAssertEqual(planned(compacted + steps)?.request, request + Compaction.goAheadMark + "continue")
        // Once more: each go-ahead is there once, and the summary isn't shown the same request twice.
        let again = "Nearly there.\n\n\(Compaction.requestHeader)\n\(gone ?? "")"
        let twice = planned([.system(Compaction.summaryHeader + again), .user("yes"), .user("go on")] + steps)
        XCTAssertEqual(twice?.request, request + Compaction.goAheadMark + "Continue.\nyes\ngo on")
        let prompt = Compaction.summaryPrompt(for: twice?.toSummarize ?? [], budgetTokens: 10_000, request: twice?.request)
        XCTAssertTrue(prompt.contains("Nearly there."))
        XCTAssertFalse(prompt.contains(request))
        // The kept tail begins with the go-ahead itself, which doesn't say what to go on with.
        let paused = planned(longTurn(request, rounds: 40) + [.assistant("Paused."), .user("continue"), .assistant("On it.")])
        XCTAssertEqual(paused?.toKeep.first, LLMMessage.user("continue"))
        XCTAssertEqual(paused?.request, request)
        // With nothing before it, it is all there is.
        XCTAssertEqual(planned(longTurn("continue", rounds: 40))?.request, "continue")
    }

    func testWhatTheAppPutsInFrontOfAMessageIsNoPartOfTheRequest() {
        let notes = Compaction.notesOpener + "\n\nLikes tea." + Compaction.contextEnd
        let facts = Compaction.knowledgeOpener + " \u{2014} use these]\nThe parser is in C." + Compaction.contextEnd
        for before in [notes, facts, notes + facts] {
            XCTAssertEqual(planned(longTurn(before + "Port the parser.", rounds: 40))?.request, "Port the parser.", before)
            XCTAssertTrue(Compaction.isGoAhead(.user(before + "continue")), before)
        }
        let own = "First part." + Compaction.contextEnd + "Second part."
        XCTAssertEqual(planned(longTurn(own, rounds: 40))?.request, own, "a line the user drew is theirs")
    }

    func testWhatOnlySaysToGoOn() {
        for text in ["continue", "Continue.", " go on\u{2026} ", "Yes, please!", "OK", "Keep going", "try again",
                     "continue\n\n[Automatic message: a background agent finished. Not from the user.]\n\n## bg-1",
                     "continue\n\n[Harness note, not from the user: capture it as a skill.]"] {
            XCTAssertTrue(Compaction.isGoAhead(.user(text)), text)
        }
        for text in ["", "no", "stop", "Port the parser.", "continue with the lexer", "yes, but keep the comments", "Yes. Now the lexer.",
                     "[Automatic message: a background agent finished.]"] {
            XCTAssertFalse(Compaction.isGoAhead(.user(text)), text)
        }
    }

    func testAPictureSentToGoOnWithIsNoOtherRequest() {
        let request = "Port the parser to Swift."
        let steps = Array(longTurn("", rounds: 40).dropFirst())
        // The picture itself, or what stands in for it: the model can't take it, or it went to make room.
        let refused = AttachmentDigest.prepare(text: "", attachments: picture.attachments ?? [], options: .init(vision: false)).text
        XCTAssertTrue(refused.contains("was not sent"), refused)
        let gone = "[1 earlier picture the user attached rolled off: the server takes 4 at most. a.png is on disk.]"
        for note in ["", refused, gone] {
            for (words, carried) in [("continue", "continue (with an attachment)"), ("", "(an attachment, without words)")] {
                let text = [words, note].filter { !$0.isEmpty }.joined(separator: "\n\n")
                let message = LLMMessage.user(text, attachments: note.isEmpty ? picture.attachments : nil)
                let sent = longTurn(request, rounds: 3) + [.assistant("Paused."), message]
                XCTAssertEqual(planned(sent + steps)?.request, request + Compaction.goAheadMark + carried, text)
            }
        }
        let drawn = "Build this page.\n\n" + gone
        XCTAssertEqual(planned(longTurn(drawn, rounds: 40))?.request, drawn, "where its picture went is part of a request")
    }

    func testAYesAfterThePictureOfAGoalIsAboutTheGoal() {
        let steps = Array(longTurn("", rounds: 40).dropFirst())
        let shot = GoalScreenshot.request(goal: "Port the parser.", means: .init(screen: true, browser: true, device: false))
        let taken = longTurn("Port the parser.", rounds: 3) + [.assistant("Done."), .user(shot)]
        XCTAssertEqual(planned(taken + steps)?.request, shot, "while it is being taken, that is the request")
        XCTAssertEqual(planned(taken + [.assistant("The title is cut off. Shall I fix it?"), .user("yes")] + steps)?.request,
                       "Port the parser." + Compaction.goAheadMark + "yes")
        // Also when a compaction came while it was being taken.
        let earlier: [LLMMessage] = [.system(Compaction.summaryHeader + "All ported.\n\n\(Compaction.requestHeader)\n\(shot)")]
        XCTAssertEqual(planned(earlier + steps)?.request, shot)
        XCTAssertEqual(planned(earlier + [.assistant("Shall I fix the title?"), .user("yes")] + steps)?.request,
                       "Port the parser." + Compaction.goAheadMark + "yes")
    }

    func testOnlyTheUsersOwnMessageIsTheRequest() {
        let request = "Port the parser to Swift."
        let report = "[Automatic message: a background agent finished. Not from the user.]"
        var msgs: [LLMMessage] = [.user(request + "\n\n" + report)]
        msgs += [.assistant("Let me look."),
                 LLMMessage(role: .user, content: "Follow through.", imageSource: FollowThrough.source),
                 .assistant("Looking."),
                 .user(SteeringInbox.header + "\nAnd keep the comments."),
                 .assistant("I will."),
                 .user("(Automatic \u{2014} not from the user.) Your background agents finished:")]
        msgs += longTurn("", rounds: 40).dropFirst()
        XCTAssertEqual(planned(msgs)?.request, request)
        XCTAssertTrue(SteeringInbox.header.hasPrefix(Compaction.steeringOpener), "the two are spelled the same")
    }

    func testAVeryLongRequestKeepsItsStartAndItsEnd() async {
        let request = "Fix this log:\n" + String(repeating: "line\n", count: 20_000) + "Only touch the parser."
        guard let plan = planned(longTurn(request, rounds: 60)) else { return XCTFail("expected a plan") }
        let summary = await Compaction.summarize(client: ScriptedClient(turns: [.init(text: "Note.")]), plan: plan)
        let carried = Compaction.parts(of: summary ?? "").request ?? ""
        XCTAssertEqual(carried.count, Compaction.requestLimit(window: 32_000))
        XCTAssertTrue(carried.hasPrefix("Fix this log:"))
        XCTAssertTrue(carried.hasSuffix("Only touch the parser."))
        XCTAssertEqual(Compaction.requestLimit(window: 1_000_000), 24_000)
    }

    // MARK: - Overflow parsing (OpenAIClient helpers)

    func testOverflowLimitSGLangMessage() {
        let body = """
        {"error":{"message":"This model's maximum context length is 262144 tokens; however, you requested 270000 tokens (255898 in messages + 14102 in the completion). Please reduce the length of the messages or the completion.","type":"InvalidRequestError","code":"context_length_exceeded"}}
        """
        XCTAssertEqual(OpenAIClient.overflowLimit(in: body), 262_144)
    }

    func testOverflowLimitLLamaCppMessage() {
        let body = "The model's maximum context length is 131072 tokens"
        XCTAssertEqual(OpenAIClient.overflowLimit(in: body), 131_072)
    }

    func testOverflowLimitNone() {
        XCTAssertNil(OpenAIClient.overflowLimit(in: "Internal server error"))
    }

    func testContextWindowFieldVariants() {
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["context_len": 262_144]), 262_144)
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["max_model_len": 1_048_576]), 1_048_576)
        XCTAssertNil(OpenAIClient.contextWindow(from: ["max_total_tokens": 100_000]))
        XCTAssertEqual(OpenAIClient.contextWindow(from: ["context": 32_768]), 32_768)
        XCTAssertNil(OpenAIClient.contextWindow(from: ["foo": 1]))
        XCTAssertNil(OpenAIClient.contextWindow(from: ["context_len": 0]))
    }

    func testStrippingV1() {
        XCTAssertEqual(OpenAIClient.strippingV1("http://192.168.1.10:8002/v1"), "http://192.168.1.10:8002")
        XCTAssertEqual(OpenAIClient.strippingV1("http://192.168.1.10:8002/v1/"), "http://192.168.1.10:8002")
        XCTAssertEqual(OpenAIClient.strippingV1("http://192.168.1.10:8002"), "http://192.168.1.10:8002")
        XCTAssertEqual(OpenAIClient.strippingV1("http://h:8002/somepath"), "http://h:8002/somepath")
    }

    func testFallbackKnowsSGLangModels() {
        // Qwen3 on the Spark is usually served with a 256K window in SGLang's
        // config, but the native base window is what the fallback table records.
        XCTAssertEqual(FallbackContextWindow.limit(for: "qwen3-30b-a3b"), 32_768)
        XCTAssertEqual(FallbackContextWindow.limit(for: "glm-4.5"), 131_072)
        XCTAssertEqual(FallbackContextWindow.limit(for: "GLM-4.5-Air"), 131_072)
        // Unknown model → nil (the default is applied by the caller).
        XCTAssertNil(FallbackContextWindow.limit(for: "totally-unknown-model"))
    }

    // MARK: - Engine integration (in-loop compaction)

    private func testRoot() -> URL {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("vision-compact-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// When the request is over budget, the engine must hand the model the
    /// compacted transcript, not the full one.
    func testInLoopCompactionShrinksRequest() async throws {
        var history: [LLMMessage] = []
        for i in 0..<10 {
            history.append(.user("q\(i) " + String(repeating: "a", count: 4_000)))
            history.append(.assistant("r\(i) " + String(repeating: "b", count: 4_000)))
        }
        // Fold everything but the last two messages into a summary.
        let compacted: @Sendable (Int, [LLMMessage]) async throws -> [LLMMessage] = { _, msgs in
            [.system("SUMMARY")] + Array(msgs.suffix(2))
        }
        let client = ScriptedClient(turns: [.init(text: "final")])
        let root = testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = Engine(client: client,
                            registry: ToolRegistry(tools: [EchoTool()]),
                            systemPrompt: "system",
                            config: .init(maxIterations: 3, toolTimeout: 5, model: "test",
                                          contextWindow: 8_000),   // trigger ≈ 6k; request is ~20k
                            workspace: root,
                            policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true },
                            compaction: compacted)
        let result = try await engine.run(messages: history, userText: "next", sink: { _ in })

        let sent = client.requests.last?.messages ?? []
        XCTAssertEqual(client.requests.count, 1, "compaction must happen before the one model call")
        XCTAssertEqual(sent.count, 3, "summed transcript + kept tail, not the full 21")
        XCTAssertEqual(sent.first?.content, "SUMMARY")
        XCTAssertEqual(result.finalText, "final")
    }

    /// When the server rejects a request as too long, the engine must compact and
    /// retry once rather than surfacing the error.
    func testOverflowTriggersCompactionAndRetry() async throws {
        final class OverflowOnce: LLMClient, @unchecked Sendable {
            private let lock = NSLock()
            private var threw = false
            private(set) var requests: [LLMRequest] = []
            func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
                lock.lock()
                requests.append(request)
                let first = !threw
                threw = true
                lock.unlock()
                return AsyncThrowingStream { continuation in
                    if first {
                        continuation.finish(throwing: LLMError.overflow(limit: 5_000, detail: "too long"))
                    } else {
                        continuation.yield(.text("ok"))
                        continuation.yield(.done(calls: [], finish: "stop", usage: nil))
                        continuation.finish()
                    }
                }
            }
            func listModels() async throws -> [String] { ["x"] }
        }

        var history: [LLMMessage] = []
        for i in 0..<8 {
            history.append(.user("q\(i) " + String(repeating: "a", count: 4_000)))
            history.append(.assistant("r\(i) " + String(repeating: "b", count: 4_000)))
        }
        let compacted: @Sendable (Int, [LLMMessage]) async throws -> [LLMMessage] = { _, msgs in
            [.system("SUMMARY")] + Array(msgs.suffix(2))
        }
        let client = OverflowOnce()
        let root = testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = Engine(client: client,
                            registry: ToolRegistry(tools: [EchoTool()]),
                            systemPrompt: "system",
                            config: .init(maxIterations: 3, toolTimeout: 5, model: "test",
                                          contextWindow: 100_000), // big: the estimate won't trigger; the overflow will
                            workspace: root,
                            policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true },
                            compaction: compacted)
        let result = try await engine.run(messages: history, userText: "go", sink: { _ in })

        XCTAssertEqual(result.finalText, "ok", "the retry after compaction must succeed")
        XCTAssertEqual(client.requests.count, 2)
        let before = client.requests[0].messages.count
        let after = client.requests[1].messages.count
        XCTAssertLessThan(after, before, "the retried request must be the compacted, smaller transcript")
    }

    /// Compaction is capped so a pathological transcript can't loop forever.
    func testCompactionIsCapped() async throws {
        // A hook that always shrinks to one summary but never actually reduces
        // below the trigger (returns a transcript still over budget) — the cap
        // must stop the engine compacting beyond maxCompactions.
        final class AlwaysOverflow: LLMClient, @unchecked Sendable {
            func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
                AsyncThrowingStream { continuation in
                    continuation.finish(throwing: LLMError.overflow(limit: 10, detail: "no"))
                }
            }
            func listModels() async throws -> [String] { ["x"] }
        }
        let history: [LLMMessage] = [
            .user("q " + String(repeating: "a", count: 4_000)),
            .assistant("r " + String(repeating: "b", count: 4_000)),
        ]
        let compacted: @Sendable (Int, [LLMMessage]) async throws -> [LLMMessage] = { _, _ in
            [.system("S"), .user("x " + String(repeating: "a", count: 4_000))]
        }
        let root = testRoot()
        defer { try? FileManager.default.removeItem(at: root) }
        let engine = Engine(client: AlwaysOverflow(),
                            registry: ToolRegistry(tools: [EchoTool()]),
                            systemPrompt: "system",
                            config: .init(maxIterations: 3, toolTimeout: 5, model: "test",
                                          contextWindow: 10, maxCompactions: 1),
                            workspace: root,
                            policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                            permissionGate: { _, _, _ in true },
                            compaction: compacted)
        do {
            _ = try await engine.run(messages: history, userText: "go", sink: { _ in })
            XCTFail("expected the overflow to propagate once compaction is exhausted")
        } catch let e as LLMError {
            if case .overflow = e { } else { XCTFail("wrong error \(e)") }
        }
    }
}
