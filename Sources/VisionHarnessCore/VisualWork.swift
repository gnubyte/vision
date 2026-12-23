import Foundation

// MARK: - Work you can look at
//
// After each turn, and each round of a goal, the chat shows what the work looks like now, or offers to
// (`GoalScreenshot`). This decides whether there is anything to look at, from what was done rather than by asking a
// model: the files that changed (a page, a view, a scene, a picture), what was used to look at the work (a window, a
// web page, a phone), and, for a goal that is finished, its own words. A wrong yes costs one line above the composer or
// a needless picture; a wrong no only means nobody offers. A picture that is taken without asking is held to more than
// an offer is (`change`, beside `reason`).

public enum VisualWork {
    /// Why the work is worth a picture.
    public enum Reason: Hashable, Sendable {
        /// Files that change what someone sees, by name, in the order they were changed.
        case files([String])
        /// Something the agent looked at while it worked.
        case looked(Surface)
        /// The goal's own words were about something visible.
        case described

        /// The reason as a sentence, for the offer.
        public var line: String {
            switch self {
            case .files(let names):
                names.count > 2 ? "The agent changed \(what) that affect what you see." : "The agent changed \(what)."
            case .looked(let surface): "The agent worked with \(surface.rawValue)."
            case .described: "This goal was about something you can see."
            }
        }

        /// What was changed, in a few words: "index.html and style.css".
        public var what: String {
            switch self {
            case .files(let names):
                switch names.count {
                case 0: "something you can see"
                case 1: names[0]
                case 2: "\(names[0]) and \(names[1])"
                default: "\(names[0]) and \(names.count - 1) other files"
                }
            case .looked(let surface): "something that shows in \(surface.rawValue)"
            case .described: "something you can see"
            }
        }
    }

    public enum Surface: String, Hashable, Sendable {
        case screen = "an app on your screen"
        case web = "a web page"
        case device = "an app on a phone or tablet"
    }

    /// Why a finished goal is worth a picture, or nil when there is nothing to look at.
    /// - Parameters:
    ///   - files: the paths it changed, oldest first.
    ///   - tools: the names of the tools it used.
    ///   - roots: the folders it worked in, which say what a folder's name means: `Tests/` inside a project holds its
    ///     tests, while a project that itself sits in a folder called "test" is a project like any other.
    ///   - contents: the start of a file's text, for files whose name alone doesn't say (nil: can't be read).
    public static func reason(goal: String, files: [String], tools: [String], roots: [String] = [],
                              contents: (String) -> String?) -> Reason? {
        let seen = files.filter { isVisual(path: $0, roots: roots, contents: contents) }
        if !seen.isEmpty { return .files(names(of: seen)) }
        if let looked = lastSurface(tools) { return .looked(looked) }
        return describesSomethingVisible(goal) ? .described : nil
    }

