import XCTest
@testable import VisionMacApp

/// Which mode a chat opens in when it's opened from another one (the Active Agents list, the queue's "Open chat",
/// a chat restored from the archive).
final class WorkspaceModeTests: XCTestCase {
    func testAnAgentThreadOpensInAgentModeFromAnywhereElse() {
        XCTAssertEqual(WorkspaceMode.chat.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertEqual(WorkspaceMode.code.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertEqual(WorkspaceMode.automations.modeShowing(isAgent: true, inCode: false), .agent)
        XCTAssertNil(WorkspaceMode.agent.modeShowing(isAgent: true, inCode: false), "already there")
    }

    func testAChatOpenedFromAgentModeGoesToItsOwnMode() {
        XCTAssertEqual(WorkspaceMode.agent.modeShowing(isAgent: false, inCode: false), .chat)
        XCTAssertEqual(WorkspaceMode.agent.modeShowing(isAgent: false, inCode: true), .code)
        XCTAssertEqual(WorkspaceMode.automations.modeShowing(isAgent: false, inCode: true), .code)
        XCTAssertEqual(WorkspaceMode.automations.modeShowing(isAgent: false, inCode: false), .chat)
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
        XCTAssertFalse(WorkspaceMode.agent.cannotShow(isAgent: true))
    }
}
