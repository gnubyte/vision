import XCTest
@testable import VisionMacApp

private final class VoiceLineLog: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String] = []
    func append(_ value: String) { lock.withLock { values.append(value) } }
    func snapshot() -> [String] { lock.withLock { values } }
}

final class LocalVoiceProcessLiveTests: XCTestCase {
    private enum Failure: Error { case timeout }

    /// A real child, real pipes, the production JSONL parser, and EOF completion. This caught a startup bug that the
    /// message-only tests missed: the parser used to copy stdoutText before appending the new bytes.
    func testRealProcessDeliversParsedLineAndOutput() async throws {
        let command = LocalVoiceCommand(executable: "/usr/bin/python3",
                                        arguments: ["-u", "-c", "import json; print(json.dumps({'type':'ready'}), flush=True)"],
                                        environment: [:])
        let lines = VoiceLineLog()
        let output = try await withThrowingTaskGroup(of: LocalVoiceOutput.self) { group in
            group.addTask {
                try await LocalVoiceProcess.run(command, onLine: { lines.append($0) }, onErrorLine: { _ in })
            }
            group.addTask {
                try await Task.sleep(nanoseconds: 5_000_000_000)
                throw Failure.timeout
            }
            let value = try await group.next()
            group.cancelAll()
            return try XCTUnwrap(value)
        }
        let line = output.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(try JSONSerialization.jsonObject(with: XCTUnwrap(line.data(using: .utf8))) as? [String: String],
                       ["type": "ready"])
        XCTAssertEqual(lines.snapshot(), [line])
    }
}
