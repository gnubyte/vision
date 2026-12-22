import Foundation

// MARK: - What the browser tools may do without asking
//
// As in Vision for Windows: opening and reading pages is like web_fetch, it never asks. Acting on a page — clicking,
// typing, sending forms, running script — acts as the user wherever they are signed in, so it is treated like a shell
// command that changes things: under workspace-write it runs on the project's own pages (a localhost dev server, a local
// file) and asks the first time on any other site (the answer holds for that site in this chat); plan mode asks every
// time; full access never asks.

/// What a browser tool does to the page it works on.
public enum BrowserAccess: Sendable, Equatable {
    /// Opens and reads pages: navigate, snapshot, read, find, screenshot, scroll, hover, wait, logs, tabs.
    case look
    /// Acts as the user: clicks, types, fills and sends forms, presses keys, drags, runs script, uploads files, answers
    /// dialogs, signs in.
    case act

    public static func of(_ tool: String) -> BrowserAccess {
        switch tool {
        case BrowserCatalog.click, BrowserCatalog.type, BrowserCatalog.fillForm, BrowserCatalog.selectOption,
             BrowserCatalog.pressKey, BrowserCatalog.drag, BrowserCatalog.evaluate, BrowserCatalog.handleDialog,
             BrowserCatalog.fileUpload, BrowserCatalog.fillLogin:
            return .act
        default:
            return .look
        }
    }

    /// What an action does, in the words of the question the user is asked.
    public static func verb(_ tool: String) -> String {
        switch tool {
        case BrowserCatalog.click: return "click"
        case BrowserCatalog.type: return "type"
        case BrowserCatalog.fillForm: return "fill in a form"
        case BrowserCatalog.selectOption: return "choose an option"
        case BrowserCatalog.pressKey: return "press keys"
        case BrowserCatalog.drag: return "drag"
        case BrowserCatalog.evaluate: return "run JavaScript"
        case BrowserCatalog.handleDialog: return "answer a dialog"
        case BrowserCatalog.fileUpload: return "upload files"
        case BrowserCatalog.fillLogin: return "sign in with a saved password"
        default: return "use the page"
        }
    }

    /// The question for acting on a page: what, where, and what an approval covers.
    public static func question(tool: String, site: String, preset: PermissionPreset) -> String {
        let place = site.isEmpty ? "this page" : site
        let what = "Browser — the agent wants to \(verb(tool)) on \(place), acting as you there (clicks, typing and forms are sent as if you did them)."
        return preset == .plan
            ? what + " Plan mode asks before every action."
            : what + " Allowing covers \(place) for the rest of this chat."
    }

    /// Whether a call on the page at `url` may go ahead, must ask, under `preset`.
    public static func decision(_ access: BrowserAccess, url: String?, preset: PermissionPreset) -> PermissionDecision {
        if access == .look || preset == .fullAccess { return .proceed }
        if preset == .plan { return .ask }
        return BrowserURLs.isLocal(url) ? .proceed : .ask
    }
}

// MARK: - Addresses

public enum BrowserURLs {
    /// Pages an agent may not open: script URLs and browsers' own pages.
    public static func isBlocked(_ url: String) -> Bool {
        let lower = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return ["edge:", "chrome:", "devtools:", "chrome-extension:", "chrome-untrusted:", "javascript:", "vbscript:",
                "view-source:"].contains { lower.hasPrefix($0) }
    }