    /// The files by name, each once.
    private static func names(of paths: [String]) -> [String] {
        var names: [String] = []
        for path in paths {
            let name = plain((path as NSString).lastPathComponent)
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// A file's name for a sentence, also one that a model reads: on one line, and no longer than a name needs to be.
    private static func plain(_ name: String) -> String {
        let line = name.components(separatedBy: CharacterSet.controlCharacters.union(.newlines)).joined(separator: " ")
        return line.count > 80 ? String(line.prefix(79)) + "…" : line
    }

    /// What was looked at last, which says best what the result is.
    private static func lastSurface(_ tools: [String]) -> Surface? {
        tools.reversed().lazy.compactMap({ surface(of: $0) }).first
    }

    // MARK: One turn, or one round of a goal

    /// What a turn or a round changed that a person can see.
    public struct Change: Equatable, Sendable {
        /// The files that show it, by their whole path, the oldest change first. None when it only showed on `surface`:
        /// a server's code was changed, and then the page it makes was looked at.
        public var files: [String]
        /// The changed files behind it: `files`, or the code when it only showed on `surface`. A picture taken after the
        /// last of them was changed shows the work as it is now.
        public var sources: [String]
        /// What the agent looked at last.
        public var surface: Surface?
        /// A picture would miss the point (see `movementMatters`).
        public var moves: Bool

        public var reason: Reason {
            files.isEmpty ? .looked(surface ?? .screen) : .files(VisualWork.names(of: files))
        }

        /// Whether one of its files has one of these extensions.
        func has(_ extensions: Set<String>) -> Bool {
            files.contains { extensions.contains(($0 as NSString).pathExtension.lowercased()) }
        }
    }

    /// Whether a turn or a round changed something to look at. It takes more than `reason`, because a picture may be
    /// taken without asking: words alone don't count, and neither does looking around. A page looked something up on is
    /// not the result, nor are the notes written from it; code that was changed, and then looked at at work, is.
    /// - Parameter request: what was asked for, which may say that it moves.
    public static func change(request: String, files: [String], tools: [String], roots: [String] = [],
                              contents: (String) -> String?) -> Change? {
        let seen = files.filter { isVisual(path: $0, roots: roots, contents: contents) }
        let looked = lastSurface(tools)
        var sources = seen
        if seen.isEmpty {
            guard looked != nil else { return nil }
            sources = files.filter { path in
                codeExtensions.contains((path as NSString).pathExtension.lowercased()) && !isTest(path, roots: roots)
            }
            guard !sources.isEmpty else { return nil }
        }
        let moves = movementMatters(goal: request, files: seen, roots: roots, contents: contents)
        return Change(files: seen, sources: sources, surface: looked, moves: moves)
    }

    /// Program code, which can change what someone sees without saying so.
    private static let codeExtensions: Set<String> = [
        "py", "rb", "go", "rs", "js", "mjs", "cjs", "ts", "java", "kt", "swift", "c", "cc", "cpp", "h", "hpp", "m", "mm",
        "cs", "fs", "ex", "exs", "dart", "lua", "scala", "clj", "pl", "zig", "sql", "graphql",
    ]

    // MARK: Files

    /// Whether changing the file changes what someone sees. (`roots`: see `reason`.)
    public static func isVisual(path: String, roots: [String] = [], contents: (String) -> String?) -> Bool {
        guard !isTest(path, roots: roots) else { return false }
        let lower = path.lowercased()
        if lower.contains(".xcassets/") || lower.contains("/res/layout") || lower.contains("/res/drawable") { return true }
        let ext = (lower as NSString).pathExtension
        if visualExtensions.contains(ext) { return true }
        guard let signs = markers[ext], let text = contents(path) else { return false }
        return signs.contains { text.contains($0) }
    }

    /// Tests are about the interface without being one. Judged by the part of the path inside `roots`; a file outside
    /// all of them (or with none given) is judged by its name alone, since the folders above it say nothing about it.
    static func isTest(_ path: String, roots: [String]) -> Bool {
        let inside = relative(path, to: roots) ?? (path as NSString).lastPathComponent
        let parts = inside.split(separator: "/").map(String.init)
        if parts.dropLast().contains(where: { isTestFolder($0) }) { return true }
        guard let name = parts.last else { return false }
        let lower = name.lowercased()
        if lower.contains(".test.") || lower.contains(".spec.") || lower.hasPrefix("test_") { return true }
        let base = (name as NSString).deletingPathExtension
        return ["_test", "_tests"].contains { base.lowercased().hasSuffix($0) } || endsInTestWord(base)
    }

    private static func isTestFolder(_ name: String) -> Bool {
        let lower = name.lowercased()
        return ["test", "tests", "spec", "specs", "__tests__", "__snapshots__"].contains(lower)
            || ["_test", "_tests", "-test", "-tests"].contains { lower.hasSuffix($0) }
            || endsInTestWord(name)
    }

    /// "AppTests", "androidTest": the word with its capital, right after a small letter or a digit. ("contests" and
    /// "latest" only end like it.)
    private static func endsInTestWord(_ name: String) -> Bool {
        ["Test", "Tests"].contains { word in
            guard name.hasSuffix(word), let before = name.dropLast(word.count).last else { return false }
            return before.isLowercase || before.isNumber
        }
    }

    /// The part of `path` inside the deepest of `roots` that holds it, or nil when none does. (`/tmp` and
    /// `/private/tmp` are the same folder: see `PermissionPolicy.withoutPrivate`.)
    private static func relative(_ path: String, to roots: [String]) -> String? {
        let full = PermissionPolicy.withoutPrivate(path)
        var deepest: String?
        for root in roots where !root.isEmpty {
            let folder = PermissionPolicy.withoutPrivate(root)
            let prefix = folder.hasSuffix("/") ? folder : folder + "/"
            guard full.hasPrefix(prefix) else { continue }
            let rest = String(full.dropFirst(prefix.count))
            if deepest.map({ rest.count < $0.count }) ?? true { deepest = rest }
        }
        return deepest
    }

    /// Kinds of file that are always something to look at: pages, their styles and templates, interface files, game
    /// scenes and shaders, pictures and diagrams, slides and documents, videos and 3D models. ("dot" isn't here: a
    /// Word template and a Graphviz graph share it.)
    private static let visualExtensions: Set<String> = [
        "html", "htm", "css", "scss", "sass", "less", "jsx", "tsx", "vue", "svelte", "astro", "mdx",
        "ejs", "hbs", "pug", "erb", "cshtml", "razor", "php", "phtml", "twig", "liquid", "njk", "jinja", "j2",
        "storyboard", "xib", "xaml", "axaml", "qml", "glade", "kv", "uxml", "uss",
        "tscn", "scn", "gd", "gdshader", "shader", "glsl", "hlsl", "unity", "prefab",
        "svg", "png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "icns", "ico", "bmp", "tiff",
        "psd", "xcf", "sketch", "fig", "ai", "eps", "drawio", "mmd",
        "pdf", "pptx", "potx", "odp", "docx",
        "mp4", "mov", "webm", "m4v",
        "gltf", "glb", "blend", "fbx", "stl", "obj", "dae", "usd", "usda", "usdz",
    ]

    /// Files that may or may not be something to look at: what in their text says they are.
    private static let markers: [String: [String]] = {
        let web = ["from 'react'", "from \"react\"", "react-dom", "document.createElement", "document.querySelector",
                   "document.getElementById", "getContext('2d')", "getContext(\"2d\")", "requestAnimationFrame",
                   "from 'three'", "from \"three\"", "phaser", "pixi.js", "BrowserWindow"]
        let jvm = ["androidx.compose", "android.widget", "android.view", "javax.swing", "java.awt", "javafx"]
        let native = ["<SDL", "imgui", "<QWidget", "<QtWidgets", "<QMainWindow", "<GLFW", "<SFML", "raylib.h", "<gtk/"]
        return [
            "swift": ["import SwiftUI", "import AppKit", "import UIKit", "import SpriteKit", "import SceneKit",
                      "import RealityKit"],
            "kt": jvm, "java": jvm,
            "dart": ["package:flutter/"],
            "js": web, "mjs": web, "ts": web,
            "py": ["import tkinter", "from tkinter", "customtkinter", "PyQt", "PySide", "import pygame", "import turtle",
                   "import streamlit", "import gradio", "matplotlib", "plotly", "from kivy", "import arcade",
                   "import seaborn", "dearpygui", "bokeh", "altair", "pptx", "reportlab", "weasyprint", "fpdf",
                   "moviepy", "manim"],
            "cs": ["using UnityEngine", "System.Windows", "Microsoft.Maui", "Avalonia"],
            "c": native, "cc": native, "cpp": native, "h": native, "hpp": native,
            "m": ["<UIKit/", "<AppKit/", "<Cocoa/"], "mm": ["<UIKit/", "<AppKit/", "<Cocoa/"],
            "rs": ["egui", "eframe", "bevy", "iced", "winit", "ratatui"],
            "go": ["fyne.io", "ebiten", "gioui.org"],
            "lua": ["love.graphics"],
            // Keynote slides, which are a zip archive, or somebody's private key.
            "key": ["PK\u{3}\u{4}"],
        ]
    }()

    // MARK: Files a command made

    /// Whether one of these tools may have written files that no tool call names, as a command, a subagent or a plugin
    /// can: only then is it worth looking for them (`made`).
    public static func mayLeaveFiles(_ tools: [String]) -> Bool {
        tools.contains { !AgentTool.nonMutatingTools.contains($0) && !tellingTools.contains($0) }
    }

    /// Tools that change no file, or say which.
    private static let tellingTools: Set<String> = ClosingReason.lookingTools.union([
        "write_file", "edit", "process_read", "process_stop", "process_list", "agent_status", "agent_stop",
    ])

    /// The finished files in `root` that were written at or after `start`: what a script drew, rendered or exported,
    /// which no tool call names. Absolute paths, the newest `limit` of them, the oldest change first. Tests and the
    /// folders of dependencies and build products are left out, and the look around is bounded (`walkEntries`,
    /// `walkSeconds`): it is only for a picture. Reads the disk, so not for the main thread.
    public static func made(since start: Date, in root: URL, limit: Int = 50) -> [String] {
        made(since: start, in: root, limit: limit, entries: walkEntries)
    }

    static func made(since start: Date, in root: URL, limit: Int = 50, entries: Int) -> [String] {
        let base = root.standardizedFileURL.path
        // A link to a folder isn't walked into, so the walk starts from the folder itself.
        let folder = root.resolvingSymlinksInPath()
        guard limit > 0, mayWalk(base), mayWalk(folder.path) else { return [] }
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey]
        guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                                                          options: [.skipsHiddenFiles, .skipsPackageDescendants])
        else { return [] }
        let deadline = Date().addingTimeInterval(walkSeconds)
        var found: [(path: String, at: Date)] = []
        var seen = 0
        while let url = walker.nextObject() as? URL {
            seen += 1
            if seen > entries || Date() > deadline { break }
            guard let values = try? url.resourceValues(forKeys: keys) else { continue }
            let name = url.lastPathComponent
            if values.isDirectory == true {
                if skippedFolders.contains(name.lowercased()) || isTestFolder(name) { walker.skipDescendants() }
                continue
            }
            guard values.isRegularFile == true, finishedExtensions.contains(url.pathExtension.lowercased()),
                  let at = values.contentModificationDate, at >= start,
                  let inside = relative(url.path, to: [folder.path]), !isTest(url.path, roots: [folder.path])
            else { continue }
            found.append((path: base + "/" + inside, at: at))
        }
        return found.sorted { $0.at != $1.at ? $0.at < $1.at : $0.path < $1.path }.suffix(limit).map { $0.path }
    }

