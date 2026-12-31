import XCTest
import VisionHarnessCore
@testable import VisionMacApp

/// Starting agents from outside the window: vision:// links, what Siri's intents and the menu-bar launcher send, and
/// where the agent's chat ends up. None of it needs the app running.
final class AgentLaunchTests: XCTestCase {
    private let recent = ["/Users/me/code/vision", "/Users/me/code/Website", "/tmp/scratch"]

    private func parse(_ string: String) throws -> VisionURLCommand {
        try VisionURLCommand.parse(URL(string: string)!, recentProjects: recent)
    }

    private func parseError(_ string: String) -> LaunchInputError? {
        do {
            _ = try VisionURLCommand.parse(URL(string: string)!, recentProjects: recent)
            return nil
        } catch {
            return error
        }
    }

    // MARK: Links

    func testAgentLinkWithProjectByNameAndMode() throws {
        let command = try parse("vision://agent?prompt=fix%20the%20tests&project=website&mode=Code")
        XCTAssertEqual(command, .startAgent(AgentLaunchRequest(prompt: "fix the tests", projectPath: "/Users/me/code/Website",
                                                               mode: .code, asGoal: false)))
    }

    func testAgentLinkAliasesAndPlusIsKeptLiteral() throws {
        XCTAssertEqual(try parse("vision://new?text=hello"),
                       .startAgent(AgentLaunchRequest(prompt: "hello", projectPath: nil, mode: nil, asGoal: false)))
        XCTAssertEqual(try parse("vision://start?q=a%2Bb"),
                       .startAgent(AgentLaunchRequest(prompt: "a+b", projectPath: nil, mode: nil, asGoal: false)))
        // The command is case-insensitive, and vision:agent (no slashes) works too.
        XCTAssertEqual(try parse("VISION://Agent?prompt=x"),
                       .startAgent(AgentLaunchRequest(prompt: "x", projectPath: nil, mode: nil, asGoal: false)))
        XCTAssertEqual(try parse("vision:agent?prompt=x"),
                       .startAgent(AgentLaunchRequest(prompt: "x", projectPath: nil, mode: nil, asGoal: false)))
    }

    func testGoalLinksAndTheGoalFlag() throws {
        XCTAssertEqual(try parse("vision://goal?text=ship%20it&project=%2FUsers%2Fme%2Fcode%2Fvision%2F"),
                       .startAgent(AgentLaunchRequest(prompt: "ship it", projectPath: "/Users/me/code/vision",
                                                      mode: nil, asGoal: true)))
        XCTAssertEqual(try parse("vision://agent?prompt=ship&goal=1"),
                       .startAgent(AgentLaunchRequest(prompt: "ship", projectPath: nil, mode: nil, asGoal: true)))
        // "/goal …" in the prompt itself means a goal too, without doubling the command.
        XCTAssertEqual(try parse("vision://agent?prompt=%2Fgoal%20ship"),
                       .startAgent(AgentLaunchRequest(prompt: "ship", projectPath: nil, mode: nil, asGoal: true)))
    }

    func testFirstValueOfARepeatedNameWins() throws {
        XCTAssertEqual(try parse("vision://agent?prompt=first&prompt=second"),
                       .startAgent(AgentLaunchRequest(prompt: "first", projectPath: nil, mode: nil, asGoal: false)))
    }

    func testWindowLinks() throws {
        XCTAssertEqual(try parse("vision://agents"), .showAgents)
        XCTAssertEqual(try parse("vision://"), .open)
        XCTAssertEqual(try parse("vision://open"), .open)
    }

    func testRefusedLinks() {
        XCTAssertEqual(parseError("https://agent?prompt=x"), .notVisionLink)
        XCTAssertEqual(parseError("vision://delete?prompt=x"), .unknownCommand("delete"))
        XCTAssertEqual(parseError("vision://agent"), .emptyPrompt)
        XCTAssertEqual(parseError("vision://agent?prompt=%20%0A"), .emptyPrompt)
        XCTAssertEqual(parseError("vision://goal?text=%2Fgoal"), .emptyPrompt)
        XCTAssertEqual(parseError("vision://agent?prompt=%2Fclear"), .slashCommand)
        XCTAssertEqual(parseError("vision://agent?prompt=x&project=%2Fetc"), .unknownProject("/etc"))
        XCTAssertEqual(parseError("vision://agent?prompt=x&project=secret"), .unknownProject("secret"))
        XCTAssertEqual(parseError("vision://agent?prompt=x&mode=root"), .unknownMode("root"))
        let long = String(repeating: "a", count: AgentLaunchRequest.maxPromptLength + 1)
        XCTAssertEqual(parseError("vision://agent?prompt=\(long)"), .promptTooLong)
    }

