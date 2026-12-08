import Foundation

// MARK: - Page snapshots for agents
//
// The page's elements as a compact indented outline, the format Ludworks Browser (desktop/src/main/agent/snapshot.js)
// writes, so a model reads the same thing in either browser:
//
//   - heading "Sign in" [level=1] [ref=e4]
//   - textbox "Email" [required] [ref=e7] value="ada@example.com"
//   - button "Continue" [ref=e9]
//   - link "Forgot password?" [ref=e11] → /reset
//
// Ludworks Browser reads Chromium's accessibility tree. A WKWebView has none to read, so the pane's script
// (`BrowserScripts.agent`) builds the same kind of tree from the page itself — roles, names, values and states — and this
// file turns it into the outline exactly as snapshot.js does. Refs are stable per element for the life of its document,
// and never reused after a navigation, so a stale ref fails instead of hitting another element.

/// The states snapshot lines show (`[checked]`, `[disabled]`…), plus what the outline needs to know about an element.
public struct BrowserAXProps: Sendable, Equatable {
    public var level: Int?
    /// "true", "false" or "mixed".
    public var checked: String?
    public var pressed: String?
    public var selected = false
    public var expanded: Bool?
    public var disabled = false
    public var readonly = false
    public var required = false
    public var invalid = false
    public var modal = false
    public var focused = false
    public var url: String?
    public var focusable = false
    /// Not a control by its role, but it takes clicks (an onclick handler, a pointer cursor).
    public var clickable = false
    public var password = false
    public var valuetext: String?

    public init() {}

    public init(json: JSONValue) {
        level = json["level"]?.int
        checked = Self.state(json["checked"])
        pressed = Self.state(json["pressed"])
        selected = json["selected"]?.bool ?? false
        expanded = json["expanded"]?.bool
        disabled = json["disabled"]?.bool ?? false
        readonly = json["readonly"]?.bool ?? false
        required = json["required"]?.bool ?? false
        invalid = json["invalid"]?.bool ?? false
        modal = json["modal"]?.bool ?? false
        focused = json["focused"]?.bool ?? false
        url = json["url"]?.string
        focusable = json["focusable"]?.bool ?? false
        clickable = json["clickable"]?.bool ?? false
        password = json["password"]?.bool ?? false
        valuetext = json["valuetext"]?.string
    }

    static func state(_ value: JSONValue?) -> String? {
        switch value {
        case .bool(let flag)?: return flag ? "true" : "false"
        case .string(let text)?: return text
        default: return nil
        }
    }
}

/// One node of the page's tree, as the pane's script reports it (role names as Chromium's accessibility tree has them).
public struct BrowserAXNode: Sendable, Equatable {
    public var role: String
    public var name = ""
    public var description = ""
    public var value: String?
    /// The script's number for the element (nil for text), which a ref stands for.
    public var nid: Int?
    public var ignored = false
    public var props = BrowserAXProps()
    public var children: [BrowserAXNode] = []
    /// The document inside an iframe the script could read (same origin): its nodes.
    public var frame: [BrowserAXNode]?

    public init(role: String, name: String = "", description: String = "", value: String? = nil, nid: Int? = nil,
                ignored: Bool = false, props: BrowserAXProps = BrowserAXProps(), children: [BrowserAXNode] = [],
                frame: [BrowserAXNode]? = nil) {
        self.role = role
        self.name = name
        self.description = description
        self.value = value
        self.nid = nid
        self.ignored = ignored
        self.props = props
        self.children = children
        self.frame = frame
    }

    /// The script's compact form: {r: role, n: name, d: description, v: value, id, ig: ignored, p: props, c: children,
    /// f: frame}.
    public init(json: JSONValue) {
        role = json["r"]?.string ?? ""
        name = json["n"]?.string ?? ""
        description = json["d"]?.string ?? ""
        switch json["v"] {
        case .string(let text)?: value = text
        case .number(let number)?: value = BrowserCatalog.numberText(number)
        default: value = nil
        }
        nid = json["id"]?.int
        ignored = json["ig"]?.bool ?? false
        props = BrowserAXProps(json: json["p"] ?? .null)
        children = json["c"]?.array?.map { BrowserAXNode(json: $0) } ?? []
        frame = json["f"]?.array?.map { BrowserAXNode(json: $0) }
    }
}

/// One line of the outline.
public struct BrowserSnapshotLine: Sendable, Equatable {
    public enum Kind: Sendable, Equatable { case node, text }