    /// The most files and folders `made` looks at, and the longest it takes.
    private static let walkEntries = 20_000
    private static let walkSeconds: TimeInterval = 2

    /// Whether `made` may go through this folder: not the whole disk, the home folder or one above it, nor a library.
    /// Going through those makes macOS ask the user about their photos, contacts and other apps' files. (Two places in
    /// the user's library are all right: one app's support folder, because a chat without a project works in Vision's
    /// own, and iCloud Drive.)
    static func mayWalk(_ path: String, home: String = NSHomeDirectory()) -> Bool {
        let folder = PermissionPolicy.withoutPrivate(path).lowercased()
        let own = PermissionPolicy.withoutPrivate(home).lowercased()
        func inside(_ parent: String) -> Bool { folder.hasPrefix(parent + "/") }
        guard !folder.isEmpty, !["/", "/users", "/private", "/volumes", "/applications", "/library", "/system"].contains(folder),
              !inside("/library"), !inside("/system") else { return false }
        if folder == own + "/library" || inside(own + "/library") {
            return inside(own + "/library/application support") || inside(own + "/library/mobile documents/com~apple~clouddocs")
        }
        return folder != own && !own.hasPrefix(folder + "/")
    }

    /// Dependencies, build products and reports about the code (in lower case): what is in them isn't the result.
    private static let skippedFolders: Set<String> = [
        "node_modules", "build", "dist", "out", "target", "deriveddata", "pods", "carthage", "vendor", "venv", "env",
        "__pycache__", "coverage", "htmlcov", "playwright-report", "test-results", "bin", "obj",
    ]

