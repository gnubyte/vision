import Foundation
import CoreGraphics
import ImageIO
#if canImport(AppKit)
import AppKit
#endif

// MARK: - Machine tools (see and steer what's on screen)
//
// The debugging loop a human uses for a GUI app — run it, look at the window,
// read the error, screenshot the wrong-looking pixel — needs the same tools
// here. Screenshots and window enumeration go through CoreGraphics
// (`CGWindowListCopyWindowInfo`, `screencapture -l<id>`), clicking and typing
// through synthesized `CGEvent`s, so there is no dependency on cliclick or a
// JavaScript bridge. Accessibility permission (granted to Vision once, in System
// Settings) gates event posting; Screen Recording gates capture — both show
// the standard macOS prompts, and failures here say which one to fix.
//
// Images come back through ToolResult.images, so the engine ships them to the
// model on an attached user message (and prunes old ones so a long debug
// session doesn't burn the window on stale frames). When the selected model
// has no vision, the engine already swaps in a "use the text tools" note.
//
// Every tool here maps to ComputerAccess.observe/.control (see Permissions),
// so the first use in a chat asks once per chat and plan mode can't drive.

// MARK: - Window services (CoreGraphics, no AppleScript needed)

/// One on-screen window, from the window server. Layer 0 is ordinary app
/// windows; menubar/HUD/overlay chrome sits above it.
public struct WindowInfo: Sendable {
    public let id: UInt32
    public let owner: String
    public let title: String
    public let bounds: (x: Int, y: Int, w: Int, h: Int)
    public let layer: Int
    /// The process it belongs to (0 when the window server doesn't say).
    public let pid: pid_t
}

public enum WindowServices {
    /// All on-screen windows, topmost first. Cheap (~ms) and needs no special
    /// permission — window *names* only require Screen Recording on some macOS
    /// versions, which is why titles may show as "?" until that is granted.
    public static func onScreenWindows(includeChrome: Bool = false) -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var out: [WindowInfo] = []
        for entry in list {
            guard let number = entry[kCGWindowNumber as String] as? UInt32 else { continue }
            let owner = entry[kCGWindowOwnerName as String] as? String ?? "?"
            let title = entry[kCGWindowName as String] as? String ?? ""
            let layer = entry[kCGWindowLayer as String] as? Int ?? 0
            if !includeChrome && layer != 0 { continue }
            var bounds = (x: 0, y: 0, w: 0, h: 0)
            if let dict = entry[kCGWindowBounds as String] as? [String: CGFloat] {
                bounds = (Int(dict["X"] ?? 0), Int(dict["Y"] ?? 0), Int(dict["Width"] ?? 0), Int(dict["Height"] ?? 0))
            }
            let pid = (entry[kCGWindowOwnerPID as String] as? Int).map { pid_t(truncatingIfNeeded: $0) } ?? 0
            out.append(WindowInfo(id: number, owner: owner, title: title, bounds: bounds, layer: layer, pid: pid))
        }
        return out
    }

    /// First window whose owner or title contains `needle` (case-insensitive),
    /// preferring ordinary windows over chrome.
    public static func match(_ needle: String) -> WindowInfo? {
        let lowered = needle.lowercased()
        let windows = onScreenWindows(includeChrome: true)
        return windows.first {
            $0.owner.lowercased().contains(lowered) || $0.title.lowercased().contains(lowered)
        }
    }

    /// The open windows, for a tool that was asked for one that isn't there (or for none).
    static func openWindows() -> String {
        onScreenWindows().prefix(12)
            .map { "\($0.owner) — \($0.title.isEmpty ? "(untitled)" : $0.title)" }
            .joined(separator: "\n")
    }
}

// MARK: - Image helpers

/// Cap what travels to the model: a 6K-px Retina window screenshot is ~1.5 MB
/// and thousands of vision tokens; 1600 px long-edge PNGs read fine and stay
/// near 200-400 KB. ImageIO downscales in-process: no helper program to spawn
/// (a spawn can fail once a long session runs short of processes or files) and
/// nothing to wait on.
enum ImagePipeline {
    /// Downscale a capture the tools wrote to a temporary file, then delete it.
    /// Always re-encoded, so two captures of the same pixels compare equal
    /// (screen_watch counts identical frames) whatever metadata the capture had.
    static func prepare(pngAt file: URL, longEdge: Int) -> Data? {
        defer { try? FileManager.default.removeItem(at: file) }
        return prepare(imageAt: file, longEdge: longEdge, reencode: true)
    }

    /// The image at `url`, downscaled so its long edge is at most `longEdge`
    /// pixels. The file is only read. An image already small enough, in a
    /// format the models take, comes back as it is; a bigger one is re-encoded
    /// (JPEG stays JPEG, anything else becomes PNG). When ImageIO can't read it,
    /// the file's own bytes come back, as before.
    static func prepare(imageAt url: URL, longEdge: Int, reencode: Bool = false) -> Data? {
        capture(imageAt: url, longEdge: longEdge, reencode: reencode)?.model
    }

    /// The biggest original kept beside the model's copy.
    static let largestOriginal = 40 * 1024 * 1024

    /// The same, with the file's own bytes when the model's copy is smaller than the picture: what the user is
    /// shown. Nil when they are the same size, in a format whose size can't be read from its header, or huge.
    static func capture(imageAt url: URL, longEdge: Int, reencode: Bool = false) -> (model: Data, original: Data?)? {
        // Read, not mapped: the bytes can outlive the file (they ride in the chat), and a mapped file
        // that is later truncated takes the app down when they're touched.
        guard let full = try? Data(contentsOf: url) else { return nil }
        let model = downscale(full, longEdge: longEdge, reencode: reencode) ?? full
        guard model.count > 32 else { return nil }
        guard full.count <= largestOriginal, let was = ImageSize.dimensions(of: full),
              let now = ImageSize.dimensions(of: model), max(was.width, was.height) > max(now.width, now.height) else {
            return (model, nil)
        }
        return (model, full)
    }

