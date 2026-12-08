import XCTest
@testable import VisionHarnessCore

/// The rules for staying on a task and for using the screen, where a model gets them.
final class WorkingRulesTests: XCTestCase {
    private let root = URL(fileURLWithPath: "/tmp/workspace", isDirectory: true)

    func testASubagentGetsTheWorkingRulesAndTheScreenRulesOnlyWithTheScreenTools() {
        let plain = AgentTool.subagentPrompt(workspace: root, permissionPreset: .workspaceWrite)
        XCTAssertTrue(plain.contains(WorkingRules.persistence))
        XCTAssertFalse(plain.contains(WorkingRules.screen))
        let seeing = AgentTool.subagentPrompt(workspace: root, permissionPreset: .workspaceWrite, screenTools: true)
        XCTAssertTrue(seeing.contains(WorkingRules.screen))
        // An agent type's own instructions still come last.
        let typed = AgentTool.subagentPrompt(workspace: root, permissionPreset: .plan,
                                             definition: AgentDefinition(name: "x", prompt: "Be brief."), screenTools: true)
        XCTAssertTrue(typed.hasSuffix("\n\nBe brief."))
    }

    func testTheScreenRulesNameArgumentsTheToolsReallyTake() {
        // The rules send the model to these; a rename in a tool must be followed here.
        XCTAssertTrue(WorkingRules.screen.contains("coordinates: \"picture\""))
        XCTAssertTrue(MouseTool.spec.parameters.contains("\"enum\":[\"screen\",\"picture\",\"normalized\"]"))
        XCTAssertTrue(WorkingRules.screen.contains("screenshot `question`"))
        XCTAssertTrue(ScreenshotTool.spec.parameters.contains("\"question\""))
        XCTAssertTrue(ViewImageTool.spec.parameters.contains("\"question\""))
        for tool in ["ui_tree", "list_windows", "mouse"] {
            XCTAssertTrue(ToolRegistry.machineTools().contains { $0.name == tool }, tool)
        }
    }

    func testTheToolSpecsAreStillValidJSON() throws {
        for spec in [MouseTool.spec, ScreenshotTool.spec, ViewImageTool.spec] {
            let object = try JSONSerialization.jsonObject(with: Data(spec.parameters.utf8))
            XCTAssertNotNil(object as? [String: Any], spec.name)
        }
    }
}