    /// Kinds of file that are a result in themselves: pictures, pages, documents, videos and 3D models. No source
    /// files (styles, components, scenes): pulling from git writes those too, and what the agent wrote itself is
    /// already known. (`reason` still looks inside a "key" file.)
    static let finishedExtensions: Set<String> = [
        "html", "htm", "pdf", "pptx", "potx", "odp", "key", "docx",
        "svg", "png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "icns", "ico", "bmp", "tiff",
        "psd", "xcf", "sketch", "fig", "ai", "eps",
        "mp4", "mov", "webm", "m4v",
        "gltf", "glb", "blend", "fbx", "stl", "obj", "dae", "usd", "usda", "usdz",
    ]

    // MARK: Tools

    /// What using a tool says the work was on. Acting on a web page (a click, typing, a form, a batch of steps) or
    /// taking a picture of one counts. Opening, reading, searching and inspecting one doesn't: looking something up
    /// is not the result, and running script in a page is mostly a way of reading it.
    static func surface(of tool: String) -> Surface? {
        switch tool {
        case "screenshot", "screen_watch", "record_video", "ui_tree", "mouse", "keyboard", "focus_app": .screen
        case "browser_screenshot", "browser_click", "browser_type", "browser_fill_form", "browser_select_option",
             "browser_press_key", "browser_drag", "browser_file_upload", "browser_batch": .web
        case "device_launch", "device_screenshot", "device_ui", "device_tap", "device_swipe", "device_type": .device
        default: nil
        }
    }

    // MARK: Words

    /// Words that are nearly always about something visible. "Window", "page", "design" and "graph" on their own are
    /// not here: a context window, a page of results, a schema's design and a dependency graph have nothing to show.
    /// Neither do the images that containers, disks and virtual machines start from, or the big picture.
    private static let words: String = {
        let any = [
            "ui", "gui", "ux", "user interface", "screenshots?", "buttons?", "modals?", "pop-?ups?", "dialogs?", "toolbars?",
            "sidebars?", "tooltips?", "drop-?downs?", "web ?pages?", "web ?sites?",
            "(?:home|landing|login|settings|sign-?up) ?(?:pages?|screens?)", "css", "style ?sheets?", "layouts?",
            "(?:dark|light) mode", "animations?", "sprites?", "shaders?", "icons?", "logos?", "wallpapers?", "posters?",
            "mock-?ups?", "wireframes?", "dashboards?", "charts?", "colou?r schemes?", "fonts?", "games?",
            "visual(?:ly|s)?", "graphical", "graphics",
            "slides?", "slide ?decks?", "presentations?", "pdfs?", "videos?", "diagrams?", "flow ?charts?", "plots?",
            "photos?", "(?<!big )pictures?", "infographics?", "banners?", "thumbnails?", "qr codes?",
            "(?<!docker )(?<!container )(?<!base )(?<!disk )(?<!vm )(?<!system )images?",
        ]
        return #"(?i)(?<![\w-])(?:"# + any.joined(separator: "|") + #")(?![\w-])"#
    }()

