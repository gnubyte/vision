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
    ///   - contents: the start of a file's text, for source files whose name alone doesn't say (nil: can't be read).
    public static func reason(goal: String, files: [String], tools: [String],
                              contents: (String) -> String?) -> Reason? {
        var names: [String] = []
        for path in files where isVisual(path: path, contents: contents) {
            let name = (path as NSString).lastPathComponent
            if !names.contains(name) { names.append(name) }
        }
        if !names.isEmpty { return .files(names) }
        // The one it used last says best what the result is.
        if let seen = tools.reversed().lazy.compactMap({ surface(of: $0) }).first { return .looked(seen) }
        return describesSomethingVisible(goal) ? .described : nil
    }

    // MARK: Files

    /// Whether changing the file changes what someone sees.
    public static func isVisual(path: String, contents: (String) -> String?) -> Bool {
        let lower = path.lowercased()
        guard !isTest(lower) else { return false }
        if lower.contains(".xcassets/") || lower.contains("/res/layout") || lower.contains("/res/drawable") { return true }
        let ext = (lower as NSString).pathExtension
        if visualExtensions.contains(ext) { return true }
        guard let signs = markers[ext], let text = contents(path) else { return false }
        return signs.contains { text.contains($0) }
    }

    /// Tests are about the interface without being one. (`path` in lower case.)
    private static func isTest(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        if parts.dropLast().contains(where: { $0.hasSuffix("tests") || $0 == "test" || $0 == "spec" || $0 == "__tests__" }) {
            return true
        }
        guard let name = parts.last else { return false }
        if name.contains(".test.") || name.contains(".spec.") || name.hasPrefix("test_") { return true }
        let base = (String(name) as NSString).deletingPathExtension
        return base.hasSuffix("tests") || base.hasSuffix("_test")
    }

    /// Kinds of file that are always something to look at: pages and styles, interface files, game scenes and
    /// shaders, pictures and 3D models.
    private static let visualExtensions: Set<String> = [
        "html", "htm", "css", "scss", "sass", "less", "jsx", "tsx", "vue", "svelte", "astro",
        "ejs", "hbs", "pug", "erb", "cshtml", "razor",
        "storyboard", "xib", "xaml", "axaml", "qml", "glade", "kv", "uxml", "uss",
        "tscn", "scn", "gd", "gdshader", "shader", "glsl", "hlsl", "unity", "prefab",
        "svg", "png", "jpg", "jpeg", "gif", "webp", "heic", "icns", "ico", "bmp", "tiff",
        "gltf", "glb", "blend", "fbx", "stl", "usdz",
    ]

    /// Source files that may or may not draw anything: what in their text says they do.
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
                   "import seaborn", "dearpygui"],
            "cs": ["using UnityEngine", "System.Windows", "Microsoft.Maui", "Avalonia"],
            "c": native, "cc": native, "cpp": native, "h": native, "hpp": native,
            "m": ["<UIKit/", "<AppKit/", "<Cocoa/"], "mm": ["<UIKit/", "<AppKit/", "<Cocoa/"],
            "rs": ["egui", "eframe", "bevy", "iced", "winit", "ratatui"],
            "go": ["fyne.io", "ebiten", "gioui.org"],
            "lua": ["love.graphics"],
        ]
    }()

    // MARK: Tools

    /// What using a tool says the work was on. Reading a web page isn't in it (looking something up is not the
    /// result); taking a picture of one is.
    static func surface(of tool: String) -> Surface? {
        switch tool {
        case "screenshot", "screen_watch", "ui_tree", "mouse", "keyboard", "focus_app": .screen
        case "browser_screenshot": .web
        case "device_launch", "device_screenshot", "device_ui", "device_tap", "device_swipe", "device_type": .device
        default: nil
        }
    }

    // MARK: Words

    /// Words that are nearly always about something visible. "Window", "page", "design" and "graph" on their own are
    /// not here: a context window, a page of results, a schema's design and a dependency graph have nothing to show.
    private static let words: String = {
        let any = [
            "ui", "gui", "ux", "user interface", "screenshots?", "buttons?", "modals?", "pop-?ups?", "dialogs?", "toolbars?",
            "sidebars?", "tooltips?", "drop-?downs?", "web ?pages?", "web ?sites?",
            "(?:home|landing|login|settings|sign-?up) ?(?:pages?|screens?)", "css", "style ?sheets?", "layouts?",
            "(?:dark|light) mode", "animations?", "sprites?", "shaders?", "icons?", "logos?", "wallpapers?", "posters?",
            "mock-?ups?", "wireframes?", "dashboards?", "charts?", "colou?r schemes?", "fonts?", "games?",
            "visual(?:ly|s)?", "graphical", "graphics",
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
    /// nothing whole was captured.
    public static func keep(_ captures: [Capture]) -> [MessageAttachment] {
        let files = captures.last?.tool == "view_image"
        let sameKind = captures.filter { ($0.tool == "view_image") == files }
        let whole = sameKind.filter { !isPartOfScreen($0.target) }
        return newest(whole.isEmpty ? sameKind : whole, limit: limit).map(\.picture)
    }

    /// Whether a capture's target is an area of the screen ("100, 200, 800, 600").
    static func isPartOfScreen(_ target: String) -> Bool {
        let parts = target.split(separator: ",", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { Double($0.trimmingCharacters(in: .whitespaces)) != nil }
    }
}