    /// Nil when the data isn't an image ImageIO can read, or can't be encoded.
    static func downscale(_ data: Data, longEdge: Int, reencode: Bool = false) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              let type = CGImageSourceGetType(source) as String? else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        let isJPEG = type == "public.jpeg"
        let modelReadable: Set<String> = ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp"]
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        if !reencode, width > 0, height > 0, max(width, height) <= longEdge, modelReadable.contains(type), orientation == 1 {
            return data
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, longEdge),
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let output = NSMutableData()
        let outType = (isJPEG ? "public.jpeg" : "public.png") as CFString
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, outType, 1, nil) else { return nil }
        let encode: [CFString: Any] = isJPEG ? [kCGImageDestinationLossyCompressionQuality: 0.85] : [:]
        CGImageDestinationAddImage(destination, image, encode as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    /// `name` with the extension that matches what `data` actually is, so the
    /// attachment's MIME type (read from the name) agrees with its bytes: a
    /// HEIC or TIFF that was re-encoded as PNG must not be sent as image/heic.
    static func attachmentName(_ name: String, for data: Data) -> String {
        let ext = (name as NSString).pathExtension.lowercased()
        let base = (name as NSString).deletingPathExtension
        let bytes = [UInt8](data.prefix(4))
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
            return ext == "png" ? name : base + ".png"
        }
        if bytes.starts(with: [0xFF, 0xD8]) {
            return ext == "jpg" || ext == "jpeg" ? name : base + ".jpg"
        }
        return name
    }
}

private func tempPNG(_ tag: String) -> URL {
    FileManager.default.temporaryDirectory
        .appendingPathComponent("vision-\(tag)-\(UUID().uuidString.prefix(8)).png")
}

/// Run a short helper binary (screencapture/osascript) capturing stdout. Never
/// wedges: output over the pipe buffer is read as it comes, the deadline
/// stops the helper, and cancelling the tool call stops it at once (see
/// ChildProcess). A helper that couldn't start, ran out of time or was
/// cancelled reports a non-zero status with the reason in `err`.
func runBinary(_ path: String, _ args: [String], timeout: TimeInterval) async
    -> (out: Data, err: Data, status: Int32) {
    let result = await ChildProcess.run(path, args, timeout: timeout)
    let name = URL(fileURLWithPath: path).lastPathComponent
    if let launchError = result.launchError {
        return (Data(), Data(launchError.utf8), -1)
    }
    if result.cancelled {
        return (result.output, Data("\(name) was stopped: the tool call was cancelled".utf8), -1)
    }
    if result.timedOut {
        // osascript waiting on an unanswered Automation prompt looks exactly like this.
        let why = "\(name) didn't finish within \(Int(timeout))s and was stopped (macOS may be waiting on a permission prompt)"
        return (result.output, Data(why.utf8) + result.error, -1)
    }
    return (result.output, result.error, result.status)
}

// MARK: - screenshot

public struct ScreenshotTool: ToolExecutor {
    public static let name = "screenshot"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Capture the screen (or one window, or one area) as a PNG and show it to \
            the model. `window` matches an app or window-title substring (e.g. "Godot") \
            — the usual way to watch a running game; `area` is x,y,w,h in points (a \
            small area is the way to read small text). Big captures are downscaled; the \
            result says how the picture maps to the screen, and `mouse` takes positions \
            in the picture (coordinates: "picture"). `question` gets a separate look: \
            the same model, shown only this picture and the question, answers from what \
            is visible — use it to check a result or read something specific. Pair with \
            process_start to debug GUI apps: start it, screenshot it, read its output, \
            fix, repeat.
            """,
        parameters: """
        {"type":"object","properties":{"window":{"type":"string","description":"Capture the window whose app or title contains this text"},"area":{"type":"string","description":"Region as x,y,width,height (points)"},"description":{"type":"string","description":"What you are looking for in the shot"},"question":{"type":"string","description":"A specific question about the picture (e.g. 'Did the dialog close? Is the Save button enabled, and where is it?'), answered by a separate look that sees only the picture"}},"required":[]}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        var captureArgs = ["-x", "-o", "-t", "png"]
        var what = "main display"
        // The part of the screen the picture will show, in points, so a position in the picture can be clicked.
        let display = CGDisplayBounds(CGMainDisplayID())
        var region = (x: Double(display.origin.x), y: Double(display.origin.y),
                      width: Double(display.width), height: Double(display.height))
        var windowID: UInt32?
        if let window = Self.string(args, "window"), !window.isEmpty {
            guard let hit = WindowServices.match(window) else {
                return .init(output: "Error: no window matching \"\(window)\". On screen now:\n"
                    + WindowServices.openWindows()
                    + "\n(list_windows shows everything; process_list shows what you started).")
            }
            what = "\(hit.owner) — \(hit.title.isEmpty ? "(window \(hit.id))" : hit.title)"
            captureArgs += ["-l", "\(hit.id)"]
            region = (Double(hit.bounds.x), Double(hit.bounds.y), Double(hit.bounds.w), Double(hit.bounds.h))
            windowID = hit.id
        } else if let area = Self.string(args, "area"), !area.isEmpty {
            let clean = area.replacingOccurrences(of: " ", with: "")
            guard clean.split(separator: ",").count == 4, let parsed = CaptureGeometry.area(clean) else {
                return .init(output: "Error: area must be x,y,width,height (e.g. \"100,200,800,600\").")
            }
            what = "region \(clean)"
            captureArgs += ["-R", clean]
            region = parsed
        }
        let file = tempPNG("shot")
        captureArgs.append(file.path)
        let result = await runBinary("/usr/sbin/screencapture", captureArgs, timeout: 20)
        let captured = result.status == 0 ? ImagePipeline.capture(imageAt: file, longEdge: 1600, reencode: true) : nil
        try? FileManager.default.removeItem(at: file)
        guard let captured else {
            let why = String(decoding: result.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = result.status == 0 ? "capture produced no image" : "screencapture exit \(result.status): \(why.prefix(200))"
            return .init(output: "Error: \(reason).\nIf nothing was captured: System Settings → Privacy & Security → Screen Recording — enable Vision, then relaunch it.")
        }
        let data = captured.model
        let note = Self.string(args, "description")
        var output = "Captured \(what) (\(data.count / 1024) KB)\(note.map { " — looking for: \($0)" } ?? ""). It is shown below; describe what you see before deciding the next step."
        let size = ImageSize.dimensions(of: data)
        if let size {
            let geometry = CaptureGeometry(label: what, x: region.x, y: region.y, width: region.width,
                                           height: region.height, pixelWidth: size.width, pixelHeight: size.height,
                                           windowID: windowID)
            CaptureMemory.shared.record(geometry)
            output += "\n" + geometry.mapping
        }
        let picture = MessageAttachment(kind: .image, name: "screenshot-\(what.prefix(30).replacingOccurrences(of: " ", with: "-")).png", data: data)
        output += await Self.separateLook(args, picture: picture, size: size, in: context)
        return .init(output: output, images: [picture],
                     originals: captured.original.map { [MessageAttachment(kind: .image, name: picture.name, data: $0)] } ?? [])
    }