    static func describesSomethingVisible(_ goal: String) -> Bool {
        goal.range(of: words, options: .regularExpression) != nil
    }

    // MARK: Does it have to be seen moving?

    /// Whether a picture would miss the point: a game, an animation, a transition, a shader, something dragged. Then the
    /// work is shown with `record_video`, otherwise with a picture. The same sources as `reason`, in the same order: the
    /// files that were changed, then what was asked for.
    ///
    /// What is not taken for movement is a style sheet's `transition:`. Nearly every page has one, on its buttons, and
    /// each change to such a page would come with a video of a page standing still. Asked for in words, it counts.
    public static func movementMatters(goal: String, files: [String], roots: [String] = [],
                                       contents: (String) -> String?) -> Bool {
        if files.contains(where: { moves(path: $0, roots: roots, contents: contents) }) { return true }
        return goal.range(of: movingWords, options: .regularExpression) != nil
    }

    static func moves(path: String, roots: [String] = [], contents: (String) -> String?) -> Bool {
        guard !isTest(path, roots: roots) else { return false }
        let ext = (path as NSString).pathExtension.lowercased()
        if movingExtensions.contains(ext) { return true }
        guard let signs = movingMarkers[ext], let text = contents(path) else { return false }
        return signs.contains { text.contains($0) }
    }

    /// Game scenes, scripts and shaders, and files that are a moving picture themselves.
    private static let movingExtensions: Set<String> = [
        "tscn", "scn", "gd", "gdshader", "shader", "glsl", "hlsl", "wgsl", "frag", "vert", "unity", "prefab",
        "mp4", "mov", "m4v", "webm", "avi", "gif",
    ]

    /// What in a file's text says that it moves.
    private static let movingMarkers: [String: [String]] = {
        let style = ["@keyframes", "animation:", "animation-name:", "scroll-timeline", "view-transition"]
        let script = ["requestAnimationFrame", "getContext(", "from 'three'", "from \"three\"", "three.module", "phaser", "Phaser",
                      "pixi.js", "gsap", "framer-motion", "motion/react", "react-spring", "lottie", ".animate(",
                      "AnimatePresence", "startViewTransition", "<Transition", "<canvas", "dragstart", "onDrag", "useDraggable",
                      "Draggable"]
        let page = style + script
        let jvm = ["ObjectAnimator", "AnimatedVisibility", "animateFloatAsState", "Animatable(", "rememberInfiniteTransition",
                   "detectDragGestures", "com.badlogic"]
        let native = ["<SDL", "raylib.h", "<SFML", "<GLFW", "glfwSwapBuffers"]
        let apple = ["withAnimation", ".animation(", ".transition(", "matchedGeometryEffect", "TimelineView", "PhaseAnimator",
                     "keyframeAnimator", "import SpriteKit", "import SceneKit", "import RealityKit", "CADisplayLink",
                     "CABasicAnimation", "UIView.animate", "NSAnimationContext", "DragGesture", "MTKView"]
        return [
            "css": style, "scss": style, "sass": style, "less": style,
            "js": script, "mjs": script, "ts": script,
            "html": page, "htm": page, "jsx": page, "tsx": page, "vue": page, "svelte": page, "astro": page,
            "swift": apple,
            "kt": jvm, "java": jvm,
            "dart": ["AnimationController", "AnimatedContainer", "AnimatedBuilder", "Hero(", "Draggable", "package:flame/"],
            "py": ["import pygame", "import arcade", "import pyglet", "import turtle", "from ursina", "FuncAnimation",
                   "manim", "moviepy"],
            "cs": ["using UnityEngine", "Microsoft.Xna", "DoubleAnimation", "using Godot"],
            "c": native, "cc": native, "cpp": native, "h": native, "hpp": native,
            "rs": ["bevy", "macroquad", "ggez"],
            "go": ["ebiten"],
            "lua": ["love."],
        ]
    }()

    /// Words that ask for something that moves. ("Slides" alone is a presentation, "motion" and "jump" have too many
    /// other meanings.)
    private static let movingWords: String = {
        let any = [
            "games?", "gameplay", "animat(?:e|es|ed|ing|ions?)", "(?<!state )transitions?", "sprites?", "shaders?", "particles?",
            "physics", "parallax", "gifs?", "videos?", "fps", "frame ?rate", "spinners?", "carousels?", "confetti",
            "drag(?:s|ged|ging|gable)?", "swip(?:e|es|ing)", "bounc(?:e|es|ing|y)", "fad(?:e|es|ing)",
            "slid(?:e|es|ing) (?:in|out|up|down|over)", "player (?:moves?|movement|jumps?)", "enem(?:y|ies)",
        ]
        return #"(?i)(?<![\w-])(?:"# + any.joined(separator: "|") + #")(?![\w-])"#
    }()
}

