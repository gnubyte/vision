import XCTest
import AppKit
import AVKit
import SwiftUI
@testable import VisionMacApp
@testable import VisionHarnessCore

/// A clip in the chat: on its tool's card and on the card of finished work, stored in the log, playing in the popup.
@MainActor
final class ClipCardTests: XCTestCase {
    private var dir: URL!

    override func setUp() async throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-clip-card-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: dir) }

    private func clip(_ name: String = "game.mp4", at path: String? = nil) -> AttachmentReference {
        .init(name: name, kind: .file, bytes: 9, path: path ?? "/tmp/0123456789abcdef-" + name)
    }

    private let picture = AttachmentReference(name: "a.png", kind: .image, bytes: 3, path: "/tmp/a.png")

    // MARK: Storage

    func testACardWithAClipRoundTripsThroughTheLog() {
        let shots = WorkShots(goal: "ship it", pictures: [picture, clip()])
        let rows = AppTransport.logRows(for: [ChatEntry(kind: .shots(shots))], sessionID: "s")
        let read = AppTransport.replayEntries(rows).first?.shots
        XCTAssertEqual(read, shots)
        XCTAssertEqual(read?.pictures.map(\.isClip), [false, true])
    }

    func testAToolsClipIsFoundAgainInItsResult() {
        let output = "Recorded Godot: 3.0 s, 1280×800. The user can play it in the chat. (Kept at /tmp/0123456789abcdef-Godot.mp4.)\nMovement: none."
        let made = ToolActivity.logged(name: "record_video", preview: "Godot", summary: "Recorded", output: output, isOk: true, edits: [])
        XCTAssertEqual(made.clips.map(\.path), ["/tmp/0123456789abcdef-Godot.mp4"])
        XCTAssertEqual(made.clips.map(\.name), ["Godot.mp4"])
        let other = ToolActivity.logged(name: "read_file", preview: "notes", summary: nil, output: output, isOk: true, edits: [])
        XCTAssertTrue(other.clips.isEmpty, "only what the tool itself said")

        let rows = AppTransport.logRows(for: [ChatEntry(kind: .tool(made))], sessionID: "s")
        XCTAssertEqual(AppTransport.replayEntries(rows).first?.tool?.clips, made.clips)
    }

    // MARK: The cards

    func testACallWithAClipKeepsItsCard() {
        var call = ToolActivity(name: "record_video", preview: "Godot", summary: "Recorded", output: "Recorded", isOk: true)
        XCTAssertTrue(TranscriptLayout.foldable(ChatEntry(kind: .tool(call))))
        call.clips = [clip()]
        XCTAssertFalse(TranscriptLayout.foldable(ChatEntry(kind: .tool(call))), "it has something to show")
    }

    func testTheTitleSaysWhatTheCardHolds() {
        func title(_ pictures: Int, _ clips: Int, of subject: String?) -> String {
            WorkShotsCard.title(pictures: pictures, clips: clips, of: WorkShots(goal: "g", subject: subject, pictures: []).what)
        }
        XCTAssertEqual(title(1, 0, of: "localhost:3000"), "Screenshot of localhost:3000")
        XCTAssertEqual(title(3, 0, of: "MyApp"), "Screenshots of MyApp")
        XCTAssertEqual(title(0, 1, of: "Godot"), "Video of Godot")
        XCTAssertEqual(title(2, 1, of: "Godot"), "Screenshots and video of Godot")
        XCTAssertEqual(title(1, 2, of: nil), "Screenshot and videos of the finished work", "a card from an older version")
    }

    func testAPlayingGIFIsToldFromAPicture() {
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8, bitsPerSample: 8, samplesPerPixel: 4,
                                   hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        let png = rep?.representation(using: .png, properties: [:]) ?? Data()
        let still = rep?.representation(using: .gif, properties: [:]) ?? Data()
        XCTAssertFalse(ImageThumbnails.isAnimated(png))
        XCTAssertFalse(ImageThumbnails.isAnimated(still))
        XCTAssertFalse(ImageThumbnails.isAnimated(Data()))
    }

    // MARK: The popup

    private struct Row: View {
        let shots: WorkShots
        var body: some View {
            ScrollView {
                LazyVStack(alignment: .leading) { WorkShotsCard(shots: shots) }
            }
            .enlargesPictures()
        }
    }

    private func player(in view: NSView?) -> AVPlayerView? {
        guard let view else { return nil }
        if let found = view as? AVPlayerView { return found }
        for child in view.subviews {
            if let found = player(in: child) { return found }
        }
        return nil
    }

    func testAClickOnTheClipPlaysItInThePopup() async throws {
        let file = dir.appendingPathComponent("game.mp4")
        try await DrawnClips.make(at: file, width: 1280, height: 800)
        let kept = AttachmentReference(name: "game.mp4", kind: .file, bytes: 1, path: file.path)
        let host = NSHostingView(rootView: Row(shots: WorkShots(goal: "g", pictures: [kept])))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 420),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer {
            if let sheet = window.attachedSheet { window.endSheet(sheet) }
            window.close()
        }
        host.layoutSubtreeIfNeeded()

        // The first frame is read off the main thread; it is 480 × 300 under the card's title, at its left edge.
        let point = NSPoint(x: Theme.gutter + 240, y: 420 - 180)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        for _ in 0..<15 where window.attachedSheet == nil {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                let event = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                                                             timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                             clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0))
                window.sendEvent(event)
            }
            try await Task.sleep(nanoseconds: 700_000_000)
        }
        let sheet = try XCTUnwrap(window.attachedSheet, "the popup")
        for _ in 0..<40 where player(in: sheet.contentView) == nil { try await Task.sleep(nanoseconds: 50_000_000) }
        let playing = try XCTUnwrap(player(in: sheet.contentView)?.player, "a player with the clip in it")
        XCTAssertTrue(playing is AVQueuePlayer, "one that goes round")
        for _ in 0..<60 where playing.rate == 0 { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertGreaterThan(playing.rate, 0, "it plays by itself")
    }

    func testThePopupFitsTheClip() {
        let screen = CGSize(width: 1440, height: 860)
        let wide = ClipSheet.size(for: CGSize(width: 1280, height: 800), on: screen)
        XCTAssertEqual(wide, EnlargedImageSheet.fit(CGSize(width: 1280, height: 800), on: screen).size)
        let phone = ClipSheet.size(for: CGSize(width: 590, height: 1280), on: screen)
        XCTAssertLessThanOrEqual(phone.height, screen.height * 0.85 + 1)
        XCTAssertGreaterThanOrEqual(phone.width, EnlargedImageSheet.usual.width)
    }

    func testSavingReplacesWhatIsThere() throws {
        let file = dir.appendingPathComponent("clip.mp4"), target = dir.appendingPathComponent("saved.mp4")
        try Data([1, 2, 3]).write(to: file)
        XCTAssertTrue(ClipFile.copy(file, over: target))
        try Data([4, 5]).write(to: file)
        XCTAssertTrue(ClipFile.copy(file, over: target), "over the one from before")
        XCTAssertEqual(try Data(contentsOf: target), Data([4, 5]))
        XCTAssertFalse(ClipFile.copy(dir.appendingPathComponent("gone.mp4"), over: target))
        XCTAssertEqual(try Data(contentsOf: target), Data([4, 5]), "a copy that fails leaves it")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted(), ["clip.mp4", "saved.mp4"])
    }
}
