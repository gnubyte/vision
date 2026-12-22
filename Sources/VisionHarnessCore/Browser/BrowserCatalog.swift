import Foundation

// MARK: - The browser tools, as models see them
//
// Ported from Ludworks Browser (desktop/src/main/agent/tools.js), the user's own browser, by way of Vision for Windows:
// the same names, arguments and result shapes, so one vocabulary works whether the agent drives the pane beside the chat
// or the user's real Ludworks Browser. Descriptions are kept short: every request carries them.

/// One browser tool: its name, what it is for, its JSON Schema properties and which of them are required.
public struct BrowserToolDef: Sendable {
    public let name: String
    public let title: String
    public let description: String
    public let properties: [String: JSONValue]
    public let required: [String]
    public let readOnly: Bool
    public let timeoutSeconds: Int

    /// The JSON Schema of the arguments.
    public var schema: JSONValue {
        var fields: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { fields["required"] = .array(required.map { JSONValue.string($0) }) }
        return .object(fields)
    }

    /// The OpenAI-shape spec sent to the model.
    public var spec: ToolSpec {
        ToolSpec(name: name, description: description, parameters: schema.serialized())
    }
}

/// An argument the tool can't use: the message says which and why ("tab must be a number.").
public struct BrowserArgError: Error, Sendable, Equatable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}

public enum BrowserCatalog {
    public static let navigate = "browser_navigate"
    public static let snapshot = "browser_snapshot"
    public static let find = "browser_find"
    public static let read = "browser_read"
    public static let click = "browser_click"
    public static let type = "browser_type"
    public static let fillForm = "browser_fill_form"
    public static let selectOption = "browser_select_option"
    public static let pressKey = "browser_press_key"
    public static let hover = "browser_hover"
    public static let scroll = "browser_scroll"
    public static let drag = "browser_drag"
    public static let screenshot = "browser_screenshot"
    public static let waitFor = "browser_wait_for"
    public static let evaluate = "browser_evaluate"
    public static let console = "browser_console_messages"
    public static let network = "browser_network_requests"
    public static let handleDialog = "browser_handle_dialog"
    public static let fileUpload = "browser_file_upload"
    public static let fillLogin = "browser_fill_login"
    public static let tabs = "browser_tabs"
    public static let downloads = "browser_downloads"
    public static let resize = "browser_resize"
    public static let batch = "browser_batch"

    // MARK: Schema pieces

    static func property(_ type: String, _ description: String? = nil) -> JSONValue {
        var fields: [String: JSONValue] = ["type": .string(type)]
        if let description { fields["description"] = .string(description) }
        return .object(fields)
    }

    static func choice(_ description: String, _ values: [String]) -> JSONValue {
        .object(["type": "string", "enum": .array(values.map { JSONValue.string($0) }), "description": .string(description)])
    }

    static func strings(_ description: String, _ values: [String]? = nil) -> JSONValue {
        var items: [String: JSONValue] = ["type": "string"]
        if let values { items["enum"] = .array(values.map { JSONValue.string($0) }) }
        return .object(["type": "array", "items": .object(items), "description": .string(description)])
    }

    static let tab = property("integer", "Tab id (from browser_tabs). Default: your current tab.")
    static let ref = property("string", "Element ref from the latest snapshot, e.g. \"e12\".")
    static let snap = property("boolean", "Also return an interactive snapshot of the page after the action.")
    static let x = property("number", "x in pixels of the latest screenshot (instead of ref).")
    static let y = property("number", "y in pixels of the latest screenshot (instead of ref).")

    static func def(_ name: String, _ title: String, _ description: String, _ properties: [String: JSONValue],
                    required: [String] = [], readOnly: Bool = false, timeout: Int = 60) -> BrowserToolDef {
        BrowserToolDef(name: name, title: title, description: description, properties: properties,
                       required: required, readOnly: readOnly, timeoutSeconds: timeout)
    }

    // MARK: The tools

