import XCTest
@testable import VisionHarnessCore

/// The sidebar's Active Agents list: which chats and runs it lists, under which heading, in what order, and how
/// each is stopped.
final class ActiveAgentsTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    private func run(_ id: String, _ description: String, background: Bool = false, status: AgentRunStatus = .running,
                     server: String? = nil, at offset: TimeInterval = 0) -> AgentRun {
        AgentRun(id: id, description: description, agentType: "explore", isBackground: background,
                 startedAt: t0.addingTimeInterval(offset), server: server, status: status, activity: "grep: TODO")
    }

    private func job(_ id: String, _ description: String, status: BackgroundAgents.Status = .running) -> BackgroundAgents.Job {
        BackgroundAgents.Job(id: id, description: description, startedAt: t0, status: status)
    }

    func testIdleChatsListNothing() {
        let sources = [
            ActiveAgentSource(id: "a", title: "Idle"),
            ActiveAgentSource(id: "b", title: "Finished subagents",
                              runs: [run("a1", "done", status: .done)], backgroundJobs: [job("bg-1", "x", status: .done)]),
        ]
        XCTAssertTrue(ActiveAgents.collect(sources).isEmpty)
    }

    func testRunningChatsGoUnderTheirModeAndCarryWhatTheyKnow() {
        let sources = [
            ActiveAgentSource(id: "c", title: "Code chat", place: .code, running: true, startedAt: t0,
                              phase: "Execution", model: "glm-4.6"),
            ActiveAgentSource(id: "p", title: "Plain chat", place: .chat, running: true, startedAt: t0),
            ActiveAgentSource(id: "t", title: "Agent", place: .agentThread, running: true, waitingForPermission: true),
        ]
        let agents = ActiveAgents.collect(sources)
        XCTAssertEqual(agents.map(\.group), [.chats, .code, .agentThreads])
        let code = agents[1]
        XCTAssertEqual(code.title, "Code chat")
        XCTAssertEqual(code.model, "glm-4.6")
        XCTAssertEqual(code.phase, "Execution")
        XCTAssertEqual(code.startedAt, t0)
        XCTAssertEqual(code.sessionID, "c")
        XCTAssertEqual(code.stop, .session("c"))
        XCTAssertTrue(agents[2].needsAttention)
    }

    func testQueueTasksAndAutomationsAreUnattendedAndStopTheirOwnWay() {
        let sources = [
            ActiveAgentSource(id: "q", title: "Fix the build", running: true, queueTaskTitle: "Fix the build"),
            ActiveAgentSource(id: "q2", title: "Chat", place: .code, running: true, queueTaskTitle: "Write docs"),
            ActiveAgentSource(id: "z", title: "⏰ Nightly", running: true, isAutomation: true),
        ]
        let agents = ActiveAgents.collect(sources)
        XCTAssertEqual(agents.map(\.group), [.unattended, .unattended, .unattended])
        XCTAssertEqual(agents[0].stop, .queue(sessionID: "q"))
        XCTAssertEqual(agents[0].detail, "Queue task")
        XCTAssertEqual(agents[1].detail, "Queue task: Write docs")
        XCTAssertEqual(agents[2].stop, .session("z"))
        XCTAssertEqual(agents[2].detail, "Automation")
    }

    func testSubagentsAreListedEvenAfterTheirChatsTurnEnds() {
        let source = ActiveAgentSource(id: "c", title: "Audit", running: false,
                                       runs: [run("a1", "audit the tests", server: "Spark 2"),
                                              run("a2", "old", status: .done)])
        let agents = ActiveAgents.collect([source])
        XCTAssertEqual(agents.count, 1)
        XCTAssertEqual(agents[0].group, .subagents)
        XCTAssertEqual(agents[0].id, "c/a1")
        XCTAssertEqual(agents[0].title, "audit the tests")
        XCTAssertEqual(agents[0].model, "Spark 2")
        XCTAssertEqual(agents[0].phase, "grep: TODO")
        XCTAssertEqual(agents[0].sessionID, "c", "a subagent opens the chat that started it")
        XCTAssertNil(agents[0].stop, "a foreground subagent stops with its chat's turn")
        XCTAssertEqual(agents[0].detail, "explore · from “Audit”")
    }

    /// A background subagent is in the roster and the pool both: listed once, with the pool's stop.
    func testBackgroundRunsAreMatchedToTheirPoolJobOnce() {
        let source = ActiveAgentSource(
            id: "c", title: "Chat", running: true,
            runs: [run("a1", "same", background: true), run("a2", "same", background: true)],
            backgroundJobs: [job("bg-1", "same"), job("bg-2", "same"), job("bg-3", "only in the pool"),
                             job("bg-4", "finished", status: .done)])
        let agents = ActiveAgents.collect([source])
        XCTAssertEqual(agents.count, 4, "the chat, two matched runs, and the pool-only job")
        let subagents = agents.filter { $0.group == .subagents }
        XCTAssertEqual(subagents.map(\.stop), [
            .backgroundJob(sessionID: "c", jobID: "bg-1"),
            .backgroundJob(sessionID: "c", jobID: "bg-2"),
            .backgroundJob(sessionID: "c", jobID: "bg-3"),
        ])
        XCTAssertEqual(subagents.last?.title, "only in the pool")
        XCTAssertEqual(Set(agents.map(\.id)).count, agents.count, "ids are unique")
    }

    func testWithinAGroupTheLongestRunningComesFirst() {
        let sources = [
            ActiveAgentSource(id: "new", title: "New", running: true, startedAt: t0.addingTimeInterval(60)),
            ActiveAgentSource(id: "unknown", title: "Unknown", running: true),
            ActiveAgentSource(id: "old", title: "Old", running: true, startedAt: t0),
        ]
        XCTAssertEqual(ActiveAgents.collect(sources).map(\.id), ["old", "new", "unknown"])
    }

    func testGroupedKeepsGroupOrderAndSkipsEmptyGroups() {
        let sources = [
            ActiveAgentSource(id: "s", title: "S", running: false, runs: [run("a1", "x")]),
            ActiveAgentSource(id: "c", title: "C", place: .code, running: true),
            ActiveAgentSource(id: "p", title: "P", running: true),
        ]
        let sections = ActiveAgents.grouped(ActiveAgents.collect(sources))
        XCTAssertEqual(sections.map(\.group), [.chats, .code, .subagents])
        XCTAssertEqual(sections.map { $0.agents.count }, [1, 1, 1])
    }

    func testPhaseSaysTheMostTellingThing() {
        XCTAssertEqual(ActiveAgents.phase(), "Working")
        XCTAssertEqual(ActiveAgents.phase(waitingForPermission: true, stopping: true), "Waiting for your permission")
        XCTAssertEqual(ActiveAgents.phase(stopping: true, retryAttempt: 2), "Stopping…")
        XCTAssertEqual(ActiveAgents.phase(retryAttempt: 2, activity: "Compacting"), "Retrying (attempt 2)")
        XCTAssertEqual(ActiveAgents.phase(activity: "Compacting conversation…", runningTool: "bash"), "Compacting conversation…")
        XCTAssertEqual(ActiveAgents.phase(activity: "  ", runningTool: "bash"), "Running bash")
        XCTAssertEqual(ActiveAgents.phase(goalRound: 3, turnPhase: .execution, runningTool: "edit_file"),
                       "Goal round 3 · Execution · Running edit_file")
        XCTAssertEqual(ActiveAgents.phase(turnPhase: .results, thinking: true), "Thinking")
    }
}