    /// With a `question`: the answer of a separate look at the picture (see `PictureQuestion`), as a paragraph to
    /// add to the result. Empty without one.
    static func separateLook(_ args: JSONString, picture: MessageAttachment, size: (width: Int, height: Int)?,
                             in context: ToolContext) async -> String {
        guard let question = Self.string(args, "question")?.trimmingCharacters(in: .whitespacesAndNewlines),
              !question.isEmpty else { return "" }
        guard context.visionEnabled else { return "\n\n(No separate look: the selected model can't take pictures.)" }
        let answer = await PictureQuestion.ask(question, picture: picture, size: size, client: context.client,
                                               model: context.model, maxTokens: context.maxOutputTokens)
        return "\n\n" + PictureQuestion.report(question: question, answer: answer)
    }
}

// MARK: - list_windows

public struct ListWindowsTool: ToolExecutor {
    public static let name = "list_windows"
    public static let spec = ToolSpec(
        name: name,
        description: "List on-screen windows: id, app — title, size. Target of screenshot/window= and the cheap way to see what is open (no screenshot tokens spent).",
        parameters: """
        {"type":"object","properties":{"app":{"type":"string","description":"Only windows of this app (substring)"}}}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let needle = Self.string(args, "app")
        var windows = WindowServices.onScreenWindows()
        if let needle, !needle.isEmpty {
            let lowered = needle.lowercased()
            windows = windows.filter { $0.owner.lowercased().contains(lowered) || $0.title.lowercased().contains(lowered) }
        }
        guard !windows.isEmpty else {
            return .init(output: needle.map { "No window matching \"\($0)\" is on screen." } ?? "No visible windows.")
        }
        let lines = windows.prefix(40).map { w in
            "• \(w.id)  \(w.owner) — \(w.title.isEmpty ? "(untitled)" : w.title)  [\(w.bounds.w)×\(w.bounds.h) at \(w.bounds.x),\(w.bounds.y)]"
        }
        return .init(output: "Windows (topmost first):\n" + lines.joined(separator: "\n")
            + (windows.count > 40 ? "\n… \(windows.count - 40) more" : ""))
    }
}

// MARK: - screen_watch

public struct ScreenWatchTool: ToolExecutor {
    public static let name = "screen_watch"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Watch a window: capture it every `interval` seconds for up to `duration`, \
            and return only the frames that actually changed — a freeze check for a \
            hung game ("every frame identical" = wedged), or watching an animation \
            settle. Cheaper than repeated screenshots when most frames are identical.
            """,
        parameters: """
        {"type":"object","properties":{"window":{"type":"string","description":"Window/app title substring"},"interval":{"type":"number","description":"Seconds between captures (default 1.5, min 0.5)"},"duration":{"type":"number","description":"Total seconds to watch (default 8, max 30)"}},"required":["window"]}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let needle = Self.string(args, "window"), !needle.isEmpty,
              let hit = WindowServices.match(needle) else {
            return .init(output: "Error: no window matching \"\(Self.string(args, "window") ?? "?")\" right now.")
        }
        let interval = min(10, max(0.5, Self.double(args, "interval", default: 1.5)))
        let duration = min(30, max(interval, Self.double(args, "duration", default: 8)))
        let shots = max(2, Int(duration / interval))

        var previous: Data?
        var changed: [MessageAttachment] = []
        var identical = 0
        for index in 0..<shots {
            // Stopped: the sleep below returns at once, so without this the
            // loop would race through its remaining frames.
            if Task.isCancelled { return .init(output: "Error: cancelled by user.") }
            let file = tempPNG("watch")
            let result = await runBinary("/usr/sbin/screencapture",
                                        ["-x", "-o", "-t", "png", "-l", "\(hit.id)", file.path],
                                        timeout: 10)
            let data = result.status == 0 ? ImagePipeline.prepare(pngAt: file, longEdge: 1280) : nil
            guard let data else {
                try? FileManager.default.removeItem(at: file)
                return .init(output: "Error: capture failed at frame \(index) for \"\(hit.owner)\" (closed? grant Screen Recording to Vision).")
            }
            if let previous, data == previous {
                identical += 1
            } else {
                changed.append(MessageAttachment(kind: .image, name: "frame-\(index).png", data: data))
            }
            previous = data
            if index < shots - 1 {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
            }
        }
        if changed.count <= 1 {
            return .init(output: "Watched \"\(hit.owner) — \(hit.title)\" for \(Int(duration))s: \(shots) frames, essentially no pixel change — the window is not redrawing (hung, or idle by design). Its process is up if process_list/inspect_process says so; that points at the game loop, not the window.")
        }
        // First frame (context) + the most recent changes, capped so tokens stay sane.
        var picked: [MessageAttachment] = []
        if let first = changed.first { picked.append(first) }
        picked.append(contentsOf: changed.suffix(4))
        var output = "Watched \"\(hit.owner) — \(hit.title)\" for \(Int(duration))s: \(changed.count) of \(shots) frames changed (\(identical) identical). Showing \(picked.count) (first + latest)."
        // Every frame is the same window at the same size: the last one is what a click maps through.
        if let last = picked.last, let size = ImageSize.dimensions(of: last.data) {
            let geometry = CaptureGeometry(label: "\(hit.owner) — \(hit.title) (last frame)",
                                           x: Double(hit.bounds.x), y: Double(hit.bounds.y),
                                           width: Double(hit.bounds.w), height: Double(hit.bounds.h),
                                           pixelWidth: size.width, pixelHeight: size.height, windowID: hit.id)
            CaptureMemory.shared.record(geometry)
            output += "\n" + geometry.mapping
        }
        return .init(output: output).withImages(picked)
    }
}

extension ToolResult {
    fileprivate func withImages(_ images: [MessageAttachment]) -> ToolResult {
        var copy = self
        copy.images = images
        return copy
    }
}

// MARK: - ui_tree

public struct UITreeTool: ToolExecutor {
    public static let name = "ui_tree"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Dump an app's accessibility tree (buttons, text, menus, values, positions) \
            by app/process name — the cheap text alternative to screenshots for NATIVE \
            apps (dialogs, editors, tool windows). Godot's own window draws its whole \
            UI with its renderer, so its tree is near-empty: use screenshot for the \
            game/editor viewport, and this for native panels (open-file dialogs, etc.).
            """,
        parameters: """
        {"type":"object","properties":{"app":{"type":"string","description":"Application/process name (e.g. 'Godot', 'Finder')"},"max_depth":{"type":"integer","description":"How deep to walk (default 3, max 6)"}},"required":["app"]}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let app = Self.string(args, "app"), !app.isEmpty else {
            return .init(output: "Error: app is required.")
        }
        let depth = min(6, max(1, Self.int(args, "max_depth", default: 3)))
        let escaped = app.replacingOccurrences(of: "\\", with: "\\\\")
                         .replacingOccurrences(of: "\"", with: "\\\"")
        // One osascript call walks the front window. Two AppleScript rules
        // learned the hard way: System Events terminology only parses inside a
        // `tell` block (so even the handlers wrap their access in one), and
        // there is no \" string escape (quotes are built with character id 34).
        let script = """
        on walk(elems, level, maxLevel)
            set out to ""
            set pad to ""
            repeat level times
                set pad to pad & "  "
            end repeat
            repeat with e in elems
                set out to out & my describe(e, pad) & linefeed
                if level < maxLevel then
                    set kids to my childrenOf(e)
                    if kids is not {} then set out to out & my walk(kids, level + 1, maxLevel)
                end if
            end repeat
            return out
        end walk

        on childrenOf(e)
            tell application "System Events"
                try
                    return UI elements of e
                on error
                    return {}
                end try
            end tell
        end childrenOf

        on describe(e, pad)
            tell application "System Events"
                set Q to character id 34
                set s to pad
                try
                    set s to s & (role of e as text)
                end try
                try
                    set d to description of e
                    if d is not missing value then
                        set d to d as text
                        if d is not "" then set s to s & " " & Q & d & Q
                    end if
                end try
                try
                    set v to value of e
                    if v is not missing value then
                        set v to v as text
                        if (count of v) > 80 then set v to (text 1 thru 80 of v) & "…"
                        if v is not "" then set s to s & " = " & v
                    end if
                end try
                try
                    set pp to position of e
                    set ss to size of e
                    set s to s & " [" & (item 1 of pp) & "," & (item 2 of pp) & " " & (item 1 of ss) & "x" & (item 2 of ss) & "]"
                end try
                return s
            end tell
        end describe

        tell application "System Events"
            if not (exists process "\(escaped)") then return "ERROR_NO_PROCESS"
            tell process "\(escaped)"
                if (count of windows) is 0 then return "ERROR_NO_WINDOWS"
                set elems to UI elements of front window
            end tell
            return my walk(elems, 0, \(depth))
        end tell
        """
        let result = await runBinary("/usr/bin/osascript", ["-e", script], timeout: 25)
        let out = String(decoding: result.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let errText = String(decoding: result.err, as: UTF8.self)
        if result.status != 0 || out.hasPrefix("ERROR_") {
            switch out {
            case "ERROR_NO_PROCESS":
                return .init(output: "Error: no running process named '\(app)'. Check the name (list_windows / process_list / inspect_process).")
            case "ERROR_NO_WINDOWS":
                return .init(output: "Error: '\(app)' is running but has no windows to inspect.")
            default:
                return .init(output: "Error: could not read the accessibility tree of '\(app)': \(errText.prefix(200)). Grant Accessibility permission: System Settings → Privacy & Security → Accessibility → Vision.")
            }
        }
        guard !out.isEmpty else {
            return .init(output: "'\(app)' exposes no UI elements — it almost certainly draws its own pixels (a game engine window). Use screenshot instead.")
        }
        let capped = out.count > 12_000 ? String(out.prefix(12_000)) + "\n… [truncated at 12k chars]" : out
        return .init(output: "Accessibility tree of '\(app)' (front window, depth \(depth)). Positions are [x,y width×height] in screen points — to click an element, give mouse the middle of its box with coordinates \"screen\":\n\(capped)")
    }
}

// MARK: - inspect_process

public struct InspectProcessTool: ToolExecutor {
    public static let name = "inspect_process"
    public static let spec = ToolSpec(
        name: name,
        description: """
            System-level process inspection via ps/lsof: pid, CPU, memory, elapsed, \
            command — filter by name substring or inspect one pid (adds open files/ \
            sockets). Was Godot really started? Is it pegging CPU (render loop) or at \
            0% (wedged)? For processes YOU started with process_start, prefer \
            process_read — this one sees everything, including what the user launched.
            """,
        parameters: """
        {"type":"object","properties":{"match":{"type":"string","description":"Substring to match against the command (e.g. 'Godot')"},"pid":{"type":"integer","description":"Inspect one pid instead (adds lsof summary)"}},"required":[]}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let pid = Self.int(args, "pid", default: 0)
        if pid > 0 {
            let out = await PTY.runCommand(
                "ps -p \(pid) -o pid,%cpu,%mem,etime,state,comm; echo '--- files ---'; lsof -p \(pid) 2>/dev/null | awk '$4 ~ /^[0-9]+[ru]?$/ || $5 == \"IPv4\" || $5 == \"IPv6\" {print $4, $5, $8, $9}' | head -25",
                cwd: context.policy.workspaceRoot, timeout: 15)
            let text = String(decoding: out.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return .init(output: text.isEmpty ? "No process with pid \(pid)." : text)
        }
        guard let match = Self.string(args, "match"), !match.isEmpty else {
            return .init(output: "Error: give a match string or a pid.")
        }
        let safe = match.replacingOccurrences(of: "'", with: "'\\''")
        let out = await PTY.runCommand(
            "ps axo pid,%cpu,%mem,etime,state,command | grep -i '\(safe)' | grep -v grep | head -20",
            cwd: context.policy.workspaceRoot, timeout: 15)
        let text = String(decoding: out.output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return .init(output: text.isEmpty ? "No process command-line matching \"\(match)\"." : text)
    }
}

// MARK: - mouse / keyboard / focus_app (control, via CGEvent)

public struct MouseTool: ToolExecutor {
    public static let name = "mouse"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Click or drag: button=left/right/middle, clicks=1 or 2 (double), or drag \
            with to_x/to_y (press at x,y, move, release). Where x,y are measured: \
            coordinates="picture" — pixels in the last screenshot (what you see in it); \
            "normalized" — 0–1000 across and down the last screenshot; "screen" (default) \
            — screen points, as ui_tree and list_windows report them. Picture positions \
            are converted to the screen for you. Needs Accessibility permission for \
            Vision. Screenshot after clicking to verify.
            """,
        parameters: """
        {"type":"object","properties":{"x":{"type":"number","description":"Horizontal position, measured as `coordinates` says"},"y":{"type":"number","description":"Vertical position, measured as `coordinates` says"},"coordinates":{"type":"string","enum":["screen","picture","normalized"],"description":"picture: pixels in the last screenshot; normalized: 0–1000 of the last screenshot; screen (default): screen points"},"button":{"type":"string","enum":["left","right","middle"],"description":"Default left"},"clicks":{"type":"integer","description":"1 default, 2 for double-click"},"to_x":{"type":"number","description":"Drag release x (same coordinates)"},"to_y":{"type":"number","description":"Drag release y (same coordinates)"}},"required":["x","y"]}
        """
    )

    public init() {}

    /// The last capture to map picture positions through — over the region its window covers now, when it was a
    /// window that has moved or resized since.
    static func currentCapture() -> CaptureGeometry? {
        guard let capture = CaptureMemory.shared.latest else { return nil }
        guard let id = capture.windowID,
              let now = WindowServices.onScreenWindows(includeChrome: true).first(where: { $0.id == id }),
              now.bounds.w > 0, now.bounds.h > 0 else { return capture }
        return capture.over(x: Double(now.bounds.x), y: Double(now.bounds.y),
                            width: Double(now.bounds.w), height: Double(now.bounds.h))
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        let rawX = Self.double(args, "x", default: -1), rawY = Self.double(args, "y", default: -1)
        guard rawX >= 0, rawY >= 0 else {
            return .init(output: "Error: x and y are required: a position in the last screenshot with coordinates \"picture\", or screen points from ui_tree/list_windows.")
        }
        guard let space = CaptureGeometry.Space(named: Self.string(args, "coordinates")) else {
            return .init(output: "Error: coordinates must be \"picture\" (pixels in the last screenshot), \"normalized\" (0–1000 of it) or \"screen\" (points).")
        }
        let capture = space == .screen ? nil : Self.currentCapture()
        let x: Double, y: Double
        switch CaptureGeometry.target(rawX, rawY, in: space, capture: capture) {
        case .success(let point): x = point.x; y = point.y
        case .failure(let error): return .init(output: error.message)
        }
        // How the position was read, said back so a miss can be traced: "picture (812,430) → screen (731,387)".
        func described(_ px: Double, _ py: Double, _ sx: Double, _ sy: Double) -> String {
            space == .screen ? "(\(Int(sx)),\(Int(sy)))"
                : "\(space.rawValue) (\(CaptureGeometry.number(px)),\(CaptureGeometry.number(py))) → screen (\(Int(sx)),\(Int(sy)))"
        }
        let seenIn = capture.map { " in the last screenshot (\($0.label))" } ?? ""
        let button = (Self.string(args, "button") ?? "left").lowercased()
        let clicks = max(1, min(2, Self.int(args, "clicks", default: 1)))
        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return .init(output: "Error: cannot create an event source (is the session headless?).")
        }
        let point = CGPoint(x: x, y: y)
        let cgButton: CGMouseButton = button == "right" ? .right : button == "middle" ? .center : .left
        let (down, up): (CGEventType, CGEventType) = button == "right"
            ? (.rightMouseDown, .rightMouseUp)
            : button == "middle" ? (.otherMouseDown, .otherMouseUp) : (.leftMouseDown, .leftMouseUp)

        func post(_ type: CGEventType, _ at: CGPoint) {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: at, mouseButton: cgButton)?
                .post(tap: .cghidEventTap)
        }

        let rawToX = Self.double(args, "to_x", default: -1), rawToY = Self.double(args, "to_y", default: -1)
        if rawToX >= 0, rawToY >= 0 {
            let toX: Double, toY: Double
            switch CaptureGeometry.target(rawToX, rawToY, in: space, capture: capture) {
            case .success(let point): toX = point.x; toY = point.y
            case .failure(let error): return .init(output: error.message)
            }
            // Drag: press, several intermediate moves while the button is held (as "dragged" events, which is
            // what a slider or a window title bar follows), release.
            let dragged: CGEventType = button == "right" ? .rightMouseDragged
                : button == "middle" ? .otherMouseDragged : .leftMouseDragged
            post(down, point)
            let steps = 6
            for step in 1...steps {
                let t = Double(step) / Double(steps)
                post(dragged, CGPoint(x: x + (toX - x) * t, y: y + (toY - y) * t))
                try? await Task.sleep(nanoseconds: 15_000_000)
            }
            post(up, CGPoint(x: toX, y: toY))
            return .init(output: "Dragged \(described(rawX, rawY, x, y)) → \(described(rawToX, rawToY, toX, toY))\(seenIn). Screenshot to verify.")
        }

        post(.mouseMoved, point)
        try? await Task.sleep(nanoseconds: 40_000_000)
        for click in 0..<clicks {
            post(down, point)
            post(up, point)
            if click < clicks - 1 { try? await Task.sleep(nanoseconds: 60_000_000) }
        }
        return .init(output: "Clicked \(button)\(clicks > 1 ? " ×\(clicks)" : "") at \(described(rawX, rawY, x, y))\(seenIn). Screenshot to verify.")
    }
}

public struct KeyboardTool: ToolExecutor {
    public static let name = "keyboard"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Type into the frontmost app: text=literal string, and/or keys like \
            ["cmd+s"] ["return"] ["ctrl+c"] ["esc"] ["up","down"] ["cmd+shift+t"] \
            ["cmd+,"] with modifiers cmd/ctrl/alt/shift joined by + (a comma works \
            too). Keys are a–z, 0–9, punctuation, enter/tab/esc/space/delete, arrows, \
            home/end/pgup/pgdn, f1–f20. `app` activates that app first (the reliable \
            pattern: keyboard(app:"Godot", keys:["f5"])). Refused into terminal \
            emulators and Vision itself — that route would bypass the shell permission gate.
            """,
        parameters: """
        {"type":"object","properties":{"text":{"type":"string","description":"Literal text to type"},"keys":{"type":"array","items":{"type":"string"},"description":"Key combos, e.g. ['cmd+s','return']"},"app":{"type":"string","description":"Activate this app first (name)"}},"required":[]}
        """
    )

    public init() {}

    /// Ask System Events for the frontmost GUI process: (name, pid). A plain
    /// osascript call keeps VisionHarnessCore AppKit-free; costs ~50 ms.
    static func frontmostProcess() async -> (name: String, pid: pid_t)? {
        let result = await runBinary("/usr/bin/osascript", [
            "-e", "tell application \"System Events\" to get name of first process whose frontmost is true",
            "-e", "tell application \"System Events\" to get unix id of first process whose frontmost is true",
        ], timeout: 10)
        guard result.status == 0 else { return nil }
        let lines = String(decoding: result.out, as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count >= 2, let pid = Int32(lines[1].trimmingCharacters(in: .whitespaces)) else { return nil }
        return (lines[0].trimmingCharacters(in: .whitespaces), pid)
    }

    /// Why typing into the frontmost process is refused, or nil to go ahead.
    /// An unidentified front app is refused too: blind keys could land in a
    /// terminal or in this harness.
    static func guardRefusal(front: (name: String, pid: pid_t)?, requested: String?,
                             isBlocked: (pid_t) -> Bool = { TerminalGuard.isBlocked(pid: $0) }) -> String? {
        guard let front else { return TerminalGuard.unknownFrontmostRefusal() }
        guard isBlocked(front.pid) else { return nil }
        return TerminalGuard.refusal(appName: requested ?? front.name)
    }

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        // Resolve every combo before anything is typed: a bad one fails the
        // whole call instead of leaving the keys before it pressed.
        var combos: [ResolvedCombo] = []
        if let raw = JSONArgs.dictionary(args)["keys"] as? [Any] {
            for case let combo as String in raw {
                switch Self.resolve(combo) {
                case .success(let resolved): combos.append(resolved)
                case .failure(let error): return .init(output: "Error: \(error.message)")
                }
            }
        }

        // Terminal-guard: resolve the *destination* app and refuse TTYs and Vision.
        var targetName = "frontmost app"
        if let app = Self.string(args, "app"), !app.isEmpty {
            targetName = app
            let quoted = app.replacingOccurrences(of: "\"", with: "\\\"")
            // set frontmost (System Events) only touches *running* processes —
            // unlike `tell application … activate`, which can launch a copy.
            let activated = await runBinary("/usr/bin/osascript", [
                "-e", "tell application \"System Events\" to set frontmost of process \"\(quoted)\" to true",
            ], timeout: 10)
            guard activated.status == 0 else {
                return .init(output: "Error: '\(app)' is not running or cannot be focused: \(String(decoding: activated.err, as: UTF8.self).prefix(200))")
            }
            try? await Task.sleep(nanoseconds: 350_000_000)
            let front = await Self.frontmostProcess()
            if let refusal = Self.guardRefusal(front: front, requested: app) {
                return .init(output: refusal)
            }
        } else {
            let front = await Self.frontmostProcess()
            if let refusal = Self.guardRefusal(front: front, requested: nil) {
                return .init(output: refusal)
            }
        }

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            return .init(output: "Error: cannot create an event source.")
        }
        var typed = 0, pressed = 0
        if let text = Self.string(args, "text"), !text.isEmpty {
            // Unicode string injection: layout-independent, handles any scalar.
            for chunk in text.splitChunked(size: 20) {
                // Stopped mid-way: the rest of the text must not keep landing in
                // whatever the user is doing now.
                if Task.isCancelled { break }
                var utf16 = Array(chunk.utf16)
                if let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true) {
                    down.keyboardSetUnicodeString(stringLength: utf16.count, unicodeString: &utf16)
                    down.post(tap: .cghidEventTap)
                }
                if let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) {
                    var empty = [UInt16]()
                    up.keyboardSetUnicodeString(stringLength: 0, unicodeString: &empty)
                    up.post(tap: .cghidEventTap)
                }
                typed += chunk.count
                try? await Task.sleep(nanoseconds: 8_000_000)
            }
        }
        for combo in combos {
            if Task.isCancelled { break }
            var flags = CGEventFlags(rawValue: 0)
            if combo.cmd { flags.insert(.maskCommand) }
            if combo.ctrl { flags.insert(.maskControl) }
            if combo.alt { flags.insert(.maskAlternate) }
            if combo.shift { flags.insert(.maskShift) }
            for down in [true, false] {
                if let event = CGEvent(keyboardEventSource: source, virtualKey: combo.code, keyDown: down) {
                    event.flags = flags
                    event.post(tap: .cghidEventTap)
                }
            }
            pressed += 1
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        guard typed > 0 || pressed > 0 else { return .init(output: "Error: give text and/or keys.") }
        return .init(output: "Typed \(typed) characters and \(pressed) key combo(s) into \(targetName). Screenshot to verify.")
    }

    // MARK: key mapping

    /// Virtual key codes: the `kVK_*` constants from Carbon's
    /// HIToolbox/Events.h. They name physical key positions on a US ANSI
    /// keyboard (an app reads ⌘ shortcuts through the active layout). Written
    /// as literals so VisionHarnessCore does not link Carbon; `KeyboardKeyCodeTests`
    /// checks every entry against the real constants.
    static let keyCodes: [String: CGKeyCode] = [
        // Letters: kVK_ANSI_A … kVK_ANSI_Z.
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06,
        "x": 0x07, "c": 0x08, "v": 0x09, "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E,
        "r": 0x0F, "y": 0x10, "t": 0x11, "o": 0x1F, "u": 0x20, "i": 0x22, "p": 0x23,
        "l": 0x25, "j": 0x26, "k": 0x28, "n": 0x2D, "m": 0x2E,
        // Digits: kVK_ANSI_0 … kVK_ANSI_9.
        "1": 0x12, "2": 0x13, "3": 0x14, "4": 0x15, "6": 0x16, "5": 0x17,
        "9": 0x19, "7": 0x1A, "8": 0x1C, "0": 0x1D,
        // Punctuation keys, by character and by name.
        "=": 0x18, "equal": 0x18, "equals": 0x18,                // kVK_ANSI_Equal
        "-": 0x1B, "minus": 0x1B,                                // kVK_ANSI_Minus
        "]": 0x1E, "rightbracket": 0x1E,                         // kVK_ANSI_RightBracket
        "[": 0x21, "leftbracket": 0x21,                          // kVK_ANSI_LeftBracket
        "'": 0x27, "quote": 0x27,                                // kVK_ANSI_Quote
        ";": 0x29, "semicolon": 0x29,                            // kVK_ANSI_Semicolon
        "\\": 0x2A, "backslash": 0x2A,                           // kVK_ANSI_Backslash
        ",": 0x2B, "comma": 0x2B,                                // kVK_ANSI_Comma
        "/": 0x2C, "slash": 0x2C,                                // kVK_ANSI_Slash
        ".": 0x2F, "period": 0x2F,                               // kVK_ANSI_Period
        "`": 0x32, "grave": 0x32, "backtick": 0x32,              // kVK_ANSI_Grave
        // Named keys.
        "enter": 0x24, "return": 0x24,                           // kVK_Return
        "tab": 0x30,                                             // kVK_Tab
        "space": 0x31,                                           // kVK_Space
        "delete": 0x33, "backspace": 0x33,                       // kVK_Delete (⌫)
        "esc": 0x35, "escape": 0x35,                             // kVK_Escape
        "forwarddelete": 0x75,                                   // kVK_ForwardDelete (⌦)
        "help": 0x72,                                            // kVK_Help
        "home": 0x73, "end": 0x77,                               // kVK_Home, kVK_End
        "pgup": 0x74, "pageup": 0x74,                            // kVK_PageUp
        "pgdn": 0x79, "pagedown": 0x79,                          // kVK_PageDown
        "left": 0x7B, "right": 0x7C, "down": 0x7D, "up": 0x7E,   // kVK_*Arrow
        // Function keys: kVK_F1 … kVK_F20.
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61,
        "f7": 0x62, "f8": 0x64, "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
        "f13": 0x69, "f14": 0x6B, "f15": 0x71, "f16": 0x6A, "f17": 0x40, "f18": 0x4F,
        "f19": 0x50, "f20": 0x5A,
    ]

    struct Combo: Equatable { var key: String; var cmd = false, ctrl = false, alt = false, shift = false }

    struct ResolvedCombo: Equatable {
        var code: CGKeyCode
        var cmd = false, ctrl = false, alt = false, shift = false
    }

    struct ComboError: Error, Equatable { var message: String }

    /// Modifiers and key joined by "+" ("cmd+shift+s"). A comma separates as
    /// well ("cmd,s"), because models write both. A literal "+" or "," key
    /// follows a separator: "cmd+," and "cmd,," are both ⌘-comma. Returns nil
    /// for an empty combo, a missing key ("cmd+") or an unknown modifier, so a
    /// typo never presses a bare key.
    static func parseCombo(_ combo: String) -> Combo? {
        let separators: Set<Character> = ["+", ","]
        let text = combo.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let last = text.last else { return nil }
        let key: String
        let modifiers: Substring
        if text.count == 1 {
            return Combo(key: text)
        } else if separators.contains(last) {
            // The separator character is itself the key only right after
            // another separator ("cmd+,"); "cmd+" alone names no key.
            var rest = text.dropLast()
            while rest.last == " " { rest = rest.dropLast() }
            guard let previous = rest.last, separators.contains(previous) else { return nil }
            key = String(last)
            modifiers = rest.dropLast()
        } else if let split = text.lastIndex(where: { separators.contains($0) }) {
            key = text[text.index(after: split)...].trimmingCharacters(in: .whitespaces)
            modifiers = text[..<split]
        } else {
            key = text
            modifiers = ""
        }
        guard !key.isEmpty else { return nil }
        var parsed = Combo(key: key)
        for raw in modifiers.split(whereSeparator: { separators.contains($0) }) {
            switch raw.trimmingCharacters(in: .whitespaces) {
            case "": continue
            case "cmd", "command", "⌘": parsed.cmd = true
            case "ctrl", "control", "⌃": parsed.ctrl = true
            case "alt", "option", "opt", "⌥": parsed.alt = true
            case "shift", "⇧": parsed.shift = true
            default: return nil
            }
        }
        return parsed
    }

    /// A combo string to the key code and modifiers it presses, or why not.
    static func resolve(_ combo: String) -> Result<ResolvedCombo, ComboError> {
        guard let parsed = parseCombo(combo) else {
            return .failure(ComboError(message: "can't read key combo '\(combo)'. Write modifiers and one key joined by +, e.g. 'cmd+s', 'cmd+shift+t', 'cmd+,', 'return'. Modifiers: cmd, ctrl, alt (option), shift."))
        }
        guard let code = keyCodes[parsed.key] else {
            return .failure(ComboError(message: "unknown key '\(parsed.key)' in '\(combo)'. Known: enter, tab, esc, space, delete, forwarddelete, up/down/left/right, home, end, pgup, pgdn, f1–f20, a–z, 0–9 and the punctuation keys - = [ ] \\ ; ' , . / `."))
        }
        return .success(ResolvedCombo(code: code, cmd: parsed.cmd, ctrl: parsed.ctrl, alt: parsed.alt, shift: parsed.shift))
    }
}

