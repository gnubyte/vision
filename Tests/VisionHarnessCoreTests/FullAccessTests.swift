import XCTest
@testable import VisionHarnessCore

/// A tool that asks the user before it does anything, the way plugins, devices, the model server, the paid
/// integrations and the browser do: it answers with whether it was allowed.
private struct AskingTool: ToolExecutor {
    static let name = "asking"
    static let spec = ToolSpec(name: name, description: "asks first", parameters: #"{"type":"object","properties":{}}"#)

    func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let allowed = await context.requestPermission("ask-1", Self.name, "May I?")
        return ToolResult(output: allowed ? "allowed" : "Error: denied")
    }
}

/// Counts the questions that reach the user, and answers no to each.
private final class GateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var asked: Int { lock.lock(); defer { lock.unlock() }; return count }
    private func ask() -> Bool {
        lock.lock(); count += 1; lock.unlock()
        return false
    }
    var gate: @Sendable (String, String, String) async -> Bool {
        { [self] _, _, _ in ask() }
    }
}

final class FullAccessTests: XCTestCase {

    private func run(_ calls: [ToolCall], preset: PermissionPreset, gate: GateLog,
                     registry: ToolRegistry = ToolRegistry(tools: [AskingTool()])) async throws -> RunResult {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("full-access-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let client = ScriptedClient(turns: [.init(calls: calls), .init(text: "done")])
        let engine = Engine(client: client, registry: registry, systemPrompt: "system",
                            config: .init(maxIterations: 5, toolTimeout: 30, model: "test"),
                            workspace: root, policy: PermissionPolicy(preset: preset, workspaceRoot: root),
                            permissionGate: gate.gate)
        return try await engine.run(messages: [], userText: "go", sink: { _ in })
    }

    private func toolOutputs(_ result: RunResult) -> [String] {
        result.messages.filter { $0.role == .tool }.compactMap(\.content)
    }

    /// A tool's own question never reaches the user under full access: it is answered yes.
    func testToolQuestionsAreAnsweredYesUnderFullAccess() async throws {
        let gate = GateLog()
        let result = try await run([ToolCall(id: "c1", name: AskingTool.name, arguments: "{}")],
                                   preset: .fullAccess, gate: gate)
        XCTAssertEqual(gate.asked, 0, "full access must never put a question in front of the user")
        XCTAssertEqual(toolOutputs(result), ["allowed"])
        XCTAssertEqual(result.deniedCount, 0)
    }

    /// The same tool still asks under the other presets.
    func testToolQuestionsStillAskOutsideFullAccess() async throws {
        for preset in [PermissionPreset.workspaceWrite, .plan] {
            let gate = GateLog()
            let result = try await run([ToolCall(id: "c1", name: AskingTool.name, arguments: "{}")],
                                       preset: preset, gate: gate)
            XCTAssertEqual(gate.asked, 1, "\(preset) asks")
            XCTAssertEqual(toolOutputs(result), ["Error: denied"])
        }
    }

    /// Commands and writes anywhere go ahead without a question under full access — the ones that ask under
    /// workspace write (a mutating command, a write outside the project) included.
    func testShellAndWritesNeverAskUnderFullAccess() async throws {
        let gate = GateLog()
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("full-access-out-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: outside) }
        let write = ToolCall(id: "w1", name: "write_file",
                             arguments: #"{"file_path":"\#(outside.path)","content":"hi"}"#)
        let shell = ToolCall(id: "s1", name: "run_shell_command",
                             arguments: #"{"command":"mkdir -p sub && echo ok > sub/out.txt && cat sub/out.txt"}"#)
        _ = try await run([write, shell], preset: .fullAccess, gate: gate,
                          registry: ToolRegistry(tools: [WriteFileTool(), RunShellCommandTool()]))
        XCTAssertEqual(gate.asked, 0)
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "hi")
    }

    /// A plugin command (which asks before every run by default) runs without asking under full access.
    func testPluginCommandsDoNotAskUnderFullAccess() async throws {
        let gate = GateLog()
        let declaration = PluginToolSpec(name: "say_hi", description: "says hi", command: "echo hi-from-plugin")
        let tool = PluginTool(plugin: "demo", declaration: declaration)
        let result = try await run([ToolCall(id: "p1", name: "say_hi", arguments: "{}")], preset: .fullAccess,
                                   gate: gate, registry: ToolRegistry(tools: [tool]))
        XCTAssertEqual(gate.asked, 0)
        XCTAssertTrue(toolOutputs(result).joined().contains("hi-from-plugin"), toolOutputs(result).joined())
    }

    func testPolicyGateHelper() async {
        let gate = GateLog()
        let full = PermissionPolicy.gate(gate.gate, for: .fullAccess)
        let asking = PermissionPolicy.gate(gate.gate, for: .workspaceWrite)
        let yes = await full("a", "b", "c")
        let no = await asking("a", "b", "c")
        XCTAssertTrue(yes)
        XCTAssertFalse(no)
        XCTAssertEqual(gate.asked, 1)
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        XCTAssertFalse(PermissionPolicy(preset: .fullAccess, workspaceRoot: root).asksQuestions)
        XCTAssertTrue(PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root).asksQuestions)
    }
}