    func testPromptsAreCleanedOfControlCharacters() throws {
        let request = try AgentLaunchRequest.validated(prompt: "  line one\u{0007}\nline\ttwo\u{001B}  ", recentProjects: [])
        XCTAssertEqual(request.prompt, "line one\nline\ttwo")
    }

    func testProjectsMatchByPathOrFolderNameOnly() {
        XCTAssertEqual(AgentLaunchRequest.matchProject("VISION", in: recent), "/Users/me/code/vision")
        XCTAssertEqual(AgentLaunchRequest.matchProject("/Users/me/code/../code/Website", in: recent), "/Users/me/code/Website")
        XCTAssertNil(AgentLaunchRequest.matchProject("code", in: recent))
        XCTAssertNil(AgentLaunchRequest.matchProject("  ", in: recent))
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        XCTAssertEqual(AgentLaunchRequest.matchProject("~/proj", in: [home + "/proj"]), home + "/proj")
    }

    func testOnlyShortcutsAndSiriStartWithoutAsking() {
        for trusted in ["com.apple.shortcuts", "com.apple.shortcuts.macos", "com.apple.WorkflowKit.BackgroundShortcutRunner",
                        "com.apple.siri.launcher", "com.apple.siriactionsd", "com.apple.Siri"] {
            XCTAssertTrue(VisionURLCommand.senderMayStartWithoutAsking(trusted), trusted)
        }
        // Vision itself asks too: a link it opens is one clicked in a reply, which a steered model can write.
        for other in ["com.apple.Safari", "com.google.Chrome", "com.apple.Terminal", "com.example.siri",
                      AppIdentity.bundleIdentifier] {
            XCTAssertFalse(VisionURLCommand.senderMayStartWithoutAsking(other), other)
        }
        XCTAssertFalse(VisionURLCommand.senderMayStartWithoutAsking(nil))
    }

    func testLooseModeNames() {
        XCTAssertEqual(AgentLaunchMode(loose: " Coding "), .code)
        XCTAssertEqual(AgentLaunchMode(loose: "conversation"), .chat)
        XCTAssertEqual(AgentLaunchMode(loose: "thread"), .agent)
        XCTAssertNil(AgentLaunchMode(loose: "automations"))
    }

    // MARK: Where the chat goes

    private func request(_ prompt: String = "do it", project: String? = nil, mode: AgentLaunchMode? = nil,
                         goal: Bool = false) -> AgentLaunchRequest {
        AgentLaunchRequest(prompt: prompt, projectPath: project, mode: mode, asGoal: goal)
    }

    func testNoModeMeansCodeWhenThereIsAProject() {
        XCTAssertEqual(AgentLaunchPlan.make(request(project: "/p"), currentProject: "/open"),
                       AgentLaunchPlan(cwd: "/p", bucket: .code, isAgentThread: false, text: "do it"))
        XCTAssertEqual(AgentLaunchPlan.make(request(), currentProject: "/open"),
                       AgentLaunchPlan(cwd: "/open", bucket: .code, isAgentThread: false, text: "do it"))
        XCTAssertEqual(AgentLaunchPlan.make(request(), currentProject: nil),
                       AgentLaunchPlan(cwd: nil, bucket: .chat, isAgentThread: false, text: "do it"))
    }

    func testEachMode() {
        XCTAssertEqual(AgentLaunchPlan.make(request(mode: .code), currentProject: nil),
                       AgentLaunchPlan(cwd: nil, bucket: .chat, isAgentThread: false, text: "do it"))
        XCTAssertEqual(AgentLaunchPlan.make(request(mode: .chat), currentProject: "/open"),
                       AgentLaunchPlan(cwd: nil, bucket: .chat, isAgentThread: false, text: "do it"))
        XCTAssertEqual(AgentLaunchPlan.make(request(project: "/p", mode: .chat), currentProject: nil),
                       AgentLaunchPlan(cwd: "/p", bucket: .chat, isAgentThread: false, text: "do it"))
        XCTAssertEqual(AgentLaunchPlan.make(request(project: "/p", mode: .agent, goal: true), currentProject: "/open"),
                       AgentLaunchPlan(cwd: "/p", bucket: .chat, isAgentThread: true, text: "/goal do it"),
                       "an explicitly requested Agent folder remains valid")
    }

    func testAgentModeDoesNotInheritACodeFolderOrRequireTheLegacyAgentFolder() {
        let plan = AgentLaunchPlan.make(request(mode: .agent), currentProject: "/open-code")
        XCTAssertEqual(plan, AgentLaunchPlan(cwd: nil, bucket: .chat, isAgentThread: true, text: "do it"))
        XCTAssertEqual(AgentLaunchPlan.make(request(mode: .agent), currentProject: "/open-code",
                                            agentFolder: "/legacy-shared-agent").cwd,
                       nil, "the URL confirmation's old call shape cannot reintroduce a shared folder")
    }

    // MARK: Returning from Agent mode

