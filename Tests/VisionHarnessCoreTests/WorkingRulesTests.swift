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

    func testASubagentIsToldHowToKeepAPlanOnlyWithTheToolForIt() {
        let without = AgentTool.subagentPrompt(workspace: root, permissionPreset: .workspaceWrite)
        XCTAssertFalse(without.contains(TodoWriteTool.name))
        let with = AgentTool.subagentPrompt(workspace: root, permissionPreset: .workspaceWrite, planTool: true)
        XCTAssertTrue(with.contains(WorkingRules.subagentPlan))
        XCTAssertFalse(with.contains(WorkingRules.plan), "its plan is on no screen: no line to the user for each step")
    }

    func testThePlanRulesShowCallsTheToolReallyTakes() throws {
        let plan = ["Read", "Change", "Test", "Write"].enumerated().map { TodoItem(id: "\($0 + 1)", content: $1) }
        let rules: [(String, [String])] = [
            (WorkingRules.plan, [#"{"current":2}"#, #"{"done":[2],"current":3}"#, #"{"drop":[4]}"#]),
            (WorkingRules.subagentPlan, [#"{"done":[2],"current":3}"#]),
        ]
        for (rule, calls) in rules {
            for call in calls {
                XCTAssertTrue(rule.contains(call), call)
                let fields = try JSONSerialization.jsonObject(with: Data(call.utf8)) as? [String: Any]
                XCTAssertNotNil(WorkPlan.apply(try XCTUnwrap(fields), to: plan).items, call)
            }
        }
        XCTAssertTrue(TodoWriteTool.spec.description.contains(#"{"done":[2],"current":3}"#))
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

    func testTheShowingRulesNameOnlyWhatTheChatHas() {
        let all = WorkingRules.showing(.init(screen: true, browser: true, device: true))
        let tools = [ScreenshotTool.name, ViewImageTool.name, RecordVideoTool.name, "browser_screenshot", "device_screenshot"]
        for tool in tools { XCTAssertTrue(all.contains("`\(tool)`"), tool) }
        XCTAssertTrue(all.contains("Leave out its `actions`"), "no question for a video nobody asked for")
        let playing = WorkingRules.showing(.init(screen: true, browser: true, device: true), acts: true)
        XCTAssertFalse(playing.contains("`actions`"))
        let web = WorkingRules.showing(.init(screen: false, browser: true, device: false))
        XCTAssertTrue(web.contains("`browser_screenshot`"))
        for tool in tools where tool != "browser_screenshot" { XCTAssertFalse(web.contains("`\(tool)`"), tool) }
        XCTAssertFalse(web.contains("\n\n"), "one block of the prompt")
    }

    func testTheToolSpecsAreStillValidJSON() throws {
        for spec in [MouseTool.spec, ScreenshotTool.spec, ViewImageTool.spec, TodoWriteTool.spec] {
            let object = try JSONSerialization.jsonObject(with: Data(spec.parameters.utf8))
            XCTAssertNotNil(object as? [String: Any], spec.name)
        }
    }
}
