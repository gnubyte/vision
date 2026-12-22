import Foundation

// MARK: - Work you can look at
//
// When a `/goal` finishes, Vision offers a screenshot of the result if there is anything to look at. This decides
// whether there is, from what the goal did rather than by asking a model: the files it changed (a page, a view, a
// scene, a picture), what it used to look at its work (a window, a web page, a phone), and, last, the goal's own
// words. A wrong yes costs one line above the composer; a wrong no only means nobody offers.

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
                switch names.count {
                case 0: "This goal changed something you can see."
                case 1: "This goal changed \(names[0])."
                case 2: "This goal changed \(names[0]) and \(names[1])."
                default: "This goal changed \(names[0]) and \(names.count - 1) other files that affect what you see."
                }
            case .looked(let surface): "This goal worked with \(surface.rawValue)."
            case .described: "This goal was about something you can see."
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
        var names: [String] = []
        for path in files where isVisual(path: path, roots: roots, contents: contents) {
            let name = (path as NSString).lastPathComponent
            if !names.contains(name) { names.append(name) }
        }
        if !names.isEmpty { return .files(names) }
        // The one it used last says best what the result is.
        if let seen = tools.reversed().lazy.compactMap({ surface(of: $0) }).first { return .looked(seen) }
        return describesSomethingVisible(goal) ? .described : nil
    }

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

    /// The finished files in `root` that were written at or after `start`: what a script drew, rendered or exported,
    /// which no tool call names. Absolute paths, the newest `limit` of them, the oldest change first. Tests and the
    /// folders of dependencies and build products are left out, and the look around is bounded (`walkEntries`,
    /// `walkSeconds`): it is only for an offer. Reads the disk, so not for the main thread.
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
        case "screenshot", "screen_watch", "ui_tree", "mouse", "keyboard", "focus_app": .screen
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
}

// MARK: - The screenshot of a finished goal

/// The agent's instructions for showing the finished work, and which of its captures to keep.
///
/// The agent takes the picture rather than the app, because only it knows how to bring the result up: the page may
/// need its server, the game its engine, the app a build. The user's click asks for exactly this, so the run may look
/// at the screen without asking again.
public enum GoalScreenshot {
    /// The user's bubble in the chat.
    public static let prompt = "📸 Take a screenshot of the finished work"

    /// The most pictures one card keeps.
    public static let limit = 4

    /// Which ways of taking a picture the chat has.
    public struct Means: Hashable, Sendable {
        /// The Mac's own screen (`screenshot`, `view_image`).
        public var screen: Bool
        /// The user's browser (`browser_screenshot`).
        public var browser: Bool
        /// A simulator, emulator or phone (`device_screenshot`).
        public var device: Bool
        public var any: Bool { screen || browser || device }

        public init(screen: Bool, browser: Bool, device: Bool) {
            self.screen = screen
            self.browser = browser
            self.device = device
        }
    }

    public static func request(goal: String, means: Means) -> String {
        var ways: [String] = []
        if means.browser { ways.append("- A web page: open it in the browser and use `browser_screenshot`.") }
        if means.device { ways.append("- A phone or tablet app: run it on its simulator, emulator or device and use `device_screenshot`.") }
        if means.screen {
            ways.append("- An app or a game: run it and use `screenshot` with `window` set to its name, so nothing else on the screen is in the picture.")
            ways.append("- A picture file you made (an icon, a chart, a render): use `view_image` on it.")
        }
        return """
        The goal below is finished, and the user clicked "Take Screenshot" to see the result. Their click allows you \
        to capture it.

        FINISHED GOAL: \(goal)

        Bring the finished work up the way a user would see it, starting whatever it needs if it isn't running, and \
        capture it:
        \(ways.joined(separator: "\n"))

        Look at each capture. If it is blank, still loading, covered by something or not the finished work, put that \
        right and capture it again. The user gets the newest capture of each window, page address or device, up to \
        \(limit) in all, so leave each one showing the work at its best. One is usually enough. Capture the whole \
        window or what the tab shows, not a part of the screen and not a full-length page. Take the pictures \
        yourself, not through a subagent: only your own reach the user.

        Change none of the work itself. If the picture shows something wrong, say so and leave it for the user to \
        decide. Stop anything you started only for this. Then say in one or two sentences what the picture shows. If \
        there is no way to show the work, say why in one sentence.
        """
    }

    /// One capture the run made.
    public struct Capture: Sendable {
        public var tool: String
        /// What it was of: a window's name, a part of the screen ("x,y,w,h"), a page's address, a device, a file.
        public var target: String
        public var picture: MessageAttachment

        public init(tool: String, target: String, picture: MessageAttachment) {
            self.tool = tool
            self.target = target
            self.picture = picture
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
    /// up, and shows the rest of the user's desktop: it counts only when no window was captured.
    public static func keep(_ captures: [Capture]) -> [MessageAttachment] {
        let files = captures.last?.tool == "view_image"
        let sameKind = captures.filter { ($0.tool == "view_image") == files }
        var views = sameKind.filter { !isPartOfScreen($0.target) }
        if views.contains(where: { $0.tool == "screenshot" && !isWholeScreen($0) }) {
            views.removeAll { isWholeScreen($0) }
        }
        return newest(views.isEmpty ? sameKind : views, limit: limit).map(\.picture)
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
