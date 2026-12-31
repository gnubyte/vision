import Foundation

// MARK: - Small local actions for Wanda
//
// These deliberately do only the two things their names say. In particular,
// opening an application is not a shell escape hatch: arguments go directly to
// `/usr/bin/open`, never through a shell. Wanda's tool guard classifies both as
// computer control; terminal commands remain a separate, always-confirmed tool.

public struct OpenApplicationTool: ToolExecutor {
    public static let name = "open_application"
    public static let spec = ToolSpec(
        name: name,
        description: "Open or bring forward a macOS application by name (for example Safari, Mail, Calendar, or Finder). Use this instead of a terminal command for routine app launching.",
        parameters: #"{"type":"object","properties":{"app":{"type":"string","description":"The application name, without .app"}},"required":["app"]}"#
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let app = Self.string(args, "app")?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else {
            return ToolResult(output: "Error: app is required.")
        }
        guard !app.contains("/"), !app.contains("\0") else {
            return ToolResult(output: "Error: give an application name, not a path.")
        }
        let result = await runBinary("/usr/bin/open", ["-a", app], timeout: 10)
        guard result.status == 0 else {
            let why = String(decoding: result.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return ToolResult(output: "Error: couldn't open \(app): \(why.isEmpty ? "open exited with status \(result.status)" : why)")
        }
        return ToolResult(output: "Opened \(app).")
    }
}

public struct OpenURLTool: ToolExecutor {
    public static let name = "open_url"
    public static let spec = ToolSpec(
        name: name,
        description: "Open an http or https web address in the user's default browser. Do not use it for deep links into another app or for non-web URL schemes.",
        parameters: #"{"type":"object","properties":{"url":{"type":"string","description":"The complete http:// or https:// address"}},"required":["url"]}"#
    )

    public init() {}

    public func execute(args: JSONString, in context: ToolContext) async -> ToolResult {
        guard let raw = Self.string(args, "url")?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), url.host?.isEmpty == false else {
            return ToolResult(output: "Error: url must be a complete http:// or https:// web address.")
        }
        let result = await runBinary("/usr/bin/open", [url.absoluteString], timeout: 10)
        guard result.status == 0 else {
            let why = String(decoding: result.err, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return ToolResult(output: "Error: couldn't open the web address: \(why.isEmpty ? "open exited with status \(result.status)" : why)")
        }
        return ToolResult(output: "Opened \(url.absoluteString) in the default browser.")
    }
}