    /// What was typed, as an address: a URL as it is, "example.com/x" with https:// (http:// for localhost and the local
    /// network), anything else as a web search. Nil for nothing.
    public static func fixup(_ input: String?) -> String? {
        let text = (input ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if let scheme = scheme(of: text) {
            // "localhost:3000" / "example.com:8443/x" read as scheme "localhost" / "example.com": a port, not a scheme.
            let rest = text.dropFirst(scheme.count + 1)
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            let isPort = !digits.isEmpty && (digits.count == rest.count || "/?#".contains(rest[digits.endIndex]))
            if !isPort {
                if scheme.lowercased() == "javascript" { return search(text) }
                return URL(string: text)?.absoluteString ?? search(text)
            }
        }
        if text.contains(where: \.isWhitespace) { return search(text) }
        if let host = host(of: text), looksLikeHost(host) {
            let proto = isLocalNetwork(host) ? "http" : "https"
            return URL(string: "\(proto)://\(text)")?.absoluteString ?? search(text)
        }
        return search(text)
    }

    static func search(_ query: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return "https://duckduckgo.com/?q=" + (query.addingPercentEncoding(withAllowedCharacters: allowed) ?? query)
    }

    /// "https" of "https://x"; nil when the text doesn't start with a scheme and a colon.
    static func scheme(of text: String) -> String? {
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let candidate = text[text.startIndex..<colon]
        guard let first = candidate.first, first.isASCII, first.isLetter,
              candidate.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "+.-".contains($0)) }) else { return nil }
        return String(candidate)
    }

    /// The host of "example.com/x", "localhost:3000", "[::1]:8080/x"; nil when it isn't shaped like one.
    static func host(of text: String) -> String? {
        let host: Substring
        var rest: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return nil }
            host = text[text.startIndex...close]
            rest = text[text.index(after: close)...]
        } else {
            let end = text.firstIndex { "/?#:".contains($0) } ?? text.endIndex
            host = text[text.startIndex..<end]
            rest = text[end...]
        }
        guard !host.isEmpty else { return nil }
        if rest.hasPrefix(":") {
            let port = rest.dropFirst().prefix { $0.isASCII && $0.isNumber }
            guard (1...5).contains(port.count) else { return nil }
            rest = rest.dropFirst(1 + port.count)
        }
        guard rest.isEmpty || "/?#".contains(rest[rest.startIndex]) else { return nil }
        return String(host)
    }

    static func isIPv4(_ host: String) -> Bool {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.allSatisfy { part in
            (1...3).contains(part.count) && part.allSatisfy { $0.isASCII && $0.isNumber } && (Int(part) ?? 999) <= 255
        }
    }

    static func looksLikeHost(_ host: String) -> Bool {
        var name = host.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        if name == "localhost" || name.hasSuffix(".localhost") || isIPv4(name) { return true }
        if name.hasPrefix("[") && name.hasSuffix("]") {
            return name.dropFirst().dropLast().allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." }
        }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels where !label.hasPrefix("xn--") {
            guard (1...63).contains(label.count), label.first != "-", label.last != "-",
                  label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return false }
        }
        // A top-level domain is letters (or an IDN); "readme.md" style names still pass, which is fine for an address box.
        let tld = labels[labels.count - 1]
        return tld.hasPrefix("xn--") || (tld.count >= 2 && tld.allSatisfy { $0.isASCII && $0.isLetter })
    }

    static func isLocalNetwork(_ host: String) -> Bool {
        let name = host.lowercased()
        if name == "localhost" || name.hasSuffix(".localhost") || name == "[::1]" { return true }
        guard isIPv4(name) else { return false }
        let parts = name.split(separator: ".").compactMap { Int($0) }
        let a = parts[0], b = parts[1]
        return a == 127 || a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
    }

    /// The project's own pages: this computer (localhost, 127.x, ::1, *.localhost), local files, and pages without a site
    /// (about:blank, data:). Acting on them is like editing inside the project. An unknown address is not local.
    public static func isLocal(_ url: String?) -> Bool {
        var text = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        let lower = text.lowercased()
        if lower.hasPrefix("about:") || lower.hasPrefix("data:") { return true }
        if lower.hasPrefix("blob:") { text = String(text.dropFirst(5)) }
        guard let parsed = URL(string: text), parsed.scheme != nil else { return false }
        if parsed.isFileURL { return true }
        let host = hostName(parsed)
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host.hasPrefix("127.")
    }

    /// A page served by this Mac or in its network, or a file on it: where an agent's own work comes up. (`address` as an
    /// agent gave it: "localhost:3000" is one too.)
    public static func isNearby(_ address: String) -> Bool {
        guard let url = fixup(address), !url.lowercased().hasPrefix("about:") else { return false }
        if isLocal(url) { return true }
        guard let host = URL(string: url).map({ hostName($0) }) else { return false }
        // (A computer in the network goes by "studio.local" as well.)
        return isLocalNetwork(host) || host.hasSuffix(".local")
    }

    /// The site a page belongs to, as the user knows it ("github.com"); "" for local pages.
    public static func site(_ url: String?) -> String {
        guard let url, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isLocal(url) else { return "" }
        var text = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("blob:") { text = String(text.dropFirst(5)) }
        guard let parsed = URL(string: text), parsed.scheme != nil else { return text }
        let host = hostName(parsed)
        guard !host.isEmpty else { return text }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The host, lowercased, without IPv6 brackets.
    static func hostName(_ url: URL) -> String {
        var host = (url.host ?? "").lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host
    }
}
