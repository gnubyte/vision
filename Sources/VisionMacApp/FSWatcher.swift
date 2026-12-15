import Foundation
import CoreServices
import VisionHarnessCore

/// Recursive filesystem watcher over a project folder.
///
/// The agent writes files from a background task and the user edits the same
/// files in the editor; both need to see the other's changes without a manual
/// refresh. FSEvents gives us one stream for the whole tree instead of a
/// descriptor per directory.
final class FSWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "vision.fswatcher", qos: .utility)
    private let handler: @Sendable ([URL]) -> Void
    private let root: URL
    /// What the stream's callback holds: the handler alone, never the watcher. The callback runs on `queue` and
    /// used to reach the watcher through an unretained pointer — a callback still in flight when the watcher was
    /// released (a project closing) touched freed memory. The box is retained for the stream and released on
    /// `queue` after the stream is gone, so it outlives any callback already running.
    private final class HandlerBox: @unchecked Sendable {
        let handler: @Sendable ([URL]) -> Void
        let rootPath: String
        init(_ handler: @escaping @Sendable ([URL]) -> Void, rootPath: String) {
            self.handler = handler
            self.rootPath = rootPath
        }
    }
    private var box: Unmanaged<HandlerBox>?

    /// `handler` is called on the main queue with the paths that changed,
    /// coalesced over a short window.
    init(root: URL, handler: @escaping @Sendable ([URL]) -> Void) {
        self.root = root
        self.handler = handler
        start()
    }

    deinit { stop() }

    private func start() {
        let box = Unmanaged.passRetained(HandlerBox(handler, rootPath: root.path))
        var context = FSEventStreamContext(
            version: 0,
            info: box.toOpaque(),
            retain: nil,
            release: nil,
            copyDescription: nil
        )

        let callback: FSEventStreamCallback = { _, info, count, eventPaths, _, _ in
            guard let info else { return }
            let box = Unmanaged<HandlerBox>.fromOpaque(info).takeUnretainedValue()
            let handler = box.handler
            // `kFSEventStreamCreateFlagUseCFTypes` makes this a CFArray of CFString.
            guard let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] else { return }
            // Drop noise (a build writes thousands of paths under .build) and duplicates here, on the watcher's
            // queue, and only wake the main thread when something worth showing is left.
            var seen = Set<String>()
            var urls: [URL] = []
            for path in paths.prefix(count) {
                let relative = path.hasPrefix(box.rootPath + "/") ? String(path.dropFirst(box.rootPath.count)) : path
                guard !FileFilter.isNoise(path: relative), seen.insert(path).inserted else { continue }
                urls.append(URL(fileURLWithPath: path))
            }
            guard !urls.isEmpty else { return }
            DispatchQueue.main.async { handler(urls) }
        }

        let flags = UInt32(
            kFSEventStreamCreateFlagUseCFTypes
            | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagNoDefer
        )
        guard let stream = FSEventStreamCreate(
            kCFAllocatorDefault,
            callback,
            &context,
            [root.path] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.25,                       // coalescing window, seconds
            flags
        ) else {
            box.release()
            return
        }

        self.stream = stream
        self.box = box
        FSEventStreamSetDispatchQueue(stream, queue)
        FSEventStreamStart(stream)
    }

    func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
        // After any callback already running on the queue.
        if let box {
            self.box = nil
            queue.async { box.release() }
        }
    }
}

/// Names never shown in the file tree, and never watched for reload.
enum FileFilter {
    static let ignoredDirectories: Set<String> = [
        ".git", ".build", "node_modules", ".swiftpm", "DerivedData",
        ".next", "dist", "build", "target", "__pycache__", ".venv", "venv",
        ".mypy_cache", ".pytest_cache", ".gradle", ".idea", "Pods",
    ]

    static let ignoredFiles: Set<String> = [".DS_Store"]

    static func isIgnored(_ url: URL, isDirectory: Bool) -> Bool {
        let name = url.lastPathComponent
        if ignoredFiles.contains(name) { return true }
        if isDirectory && ignoredDirectories.contains(name) { return true }
        return false
    }

    /// Anything under an ignored directory is noise for reload purposes too.
    static func isNoise(_ url: URL) -> Bool {
        isNoise(path: url.path)
    }

    /// `isNoise` on a path string, by substring search (splitting into components allocated for every path of every
    /// event).
    static func isNoise(path: String) -> Bool {
        for name in noiseNames {
            if path.contains("/\(name)/") || path.hasSuffix("/\(name)") || path == name || path.hasPrefix("\(name)/") {
                return true
            }
        }
        return false
    }

    private static let noiseNames: [String] = Array(ignoredDirectories) + Array(ignoredFiles)

    /// Extensions the editor will open as text. Anything else opens in Finder.
    static let textExtensions: Set<String> = [
        "swift", "m", "mm", "h", "hpp", "c", "cc", "cpp", "rs", "go", "java", "kt",
        "js", "jsx", "ts", "tsx", "mjs", "cjs", "py", "rb", "php", "pl", "lua", "sh",
        "bash", "zsh", "fish", "sql", "r", "jl", "scala", "clj", "ex", "exs", "erl",
        "hs", "ml", "cs", "vb", "dart", "zig", "nim",
        "json", "yaml", "yml", "toml", "ini", "cfg", "conf", "env", "properties",
        "md", "markdown", "mdx", "txt", "rst", "adoc", "tex", "csv", "tsv", "log",
        "html", "htm", "xml", "svg", "css", "scss", "sass", "less",
        "gitignore", "gitattributes", "dockerfile", "makefile", "cmake", "gradle",
        "plist", "entitlements", "xcconfig", "podspec", "lock", "patch", "diff",
    ]

    static func isTextFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        if !ext.isEmpty { return textExtensions.contains(ext) }
        // Extensionless files that are conventionally text.
        let name = url.lastPathComponent.lowercased()
        return ["makefile", "dockerfile", "readme", "license", "changelog",
                "package.swift", "cargo.toml", "gemfile", "rakefile", "procfile",
                "brewfile", ".gitignore", ".env"].contains(name)
    }

    /// A guard against opening a 200 MB log in a text view.
    static var maxEditableBytes: Int { EditorBuffer.maxEditableBytes }
}