// MARK: - The picture of the work

/// How the agent is asked to show its work, and which of its captures to keep.
///
/// The agent takes the picture rather than the app, because only it knows how to bring the result up: the page may
/// need its server, the game its engine, the app a build. It is asked in one of two ways. A run that is about to end is
/// asked by itself (`ShowWork`, in `ClosingAsk`), for what the chat may do without a question. And the user can ask, by
/// clicking the offer (`request`): then the run may look at the screen without asking again, since that is what the
/// click is for.
public enum GoalScreenshot {
    /// The user's bubble in the chat, when they took up the offer.
    public static let prompt = "📸 Take a screenshot of the finished work"
    public static let videoPrompt = "🎬 Record a video of the finished work"

    public static func bubble(moves: Bool) -> String { moves ? videoPrompt : prompt }
    public static func isPrompt(_ text: String) -> Bool { text == prompt || text == videoPrompt }

    /// The most pictures one card keeps.
    public static let limit = 4

    /// Which ways of taking a picture the chat has.
    public struct Means: Hashable, Sendable {
        /// The Mac's own screen (`screenshot`).
        public var screen: Bool
        /// The user's browser (`browser_screenshot`).
        public var browser: Bool
        /// A simulator, emulator or phone (`device_screenshot`).
        public var device: Bool
        /// Picture files in the project (`view_image`).
        public var files: Bool
        public var any: Bool { screen || browser || device || files }
        /// It can record what moves (`record_video`).
        public var records: Bool { screen || device }

        /// `files`: as `screen` when it isn't said, since the two tools come together.
        public init(screen: Bool, browser: Bool, device: Bool, files: Bool? = nil) {
            self.screen = screen
            self.browser = browser
            self.device = device
            self.files = files ?? screen
        }

        /// Whether one of these ways can show the change. A page needs the browser, an app its device, and a picture is
        /// opened as the file it is; the screen shows them all.
        public func canShow(_ change: VisualWork.Change) -> Bool {
            if screen { return true }
            if browser, change.surface == .web || change.has(Self.pages) { return true }
            if device, change.surface == .device || change.has(Self.apps) { return true }
            return files && change.has(Self.pictures)
        }

        /// What a browser shows, and what makes a page.
        private static let pages: Set<String> = [
            "html", "htm", "css", "scss", "sass", "less", "js", "mjs", "ts", "jsx", "tsx", "vue", "svelte", "astro", "mdx",
            "ejs", "hbs", "pug", "erb", "cshtml", "razor", "php", "phtml", "twig", "liquid", "njk", "jinja", "j2",
            "svg", "pdf",
        ]
        /// What makes a phone app.
        private static let apps: Set<String> = [
            "swift", "storyboard", "xib", "m", "mm", "kt", "java", "xml", "dart", "js", "ts", "jsx", "tsx",
        ]
        /// What `view_image` and `record_video` open as a file.
        private static let pictures: Set<String> = [
            "png", "jpg", "jpeg", "gif", "webp", "heic", "tiff", "bmp", "mp4", "mov", "m4v",
        ]
    }

    /// How to capture each kind of work with what the chat has, a line each.
    /// - Parameters:
    ///   - moves: the work has to be seen moving.
    ///   - acts: the run may use the keyboard and the mouse without a question.
    ///   - sees: the model is given the pictures. One that isn't has to make sure by other means that there is something on
    ///     them.
    static func ways(_ means: Means, moves: Bool, acts: Bool, sees: Bool = true) -> String {
        var ways: [String] = []
        if means.browser {
            ways.append("- A web page: open it in the browser from this Mac (its localhost address, or the file itself) and use `browser_screenshot`.")
        }
        if means.device { ways.append("- A phone or tablet app: run it on its simulator, emulator or device and use `device_screenshot`.") }
        if means.screen {
            ways.append("- An app or a game: run it and use `screenshot` with `window` set to its name, so nothing else on the screen is in the picture.")
        }
        if means.files {
            ways.append("- A picture file you made (an icon, a chart, a render): use `view_image` on it. A video file: `record_video` with `file` set to it.")
        }
        if moves, means.records {
            let source = means.screen ? (means.device ? "`window` or `device`" : "`window`") : "`device`"
            let play = acts ? "Play it with `actions` if it only moves when played."
                : "Leave out `actions`: they need the user's permission."
            ways.append("- What moves (a game, an animation, a drag): a still says little, so record a few seconds of it with `record_video` instead, with \(source) set to its name. \(play)")
        }
        if means.screen || means.browser || means.device {
            ways.append("- What has to keep running for it (a server, an app, a game): start it with `process_start` and end it with `process_stop`. Never with `run_shell_command`, which waits until it ends.")
        }
        if !sees { ways.append("- To make sure that it is up without seeing it: \(textLooks(means)).") }
        return ways.joined(separator: "\n")
    }

