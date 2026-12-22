import XCTest
import CoreGraphics
import ImageIO
@testable import VisionHarnessCore

/// Encode a flat-colour image, for header/size tests.
func makeTestImage(width: Int, height: Int, jpeg: Bool = false,
                   color: (CGFloat, CGFloat, CGFloat) = (0.2, 0.4, 0.8)) -> Data {
    let space = CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                        space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let image = ctx.makeImage()!
    let data = NSMutableData()
    let type = (jpeg ? "public.jpeg" : "public.png") as CFString
    let dest = CGImageDestinationCreateWithData(data, type, 1, nil)!
    CGImageDestinationAddImage(dest, image, nil)
    CGImageDestinationFinalize(dest)
    return data as Data
}

/// A stub "screenshot" tool that returns an image.
struct FakeShotTool: ToolExecutor {
    static let name = "screenshot"
    static let spec = ToolSpec(name: name, description: "fake", parameters: "{}")
    func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        ToolResult(output: "Screenshot 64x48",
                   images: [MessageAttachment(kind: .image, name: "shot.png", data: makeTestImage(width: 64, height: 48))])
    }
}

/// The same, with the capture at its own size beside the model's smaller copy.
struct FakeBigShotTool: ToolExecutor {
    static let name = "screenshot"
    static let spec = ToolSpec(name: name, description: "fake", parameters: "{}")
    func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        ToolResult(output: "Screenshot 64x48",
                   images: [MessageAttachment(kind: .image, name: "shot.png", data: makeTestImage(width: 64, height: 48))],
                   originals: [MessageAttachment(kind: .image, name: "shot.png", data: makeTestImage(width: 640, height: 480))])
    }
}

final class ImageSizeTests: XCTestCase {
    func testPNGAndJPEGDimensionsFromHeader() {
        XCTAssertEqual(ImageSize.dimensions(of: makeTestImage(width: 320, height: 200))?.width, 320)
        XCTAssertEqual(ImageSize.dimensions(of: makeTestImage(width: 320, height: 200))?.height, 200)
        let jpeg = makeTestImage(width: 411, height: 97, jpeg: true)
        XCTAssertEqual(ImageSize.dimensions(of: jpeg)?.width, 411)
        XCTAssertEqual(ImageSize.dimensions(of: jpeg)?.height, 97)
        XCTAssertNil(ImageSize.dimensions(of: Data([1, 2, 3])))
    }

    func testTokenCostFollowsPixelsNotBytes() {
        let shot = makeTestImage(width: 1400, height: 900)
        // 50 x 33 patches of 28px.
        XCTAssertEqual(ImageSize.tokens(for: shot), 50 * 33)
        XCTAssertEqual(ImageSize.tokens(for: Data([9, 9, 9])), 1_500)
        // The estimator must not count base64 length for an image.
        let msg = LLMMessage.user("look", attachments: [MessageAttachment(kind: .image, name: "a.png", data: shot)])
        XCTAssertLessThan(TokenEstimate.message(msg), 3_000)
    }
}

final class ToolImageEngineTests: XCTestCase {
    private func engine(_ client: ScriptedClient, preset: PermissionPreset = .fullAccess,
                        vision: Bool = true, keep: Int = 3,
                        gate: @escaping @Sendable (String, String, String) async -> Bool = { _, _, _ in true },
                        grants: ComputerGrants = ComputerGrants()) -> Engine {
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        return Engine(client: client, registry: ToolRegistry(tools: [FakeShotTool(), EchoTool()]),
                      systemPrompt: "s",
                      config: .init(maxIterations: 8, toolTimeout: 5, model: "t",
                                    maxToolImageMessages: keep, visionEnabled: vision),
                      workspace: root, policy: PermissionPolicy(preset: preset, workspaceRoot: root),
                      permissionGate: gate, computerGrants: grants)
    }