public struct FocusAppTool: ToolExecutor {
    public static let name = "focus_app"
    public static let spec = ToolSpec(
        name: name,
        description: "Bring an application to the front by name (before screenshotting a game that renders behind other windows, or before keyboard/mouse input).",
        parameters: """
        {"type":"object","properties":{"app":{"type":"string","description":"Application name (e.g. 'Godot')"}},"required":["app"]}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let app = Self.string(args, "app"), !app.isEmpty else {
            return .init(output: "Error: app is required.")
        }
        #if canImport(AppKit)
        // AppleScript asks for a second, separate Automation permission and can leave an invisible System Events
        // prompt hanging. Activation through NSRunningApplication needs no AppleEvents grant; CGEvent control still
        // uses the Accessibility grant checked by the input tools themselves.
        let outcome = await Self.activate(app)
        if let error = outcome.error {
            return .init(output: "Error: \(error) process_list/inspect_process to check; process_start or `open -a \"\(app)\"` to launch it.")
        }
        guard let pid = outcome.pid else { return .init(output: "Error: '\(app)' is not running or not focusable.") }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard await Self.isActive(pid) else {
            return .init(output: "Error: macOS did not bring '\(app)' to the foreground. No input was sent.")
        }
        return .init(output: "Focused \(app).")
        #else
        return .init(output: "Error: focusing applications is available only on macOS.")
        #endif
    }

    #if canImport(AppKit)
    @MainActor
    private static func activate(_ name: String) -> (pid: pid_t?, error: String?) {
        let running = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy != .prohibited }
        let matches = running.filter { candidate in
            [candidate.localizedName, candidate.bundleIdentifier].compactMap { $0 }.contains {
                $0.caseInsensitiveCompare(name) == .orderedSame
            }
        }
        // "Safari" must never mean Safari Technology Preview, and two copies named Vision need a bundle id. A wrong
        // focus target is worse than a clear refusal because the next click/keystroke would land in the wrong app.
        guard matches.count <= 1 else {
            return (nil, "More than one running application is named '\(name)'; use its exact bundle identifier.")
        }
        guard let target = matches.first else { return (nil, "'\(name)' is not running or not focusable.") }
        if target.isHidden { target.unhide() }
        guard target.activate(options: [.activateAllWindows, .activateIgnoringOtherApps]) else {
            return (nil, "macOS refused to focus '\(target.localizedName ?? name)'.")
        }
        return (target.processIdentifier, nil)
    }

    @MainActor
    private static func isActive(_ pid: pid_t) -> Bool {
        NSRunningApplication(processIdentifier: pid)?.isActive == true
    }
    #endif
}

// MARK: - view_image

public struct ViewImageTool: ToolExecutor {
    public static let name = "view_image"
    public static let spec = ToolSpec(
        name: name,
        description: """
            Show an image FILE to the model — a screenshot the user dropped in, a \
            frame a process saved, an art asset under review. Downscaled to ~1600 px \
            long edge so vision tokens stay sane. `question` gets a separate look that \
            sees only this picture and answers from what is visible.
            """,
        parameters: """
        {"type":"object","properties":{"file_path":{"type":"string","description":"Image path (png/jpg/gif/webp; may be relative to the project)"},"question":{"type":"string","description":"A specific question about the picture, answered by a separate look that sees only the picture"}},"required":["file_path"]}
        """
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let raw = Self.string(args, "file_path") else {
            return .init(output: "Error: file_path is required.")
        }
        let (url, _) = context.policy.resolve(raw)
        let ext = url.pathExtension.lowercased()
        if ClipReader.playable.contains(ext) || RecordVideoTool.convertible.contains(ext) {
            return .init(output: "Error: \(url.lastPathComponent) is a video, not an image. record_video with \"file\" shows it to the user and gives you frames of it.")
        }
        guard ["png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp"].contains(ext) else {
            return .init(output: "Error: \(url.lastPathComponent) doesn't look like an image (\(ext.isEmpty ? "no extension" : ext)).")
        }
        // Read and downscale in this process; the user's file is only read. Off the
        // cooperative pool, so a file on a stalled network volume holds a GCD
        // thread rather than one of the few threads every chat shares.
        let loaded: (model: Data, original: Data?)? = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: ImagePipeline.capture(imageAt: url, longEdge: 1600))
            }
        }
        guard let loaded else {
            return .init(output: "Error: cannot read \(url.path).")
        }
        let data = loaded.model
        let picture = MessageAttachment(kind: .image, name: ImagePipeline.attachmentName(url.lastPathComponent, for: data),
                                        data: data)
        let size = ImageSize.dimensions(of: data)
        let look = await ScreenshotTool.separateLook(args, picture: picture, size: size, in: context)
        return .init(output: "Loaded \(url.lastPathComponent) (\(data.count / 1024) KB\(size.map { ", \($0.width)×\($0.height) px" } ?? "")).\(look)",
                     images: [picture],
                     originals: loaded.original.map { [MessageAttachment(kind: .image, name: url.lastPathComponent, data: $0)] } ?? [])
    }
}

// MARK: - arg helpers

extension ToolExecutor {
    fileprivate static func double(_ json: JSONString, _ key: String, default def: Double) -> Double {
        guard let data = json.raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else { return def }
        if let d = dict[key] as? Double, d.isFinite { return d }
        if let i = dict[key] as? Int { return Double(i) }
        // Numbers sent as text ("512"), as `JSONArgs.int` reads them: a click must not fail as "x is required"
        // because the model quoted its coordinates.
        if let text = dict[key] as? String, let d = Double(text.trimmingCharacters(in: .whitespacesAndNewlines)),
           d.isFinite { return d }
        return def
    }
}

extension String {
    /// Chunk for unicode keyboard injection (events carry ~20 utf16 units well).
    fileprivate func splitChunked(size: Int) -> [String] {
        var chunks: [String] = []
        var current = ""
        var count = 0
        for character in self {
            current.append(character)
            count += String(character).utf16.count
            if count >= size { chunks.append(current); current = ""; count = 0 }
        }
        if !current.isEmpty { chunks.append(current) }
        return chunks
    }
}