    /// Every tool, most used first (the order Ludworks Browser lists them in).
    public static let all: [BrowserToolDef] = [
        def(navigate, "Open a page",
            "Open a URL in your current tab (one is created on first use), or go back / forward / reload. Waits for the page to load and returns its title, final URL and an interactive snapshot.",
            ["url": property("string", "URL to open (https:// is added when missing), or \"back\", \"forward\", \"reload\"."),
             "tab": tab,
             "new_tab": property("boolean", "Open in a new tab, which becomes your current tab."),
             "wait": choice("What to wait for (default load).", ["load", "domcontentloaded", "networkidle", "none"]),
             "snapshot": property("boolean", "Include the interactive snapshot (default true).")],
            required: ["url"], timeout: 90),
        def(snapshot, "Page snapshot",
            "Accessibility snapshot of the page as an indented list: roles, names, values and states. Elements you can act on carry [ref=eN]. filter=interactive lists only actionable elements (plus headings). Long pages are cut: continue with offset, or narrow with ref.",
            ["tab": tab,
             "filter": choice("all (default) or interactive.", ["all", "interactive"]),
             "ref": property("string", "Only this element and what is inside it."),
             "max_chars": property("integer", "Size limit of the answer (default 12000)."),
             "offset": property("integer", "Start at this line (from the note at the end of a cut snapshot).")],
            readOnly: true),
        def(find, "Find elements",
            "Find elements by what they say or are (words matched against roles, names, values and link URLs; all words must match). Returns their snapshot lines with refs — quicker than a full snapshot on big pages.",
            ["query": property("string", "For example: \"sign in button\", \"email\", \"price\"."),
             "tab": tab,
             "limit": property("integer", "Maximum matches (default 20).")],
            required: ["query"], readOnly: true),
        def(read, "Read page text",
            "The readable text of the page (the main content first, like reader mode; headings as #, links as [text](url)). Best for articles, docs and search results. Long pages: continue with offset.",
            ["tab": tab,
             "ref": property("string", "Only the text inside this element."),
             "max_chars": property("integer", "Size limit (default 20000)."),
             "offset": property("integer", "Character offset to continue from."),
             "links": property("boolean", "Include link URLs (default true).")],
            readOnly: true),
        def(click, "Click",
            "Click an element by ref (preferred) or at x,y. Scrolls it into view and uses real mouse input. Says what happened: navigation, a new tab, a dialog, a download.",
            ["ref": ref, "x": x, "y": y,
             "button": choice("Default left.", ["left", "right", "middle"]),
             "double": property("boolean", "Double-click."),
             "modifiers": strings("Keys held during the click.", ["Alt", "Control", "Meta", "Shift"]),
             "force": property("boolean", "Click even when another element covers it."),
             "tab": tab, "snapshot": snap]),
        def(type, "Type text",
            "Type text into a field (ref), or into the focused element without a ref. Replaces what the field holds unless clear=false. submit=true presses Enter afterwards. slowly=true types key by key, for pages that react to each keystroke.",
            ["ref": ref,
             "text": property("string", "The text to type."),
             "clear": property("boolean", "Replace the current content (default true)."),
             "submit": property("boolean", "Press Enter afterwards."),
             "slowly": property("boolean", "One key at a time."),
             "tab": tab, "snapshot": snap],
            required: ["text"]),
        def(fillForm, "Fill a form",
            "Fill several fields in one call: text fields and areas, checkboxes and radio buttons (true/false), selects (option label or value), date/number inputs, and file inputs (local file paths).",
            ["fields": .object([
                "type": "array",
                "description": "The fields, in order.",
                "items": .object([
                    "type": "object",
                    "properties": .object([
                        "ref": property("string"),
                        "value": .object(["description": "Text, true/false, an option, or file path(s)."]),
                    ]),
                    "required": ["ref", "value"],
                ]),
             ]),
             "tab": tab, "snapshot": snap],
            required: ["fields"]),
        def(selectOption, "Choose an option",
            "Choose option(s) in a select or listbox by label or value.",
            ["ref": ref,
             "values": strings("Option labels or values (several for a multi-select)."),
             "tab": tab, "snapshot": snap],
            required: ["ref", "values"]),
        def(pressKey, "Press a key",
            "Press a key or shortcut in the page: Enter, Escape, Tab, ArrowDown, PageDown, Backspace, Control+A, Shift+Tab, a character… Focuses ref first when given.",
            ["key": property("string", "Key or chord, e.g. \"Enter\", \"Control+Shift+K\"."),
             "ref": ref,
             "repeat": property("integer", "Press it this many times (default 1)."),
             "tab": tab, "snapshot": snap],
            required: ["key"]),
        def(hover, "Hover",
            "Move the mouse over an element (ref) or to x,y — opens hover menus and tooltips.",
            ["ref": ref, "x": x, "y": y, "tab": tab, "snapshot": snap]),
        def(scroll, "Scroll",
            "Scroll the page — or inside the scrollable element ref — up, down, left or right, or to the top/bottom. With only a ref, scrolls that element into view.",
            ["direction": .object(["type": "string", "enum": ["up", "down", "left", "right"]]),
             "amount": property("number", "Pixels (default: most of the visible height or width)."),
             "to": choice("Jump to the top or bottom.", ["top", "bottom"]),
             "ref": ref, "tab": tab, "snapshot": snap]),
        def(drag, "Drag and drop",
            "Drag from one element or point to another with real mouse input.",
            ["from_ref": property("string"), "from_x": property("number"), "from_y": property("number"),
             "to_ref": property("string"), "to_x": property("number"), "to_y": property("number"),
             "tab": tab, "snapshot": snap]),
        def(screenshot, "Screenshot",
            "Screenshot of what the tab shows (or full_page, or one element). Its pixels are the x/y coordinates other tools take. annotate=true labels the interactive elements with their refs.",
            ["tab": tab,
             "full_page": property("boolean", "The whole scrollable page."),
             "ref": property("string", "Only this element."),
             "annotate": property("boolean", "Draw each interactive element's ref on the image."),
             "format": choice("Default png (jpeg for full pages).", ["png", "jpeg"])],
            readOnly: true),
        def(waitFor, "Wait",
            "Wait until text appears or disappears, an element matching a CSS selector shows up, the URL matches, the network goes quiet — or for a number of seconds.",
            ["text": property("string", "Text that must appear."),
             "text_gone": property("string", "Text that must disappear."),
             "selector": property("string", "CSS selector of a visible element that must appear."),
             "url": property("string", "Part of the URL to wait for (or /regex/)."),
             "network_idle": property("boolean", "Wait for no network activity for 500 ms."),
             "time": property("number", "Seconds to wait (alone or after the conditions)."),
             "timeout": property("number", "Give up after this many seconds (default 15, max 120)."),
             "tab": tab],
            readOnly: true, timeout: 150),
        def(evaluate, "Run JavaScript",
            "Run JavaScript in the page and return its result as JSON: an expression, or a function such as \"() => document.title\" or \"(el) => el.textContent\" (it gets the ref element). Promises are awaited. Prefer the other tools for clicking and typing.",
            ["script": property("string", "Expression or function source."),
             "ref": property("string", "Element passed to the function."),
             "tab": tab],
            required: ["script"]),
        def(console, "Console messages",
            "Console messages and uncaught errors of the page, newest last (since your last call unless all=true).",
            ["level": choice("Default all.", ["all", "error", "warning"]),
             "all": property("boolean", "Everything kept for the tab (last 300), not just new messages."),
             "tab": tab],
            readOnly: true),
        def(network, "Network requests",
            "Requests the page made: method, URL, status, type and failures (since your last call unless all=true).",
            ["filter": property("string", "Only URLs containing this text."),
             "failed": property("boolean", "Only failed requests and HTTP errors (status ≥ 400)."),
             "all": property("boolean", "Everything kept for the tab (last 500)."),
             "tab": tab],
            readOnly: true),
        def(handleDialog, "Answer a dialog",
            "Accept or dismiss the JavaScript dialog (alert, confirm, prompt, leave-page) open in the tab.",
            ["accept": property("boolean", "true = OK, false = Cancel."),
             "prompt_text": property("string", "Text to answer a prompt() with."),
             "tab": tab],
            required: ["accept"]),
        def(fileUpload, "Upload files",
            "Choose local files for a file input (its ref, or the button that opens the file chooser).",
            ["ref": ref,
             "paths": strings("Absolute paths of the files."),
             "tab": tab, "snapshot": snap],
            required: ["ref", "paths"]),
        def(fillLogin, "Sign in with a saved password",
            "Fill the page's sign-in form with a login saved in the user's Ludworks password vault. The browser fills the username, password and one-time code itself — you never see them. The user is asked first. Then submit the form (e.g. click the sign-in button).",
            ["username": property("string", "Which saved account to use when there are several."), "tab": tab]),
        def(tabs, "Tabs",
            "List your tabs, open one (url), make one your current tab (select), or close one or all of them. action=share asks the user to share the tab they are looking at with you.",
            ["action": choice("Default list.", ["list", "new", "select", "close", "close_all", "share"]),
             "tab": property("integer", "The tab for select / close."),
             "url": property("string", "For new: the page to open.")]),
        def(downloads, "Downloads",
            "Files your tabs downloaded: name, state, size and where they were saved.",
            [:], readOnly: true),
        def(resize, "Resize the viewport",
            "Set the size of your window's page area in CSS pixels (to test layouts at phone or desktop widths).",
            ["width": property("integer"), "height": property("integer"), "tab": tab],
            required: ["width", "height"]),
        def(batch, "Several steps at once",
            "Run several browser tools in order in one call, e.g. fill fields, click, wait, screenshot. Stops at the first error unless continue_on_error=true. Returns every result.",
            ["actions": .object([
                "type": "array",
                "description": "Steps: {\"tool\": \"browser_click\", \"args\": {\"ref\": \"e12\"}}.",
                "items": .object([
                    "type": "object",
                    "properties": .object(["tool": property("string"), "args": property("object")]),
                    "required": ["tool"],
                ]),
             ]),
             "continue_on_error": property("boolean")],
            required: ["actions"], timeout: 300),
    ]