    func testToolImagesReachTheModelOnAFollowUpUserMessage() async throws {
        let shot = ToolCall(id: "c1", name: "screenshot", arguments: "{}")
        let client = ScriptedClient(turns: [.init(text: "looking", calls: [shot]), .init(text: "I see a blue box")])
        let result = try await engine(client).run(messages: [], userText: "what's on screen?", sink: { _ in })
        // Second request: assistant call, its tool result, THEN the image message.
        let second = client.requests[1].messages
        XCTAssertEqual(second.map(\.role), [.user, .assistant, .tool, .user])
        XCTAssertEqual(second.last?.attachments?.count, 1)
        XCTAssertEqual(second.last?.imageSource, "screenshot")
        XCTAssertEqual(result.finalText, "I see a blue box")
    }

    func testOldToolImagesArePrunedButNewestKept() async throws {
        var turns: [ScriptedClient.Turn] = []
        for i in 0..<5 { turns.append(.init(text: "s\(i)", calls: [ToolCall(id: "c\(i)", name: "screenshot", arguments: "{}")])) }
        turns.append(.init(text: "done"))
        let client = ScriptedClient(turns: turns)
        let result = try await engine(client, keep: 2).run(messages: [], userText: "go", sink: { _ in })
        let images = result.messages.filter { $0.imageSource != nil }
        XCTAssertEqual(images.count, 5)
        XCTAssertEqual(images.filter { $0.attachments?.isEmpty == false }.count, 2, "only the newest 2 keep pixels")
        XCTAssertTrue(images.first?.content?.contains("removed to save context") ?? false)
        // A user's own attachment is never pruned.
        var msgs: [LLMMessage] = [.user("mine", attachments: [MessageAttachment(kind: .image, name: "x.png", data: Data([1]))])]
        Engine.pruneToolImages(&msgs, keep: 0)
        XCTAssertEqual(msgs[0].attachments?.count, 1)
    }

    func testNoVisionModelGetsTextInsteadOfImages() async throws {
        let client = ScriptedClient(turns: [.init(text: "", calls: [ToolCall(id: "c1", name: "screenshot", arguments: "{}")]), .init(text: "ok")])
        let shown = LockedList()
        let result = try await engine(client, vision: false).run(messages: [], userText: "look", sink: { event in
            if case .toolImages(let id, let images) = event { shown.add("\(id): \(images.count)") }
        })
        XCTAssertNil(result.messages.first { $0.imageSource != nil })
        XCTAssertEqual(shown.items, ["c1: 1"], "the user still sees what was captured")
        let tool = result.messages.first { $0.role == .tool }
        XCTAssertTrue(tool?.content?.contains("can't take images") ?? false)
    }

    func testTheUserIsShownTheCaptureAtItsOwnSizeAndTheModelTheSmallerCopy() async throws {
        let client = ScriptedClient(turns: [.init(text: "", calls: [ToolCall(id: "c1", name: "screenshot", arguments: "{}")]), .init(text: "ok")])
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let engine = Engine.autoApproving(client: client, registry: ToolRegistry(tools: [FakeBigShotTool()]), systemPrompt: "system",
                                          config: .init(maxIterations: 4, toolTimeout: 5, model: "m"), workspace: root,
                                          policy: PermissionPolicy(preset: .fullAccess, workspaceRoot: root))
        let shown = LockedList()
        let result = try await engine.run(messages: [], userText: "look", sink: { event in
            if case .toolImages(_, let images) = event {
                for image in images { shown.add("\(ImageSize.dimensions(of: image.data)?.width ?? 0)") }
            }
        })
        XCTAssertEqual(shown.items, ["640"])
        let sent = result.messages.first { $0.imageSource != nil }?.attachments?.first
        XCTAssertEqual(sent.flatMap { ImageSize.dimensions(of: $0.data)?.width }, 64)
    }

