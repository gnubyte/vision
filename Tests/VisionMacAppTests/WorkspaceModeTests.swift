import XCTest
@testable import VisionMacApp

/// Which mode a chat opens in when it's opened from another one (the Active Agents list, the queue's "Open chat",
/// a chat restored from the archive).
final class WorkspaceModeTests: XCTestCase {
    func testAnAgentThreadOpensInAgentModeFromAnywhereElse() {
        XCTAssertEqual(WorkspaceMode.chat.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertEqual(WorkspaceMode.code.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertEqual(WorkspaceMode.automations.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertEqual(WorkspaceMode.wanda.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertNil(WorkspaceMode.agent.modeShowing(isAgent: true, inCode: false), "already there")
    }

    func testAChatOpenedFromAgentModeGoesToItsOwnMode() {
        XCTAssertEqual(WorkspaceMode.agent.modeShowing(isAgent: false, inCode: false), .chat)
        XCTAssertEqual(WorkspaceMode.agent.modeShowing(isAgent: false, inCode: true), .code)
        XCTAssertEqual(WorkspaceMode.automations.modeShowing(isAgent: false, inCode: true), .code)
        XCTAssertEqual(WorkspaceMode.automations.modeShowing(isAgent: false, inCode: false), .chat)
        XCTAssertEqual(WorkspaceMode.wanda.modeShowing(isAgent: false, inCode: true), .code)
        XCTAssertEqual(WorkspaceMode.wanda.modeShowing(isAgent: false, inCode: false), .chat)
    }

    func testChatAndCodeModeKeepAnyChatTheyCanDraw() {
        // Either one draws any chat: picking one from the sidebar or search never swaps the mode under you.
        XCTAssertNil(WorkspaceMode.chat.modeShowing(isAgent: false, inCode: true))
        XCTAssertNil(WorkspaceMode.code.modeShowing(isAgent: false, inCode: false))
    }

    func testOnlyAScreenThatCantDrawTheChatIsLeftWhenItIsSelectedElsewhere() {
        XCTAssertTrue(WorkspaceMode.agent.cannotShow(isAgent: false))
        XCTAssertTrue(WorkspaceMode.chat.cannotShow(isAgent: true))
        XCTAssertFalse(WorkspaceMode.code.cannotShow(isAgent: true))
        // Automations keeps its own screen: a chat selected meanwhile doesn't pull you out of it.
        XCTAssertFalse(WorkspaceMode.automations.cannotShow(isAgent: false))
        // Wanda also keeps its own screen while a background chat is selected.
        XCTAssertFalse(WorkspaceMode.wanda.cannotShow(isAgent: false))
        XCTAssertFalse(WorkspaceMode.agent.cannotShow(isAgent: true))
    }

    // MARK: What a mode opens on

    func testMovingBetweenChatAndCodeKeepsAChatButNotANewOne() {
        XCTAssertEqual(WorkspaceMode.code.opens(from: .chat, left: .chat("a"), chatsLeftAt: .chat("a")), .whatIsOpen)
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .code, left: nil, chatsLeftAt: nil), .whatIsOpen)
        // A new chat nobody used belongs to its mode: the other mode has its own.
        XCTAssertEqual(WorkspaceMode.code.opens(from: .chat, left: .newChat, chatsLeftAt: .newChat), .newChat(plain: false))
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .code, left: .newChat, chatsLeftAt: .newChat), .newChat(plain: false))
    }

    func testTheChatsComeBackAsTheyWereLeftForAgentMode() {
        XCTAssertEqual(WorkspaceMode.agent.opens(from: .chat, left: .newChat, chatsLeftAt: .newChat), .agentThread)
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .agent, left: .chat("thread"), chatsLeftAt: .chat("a")), .chat("a"))
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .agent, left: .chat("thread"), chatsLeftAt: nil), .chat(nil))
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .agent, left: .newChat, chatsLeftAt: .newChat), .newChat(plain: false))
        XCTAssertEqual(WorkspaceMode.code.opens(from: .agent, left: nil, chatsLeftAt: .newChat), .newChat(plain: false))
    }

    func testAutomationsKeepsNoNewChatBehindIt() {
        XCTAssertEqual(WorkspaceMode.automations.opens(from: .chat, left: .newChat, chatsLeftAt: .newChat), .nothing)
        XCTAssertEqual(WorkspaceMode.automations.opens(from: .code, left: .chat("a"), chatsLeftAt: .chat("a")), .whatIsOpen)
        XCTAssertEqual(WorkspaceMode.automations.opens(from: .agent, left: .chat("thread"), chatsLeftAt: .chat("a")), .chat("a"),
                       "the chats' side waits behind it, not the thread")
        // And back: a new one where a new one was.
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .automations, left: nil, chatsLeftAt: .newChat), .newChat(plain: false))
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .automations, left: .chat("a"), chatsLeftAt: .chat("a")), .whatIsOpen)
    }

    func testWandaKeepsNoNewChatBehindItAndRestoresTheChatSide() {
        XCTAssertEqual(WorkspaceMode.wanda.opens(from: .chat, left: .newChat, chatsLeftAt: .newChat), .nothing)
        XCTAssertEqual(WorkspaceMode.wanda.opens(from: .code, left: .chat("a"), chatsLeftAt: .chat("a")), .whatIsOpen)
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .wanda, left: nil, chatsLeftAt: .newChat), .newChat(plain: false))
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .wanda, left: .chat("a"), chatsLeftAt: .chat("a")), .whatIsOpen)
    }

    /// A new chat without a project, left in Chat mode with a project open: what was typed there is in no other box, so
    /// that is the kind that comes back, whatever was on screen in between (in code mode, a new chat in the project).
    func testAChatWithoutAProjectComesBackAsOne() {
        for between in [WorkspaceMode.code, .agent, .wanda, .automations] {
            XCTAssertEqual(WorkspaceMode.chat.opens(from: between, left: .newChat, chatsLeftAt: .newChat, plainInChat: true),
                           .newChat(plain: true), "back from \(between)")
        }
        XCTAssertEqual(WorkspaceMode.code.opens(from: .chat, left: .newChat, chatsLeftAt: .newChat, plainInChat: true),
                       .newChat(plain: false), "code mode's are about the project")
        // Code mode was left on a chat by then: that one.
        XCTAssertEqual(WorkspaceMode.chat.opens(from: .code, left: .chat("a"), chatsLeftAt: .chat("a"), plainInChat: true),
                       .whatIsOpen)
    }

    /// The latest project is opened first at launch, whatever the chat that comes up is about.
    func testTheLaunchGoesOnWithANewChatWithoutAProject() {
        XCTAssertTrue(WorkspaceMode.chat.goesOnWithNewChat(isAgent: false, inCode: false, hasProject: false))
        XCTAssertFalse(WorkspaceMode.chat.goesOnWithNewChat(isAgent: false, inCode: false, hasProject: true))
        XCTAssertFalse(WorkspaceMode.chat.goesOnWithNewChat(isAgent: false, inCode: true, hasProject: false), "another mode's")
        XCTAssertFalse(WorkspaceMode.code.goesOnWithNewChat(isAgent: false, inCode: false, hasProject: false), "another mode's")
        XCTAssertFalse(WorkspaceMode.chat.goesOnWithNewChat(isAgent: true, inCode: false, hasProject: false))
    }
}
