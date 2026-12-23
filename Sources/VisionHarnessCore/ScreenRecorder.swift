import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
import ApplicationServices
@preconcurrency import ScreenCaptureKit

// MARK: - Recording a window or a part of the screen
//
// ScreenCaptureKit records one window by itself, also when another covers it, so a clip of a game shows the game and
// nothing else on the user's desktop. It needs the same Screen Recording permission as a screenshot. It sends a frame
// when something changed, up to thirty a second.

final class ScreenRecorder: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    enum Target: Sendable, Equatable {
        case window(UInt32)
        /// In screen points, from the top left of the main display.
        case area(CGRect)
    }

    static let permission = "System Settings → Privacy & Security → Screen Recording — enable Vision, then relaunch it."

    private let writer: ClipWriter
    private let queue = DispatchQueue(label: "vision.screen-recorder", qos: .userInitiated)
    private let lock = NSLock()
    private var stream: SCStream?
    private var ended: String?

    private init(writer: ClipWriter) {
        self.writer = writer
        super.init()
    }

    /// Start recording into `file` and wait for the first picture.
    static func start(_ target: Target, to file: URL, showsCursor: Bool) async -> Result<ScreenRecorder, ClipError> {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            return .failure(ClipError("couldn't look at the screen (\(error.localizedDescription)).\nIf Vision isn't allowed to: \(permission)"))
        }
        let filter: SCContentFilter
        let configuration = SCStreamConfiguration()
        var points: CGSize
        switch target {
        case .window(let id):
            guard let window = content.windows.first(where: { $0.windowID == id }) else {
                return .failure(ClipError("that window isn't on the screen any more"))
            }
            filter = SCContentFilter(desktopIndependentWindow: window)
            points = filter.contentRect.size
            if points.width < 1 || points.height < 1 { points = window.frame.size }
            configuration.ignoreShadowsSingleWindow = true
        case .area(let area):
            guard let display = content.displays.first(where: { $0.frame.contains(CGPoint(x: area.midX, y: area.midY)) }) else {
                return .failure(ClipError("that area isn't on any screen"))
            }
            let shown = area.intersection(display.frame)
            filter = SCContentFilter(display: display, excludingWindows: [])
            points = shown.size
            configuration.sourceRect = shown.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        }
        let scale = Double(filter.pointPixelScale)
        let size = ClipSize.fitted(width: Double(points.width) * scale, height: Double(points.height) * scale)
        configuration.width = size.width
        configuration.height = size.height
        configuration.scalesToFit = true
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: ClipWriter.framesPerSecond)
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.colorSpaceName = CGColorSpace.sRGB
        configuration.showsCursor = showsCursor
        configuration.capturesAudio = false
        configuration.queueDepth = 6

        let recorder: ScreenRecorder
        do {
            recorder = ScreenRecorder(writer: try ClipWriter(to: file, width: size.width, height: size.height))
        } catch {
            return .failure((error as? ClipError) ?? ClipError(error.localizedDescription))
        }
        let stream = SCStream(filter: filter, configuration: configuration, delegate: recorder)
        do {
            try stream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.queue)
            recorder.hold(stream)
            try await stream.startCapture()
        } catch {
            _ = recorder.takeStream()
            recorder.writer.cancel()
            return .failure(ClipError("couldn't start recording (\(error.localizedDescription)).\nIf Vision isn't allowed to: \(permission)"))
        }
        // The first picture comes at once, whatever the window is doing. None at all means it shows nothing.
        for _ in 0..<100 {
            if recorder.writer.frames > 0 { return .success(recorder) }
            if Task.isCancelled || recorder.endedEarly != nil { break }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        let why = recorder.endedEarly
        await recorder.abandon()
        return .failure(ClipError(Task.isCancelled ? "cancelled by user."
                                  : why ?? "nothing came from that window (is it minimised, or on another desktop?)"))
    }

    /// Why the recording ended by itself (the window closed, the user stopped it from the menu bar). Nil while it runs.
    var endedEarly: String? { lock.withLock { ended } }

    private func hold(_ stream: SCStream?) { lock.withLock { self.stream = stream } }

    private func takeStream() -> SCStream? {
        lock.withLock {
            let held = stream
            stream = nil
            return held
        }
    }

    /// Stop recording and close the file.
    func finish() async -> Result<Void, ClipError> {
        let end = CMClockGetTime(CMClockGetHostTimeClock())
        let early = endedEarly != nil
        if let stream = takeStream() { try? await stream.stopCapture() }
        do {
            // (A recording that ended by itself ends with its last picture.)
            try await writer.finish(at: early ? nil : end)
            return .success(())
        } catch {
            return .failure((error as? ClipError) ?? ClipError(error.localizedDescription))
        }
    }

    /// Stop recording and keep nothing.
    func abandon() async {
        if let stream = takeStream() { try? await stream.stopCapture() }
        writer.cancel()
    }

    // MARK: ScreenCaptureKit's callbacks (on `queue`)

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, CMSampleBufferIsValid(sampleBuffer), Self.isWhole(sampleBuffer),
              let frame = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        writer.add(frame, at: CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
    }

    /// Whether this is a new picture. (Between changes the stream sends empty notes that nothing happened.)
    private static func isWhole(_ sample: CMSampleBuffer) -> Bool {
        guard let list = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let status = list.first?[.status] as? Int else { return false }
        return status == SCFrameStatus.complete.rawValue
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        lock.withLock {
            ended = "the recording ended by itself (\(error.localizedDescription))"
            self.stream = nil
        }
    }
}

// MARK: - Playing a script