    public var depth: Int
    public var kind: Kind
    public var text: String
    /// A text line's whole text (`text` is cut).
    public var raw = ""
    public var ref: String?
    public var interactive = false
    public var heading = false
    /// Dialogs and frames: kept by filter=interactive.
    public var landmark = false
}

/// Which element each ref stands for, per tab. A new document makes old refs stop resolving; numbering continues.
public struct BrowserRefMap: Sendable, Equatable {
    public struct Target: Sendable, Equatable {
        public var doc: String
        public var nid: Int
    }

    public private(set) var next = 1
    private var byKey: [String: String] = [:]
    private var byRef: [String: Target] = [:]

    public init() {}

    public mutating func ref(doc: String, nid: Int) -> String {
        let key = "\(doc)|\(nid)"
        if let known = byKey[key] { return known }
        let made = "e\(next)"
        next += 1
        byKey[key] = made
        byRef[made] = Target(doc: doc, nid: nid)
        return made
    }

    public func target(_ ref: String) -> Target? {
        byRef[ref.trimmingCharacters(in: .whitespacesAndNewlines)]
    }

    public mutating func reset() {
        byKey.removeAll()
        byRef.removeAll()
    }
}

public enum BrowserSnapshot {
    /// Roles whose element can be clicked, typed into or otherwise operated.
    static let interactiveRoles: Set<String> = [
        "link", "button", "textbox", "searchbox", "checkbox", "radio", "combobox", "listbox", "option", "menuitem",
        "menuitemcheckbox", "menuitemradio", "tab", "switch", "slider", "spinbutton", "treeitem", "DisclosureTriangle",
        "ComboBoxSelect", "ComboBoxMenuButton", "MenuListOption", "PopUpButton", "ToggleButton", "textFieldWithComboBox",
        "ColorWell", "Date", "DateTime", "InputTime", "SearchBox", "scrollbar", "Video", "Audio",
    ]
    /// Containers that add nothing to the outline: their children are printed in their place.
    static let transparent: Set<String> = [
        "generic", "none", "presentation", "GenericContainer", "LayoutTable", "LayoutTableRow", "LayoutTableCell", "Unknown",
        "Section", "Div", "Span", "Ruby",
    ]
    /// Inline formatting: its text joins the surrounding text.
    static let inlineRoles: Set<String> = [
        "strong", "emphasis", "mark", "code", "time", "Abbr", "superscript", "subscript", "deletion", "insertion", "Strong",
        "Emphasis", "Code", "Time", "Mark", "Superscript", "Subscript",
    ]
    /// Never printed (with their subtree).
    static let skipped: Set<String> = ["InlineTextBox", "LineBreak", "ListMarker"]
    /// Non-interactive nodes that still get a ref (to scroll to, screenshot, or read).
    static let refRoles: Set<String> = [
        "heading", "img", "image", "Iframe", "IframePresentational", "dialog", "alertdialog", "form", "table", "grid",
        "article", "region", "Canvas", "figure", "Figure",
    ]
    static let display: [String: String] = [
        "StaticText": "text", "image": "img", "Iframe": "iframe", "IframePresentational": "iframe", "LabelText": "label",
        "DisclosureTriangle": "button", "ComboBoxSelect": "combobox", "ComboBoxMenuButton": "combobox",
        "MenuListPopup": "listbox", "MenuListOption": "option", "PopUpButton": "button", "ToggleButton": "button",
        "textFieldWithComboBox": "combobox", "SearchBox": "searchbox", "DescriptionList": "list",
        "DescriptionListTerm": "term", "DescriptionListDetail": "definition", "Figcaption": "caption", "Pre": "pre",
        "Video": "video", "Audio": "audio", "Canvas": "canvas", "Figure": "figure", "ColorWell": "colorpicker",
        "Date": "date", "DateTime": "datetime", "InputTime": "time", "Legend": "legend", "Abbr": "abbr", "Mark": "mark",
    ]
    /// Controls printed without their inner parts.
    static let leafRoles: Set<String> = ["Date", "DateTime", "InputTime", "ColorWell", "slider", "progressbar", "meter"]
    static let valueRoles: Set<String> = [
        "textbox", "searchbox", "combobox", "ComboBoxSelect", "ComboBoxMenuButton", "textFieldWithComboBox", "spinbutton",
        "slider", "SearchBox", "Date", "DateTime", "InputTime", "ColorWell", "progressbar", "meter",
    ]
    static let notClickable: Set<String> = ["RootWebArea", "StaticText", "LabelText", "label"]
    static let notFocusable: Set<String> = [
        "RootWebArea", "StaticText", "Iframe", "dialog", "alertdialog", "region", "main", "article", "document", "application",
    ]

