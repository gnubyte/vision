import Foundation
import CoreGraphics

// MARK: - record_video
//
// A screenshot of a game says little about how it plays. This records a few seconds of a window, a part of the screen
// or a device, plays keys and clicks into it meanwhile when asked to, and also takes a video the work made itself. The
// user gets the clip in the chat; the model gets frames of it (see `ClipReader`), never the video: no model server here
// takes one, so a clip travels as a file reference beside the pictures and can't end up in a request.

public struct RecordVideoTool: ToolExecutor {
    public static let name = "record_video"

    /// Whether it may record the Mac's own screen (the computer tools are on).
    let screen: Bool
    /// The simulators, emulators and phones, when this chat has them.
    let hub: DeviceHub?
    let grants: DeviceGrants?

    public init(screen: Bool = true, hub: DeviceHub? = nil, grants: DeviceGrants? = nil) {
        self.screen = screen
        self.hub = hub
        self.grants = grants
    }

    // MARK: What the model is told

    public static let spec = describe(screen: true, devices: true)

    /// Only what this chat can record is offered.
    public var spec: ToolSpec { Self.describe(screen: screen, devices: hub != nil) }

    static func describe(screen: Bool, devices: Bool) -> ToolSpec {
        var sources: [String] = []
        var properties: [String] = []
        if screen {
            sources += ["`window` (app or title, as in screenshot)", "`area` (x,y,width,height in points)"]
            properties.append(#""window":{"type":"string","description":"Record the window whose app or title contains this text"}"#)
            properties.append(#""area":{"type":"string","description":"Record this part of the screen: x,y,width,height (points)"}"#)
        }
        if devices {
            sources.append("`device` (a running simulator, emulator or phone)")
            properties.append(#""device":{"type":"string","description":"Record this device's screen: its id or name from device_list, or \"current\" for the one in use"}"#)
        }
        sources.append("`file` (a video the work made)")
        properties.append(#""file":{"type":"string","description":"A video or GIF file to show instead of recording: .mp4, .mov, .m4v, .gif, or .avi and .webm when ffmpeg is installed"}"#)
        if screen || devices {
            properties.append(#""seconds":{"type":"number","description":"How long to record, 1-20 (default 5)"}"#)
            properties.append(#""actions":{"type":"array","description":"Played while it records. Each: at (seconds from the start) and key (held for hold seconds), or x and y to click, with to_x and to_y to drag","items":{"type":"object","properties":{"at":{"type":"number"},"key":{"type":"string","description":"A key or combo as in keyboard: w, space, up, shift, cmd+s"},"hold":{"type":"number","description":"Seconds to hold it"},"x":{"type":"number"},"y":{"type":"number"},"to_x":{"type":"number"},"to_y":{"type":"number"},"coordinates":{"type":"string","enum":["screen","picture","normalized"],"description":"How x and y are measured, as in mouse (a device: always the screenshot's pixels)"}}}}"#)
        }
        properties.append(#""question":{"type":"string","description":"A question about the clip, answered by a separate look that sees only its frames"}"#)

        var text = """
            Make a short video for work where movement matters: a game, an animation, a transition, a drag. The user \
            gets the clip in the chat; you get frames of it, in order, in one picture, and whether anything moved. \
            Give one of: \(sources.joined(separator: ", ")).
            """
        if screen || devices {
            text += """
                 `actions` press keys and click while it records, for example \
                [{"at":0.5,"key":"w","hold":2},{"at":1,"key":"space"},{"at":3,"x":400,"y":300}]; without them it only \
                watches. Start the app or game first.
                """
        }
        text += """
             Godot can also write a video itself (--write-movie out.avi): pass that as `file`. For something that \
            stands still, use a screenshot.
            """
        return ToolSpec(name: name, description: text, parameters: """
            {"type":"object","properties":{\(properties.joined(separator: ","))},"required":[]}
            """)
    }

    // MARK: What a call asks for

    /// What a call records.
    enum Source: Equatable, Sendable {
        case window(String)
        case area(String)
        /// Nil: the device in use.
        case device(String?)
        case file(String)
    }

    static func source(_ args: JSONString) -> Source? {
        let fields = JSONArgs.dictionary(args)
        func text(_ names: String...) -> String? {
            for name in names {
                if let value = (fields[name] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                    return value
                }
            }
            return nil
        }
        if let path = text("file", "file_path", "path") { return .file(path) }
        if let device = text("device") {
            return .device(["current", "booted", "default", "true"].contains(device.lowercased()) ? nil : device)
        }
        if (fields["device"] as? Bool) == true { return .device(nil) }
        if let window = text("window", "app") { return .window(window) }
        if let area = text("area") { return .area(area) }
        return nil
    }

    /// Whether the call plays something into what it records. (A list that can't be read plays nothing: the call fails.)
    static func hasActions(_ args: JSONString) -> Bool {
        guard case .success(let script) = script(args) else { return false }
        return !script.isEmpty
    }

    static func script(_ args: JSONString) -> Result<ClipScript, ClipScript.Problem> {
        ClipScript.parse(JSONArgs.dictionary(args)["actions"])
    }

    /// What the clip is of, for the tool's card and for telling one view from another.
    static func target(_ args: JSONString) -> String? {
        switch source(args) {
        case .window(let name), .area(let name), .file(let name): name
        case .device(let name): name ?? "the device"
        case nil: nil
        }
    }

    static func seconds(_ args: JSONString, script: ClipScript) -> Double {
        let fields = JSONArgs.dictionary(args)
        let asked = ["seconds", "duration", "length"].lazy.compactMap { ClipScript.amount(fields[$0]) }.first ?? 5
        // Long enough to see what the last action did.
        let needed = script.isEmpty ? 0 : script.end + 0.5
        return min(ClipScript.longest, max(1, asked, needed))
    }

    // MARK: Doing it

    /// A clip on disk that the user hasn't been given yet.
    struct Taken: Sendable {
        var file: URL
        /// What it is of ("Godot — Platformer", "iPhone 16", "trailer.mp4").
        var label: String
        /// Made for this call, and removed after it.
        var isTemporary: Bool
        var isWorkFile = false
        /// What the model must know besides the frames.
        var notes: [String] = []
        /// An animated GIF: shown as the picture it is.
        var gif: Data?
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let script: ClipScript
        switch Self.script(args) {
        case .success(let read): script = read
        case .failure(let problem): return .init(output: "Error: \(problem.message)")
        }
        let seconds = Self.seconds(args, script: script)
        let taken: Result<Taken, ClipError>
        switch Self.source(args) {
        case .file(let path):
            taken = await Self.workFile(path, policy: context.policy)
        case .device(let name):
            taken = await recordDevice(name, seconds: seconds, script: script, in: context)
        case .window(let name):
            guard screen else { return Self.noScreen }
            guard let hit = WindowServices.match(name) else {
                return .init(output: "Error: no window matching \"\(name)\". On screen now:\n\(WindowServices.openWindows())\n(Start the app first, with process_start, if it isn't running.)")
            }
            taken = await Self.recordScreen(window: hit, area: nil, seconds: seconds, script: script)
        case .area(let text):
            guard screen else { return Self.noScreen }
            guard let area = CaptureGeometry.area(text) else {
                return .init(output: "Error: area must be x,y,width,height (e.g. \"100,200,800,600\").")
            }
            taken = await Self.recordScreen(window: nil, area: CGRect(x: area.x, y: area.y, width: area.width, height: area.height),
                                            seconds: seconds, script: script)
        case nil:
            let windows = screen ? " Windows on screen now:\n\(WindowServices.openWindows())" : ""
            return .init(output: "Error: say what to record: \(screen ? "window, area, " : "")\(hub != nil ? "device " : "")or file.\(windows)")
        }
        switch taken {
        case .failure(let error): return .init(output: "Error: \(error.message)")
        case .success(let clip): return await Self.deliver(clip, script: script, args: args, in: context)
        }
    }

    private static let noScreen = ToolResult(output: "Error: this chat can't record the Mac's screen (the computer tools are off in Settings). `file` works, and so does `device` when there is one.")

    static func temporaryFile(_ ext: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vision-clip-\(UUID().uuidString.prefix(8)).\(ext)")
    }

    /// Work that blocks (hashing a file, drawing) on a thread of its own, not on one of the few every chat shares.
    private static func offPool<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }

    // MARK: The Mac's screen

    private static func recordScreen(window: WindowInfo?, area: CGRect?, seconds: Double,
                                     script: ClipScript) async -> Result<Taken, ClipError> {
        var label = "a part of the screen"
        var target = ScreenRecorder.Target.area(area ?? .zero)
        if let window {
            label = window.title.isEmpty || window.title == window.owner ? window.owner : "\(window.owner) — \(window.title)"
            target = .window(window.id)
        }
        // Everything that can be wrong with the actions is found before anything is recorded or pressed.
        var cues: [ClipScript.Cue] = []
        var app: pid_t = 0
        if !script.isEmpty {
            switch await prepare(script, window: window, area: area) {
            case .success(let ready):
                cues = ready.cues
                app = ready.app
            case .failure(let error): return .failure(error)
            }
        }
        let file = temporaryFile("mp4")
        let recorder: ScreenRecorder
        switch await ScreenRecorder.start(target, to: file, showsCursor: script.hasMouse) {
        case .success(let started): recorder = started
        case .failure(let error): return .failure(error)
        }
        let began = Date()
        let front = app
        let report = await ClipPlayer.play(cues, from: began, inFront: { ClipPlayer.isFront(front) },
                                           recording: { recorder.endedEarly == nil }, post: ClipPlayer.mac)
        while !Task.isCancelled, recorder.endedEarly == nil {
            let left = seconds + began.timeIntervalSinceNow
            guard left > 0 else { break }
            try? await Task.sleep(nanoseconds: UInt64(min(left, 0.2) * 1_000_000_000))
        }
        if Task.isCancelled {
            await recorder.abandon()
            return .failure(ClipError("cancelled by user."))
        }
        let early = recorder.endedEarly
        if case .failure(let error) = await recorder.finish() { return .failure(error) }
        var taken = Taken(file: file, label: label, isTemporary: true)
        if let stopped = report.stopped { taken.notes.append("Note: \(stopped).") }
        if let early { taken.notes.append("Note: \(early), before the \(CaptureGeometry.number(seconds, places: 1)) s were over.") }
        return .success(taken)
    }

    /// Bring the recorded app to the front and work out where every key and click goes. The rules are `keyboard`'s:
    /// nothing is typed into a terminal, into Vision, or into an app that can't be identified.
    private static func prepare(_ script: ClipScript, window: WindowInfo?,
                                area: CGRect?) async -> Result<(cues: [ClipScript.Cue], app: pid_t), ClipError> {
        // A key that doesn't exist is told before any window moves.
        if case .failure(let problem) = script.cues(place: { _ in .success(.zero) }) { return .failure(ClipError(problem.message)) }
        guard SimulatorWindow.mayPostEvents() else {
            return .failure(ClipError("Vision needs Accessibility permission to press keys and click: System Settings → Privacy & Security → Accessibility → Vision. (Without `actions` it can still record.)"))
        }
        var front: (name: String, pid: pid_t)?
        if let window {
            // (AppleScript only where that doesn't work: macOS asks the user before an app may use it on another.)
            if await SimulatorWindow.bringToFront(pid: window.pid) {
                front = (name: window.owner, pid: window.pid)
            } else {
                let bring = "tell application \"System Events\" to set frontmost of (first process whose unix id is \(window.pid)) to true"
                let result = await runBinary("/usr/bin/osascript", ["-e", bring], timeout: 10)
                guard result.status == 0 else {
                    return .failure(ClipError("couldn't bring \(window.owner) to the front: \(String(decoding: result.err, as: UTF8.self).prefix(200))"))
                }
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
        }
        if front == nil { front = await KeyboardTool.frontmostProcess() }
        if script.hasKeys, let refusal = KeyboardTool.guardRefusal(front: front, requested: nil) {
            return .failure(ClipError(withoutPrefix(refusal)))
        }
        if let window, let front, front.pid != window.pid {
            return .failure(ClipError("\(window.owner) didn't come to the front (\(front.name) is), so nothing was pressed or recorded"))
        }
        let app = window?.pid ?? front?.pid ?? WindowServices.onScreenWindows().first?.pid ?? 0

        // Where the window is now that it is in front.
        var bounds = area ?? .zero
        if let window {
            let now = WindowServices.onScreenWindows(includeChrome: true).first { $0.id == window.id } ?? window
            bounds = CGRect(x: now.bounds.x, y: now.bounds.y, width: now.bounds.w, height: now.bounds.h)
        }
        let capture = MouseTool.currentCapture()
        let placed = script.cues { spot in place(spot, inside: bounds, capture: capture) }
        switch placed {
        case .failure(let problem): return .failure(ClipError(problem.message))
        case .success(let cues): return .success((cues: cues, app: app))
        }
    }

    /// Where on the screen a position is. It has to be in what is recorded: a click beside it lands in another app.
    static func place(_ spot: ClipScript.Spot, inside bounds: CGRect,
                      capture: CaptureGeometry?) -> Result<CGPoint, ClipScript.Problem> {
        switch CaptureGeometry.target(spot.x, spot.y, in: spot.space, capture: capture) {
        case .failure(let error): return .failure(.init(message: withoutPrefix(error.message)))
        case .success(let point):
            let at = CGPoint(x: point.x, y: point.y)
            guard bounds.insetBy(dx: -1, dy: -1).contains(at) else {
                let across = "x \(Int(bounds.minX))–\(Int(bounds.maxX)), y \(Int(bounds.minY))–\(Int(bounds.maxY))"
                return .failure(.init(message: "(\(CaptureGeometry.number(spot.x)),\(CaptureGeometry.number(spot.y))) is outside what is recorded (\(across) in screen points). For a position you see in the last screenshot, add \"coordinates\":\"picture\"."))
            }
            return .success(at)
        }
    }

    private static func withoutPrefix(_ message: String) -> String {
        message.hasPrefix("Error: ") ? String(message.dropFirst(7)) : message
    }

    // MARK: A device

    /// What went wrong while a script was played on a device, handed out of the closure that plays it.
    private final class Remark: @unchecked Sendable {
        private let lock = NSLock()
        private var text: String?
        var value: String? { lock.withLock { text } }
        func set(_ new: String) { lock.withLock { text = new } }
    }

    private func recordDevice(_ name: String?, seconds: Double, script: ClipScript,
                              in context: ToolContext) async -> Result<Taken, ClipError> {
        guard let hub, let grants else {
            return .failure(ClipError("this chat has no simulators, emulators or phones to record"))
        }
        let device: DeviceInfo
        switch await hub.resolve(name) {
        case .success(let found): device = found
        case .failure(let error): return .failure(ClipError(error.message))
        }
        let acts = !script.isEmpty
        var window = false
        if acts { window = await hub.usesSimulatorWindow(device) }
        if let refused = await DeviceTools.allow(device, tool: Self.name, acts: acts, usesWindow: window,
                                                 grants: grants, in: context) {
            return .failure(ClipError(refused.message))
        }
        let file = Self.temporaryFile(DeviceHub.recordingExtension(device))
        let remark = Remark()
        let problem = await hub.record(device, seconds: seconds, to: file) { began in
            if let wrong = await Self.play(script, on: device, hub: hub, from: began) { remark.set(wrong) }
        }
        if let problem {
            try? FileManager.default.removeItem(at: file)
            return .failure(ClipError(problem.message))
        }
        var taken = Taken(file: file, label: device.name, isTemporary: true)
        if let wrong = remark.value { taken.notes.append("Note: \(wrong).") }
        return .success(taken)
    }

    /// Tap, swipe and press on the device at the script's times. What stopped it, or nil.
    private static func play(_ script: ClipScript, on device: DeviceInfo, hub: DeviceHub, from start: Date) async -> String? {
        for (index, item) in script.items.enumerated() {
            let wait = item.at + start.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            if Task.isCancelled { return nil }
            var done: [Result<String, DeviceError>] = []
            switch item.what {
            case .keys(let names):
                for name in names { done.append(await hub.key(device, key: name, longPress: item.hold > 0.5)) }
            case .click(let spot, _, let count):
                let target = await place(spot, on: device, hub: hub)
                for _ in 0..<max(1, count) {
                    done.append(await hub.tap(device, target: target, holdSeconds: item.hold > 0.3 ? item.hold : 0))
                }
            case .drag(let from, let to, _):
                let start = await place(from, on: device, hub: hub)
                let end = await place(to, on: device, hub: hub)
                done.append(await hub.swipe(device, from: start, to: end, seconds: item.hold))
            }
            for case .failure(let error) in done {
                return "action \(index + 1) didn't work (\(error.message)), so the actions after it weren't played"
            }
        }
        return nil
    }

    /// A position on a device is always in its last screenshot, in pixels unless it says "normalized".
    private static func place(_ spot: ClipScript.Spot, on device: DeviceInfo, hub: DeviceHub) async -> DeviceTarget {
        guard spot.space == .normalized, case .success(let shot) = await hub.currentGeometry(device) else {
            return .picture(x: spot.x, y: spot.y)
        }
        return .picture(x: spot.x / 1000 * Double(shot.shotWidth), y: spot.y / 1000 * Double(shot.shotHeight))
    }

    // MARK: A video the work made

    /// The most a file may take in the chat's store.
    static let largestFile = 250 * 1024 * 1024
    /// Kinds of video macOS doesn't play, which ffmpeg turns into one it does.
    static let convertible: Set<String> = ["avi", "webm", "mkv", "ogv", "mpg", "mpeg", "wmv", "flv"]

    static func workFile(_ path: String, policy: PermissionPolicy,
                         ffmpeg: String? = RecordVideoTool.findFFmpeg()) async -> Result<Taken, ClipError> {
        let url = policy.resolve(path).url
        let name = url.lastPathComponent
        let ext = url.pathExtension.lowercased()
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber else {
            return .failure(ClipError("there is no file \(url.path)"))
        }
        guard size.intValue <= largestFile else {
            return .failure(ClipError("\(name) is \(size.intValue / 1_048_576) MB; at most \(largestFile / 1_048_576) MB can be shown. Make a shorter or smaller one."))
        }
        if ext == "gif" {
            guard let data = await offPool({ try? Data(contentsOf: url) }) else { return .failure(ClipError("can't read \(url.path)")) }
            return .success(Taken(file: url, label: name, isTemporary: false, isWorkFile: true, gif: data))
        }
        if ClipReader.playable.contains(ext) {
            return .success(Taken(file: url, label: name, isTemporary: false, isWorkFile: true))
        }
        guard convertible.contains(ext) else {
            return .failure(ClipError("\(name) isn't a video this can show (.mp4, .mov, .m4v, .gif). For a picture use view_image."))
        }
        guard let ffmpeg else {
            return .failure(ClipError("macOS can't play .\(ext), and ffmpeg, which would convert it, isn't installed (brew install ffmpeg). Save it as .mp4 or .mov, or record the window instead."))
        }
        switch await convert(url, with: ffmpeg) {
        case .failure(let error): return .failure(error)
        case .success(let made):
            return .success(Taken(file: made, label: name, isTemporary: true, isWorkFile: true, notes: ["Converted from .\(ext)."]))
        }
    }

    static func findFFmpeg(path: String = ProcessInfo.processInfo.environment["PATH"] ?? "") -> String? {
        (["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin"] + path.split(separator: ":").map(String.init))
            .map { $0 + "/ffmpeg" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    private static func convert(_ file: URL, with ffmpeg: String) async -> Result<URL, ClipError> {
        let made = temporaryFile("mp4")
        var problem = ""
        // The usual encoder first; a build without it has Apple's.
        for encoder in [["libx264", "-preset", "veryfast", "-crf", "23"], ["h264_videotoolbox", "-b:v", "4M"]] {
            var arguments = ["-nostdin", "-y", "-v", "error", "-i", file.path, "-vf", "scale='min(1280,iw)':-2", "-c:v"]
            arguments += encoder
            arguments += ["-pix_fmt", "yuv420p", "-c:a", "aac", "-movflags", "+faststart", made.path]
            let result = await ChildProcess.run(ffmpeg, arguments, timeout: 180)
            if result.ok { return .success(made) }
            try? FileManager.default.removeItem(at: made)
            if result.cancelled { return .failure(ClipError("cancelled by user.")) }
            problem = result.timedOut ? "it took too long" : String(decoding: result.error, as: UTF8.self)
        }
        return .failure(ClipError("ffmpeg couldn't convert \(file.lastPathComponent): \(problem.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))"))
    }

    // MARK: Handing it over

    /// The frames for the model, and the clip for the user.
    static func deliver(_ taken: Taken, script: ClipScript = ClipScript(), args: JSONString,
                        in context: ToolContext) async -> ToolResult {
        defer { if taken.isTemporary { try? FileManager.default.removeItem(at: taken.file) } }
        let info: ClipInfo
        let frames: [ClipFrame]
        if let gif = taken.gif {
            guard let read = await offPool({ ClipReader.gif(gif) }) else {
                return .init(output: "Error: \(taken.label) has only one picture in it. Use view_image to look at it.")
            }
            info = read.info
            frames = read.frames
        } else {
            switch await ClipReader.info(of: taken.file) {
            case .failure(let error): return .init(output: "Error: \(error.message)")
            case .success(let read): info = read
            }
            let times = ClipReader.times(seconds: info.seconds, count: ClipReader.frameCount(seconds: info.seconds))
            frames = await ClipReader.frames(of: taken.file, at: times, maxEdge: Int(ClipSize.longEdge))
        }
        let drawn = await offPool { (sheet: ClipReader.sheet(frames), changes: ClipReader.changes(frames)) }
        guard let sheet = drawn.sheet else {
            return .init(output: "Error: no frame of \(taken.label) could be read. If it is a video file, save it as H.264.")
        }

        // (Stopped meanwhile: nobody gets the clip, and when the chat was deleted its folder must not come back.)
        if Task.isCancelled { return .init(output: ToolWatchdog.cancelledMessage) }

        // The user's copy, kept before the result names it.
        var clips: [RecordedClip] = []
        var kept = ""
        if taken.gif == nil, let store = context.attachments {
            let name = clipName(taken.label, ext: taken.file.pathExtension.lowercased())
            let (file, moving) = (taken.file, taken.isTemporary)
            if let reference = await offPool({ store.keep(fileAt: file, name: name, moving: moving) }) {
                clips = [RecordedClip(file: reference, seconds: info.seconds, isWorkFile: taken.isWorkFile)]
                kept = " The user can play it in the chat."
                if let path = reference.path { kept += " (Kept at \(path).)" }
            } else {
                kept = " It couldn't be kept (is the disk full?), so the user can't play it."
            }
        } else if taken.gif == nil {
            kept = " The clip itself isn't kept: only the chat's own agent can show one to the user."
        }

        let what = taken.isWorkFile ? "Loaded \(taken.label)" : "Recorded \(taken.label)"
        var lines = ["\(what): \(info.length), \(info.width)×\(info.height).\(kept)"]
        if !script.isEmpty, !taken.isWorkFile { lines.append("Played: \(script.line).") }
        lines += taken.notes
        let movement = ClipReader.movement(drawn.changes)
        if !movement.isEmpty { lines.append(movement) }
        lines.append("Below: \(frames.count) frames of it in one picture, in order, left to right and top to bottom, each under its number and time. Say what moves and whether it looks right before the next step.")

        let base = (clipName(taken.label, ext: "jpg") as NSString).deletingPathExtension
        let picture = MessageAttachment(kind: .image, name: "frames-\(base).jpg", data: sheet)
        var output = lines.joined(separator: "\n")
        output += await look(args, picture: picture, frames: frames.count, in: context)
        var result = ToolResult(output: output, images: [picture])
        result.clips = clips
        if let gif = taken.gif { result.originals = [MessageAttachment(kind: .image, name: taken.label, data: gif)] }
        return result
    }

    /// The clip a stored result names, so the tool's card still plays it when the chat is opened again.
    public static func keptClip(in output: String?) -> AttachmentReference? {
        guard let output, let start = output.range(of: "(Kept at "),
              let end = output.range(of: ".)", range: start.upperBound..<output.endIndex) else { return nil }
        let path = String(output[start.upperBound..<end.lowerBound])
        // (The store's names begin with 16 digits and a dash.)
        let name = String((path as NSString).lastPathComponent.dropFirst(17))
        let clip = AttachmentReference(name: name, kind: .file, bytes: 0, path: path)
        return clip.isClip ? clip : nil
    }

    /// With a `question`: a separate look at the frames (as `screenshot` has at its picture), told what they are.
    private static func look(_ args: JSONString, picture: MessageAttachment, frames: Int, in context: ToolContext) async -> String {
        guard let question = JSONArgs.string(args, "question")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !question.isEmpty else { return "" }
        guard context.visionEnabled else { return "\n\n(No separate look: the selected model can't take pictures.)" }
        let asked = "\(question) (The picture is \(frames) frames of one short video in order, left to right and top to bottom, each under its number and time.)"
        let answer = await PictureQuestion.ask(asked, picture: picture, size: ImageSize.dimensions(of: picture.data),
                                               client: context.client, model: context.model, maxTokens: context.maxOutputTokens)
        return "\n\n" + PictureQuestion.report(question: question, answer: answer)
    }

    /// The clip's name as the user meets it (when they save it): what it is of.
    static func clipName(_ label: String, ext: String) -> String {
        let isFile = ClipReader.isClip(label) || convertible.contains((label as NSString).pathExtension.lowercased())
        let plain = isFile ? (label as NSString).deletingPathExtension : label
        let awkward: Set<Character> = ["/", ":", "\\", "\n"]
        let cleaned = plain.prefix(60).map { (character: Character) -> Character in awkward.contains(character) ? "-" : character }
        let safe = String(cleaned).trimmingCharacters(in: .whitespaces)
        return (safe.isEmpty ? "Clip" : safe) + "." + ext
    }
}