/// Presses the keys and moves the mouse of a `ClipScript` while the recording runs.
enum ClipPlayer {
    struct Report: Sendable, Equatable {
        /// Why it stopped before the script was over.
        var stopped: String?
    }

    /// Plays `cues`, each at its time after `start`. `inFront` is asked before every key and click, and all through a drag:
    /// the user may have switched to another app meanwhile, and what was meant for a game must not be typed into their mail,
    /// nor their pointer pulled away. Whatever is held down when it ends, however it ends, is let go.
    static func play(_ cues: [ClipScript.Cue], from start: Date, inFront: @Sendable () -> Bool,
                     recording: @Sendable () -> Bool, post: @Sendable (ClipScript.Event, _ flags: CGEventFlags) -> Void) async -> Report {
        var held: [ClipScript.Press] = []
        var button: (point: CGPoint, button: ClipScript.Button)?
        var report = Report()
        var looked = Date.distantPast
        for cue in cues {
            let wait = start.timeIntervalSinceNow + cue.at
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            if Task.isCancelled { break }
            if !recording() { break }
            switch cue.event {
            case .keyUp, .mouseUp: break
            // (A drag moves sixty times a second: ten looks are enough.)
            case .mouseDrag where looked.timeIntervalSinceNow > -0.1: break
            case .keyDown, .mouseDown, .mouseMove, .mouseDrag:
                looked = Date()
                guard inFront() else {
                    report.stopped = "another app came to the front \(CaptureGeometry.number(max(0, -start.timeIntervalSinceNow), places: 1)) s in, so the rest of the actions weren't played"
                    break
                }
            }
            if report.stopped != nil { break }
            switch cue.event {
            case .keyDown(let press): held.append(press)
            case .keyUp(let press):
                if let index = held.lastIndex(of: press) { held.remove(at: index) }
            case .mouseDown(let point, let which, _): button = (point, which)
            case .mouseDrag(let point, let which): button = (point, which)
            case .mouseUp: button = nil
            case .mouseMove: break
            }
            post(cue.event, flags(of: held, with: cue.event))
        }
        for press in held.reversed() { post(.keyUp(press), []) }
        if let button { post(.mouseUp(button.point, button.button, click: 1), []) }
        return report
    }

    /// The modifiers in effect for an event: those of its own key, and those held down on their own (Shift, to run).
    static func flags(of held: [ClipScript.Press], with event: ClipScript.Event) -> CGEventFlags {
        var flags = CGEventFlags()
        for press in held where press.isModifier { flags.formUnion(Self.flags(press.combo)) }
        switch event {
        case .keyDown(let press): flags.formUnion(Self.flags(press.combo))
        case .keyUp(let press) where !press.isModifier: flags.formUnion(Self.flags(press.combo))
        default: break
        }
        return flags
    }

    private static func flags(_ combo: KeyboardTool.ResolvedCombo) -> CGEventFlags {
        var flags = CGEventFlags()
        if combo.cmd { flags.insert(.maskCommand) }
        if combo.ctrl { flags.insert(.maskControl) }
        if combo.alt { flags.insert(.maskAlternate) }
        if combo.shift { flags.insert(.maskShift) }
        return flags
    }

    /// Posts an event to the Mac, as `mouse` and `keyboard` do.
    static let mac: @Sendable (ClipScript.Event, CGEventFlags) -> Void = { event, flags in
        guard let source = CGEventSource(stateID: .hidSystemState) else { return }
        func key(_ press: ClipScript.Press, down: Bool) {
            guard let made = CGEvent(keyboardEventSource: source, virtualKey: press.combo.code, keyDown: down) else { return }
            if press.isModifier { made.type = .flagsChanged }
            made.flags = flags
            made.post(tap: .cghidEventTap)
        }
        func mouse(_ type: CGEventType, _ point: CGPoint, _ button: CGMouseButton, click: Int = 0) {
            guard let made = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button) else { return }
            if click > 0 { made.setIntegerValueField(.mouseEventClickState, value: Int64(click)) }
            made.flags = flags
            made.post(tap: .cghidEventTap)
        }
        switch event {
        case .keyDown(let press): key(press, down: true)
        case .keyUp(let press): key(press, down: false)
        case .mouseMove(let point): mouse(.mouseMoved, point, .left)
        case .mouseDown(let point, let button, let click):
            switch button {
            case .left: mouse(.leftMouseDown, point, .left, click: click)
            case .right: mouse(.rightMouseDown, point, .right, click: click)
            case .middle: mouse(.otherMouseDown, point, .center, click: click)
            }
        case .mouseDrag(let point, let button):
            switch button {
            case .left: mouse(.leftMouseDragged, point, .left)
            case .right: mouse(.rightMouseDragged, point, .right)
            case .middle: mouse(.otherMouseDragged, point, .center)
            }
        case .mouseUp(let point, let button, let click):
            switch button {
            case .left: mouse(.leftMouseUp, point, .left, click: click)
            case .right: mouse(.rightMouseUp, point, .right, click: click)
            case .middle: mouse(.otherMouseUp, point, .center, click: click)
            }
        }
    }

    /// Whether the app with this process id is the one in front: the topmost ordinary window is its. (The window server
    /// answers at once, however busy the app is. A window that floats above the ordinary ones, or none, needs the
    /// slower question.)
    static func isFront(_ pid: pid_t) -> Bool {
        if WindowServices.onScreenWindows().first?.pid == pid { return true }
        let app = AXUIElementCreateApplication(pid)
        _ = AXUIElementSetMessagingTimeout(app, 0.5)
        return SimulatorWindow.isFrontmost(app)
    }
}