    static let nameMax = 160
    static let textMax = 300
    static let valueMax = 200
    static let urlMax = 140

    // MARK: Text helpers

    /// Runs of white space as one space, trimmed.
    public static func collapse(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// At most `max` characters, the last one an ellipsis when cut.
    public static func cut(_ text: String, _ max: Int) -> String {
        text.count > max ? String(text.prefix(max - 1)) + "…" : text
    }

    /// The text as a JSON string literal (as JSON.stringify writes it).
    public static func quote(_ text: String) -> String {
        var out = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }

    /// "https://example.com" of a page's address ("" when it has none).
    static func origin(_ url: String) -> String {
        guard let parts = URLComponents(string: url), let scheme = parts.scheme, let host = parts.host, !host.isEmpty else { return "" }
        return "\(scheme)://\(host)" + (parts.port.map { ":\($0)" } ?? "")
    }

    static func shortURL(_ url: String, origin: String) -> String {
        var text = url
        if text.isEmpty || text.lowercased().hasPrefix("javascript:") { return "" }
        if !origin.isEmpty, text.hasPrefix(origin + "/") { text = String(text.dropFirst(origin.count)) }
        return cut(text, urlMax)
    }

    static func displayRole(_ role: String) -> String {
        if let shown = display[role] { return shown }
        guard let first = role.first else { return "node" }
        return first.lowercased() + role.dropFirst()
    }

    // MARK: Building the outline

    private struct Context {
        var lines: [BrowserSnapshotLine] = []
        var refs: BrowserRefMap
        let doc: String
        let origin: String
        /// The text line that the next text at the same depth joins.
        var lastText: Int?
    }

    /// The outline of a page's tree (the children of its root), with refs from (and added to) `refs`.
    public static func build(_ root: BrowserAXNode, doc: String, pageURL: String, refs: inout BrowserRefMap) -> [BrowserSnapshotLine] {
        var context = Context(refs: refs, doc: doc, origin: origin(pageURL))
        for child in root.children { emit(child, depth: 0, &context) }
        refs = context.refs
        return context.lines
    }

    static func isInteractive(_ node: BrowserAXNode) -> Bool {
        if interactiveRoles.contains(node.role) { return true }
        // labels take clicks for their field, which is listed itself
        if node.props.clickable && !notClickable.contains(node.role) && !refRoles.contains(node.role) { return true }
        // focusable widgets without an interactive role (div tabindex=0 with a name)
        return node.props.focusable && !node.name.isEmpty && !notFocusable.contains(node.role)
    }

    /// Text of a node made only of text and inline formatting (nil when it has other content).
    static func inlineText(_ node: BrowserAXNode, depth: Int) -> String? {
        if depth > 12 { return nil }
        if node.role == "StaticText" { return node.name }
        if node.role == "LineBreak" { return " " }
        if node.ignored || transparent.contains(node.role) || inlineRoles.contains(node.role) {
            if !node.ignored && isInteractive(node) { return nil }
            return inlineChildren(node, depth: depth + 1)
        }
        return nil
    }

    /// The text of a node's children when they are only text (nil when they are more than that).
    static func inlineChildren(_ node: BrowserAXNode, depth: Int = 0) -> String? {
        var parts: [String] = []
        for child in node.children {
            if skipped.contains(child.role) && child.role != "LineBreak" { continue }
            guard let text = inlineText(child, depth: depth) else { return nil }
            parts.append(text)
        }
        return collapse(parts.joined(separator: " "))
    }

    static func contentText(_ node: BrowserAXNode, depth: Int, budget: inout Int) -> String {
        if depth > 20 || budget <= 0 { return "" }
        if node.role == "StaticText" {
            budget -= node.name.count
            return node.name
        }
        var parts: [String] = []
        for child in node.children { parts.append(contentText(child, depth: depth + 1, budget: &budget)) }
        return collapse(parts.joined(separator: " "))
    }

    static func hasInteractive(_ node: BrowserAXNode, depth: Int = 0) -> Bool {
        if depth > 40 { return false }
        for child in node.children {
            if !child.ignored && isInteractive(child) { return true }
            if hasInteractive(child, depth: depth + 1) { return true }
        }
        return node.frame != nil
    }

    static func stateAttributes(_ node: BrowserAXNode, role: String) -> [String] {
        let p = node.props
        var attributes: [String] = []
        if node.role == "heading", let level = p.level, level != 0 { attributes.append("[level=\(level)]") }
        if p.checked == "true" { attributes.append("[checked]") } else if p.checked == "mixed" { attributes.append("[checked=mixed]") }
        if p.pressed == "true" { attributes.append("[pressed]") } else if p.pressed == "mixed" { attributes.append("[pressed=mixed]") }
        if p.selected { attributes.append("[selected]") }
        if p.expanded == true { attributes.append("[expanded]") } else if p.expanded == false { attributes.append("[collapsed]") }
        if p.disabled { attributes.append("[disabled]") }
        if p.readonly && valueRoles.contains(node.role) { attributes.append("[readonly]") }
        if p.required { attributes.append("[required]") }
        if p.invalid { attributes.append("[invalid]") }
        if p.modal { attributes.append("[modal]") }
        if p.focused { attributes.append("[focused]") }
        if p.clickable && !interactiveRoles.contains(node.role) && role != "clickable" { attributes.append("[clickable]") }
        return attributes
    }

    static func valueText(_ node: BrowserAXNode) -> String {
        guard valueRoles.contains(node.role) else { return "" }
        guard let value = node.props.valuetext ?? node.value, !value.isEmpty else { return "" }
        if node.props.password { return " value=\"••••••\"" }
        let lines = value.replacingOccurrences(of: "\r\n", with: "\n")
        return " value=" + quote(cut(lines, valueMax))
    }

    private static func pushText(_ context: inout Context, depth: Int, _ text: String) {
        let collapsed = collapse(text)
        guard !collapsed.isEmpty else { return }
        if let last = context.lastText, last == context.lines.count - 1, context.lines[last].depth == depth {
            let joined = context.lines[last].raw + " " + collapsed
            context.lines[last].raw = joined
            context.lines[last].text = "- text: " + cut(joined, textMax)
            return
        }
        context.lines.append(BrowserSnapshotLine(depth: depth, kind: .text, text: "- text: " + cut(collapsed, textMax), raw: collapsed))
        context.lastText = context.lines.count - 1
    }

    private static func emit(_ node: BrowserAXNode, depth: Int, _ context: inout Context) {
        if skipped.contains(node.role) { return }
        let interactive = !node.ignored && isInteractive(node)
        if node.ignored || ((transparent.contains(node.role) || inlineRoles.contains(node.role)) && !interactive) {
            for child in node.children { emit(child, depth: depth, &context) }
            for child in node.frame ?? [] { emit(child, depth: depth, &context) }
            return
        }
        if node.role == "StaticText" {
            pushText(&context, depth: depth, node.name)
            return
        }
        if node.role == "RootWebArea" {
            // a stitched frame's document: its content
            for child in node.children { emit(child, depth: depth, &context) }
            return
        }
        var name = node.name
        let inline: String? = node.frame == nil && !hasInteractive(node) ? inlineChildren(node) : nil
        if name.isEmpty && interactive {
            name = collapse(node.description)
            if name.isEmpty {
                var budget = 400
                name = cut(contentText(node, depth: 0, budget: &budget), 80)
            }
        }
        let role = interactive && !interactiveRoles.contains(node.role) && transparent.contains(node.role) ? "clickable" : displayRole(node.role)
        var ref: String?
        if let nid = node.nid, interactive || refRoles.contains(node.role) || node.frame != nil {
            ref = context.refs.ref(doc: context.doc, nid: nid)
        }
        let attributes = stateAttributes(node, role: role)
        var text = "- " + role
        if !name.isEmpty { text += " " + quote(cut(name, nameMax)) }
        if !attributes.isEmpty { text += " " + attributes.joined(separator: " ") }
        if let ref { text += " [ref=\(ref)]" }
        text += valueText(node)
        if node.role == "link", let url = node.props.url, !url.isEmpty {
            let short = shortURL(url, origin: context.origin)
            if !short.isEmpty { text += " → " + short }
        }
        if let inline, !inline.isEmpty, inline != name, !(!name.isEmpty && name.contains(inline)) {
            text += ": " + cut(inline, textMax)
        }
        context.lines.append(BrowserSnapshotLine(depth: depth, kind: .node, text: text, ref: ref, interactive: interactive,
                                                 heading: node.role == "heading",
                                                 landmark: node.role == "dialog" || node.role == "alertdialog" || node.frame != nil))
        context.lastText = nil
        if inline != nil { return } // text already on the line (or equal to the name)
        if leafRoles.contains(node.role) { return } // its parts (a date's day/month/year fields) are set through it
        if valueRoles.contains(node.role) && node.role != "combobox" && node.role != "ComboBoxSelect" && !valueText(node).isEmpty {
            return // its inner text is the value shown
        }
        for child in node.children { emit(child, depth: depth + 1, &context) }
        for child in node.frame ?? [] { emit(child, depth: depth + 1, &context) }
        context.lastText = nil
    }

    // MARK: Showing it

    /// A part of the outline as text.
    public struct Page: Sendable, Equatable {
        public var text: String
        public var total: Int
        public var from: Int
        public var to: Int
        public var more: Bool
        /// The ref asked for isn't in the outline.
        public var missing = false
    }

    /// The outline as text: everything, or only what you can act on (plus headings, dialogs and frames); one element and
    /// what is inside it; from a line on; up to `maxChars`.
    public static func format(_ all: [BrowserSnapshotLine], filter: String = "all", ref: String? = nil,
                              maxChars: Int = 12000, offset: Int = 0) -> Page {
        var lines = all
        if let ref, !ref.isEmpty {
            guard let start = lines.firstIndex(where: { $0.ref == ref }) else {
                return Page(text: "", total: 0, from: 0, to: 0, more: false, missing: true)
            }
            let base = lines[start].depth
            var end = start + 1
            while end < lines.count && lines[end].depth > base { end += 1 }
            lines = lines[start..<end].map { line in
                var moved = line
                moved.depth -= base
                return moved
            }
        }
        if filter == "interactive" {
            lines = lines.filter { $0.interactive || $0.heading || $0.landmark }.map { line in
                var flat = line
                flat.depth = 0
                return flat
            }
        }
        let total = lines.count
        let from = max(0, min(offset, total))
        var out: [String] = []
        var size = 0
        var to = from
        while to < total {
            let shown = String(repeating: "  ", count: min(lines[to].depth, 40)) + lines[to].text
            if size + shown.count + 1 > maxChars && !out.isEmpty { break }
            out.append(shown)
            size += shown.count + 1
            to += 1
        }
        return Page(text: out.joined(separator: "\n"), total: total, from: from, to: to, more: to < total)
    }

    static let synonyms: [String: [String]] = [
        "input": ["textbox", "searchbox", "combobox", "spinbutton"],
        "field": ["textbox", "searchbox", "combobox", "spinbutton"],
        "box": ["textbox", "searchbox", "checkbox", "combobox", "listbox"],
        "dropdown": ["combobox", "listbox", "menu"],
        "select": ["combobox", "listbox"],
        "image": ["img"],
        "picture": ["img"],
        "photo": ["img"],
        "title": ["heading"],
        "toggle": ["switch", "checkbox"],
    ]

    /// Lines (elements and text) matching every word of the query (or a synonym of it), in page order.
    public static func find(_ lines: [BrowserSnapshotLine], query: String, limit: Int = 20) -> [BrowserSnapshotLine] {
        let words = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty else { return [] }
        var out: [BrowserSnapshotLine] = []
        for line in lines {
            let hay = (line.kind == .text ? "- text: " + line.raw : line.text).lowercased()
            let matches = words.allSatisfy { word in
                hay.contains(word) || (synonyms[word] ?? []).contains { hay.contains("- " + $0) }
            }
            if matches {
                out.append(line)
                if out.count >= limit { break }
            }
        }
        return out
    }

    /// `button "Sign in"`: the role and name of a line, for action reports.
    public static func describe(_ line: BrowserSnapshotLine?) -> String {
        guard let line else { return "" }
        let text = line.text
        guard let regex = try? NSRegularExpression(pattern: #"^- (\S+)( "(?:[^"\\]|\\.)*")?"#),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let role = Range(match.range(at: 1), in: text) else { return "" }
        var out = String(text[role])
        if let name = Range(match.range(at: 2), in: text) { out += text[name] }
        return String(out.prefix(120))
    }
}