    public static let names: [String] = all.map(\.name)

    public static func get(_ name: String) -> BrowserToolDef? {
        all.first { $0.name == name }
    }

    public static func isBrowserTool(_ name: String) -> Bool {
        names.contains(name)
    }

    /// The tool's name, also for the shorthand without the prefix ("navigate" for browser_navigate); nil when there is no
    /// such tool.
    public static func canonical(_ name: String?) -> String? {
        let trimmed = (name ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if names.contains(trimmed) { return trimmed }
        return names.contains("browser_" + trimmed) ? "browser_" + trimmed : nil
    }

    // MARK: Where a call leads

    /// The page a call opens, as the agent gave it ("http://localhost:3000", "back"): the last one, for several steps in one
    /// call. Nil when it opens none.
    static func opens(_ tool: String, _ arguments: JSONString) -> String? {
        opens(tool, JSONArgs.dictionary(arguments))
    }

    private static func opens(_ tool: String, _ args: [String: Any]) -> String? {
        guard let name = canonical(tool) else { return nil }
        switch name {
        case navigate, tabs:
            return args["url"] as? String
        case batch:
            for step in (list(args["actions"]) ?? []).reversed() {
                guard let step = step as? [String: Any], let tool = step["tool"] as? String, canonical(tool) != batch else { continue }
                var given = step["args"] as? [String: Any]
                if given == nil, let text = step["args"] as? String { given = JSONArgs.dictionary(JSONString(text)) }
                if let url = opens(tool, given ?? [:]) { return url }
            }
            return nil
        default:
            return nil
        }
    }

    /// A list, also when it was sent as text.
    private static func list(_ value: Any?) -> [Any]? {
        if let array = value as? [Any] { return array }
        guard let text = value as? String else { return nil }
        return (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any]
    }

    // MARK: Arguments

    /// The arguments converted to the tool's schema. Models differ: some send typed JSON, some send every value as a
    /// string ("3", "true", a JSON array as text). Empty strings mean "not given" and unknown keys are ignored.
    public static func coerce(_ name: String, _ args: [String: JSONValue]) throws -> BrowserArgs {
        guard let def = get(name) else { throw BrowserArgError("Unknown tool \(name).") }
        var output: [String: JSONValue] = [:]
        for key in def.properties.keys.sorted() {
            guard let schema = def.properties[key], let value = args[key], !value.isNull else { continue }
            if case .string(let text) = value, text.isEmpty { continue }
            output[key] = try coerceValue(value, schema: schema, key: key)
        }
        for key in def.required where output[key] == nil {
            throw BrowserArgError("\(key) is required.")
        }
        return BrowserArgs(output)
    }

    static func coerceValue(_ value: JSONValue, schema: JSONValue, key: String) throws -> JSONValue {
        let type = schema["type"]?.string
        switch type {
        case "integer", "number":
            var number: Double
            switch value {
            case .number(let n):
                number = n
            case .string(let text):
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, let parsed = Double(trimmed) else { throw BrowserArgError("\(key) must be a number.") }
                number = parsed
            default:
                throw BrowserArgError("\(key) must be a number.")
            }
            guard number.isFinite else { throw BrowserArgError("\(key) must be a number.") }
            if type == "integer" { number = number.rounded(.towardZero) }
            return .number(number)
        case "boolean":
            if case .bool(let flag) = value { return .bool(flag) }
            let text: String
            if case .string(let raw) = value { text = raw } else { text = value.serialized() }
            switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "true", "1", "yes", "on": return .bool(true)
            case "false", "0", "no", "off": return .bool(false)
            default: throw BrowserArgError("\(key) must be true or false.")
            }
        case "string":
            let text: String
            switch value {
            case .string(let raw): text = raw
            case .number(let n): text = numberText(n)
            case .bool(let flag): text = flag ? "true" : "false"
            default: throw BrowserArgError("\(key) must be text.")
            }
            if let choices = schema["enum"]?.array?.compactMap(\.string) {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let hit = choices.first(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else {
                    throw BrowserArgError("\(key) must be one of: \(choices.joined(separator: ", ")).")
                }
                return .string(hit)
            }
            return .string(text)
        case "array":
            return try coerceArray(value, schema: schema, key: key)
        case "object":
            switch value {
            case .object(let fields): return .object(fields)
            case .string(let text): return .object(try parseObject(text, key: key))
            default: throw BrowserArgError("\(key) must be an object.")
            }
        default:
            return value
        }
    }

    static func coerceArray(_ value: JSONValue, schema: JSONValue, key: String) throws -> JSONValue {
        let items = schema["items"]
        let itemType = items?["type"]?.string
        var array: [JSONValue]
        switch value {
        case .array(let list):
            array = list
        case .string(let text):
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("[") {
                guard let parsed = JSONValue(parsing: trimmed), case .array(let list) = parsed else {
                    throw BrowserArgError("\(key) must be a JSON array.")
                }
                array = list
            } else if itemType == "string" {
                // Shorthand: "a,b" or a single value. Modifiers may be written "Control+Shift".
                let separators: Set<Character> = items?["enum"] != nil ? [",", "+"] : [","]
                array = trimmed.split(whereSeparator: { separators.contains($0) })
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .map { JSONValue.string($0) }
            } else {
                throw BrowserArgError("\(key) must be a JSON array.")
            }
        default:
            array = [value]
        }
        guard array.count <= 500 else { throw BrowserArgError("\(key) has too many items.") }
        var output: [JSONValue] = []
        for (index, item) in array.enumerated() {
            let itemKey = "\(key)[\(index)]"
            if itemType == "string" {
                if item.isNull { throw BrowserArgError("\(itemKey) must be text.") }
                output.append(try coerceValue(item, schema: items ?? .null, key: itemKey))
            } else if itemType == "object" {
                let fields: [String: JSONValue]
                switch item {
                case .object(let object): fields = object
                case .string(let text): fields = try parseObject(text, key: itemKey)
                default: throw BrowserArgError("\(itemKey) must be an object.")
                }
                for name in items?["required"]?.array?.compactMap(\.string) ?? [] {
                    let given = fields[name] ?? .null
                    if given.isNull || given == .string("") { throw BrowserArgError("\(itemKey).\(name) is required.") }
                }
                output.append(.object(fields))
            } else {
                output.append(item)
            }
        }
        return .array(output)
    }

    static func parseObject(_ text: String, key: String) throws -> [String: JSONValue] {
        guard let parsed = JSONValue(parsing: text), case .object(let fields) = parsed else {
            throw BrowserArgError("\(key) must be a JSON object.")
        }
        return fields
    }

    /// A number as JSON writes it: 3, 2.5.
    static func numberText(_ value: Double) -> String {
        if value.rounded() == value, abs(value) < 1e15 { return String(Int64(value)) }
        return String(value)
    }
}

/// Coerced arguments of one call (see `BrowserCatalog.coerce`), with typed readers.
public struct BrowserArgs: Sendable, Equatable {
    public var values: [String: JSONValue]

    public init(_ values: [String: JSONValue] = [:]) {
        self.values = values
    }

    public subscript(key: String) -> JSONValue? { values[key] }

    public func str(_ key: String) -> String? { values[key]?.string }

    public func bool(_ key: String) -> Bool? { values[key]?.bool }

    public func flag(_ key: String) -> Bool { bool(key) == true }

    public func num(_ key: String) -> Double? { values[key]?.double }

    public func int(_ key: String) -> Int? {
        guard let value = num(key), value.isFinite else { return nil }
        return Int(max(-1e12, min(1e12, value.rounded(.towardZero))))
    }

    public func strings(_ key: String) -> [String] {
        guard let list = values[key]?.array else { return [] }
        return list.map { $0.string ?? $0.serialized() }
    }

    /// The arguments as one JSON object (what Ludworks Browser is sent).
    public var json: JSONValue { .object(values) }
}