    /// How a model that isn't given pictures finds out what is up.
    static func textLooks(_ means: Means) -> String {
        var looks: [String] = []
        if means.browser { looks.append("`browser_snapshot` for a page") }
        if means.device { looks.append("`device_ui` for a device") }
        if means.screen { looks.append("`ui_tree` for an app") }
        looks.append("`process_read` for what it printed")
        return looks.joined(separator: ", ")
    }

    /// What the user's click on the offer asks for. (`Compaction` finds the goal in it.)
    public static func request(goal: String, means: Means, moves: Bool = false, acts: Bool = false, sees: Bool = true) -> String {
        var check = "Look at each capture. If it is blank, still loading, covered by something or not the finished work, put that "
            + "right and capture it again."
        var wrong = "If the capture shows something wrong, say so and leave it for the user to decide."
        var say = "what it shows"
        if !sees {
            check = "You aren't given the pictures, only the user is. So before each capture, make sure by what you can read that "
                + "the finished work is up and has finished loading."
            wrong = "If you notice something wrong, say so and leave it for the user to decide."
            say = "what you captured, not how it looks"
        }
        return """
        \(Compaction.pictureOpener) "\(moves ? "Record Video" : "Take Screenshot")" to see the result. Their click allows you to capture it.

        FINISHED GOAL: \(goal)

        Bring the finished work up the way a user would see it, starting whatever it needs if it isn't running, and \
        capture it:
        \(ways(means, moves: moves, acts: acts, sees: sees))

        \(check) The user gets the newest capture of each window, page address or device, up to \
        \(limit) in all, so leave each one showing the work at its best. One is usually enough. Capture the whole \
        window or what the tab shows, not a part of the screen and not a full-length page. Take the pictures \
        yourself, not through a subagent: only your own reach the user.

        Change none of the work itself. \(wrong) Stop anything you started only for this. Then say in one or two \
        sentences \(say). If there is no way to show the work, say why in one sentence.
        """
    }

    /// One capture the run made.
    public struct Capture: Sendable {
        public var tool: String
        /// What it was of: a window's name, a part of the screen ("x,y,w,h"), a page's address, a device, a file.
        public var target: String
        /// The picture. Empty for a clip.
        public var picture: MessageAttachment
        /// The clip, when it is one: already kept on disk (`record_video` does), for the card to play.
        public var clip: AttachmentReference?
        /// A file the agent opened to show it, rather than a look at the work itself.
        public var isFile: Bool
        /// When it was taken: what was changed after that isn't in it.
        public var at = Date()

        public init(tool: String, target: String, picture: MessageAttachment) {
            self.tool = tool
            self.target = target
            self.picture = picture
            // (The only picture that comes from `record_video` is a GIF file.)
            self.isFile = tool == "view_image" || tool == RecordVideoTool.name
        }

        public init(tool: String, target: String, clip: RecordedClip) {
            self.tool = tool
            self.target = target
            self.picture = MessageAttachment(kind: .file, name: clip.file.name, data: Data())
            self.clip = clip.file
            self.isFile = clip.isWorkFile
        }
    }

    /// The newest capture of each view, newest `limit` of them, in the order they were taken: an earlier try at the
    /// same thing was blank, or still loading.
    public static func newest(_ captures: [Capture], limit: Int) -> [Capture] {
        var seen: Set<String> = []
        var kept: [Capture] = []
        for capture in captures.reversed() where kept.count < limit {
            if seen.insert(capture.tool + "\u{0}" + capture.target).inserted { kept.append(capture) }
        }
        return kept.reversed()
    }

    /// The captures worth keeping (see `newest`). The run's last one says which kind to go by: picture files the
    /// agent opened are the result when it ended on one (a render, or a page it could only draw to a file), and
    /// otherwise a mock-up it compared with. A part of the screen is a look at some detail, and counts only when
    /// nothing whole was captured. The whole screen beside a window of its own was a look at whether the work had come
    /// up, and shows the rest of the user's desktop: it counts only when no window was captured. A clip
    /// is a view of its own beside a picture of the same window.
    public static func kept(_ captures: [Capture]) -> [Capture] {
        let files = captures.last?.isFile == true
        let sameKind = captures.filter { $0.isFile == files }
        var views = sameKind.filter { !isPartOfScreen($0.target) }
        if views.contains(where: { ["screenshot", RecordVideoTool.name].contains($0.tool) && !isWholeScreen($0) }) {
            views.removeAll { isWholeScreen($0) }
        }
        return newest(views.isEmpty ? sameKind : views, limit: limit)
    }