    func testChatAndCodeRestoreTheirOwnSelectionsAfterAgent() {
        var memory = WorkspaceSelectionMemory()
        memory.record(.chat("chat-1"), isAgent: false, from: .chat)
        memory.record(.chat("code-1"), isAgent: false, from: .code)
        memory.record(.chat("agent-1"), isAgent: true, from: .agent)

        XCTAssertEqual(memory.ordinaryChats(for: .chat, from: .agent), .chat("chat-1"))
        XCTAssertEqual(memory.ordinaryChats(for: .code, from: .agent), .chat("code-1"))
        XCTAssertEqual(memory.agent, .chat("agent-1"))
        XCTAssertEqual(memory.ordinary, .chat("code-1"), "direct Chat/Code switches still share what is on screen")
    }

    func testChatDoesNotBorrowCodeWhenItHasNoPriorSelection() {
        var memory = WorkspaceSelectionMemory()
        memory.record(.chat("code-1"), isAgent: false, from: .code)
        XCTAssertNil(memory.ordinaryChats(for: .chat, from: .agent))
        XCTAssertEqual(memory.ordinaryChats(for: .code, from: .agent), .chat("code-1"))
        XCTAssertTrue(WorkspaceSelectionMemory.usesOwnChatHistory(.chat, returningFrom: .agent))
        XCTAssertFalse(WorkspaceSelectionMemory.usesOwnChatHistory(.chat, returningFrom: .code))
    }

    func testUnusedChatRestorePointsArePerModeToo() {
        var memory = WorkspaceSelectionMemory()
        memory.record(.newChat, isAgent: false, from: .chat)
        memory.record(.chat("code-1"), isAgent: false, from: .code)
        XCTAssertEqual(memory.ordinaryChats(for: .chat, from: .agent), .newChat)
        XCTAssertEqual(memory.ordinaryChats(for: .code, from: .agent), .chat("code-1"))
    }

    // MARK: The menu-bar launcher

    func testLauncherDefaultsAndRequests() throws {
        XCTAssertEqual(TrayDefaults.mode(for: .automations), .code)
        XCTAssertEqual(TrayDefaults.mode(for: .agent), .agent)
        XCTAssertEqual(TrayDefaults.projects(current: "/b", recent: ["/a", "/b", "/c"]), ["/b", "/a", "/c"])
        XCTAssertEqual(TrayDefaults.projects(current: "/wt", recent: ["/a"]), ["/wt", "/a"])

        // Code mode with "No project" is a chat without one; an Agent thread never takes the project.
        XCTAssertEqual(try TrayDefaults.request(prompt: "x", project: nil, mode: .code, goal: false, projects: ["/a"]),
                       request("x", mode: .chat))
        XCTAssertEqual(try TrayDefaults.request(prompt: "x", project: "/a", mode: .agent, goal: true, projects: ["/a"]),
                       request("x", project: "/a", mode: .agent, goal: true))
        XCTAssertEqual(try TrayDefaults.request(prompt: "x", project: nil, mode: .agent, goal: false, projects: ["/a"]),
                       request("x", mode: .agent))
        XCTAssertEqual(try TrayDefaults.request(prompt: "x", project: "/a", mode: .code, goal: false, projects: ["/a"]),
                       request("x", project: "/a", mode: .code))
    }

    // MARK: Replies

    func testReplies() {
        XCTAssertEqual(LaunchReplies.started(request("fix tests"), projectName: "vision"),
                       "Started ‘fix tests’ on vision in \(AppIdentity.name).")
        XCTAssertEqual(LaunchReplies.started(request("ship", goal: true), projectName: nil),
                       "Started the goal ‘ship’ in \(AppIdentity.name).")
        XCTAssertEqual(AgentLaunchRequest.shorten(String(repeating: "word ", count: 20), limit: 12), "word word w…")
        XCTAssertEqual(AgentLaunchRequest.shorten("first line\nsecond"), "first line")

        XCTAssertEqual(LaunchReplies.active([]), "Nothing is working in \(AppIdentity.name) right now.")
        let agents = [
            ActiveAgent(id: "1", group: .chats, title: "Fix tests", phase: "Execution", sessionID: "1"),
            ActiveAgent(id: "2", group: .code, title: "Docs", sessionID: "2", needsAttention: true),
            ActiveAgent(id: "3", group: .code, title: "Lint", sessionID: "3"),
        ]
        XCTAssertEqual(LaunchReplies.active(agents, limit: 2),
                       "3 agents are working: ‘Fix tests’ (Execution), ‘Docs’ (waiting for you), and 1 more.")
        XCTAssertEqual(LaunchReplies.stopped(0), "Nothing was working in \(AppIdentity.name).")
        XCTAssertEqual(LaunchReplies.stopped(3), "Stopped all 3 agents.")
    }
}