    func testAScreenshotIsNamedByItsWindowNotByTheQuestionAboutIt() {
        func preview(_ arguments: String) -> String {
            Engine.preview(of: ToolCall(id: "1", name: "screenshot", arguments: arguments))
        }
        XCTAssertEqual(preview(#"{"window":"MyGame","question":"Is it running?","description":"the title"}"#), "MyGame")
        XCTAssertEqual(preview(#"{"area":"1,2,3,4","question":"What does it say?"}"#), "1,2,3,4")
        XCTAssertEqual(preview("{}"), "screenshot")
    }

    func testFirstScreenshotAsksOnceThenHoldsForTheChat() async throws {
        let asked = LockedList()
        let grants = ComputerGrants()
        let calls = (0..<3).map { ToolCall(id: "c\($0)", name: "screenshot", arguments: "{}") }
        let client = ScriptedClient(turns: [.init(text: "", calls: calls), .init(text: "done")])
        _ = try await engine(client, preset: .workspaceWrite,
                             gate: { _, name, detail in asked.add("\(name): \(detail)"); return true },
                             grants: grants).run(messages: [], userText: "go", sink: { _ in })
        XCTAssertEqual(asked.items.count, 1)
        XCTAssertTrue(asked.items[0].contains("Screen access"))
        XCTAssertTrue(grants.has(.observe))
        XCTAssertFalse(grants.has(.control))
        grants.revoke(.observe)
        XCTAssertFalse(grants.has(.observe), "an approval lent for one run can be taken back")
    }

    func testDeclinedScreenAccessReturnsDenial() async throws {
        let client = ScriptedClient(turns: [.init(text: "", calls: [ToolCall(id: "c1", name: "screenshot", arguments: "{}")]), .init(text: "ok")])
        let result = try await engine(client, preset: .workspaceWrite, gate: { _, _, _ in false })
            .run(messages: [], userText: "go", sink: { _ in })
        XCTAssertEqual(result.deniedCount, 1)
        XCTAssertNil(result.messages.first { $0.imageSource != nil })
    }

    func testPlanModeNeverDrivesTheMachine() async throws {
        struct FakeMouse: ToolExecutor {
            static let name = "mouse"
            static let spec = ToolSpec(name: name, description: "", parameters: "{}")
            func execute(args: JSONString, in context: ToolContext) async -> ToolResult { ToolResult(output: "clicked") }
        }
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let client = ScriptedClient(turns: [.init(text: "", calls: [ToolCall(id: "c1", name: "mouse", arguments: "{}")]), .init(text: "ok")])
        let e = Engine(client: client, registry: ToolRegistry(tools: [FakeMouse()]), systemPrompt: "s",
                       config: .init(model: "t"), workspace: root,
                       policy: PermissionPolicy(preset: .plan, workspaceRoot: root),
                       permissionGate: { _, _, _ in true })
        let result = try await e.run(messages: [], userText: "click", sink: { _ in })
        XCTAssertEqual(result.deniedCount, 1)
        XCTAssertTrue(result.messages.first { $0.role == .tool }?.content?.contains("Plan mode") ?? false)
    }

    func testBackgroundProcessStartIsGatedLikeShell() async throws {
        struct FakeStart: ToolExecutor {
            static let name = "process_start"
            static let spec = ToolSpec(name: name, description: "", parameters: "{}")
            func execute(args: JSONString, in context: ToolContext) async -> ToolResult { ToolResult(output: "started") }
        }
        let asked = LockedList()
        let root = URL(fileURLWithPath: NSTemporaryDirectory())
        let calls = [ToolCall(id: "a", name: "process_start", arguments: #"{"command":"godot --path ."}"#),
                     ToolCall(id: "b", name: "process_start", arguments: #"{"command":"rm -rf build"}"#)]
        let client = ScriptedClient(turns: [.init(text: "", calls: calls), .init(text: "ok")])
        let e = Engine(client: client, registry: ToolRegistry(tools: [FakeStart()]), systemPrompt: "s",
                       config: .init(model: "t"), workspace: root,
                       policy: PermissionPolicy(preset: .workspaceWrite, workspaceRoot: root),
                       permissionGate: { _, _, detail in asked.add(detail); return false })
        _ = try await e.run(messages: [], userText: "go", sink: { _ in })
        XCTAssertEqual(asked.items.count, 1, "the harmless command runs; the rm asks")
        XCTAssertTrue(asked.items[0].contains("rm -rf build"))
    }
}

final class LockedList: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [String] = []
    func add(_ s: String) { lock.lock(); storage.append(s); lock.unlock() }
    var items: [String] { lock.lock(); defer { lock.unlock() }; return storage }
}

final class TerminalGuardTests: XCTestCase {
    typealias Identity = TerminalGuard.Identity
    typealias Target = TerminalGuard.Target

    /// A harness identity that is not this test process, for the pure checks.
    let harness = Identity(pid: 4242, bundleIdentifier: "com.example.harness",
                           executablePath: "/Applications/Harness.app/Contents/MacOS/Harness")

    func testTerminalsAndHarnessBundlesAreBlockedOthersAreNot() {
        XCTAssertTrue(TerminalGuard.isBlocked(executablePath: "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"))
        XCTAssertTrue(TerminalGuard.isBlocked(executablePath: "/Applications/iTerm.app/Contents/MacOS/iTerm2"))
        XCTAssertTrue(TerminalGuard.isBlocked(executablePath: "/Applications/Ghostty.app/Contents/MacOS/ghostty"))
        XCTAssertTrue(TerminalGuard.isBlocked(executablePath: "/Applications/Vision.app/Contents/MacOS/Vision"))
        XCTAssertTrue(TerminalGuard.isBlocked(executablePath: "/Users/me/Downloads/vision.APP/Contents/MacOS/Vision"), "case-insensitive")
        // Legacy: a copy of an old build (named before the Vision rename) is still the harness.
        XCTAssertTrue(TerminalGuard.isBlocked(executablePath: "/Applications/DSH.app/Contents/MacOS/DSH"))
        XCTAssertFalse(TerminalGuard.isBlocked(executablePath: "/Applications/Godot.app/Contents/MacOS/Godot"))
        XCTAssertFalse(TerminalGuard.isBlocked(executablePath: "/Applications/Safari.app/Contents/MacOS/Safari"))
        XCTAssertFalse(TerminalGuard.isBlocked(executablePath: "/Users/me/Terminal.txt/bin/godot"), "only whole path components match")
    }

    func testOwnProcessIsBlockedWhateverItIsCalled() {
        // Same pid: blocked even when the bundle has an innocent name.
        let renamed = Target(pid: harness.pid, executablePath: "/Applications/Notes Helper.app/Contents/MacOS/Helper",
                             bundleIdentifier: "com.example.innocent")
        XCTAssertTrue(TerminalGuard.isBlocked(renamed, ownIdentity: harness))
    }

    func testOwnBundleIdentifierIsBlockedInAnotherProcess() {
        // A second instance, or the app renamed on disk, still carries our bundle id.
        let copy = Target(pid: 777, executablePath: "/Users/me/Desktop/Old Copy.app/Contents/MacOS/Harness",
                          bundleIdentifier: "COM.EXAMPLE.HARNESS")
        XCTAssertTrue(TerminalGuard.isBlocked(copy, ownIdentity: harness))
    }

    func testShippedAndLegacyBundleIdentifiersAreBlocked() {
        let shipped = Target(pid: 778, executablePath: "/Applications/Renamed.app/Contents/MacOS/Vision",
                             bundleIdentifier: "com.503cm.vision.mac")
        XCTAssertTrue(TerminalGuard.isBlocked(shipped, ownIdentity: harness))
        // Legacy: the bundle id of builds before the Vision rename.
        let legacy = Target(pid: 779, executablePath: "/Applications/Renamed Old.app/Contents/MacOS/DSH",
                            bundleIdentifier: "dev.local.dsh.mac")
        XCTAssertTrue(TerminalGuard.isBlocked(legacy, ownIdentity: harness))
    }

    func testSecondCopyOfOwnExecutableIsBlocked() {
        // An unbundled `swift run` binary has no bundle id and no .app name.
        let bare = Identity(pid: 4243, bundleIdentifier: nil, executablePath: "/tmp/build/debug/VisionMacApp")
        let other = Target(pid: 780, executablePath: "/tmp/build/debug/VisionMacApp", bundleIdentifier: nil)
        XCTAssertTrue(TerminalGuard.isBlocked(other, ownIdentity: bare))
        let symlinked = Target(pid: 781, executablePath: "/tmp/build/debug/../debug/VisionMacApp", bundleIdentifier: nil)
        XCTAssertTrue(TerminalGuard.isBlocked(symlinked, ownIdentity: bare), "paths are compared canonically")
    }

    func testOrdinaryAppsAreNotBlocked() {
        let safari = Target(pid: 782, executablePath: "/Applications/Safari.app/Contents/MacOS/Safari",
                            bundleIdentifier: "com.apple.Safari")
        XCTAssertFalse(TerminalGuard.isBlocked(safari, ownIdentity: harness))
        // Two unknown bundle ids are not "the same app".
        let anonymous = Identity(pid: 4244, bundleIdentifier: nil, executablePath: nil)
        let bareTool = Target(pid: 783, executablePath: nil, bundleIdentifier: nil)
        XCTAssertFalse(TerminalGuard.isBlocked(bareTool, ownIdentity: anonymous))
        let emptyID = Identity(pid: 4245, bundleIdentifier: "", executablePath: nil)
        let emptyTarget = Target(pid: 784, executablePath: nil, bundleIdentifier: "")
        XCTAssertFalse(TerminalGuard.isBlocked(emptyTarget, ownIdentity: emptyID))
    }

    func testLiveProcessLookups() {
        XCTAssertNotNil(TerminalGuard.executablePath(pid: getpid()), "resolves this test process")
        XCTAssertEqual(TerminalGuard.Identity.current.pid, getpid())
        XCTAssertTrue(TerminalGuard.isBlocked(pid: getpid()), "the harness never types into its own process")
        XCTAssertEqual(TerminalGuard.bundleIdentifier(executablePath: "/System/Library/CoreServices/Finder.app/Contents/MacOS/Finder")?.lowercased(),
                       "com.apple.finder")
        XCTAssertNil(TerminalGuard.bundleIdentifier(executablePath: "/usr/bin/true"), "a bare binary has no bundle")
        let launchd = TerminalGuard.target(pid: 1)
        XCTAssertFalse(TerminalGuard.isBlocked(launchd), "an unrelated process is not blocked")
    }

    func testKeyboardRefusesWhenTheFrontAppIsUnknownOrBlocked() {
        let unknown = KeyboardTool.guardRefusal(front: nil, requested: nil, isBlocked: { _ in false })
        XCTAssertNotNil(unknown, "typing blind is refused")
        XCTAssertTrue(unknown?.contains("Automation") ?? false)

        let terminal = KeyboardTool.guardRefusal(front: ("Terminal", 501), requested: nil, isBlocked: { $0 == 501 })
        XCTAssertTrue(terminal?.contains("not typing into Terminal") ?? false, terminal ?? "nil")
        let named = KeyboardTool.guardRefusal(front: ("iTerm2", 502), requested: "iTerm", isBlocked: { _ in true })
        XCTAssertTrue(named?.contains("not typing into iTerm") ?? false, named ?? "nil")

        XCTAssertNil(KeyboardTool.guardRefusal(front: ("Godot", 503), requested: "Godot", isBlocked: { _ in false }))
        // The default check is the real guard: this test process is "the harness" here.
        XCTAssertNotNil(KeyboardTool.guardRefusal(front: ("xctest", getpid()), requested: nil))
    }
}