    /// Whether a capture may go on a card that nobody asked for, as a picture of `change`. The agent takes pictures for many
    /// reasons: of a page it read something up on, of a window of the user's, of their phone. So this says yes only where the
    /// work comes up, and a wrong no costs an offer at most. (What the user asked for with a click isn't held to it. Which
    /// picture files count, the app knows: the ones made meanwhile.)
    public static func shows(_ change: VisualWork.Change, in capture: Capture) -> Bool {
        if capture.isFile { return true }
        if capture.tool.hasPrefix("browser_") {
            // A page from this Mac or its network. (A web build of a game or a Flutter app is one too, which its files don't
            // say. Those of a Mac or phone app do say that it isn't.)
            let onlyNative = !change.files.isEmpty && change.files.allSatisfy { isKind($0, nativeOnly) }
            return !onlyNative && BrowserURLs.isNearby(address(of: capture))
        }
        if capture.tool.hasPrefix("device_") {
            guard !change.files.isEmpty else { return change.surface == .device }
            return change.files.contains { !isKind($0, documents) || isAsset($0) }
        }
        // The Mac's screen: a window by its name, and not whatever else is open.
        return !isWholeScreen(capture) && !isPartOfScreen(capture.target)
    }

    private static func isKind(_ path: String, _ extensions: Set<String>) -> Bool {
        extensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A picture that belongs to an app: its icon, a sprite.
    private static func isAsset(_ path: String) -> Bool {
        let lower = path.lowercased()
        return [".xcassets/", "/res/", "/assets/"].contains { lower.contains($0) }
    }

    /// What only a Mac, a phone or a tablet shows.
    private static let nativeOnly: Set<String> = ["swift", "storyboard", "xib", "m", "mm", "kt", "java"]
    /// Pictures and documents, which are opened by themselves and not in an app that is being made.
    private static let documents: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "avif", "heic", "icns", "ico", "bmp", "tiff", "svg", "psd", "ai", "eps",
        "pdf", "pptx", "potx", "odp", "key", "docx", "mp4", "mov", "webm", "m4v",
    ]

    /// What the captures are of, for the card: a page's address, a window, a device, a file. Nil without captures.
    public static func subject(of captures: [Capture]) -> String? {
        var names: [String] = []
        for capture in captures {
            let name = label(capture)
            if !names.contains(name) { names.append(name) }
        }
        return names.isEmpty ? nil : names.joined(separator: ", ")
    }

    private static func label(_ capture: Capture) -> String {
        let target = capture.target.trimmingCharacters(in: .whitespacesAndNewlines)
        if capture.isFile { return (target as NSString).lastPathComponent }
        if capture.tool.hasPrefix("browser_") { return page(target, numbered: capture.tool == "browser_batch") }
        if capture.tool.hasPrefix("device_") { return ["", "current"].contains(target) || target.hasPrefix("device_") ? "the device" : target }
        if isPartOfScreen(target) { return "a part of the screen" }
        return target.isEmpty || target == capture.tool ? "the screen" : target
    }

    /// A page by its address, as short as it can be: "localhost:3000/cart", "index.html" for a file.
    /// `numbered`: the picture's number in its batch comes after the address.
    private static func page(_ target: String, numbered: Bool) -> String {
        var address = numbered ? withoutNumber(target) : target
        // Where going back or forward, or to another tab, led isn't known.
        if ["back#", "forward#", "tab#"].contains(where: { address.hasPrefix($0) }) { return "a web page" }
        if address.hasPrefix("file://") { return (address as NSString).lastPathComponent }
        for scheme in ["https://", "http://"] where address.hasPrefix(scheme) { address.removeFirst(scheme.count) }
        while address.hasSuffix("/") { address.removeLast() }
        // (No address at all: the browser was on the page already.)
        guard address.hasPrefix("localhost") || address.contains(where: { ".:/".contains($0) }) else { return "a web page" }
        return address.count > 60 ? String(address.prefix(59)) + "…" : address
    }

    private static func address(of capture: Capture) -> String {
        capture.tool == BrowserCatalog.batch ? withoutNumber(capture.target) : capture.target
    }

    private static func withoutNumber(_ target: String) -> String {
        target.lastIndex(of: "#").map { String(target[..<$0]) } ?? target
    }

    /// The pictures of `kept`.
    public static func keep(_ captures: [Capture]) -> [MessageAttachment] {
        kept(captures).filter { $0.clip == nil }.map(\.picture)
    }

    /// Whether a capture is of the whole screen: a screen tool given neither a window nor an area, which leaves its own
    /// name as the target.
    private static func isWholeScreen(_ capture: Capture) -> Bool {
        ["screenshot", "screen_watch"].contains(capture.tool)
            && (capture.target.isEmpty || capture.target == capture.tool)
    }

    /// Whether a capture's target is an area of the screen ("100, 200, 800, 600").
    static func isPartOfScreen(_ target: String) -> Bool {
        let parts = target.split(separator: ",", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Double($0.trimmingCharacters(in: .whitespaces)) != nil }
    }
}
