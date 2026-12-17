import XCTest
import Darwin
@testable import VisionHarnessCore

// MARK: - The watchdog answers even when the tool doesn't

/// Blocks a GCD thread until `release()`, ignoring cancellation: the shape of a tool stuck in a blocking read or a
/// helper that never answers.
private final class Gate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var started = false

    var hasStarted: Bool { lock.withLock { started } }

    func block() async {
        lock.withLock { started = true }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global().async {
                self.semaphore.wait()
                continuation.resume()
            }
        }
    }

    func release() { semaphore.signal() }
}

final class ToolWatchdogTests: XCTestCase {
    private func waitUntil(_ timeout: TimeInterval = 5, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 10_000_000)
        }
        return condition()
    }

    func testPassesTheToolsResultThrough() async {
        let result = await ToolWatchdog.run(timeout: 5) { ToolResult(output: "done") }
        XCTAssertEqual(result.output, "done")
    }

    func testAnUnboundedLimitDoesNotTrap() async {
        let result = await ToolWatchdog.run(timeout: .infinity) {
            try? await Task.sleep(nanoseconds: 50_000_000)
            return ToolResult(output: "done")
        }
        XCTAssertEqual(result.output, "done")
    }

    func testTimesOutEvenWhenTheToolIgnoresCancellation() async {
        let gate = Gate()
        defer { gate.release() }
        let before = ToolWatchdog.abandonedCount
        let started = Date()
        let result = await ToolWatchdog.run(timeout: 0.3) {
            await gate.block()
            return ToolResult(output: "finished late")
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 3, "the deadline answers without waiting for the tool")
        XCTAssertTrue(result.output.hasPrefix("Error: tool timed out after 0s."), result.output)
        XCTAssertTrue(result.output.contains("may still be running"), result.output)
        XCTAssertEqual(ToolWatchdog.abandonedCount, before + 1, "the stuck tool is counted")
        gate.release()
        let settled = await waitUntil { ToolWatchdog.abandonedCount == before }
        XCTAssertTrue(settled, "and uncounted once it finally finishes")
    }

    func testCancellationAnswersAtOnceEvenWhenTheToolIgnoresIt() async throws {
        let gate = Gate()
        defer { gate.release() }
        let before = ToolWatchdog.abandonedCount
        let call = Task { await ToolWatchdog.run(timeout: 300) {
            await gate.block()
            return ToolResult(output: "finished late")
        } }
        let blocked = await waitUntil { gate.hasStarted }
        XCTAssertTrue(blocked)
        let started = Date()
        call.cancel()
        let result = await call.value
        XCTAssertLessThan(Date().timeIntervalSince(started), 2, "Stop doesn't wait for the tool")
        XCTAssertEqual(result.output, "Error: cancelled by user.")
        // Leave the count as it was for the tests after this one.
        gate.release()
        let settled = await waitUntil { ToolWatchdog.abandonedCount == before }
        XCTAssertTrue(settled)
    }

    func testAnAlreadyCancelledCallDoesNotStartTheTool() async {
        let ran = Gate()
        let call = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ToolWatchdog.run(timeout: 5) {
                await ran.block()
                return ToolResult(output: "ran")
            }
        }
        let result = await call.value
        XCTAssertEqual(result.output, "Error: cancelled by user.")
        XCTAssertFalse(ran.hasStarted)
    }

    func testTheEngineReturnsWhenAToolNeverDoes() async throws {
        let gate = Gate()
        defer { gate.release() }
        let before = ToolWatchdog.abandonedCount
        let config = EngineConfig(maxIterations: 3, toolTimeout: 1, model: "m")
        let client = ScriptedClient(turns: [.init(calls: [ToolCall(id: "c", name: "stuck", arguments: "{}")]),
                                            .init(text: "done")])
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine(client: client, registry: ToolRegistry(tools: [StuckTool(gate: gate)]), systemPrompt: "s",
                            config: config, workspace: root,
                            policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root),
                            permissionGate: { _, _, _ in true })
        let started = Date()
        let result = try await engine.run(messages: [], userText: "go", sink: { _ in })
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        let outputs = result.messages.filter { $0.role == .tool }.compactMap(\.content)
        XCTAssertEqual(outputs.count, 1)
        XCTAssertTrue(outputs.first?.hasPrefix("Error: tool timed out after 1s.") ?? false, "\(outputs)")
        gate.release()
        let settled = await waitUntil { ToolWatchdog.abandonedCount == before }
        XCTAssertTrue(settled)
    }
}

private struct StuckTool: ToolExecutor {
    static let name = "stuck"
    static let spec = ToolSpec(name: name, description: "never returns on its own",
                               parameters: #"{"type":"object","properties":{}}"#)
    let gate: Gate

    func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        await gate.block()
        return ToolResult(output: "finished late")
    }
}
