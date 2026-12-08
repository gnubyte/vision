import Foundation

// MARK: - The user's own Ludworks Browser
//
// "Browser for the agent: Ludworks Browser" sends every browser_* call to the real browser, through the agent API it
// serves on 127.0.0.1 while AI agent access is on (desktop/src/main/agent/server.js). The address and a bearer token are
// in <profile>/agent-endpoint.json, which exists only while the server runs. Each chat is its own session there (its own
// window and tabs), labelled with the chat's title. Ludworks Browser asks the user before Vision may use it at all; the
// token is never logged or shown. The same client as Vision for Windows (LudworksBrowser.cs).

public final class LudworksBrowser: BrowserBackend, @unchecked Sendable {
    public static let endpointFile = "agent-endpoint.json"
    public static let accessHint = "Ludworks Browser → Settings → AI agents"
    /// The name Ludworks Browser shows for Vision (it knows "vision").
    public static let client = "Vision"

    struct Endpoint: Sendable, Equatable {
        var port: Int
        var token: String
        var pid: Int
    }

    struct Status: Sendable {
        var endpoint: Endpoint
        var access: Bool?
    }

    let file: URL
    /// The browser to start when it isn't running (nil: never start it).
    let app: URL?
    let explicitProfile: Bool
    let session: URLSession
    let pidAlive: @Sendable (Int) -> Bool
    let launchWait: TimeInterval
    let launcher: @Sendable (URL, [String]) throws -> Void
    private let lock = NSLock()
    private var endpoint: Endpoint?

    /// - Parameters:
    ///   - profile: the browser profile (default: LWB_PROFILE, else the browser's default profile).
    ///   - app: the browser to start when it isn't running (default: the installed one, for the default profile).
    public init(profile: URL? = nil, app: URL? = nil, protocolClasses: [AnyClass]? = nil,
                pidAlive: (@Sendable (Int) -> Bool)? = nil, launchWait: TimeInterval = 90,
                launcher: (@Sendable (URL, [String]) throws -> Void)? = nil) {
        let environment = ProcessInfo.processInfo.environment
        explicitProfile = profile != nil || !(environment["LWB_PROFILE"] ?? "").isEmpty
        file = (profile ?? Self.defaultProfile).appendingPathComponent(Self.endpointFile)
        self.app = app ?? (profile == nil ? Self.installedApp : nil)
        self.pidAlive = pidAlive ?? { pid in LudworksBrowser.isAlive(pid) }
        self.launchWait = launchWait
        self.launcher = launcher ?? { app, arguments in try LudworksBrowser.open(app, arguments) }
        let configuration = URLSessionConfiguration.ephemeral
        // 127.0.0.1 only: never through a proxy. No overall limit of our own: a call may wait minutes for a page, or for
        // the user to allow Vision.
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForRequest = 600
        configuration.timeoutIntervalForResource = 1_800
        configuration.httpShouldSetCookies = false
        if let protocolClasses { configuration.protocolClasses = protocolClasses + (configuration.protocolClasses ?? []) }
        // Never a redirect: the token must not follow one anywhere.
        session = URLSession(configuration: configuration, delegate: LudworksNoRedirects(), delegateQueue: nil)
    }

    deinit { session.finishTasksAndInvalidate() }

    /// Where the browser keeps its default profile (desktop/src/main/paths.js); LWB_PROFILE overrides.
    public static var defaultProfile: URL {
        if let custom = ProcessInfo.processInfo.environment["LWB_PROFILE"], !custom.isEmpty {
            return URL(fileURLWithPath: custom, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Ludworks Browser", isDirectory: true)
    }

    /// The installed browser (LWB_BROWSER, /Applications or ~/Applications), or nil.
    public static var installedApp: URL? {
        var candidates: [URL] = []
        if let custom = ProcessInfo.processInfo.environment["LWB_BROWSER"], !custom.isEmpty {
            candidates.append(URL(fileURLWithPath: custom))
        }
        candidates.append(URL(fileURLWithPath: "/Applications/Ludworks Browser.app"))
        candidates.append(FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/Ludworks Browser.app"))
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public var name: String { "Ludworks Browser" }

    public var tools: Set<String> { Set(BrowserCatalog.names.filter { $0 != BrowserCatalog.batch }) }

    /// The browser may be starting, or asking the user whether Vision may use it (it waits three minutes).
    public var extraSeconds: Int { 180 }

    public func call(_ call: BrowserCall) async -> BrowserResult {
        let body = JSONValue.object(["tool": .string(call.tool), "args": call.args.json]).serialized()
        do {
            let (code, data) = try await roundTrip("POST", "/v1/call", body: body, chat: call.chat, launch: true)
            return code == 200 ? Self.parse(data) : .fail(Self.statusText(code, data))
        } catch let failure as BrowserFailure {
            return .fail(failure.message)
        } catch {
            return .fail("Ludworks Browser: \(error.localizedDescription)")
        }
    }

    /// The address of the tab a call would use, from browser_tabs: the one given, the current one (marked *), or the
    /// chat's newest.
    public func pageURL(chat: BrowserChat, tab: Int?) async throws -> String? {
        let body = JSONValue.object(["tool": .string(BrowserCatalog.tabs), "args": ["action": "list"]]).serialized()
        let (code, data) = try await roundTrip("POST", "/v1/call", body: body, chat: chat, launch: true)
        guard code == 200 else { throw BrowserFailure(Self.statusText(code, data)) }
        return Self.tabURL(Self.parse(data).text, tab: tab)
    }

    /// The URL of a tab in browser_tabs' list ("* 12  Title — https://…"): the one given, else the chat's current one,
    /// else its newest; about:blank when the chat has no tab yet (a call opens one).
    static func tabURL(_ list: String, tab: Int?) -> String? {
        let lines = list.components(separatedBy: "\n")
        var pick: String?
        if let tab {
            pick = lines.first { line in
                line.count > 2 && line.dropFirst(2).hasPrefix("\(tab)  ") && line.contains(" — ")
            }
        } else {
            guard let start = lines.firstIndex(where: { $0.hasPrefix("Your tabs") }) else { return "about:blank" }
            var mine: [String] = []
            for line in lines[(start + 1)...] {
                if line.trimmingCharacters(in: .whitespaces).isEmpty { break }
                mine.append(line)
            }
            if mine.isEmpty { return "about:blank" }
            pick = mine.first { $0.hasPrefix("* ") } ?? mine.last
        }
        guard let pick, let at = pick.range(of: " — ", options: .backwards) else { return nil }
        let rest = pick[at.upperBound...].trimmingCharacters(in: .whitespaces)
        if let space = rest.firstIndex(of: " ") { return String(rest[..<space]) }
        return rest
    }

    /// How the browser is, in a sentence for Settings (it answers at once; nothing is started): whether Vision can use it
    /// now, and if not, what to do.
    public func describe() async -> (ready: Bool, text: String) {
        let probe = await self.probe()
        if let status = probe.status {
            if status.access == false {
                return (false, "Ludworks Browser is running, but AI agent access is off. Turn it on in \(Self.accessHint).")
            }
            return (true, "Ludworks Browser is running with AI agent access on. The first time, it asks you to allow Vision.")
        }
        if probe.code != 0 { return (false, probe.why) }
        if app != nil {
            return (false, "Ludworks Browser isn't running. Vision starts it when the agent first uses the browser, and it asks you to let Vision in.")
        }
        return (false, Self.unreachable(probe.why))
    }

    // MARK: Talking to the browser

    static func unreachable(_ why: String) -> String {
        "Ludworks Browser is not reachable: \(why). Start Ludworks Browser and turn on AI agent access: \(accessHint)."
    }

    /// The endpoint file, or why there is none to use.
    func readEndpoint() -> (endpoint: Endpoint?, why: String) {
        guard FileManager.default.fileExists(atPath: file.path) else {
            return (nil, "it is not running, or AI agent access is off")
        }
        guard let data = try? Data(contentsOf: file) else { return (nil, "its agent-endpoint.json can't be read") }
        var text = String(decoding: data, as: UTF8.self)
        if text.hasPrefix("\u{FEFF}") { text.removeFirst() }
        guard let parsed = JSONValue(parsing: text), case .object = parsed else {
            return (nil, "its agent-endpoint.json is incomplete or damaged")
        }
        let port = parsed["port"]?.int ?? 0
        let token = parsed["token"]?.string ?? ""
        let pid = parsed["pid"]?.int ?? 0
        let printable = token.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7F }
        guard (1...65_535).contains(port), !token.isEmpty, printable else {
            return (nil, "its agent-endpoint.json is incomplete or damaged")
        }
        if pid > 0 && !pidAlive(pid) { return (nil, "it is not running (its agent-endpoint.json is left over)") }
        return (Endpoint(port: port, token: token, pid: pid), "")
    }

    private func current(launch: Bool) async throws -> Endpoint {
        if let known = lock.withLock({ endpoint }) { return known }
        let read = readEndpoint()
        if let found = read.endpoint {
            lock.withLock { endpoint = found }
            return found
        }
        guard launch, let app else { throw BrowserFailure(Self.unreachable(read.why)) }
        return try await launchAndWait(app)
    }

    private func forget(_ old: Endpoint) {
        lock.withLock {
            if endpoint == old { endpoint = nil }
        }
    }

    /// Sends a request, starting the browser first when it isn't reachable (and `launch` is set). When the browser quit
    /// or restarted in between, it looks it up again and tries once more.
    func roundTrip(_ method: String, _ path: String, body: String?, chat: BrowserChat?, launch: Bool) async throws -> (Int, String) {
        var attempt = 0
        while true {
            let target = try await current(launch: launch)
            do {
                let (code, data) = try await send(target, method, path, body: body, chat: chat, timeout: nil)
                if code == 401, attempt == 0, let fresh = readEndpoint().endpoint, fresh.token != target.token {
                    // A restarted browser has a new token, possibly on the same port.
                    forget(target)
                    attempt += 1
                    continue
                }
                return (code, data)
            } catch let error as URLError {
                forget(target)
                // Only a connection that never opened is tried again: a call that broke halfway may have clicked already.
                let neverOpened = error.code == .cannotConnectToHost || error.code == .cannotFindHost
                if neverOpened && attempt == 0 {
                    attempt += 1
                    continue
                }
                if neverOpened || error.code == .timedOut {
                    throw BrowserFailure(Self.unreachable("nothing answers on 127.0.0.1:\(target.port)"))
                }
                throw BrowserFailure("Lost the connection to Ludworks Browser: \(error.localizedDescription)")
            }
        }
    }

    func send(_ target: Endpoint, _ method: String, _ path: String, body: String?, chat: BrowserChat?,
              timeout: TimeInterval?) async throws -> (Int, String) {
        guard let url = URL(string: "http://127.0.0.1:\(target.port)\(path)") else {
            throw BrowserFailure(Self.unreachable("its address is not valid"))
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let timeout { request.timeoutInterval = timeout }
        request.setValue("Bearer \(target.token)", forHTTPHeaderField: "Authorization")
        request.setValue(Self.client, forHTTPHeaderField: "X-Lwb-Client")
        if let chat {
            request.setValue(Self.header(chat.id, max: 200), forHTTPHeaderField: "X-Lwb-Session")
            request.setValue(Self.header(chat.title, max: 100), forHTTPHeaderField: "X-Lwb-Label")
        }
        request.setValue("Vision", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(body.utf8)
        }
        let (data, response) = try await session.data(for: request)
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (code, String(decoding: data, as: UTF8.self))
    }

    /// A header value: one line, printable, short.
    static func header(_ value: String, max: Int) -> String {
        var scalars = String.UnicodeScalarView()
        for scalar in value.unicodeScalars where !CharacterSet.controlCharacters.contains(scalar) { scalars.append(scalar) }
        let clean = String(scalars).trimmingCharacters(in: .whitespaces)
        return String(clean.prefix(max))
    }

    /// Reads the endpoint file and asks GET /v1/status, which answers at once.
    func probe() async -> (status: Status?, why: String, code: Int) {
        let read = readEndpoint()
        guard let target = read.endpoint else { return (nil, read.why, 0) }
        do {
            let (code, data) = try await send(target, "GET", "/v1/status", body: nil, chat: nil, timeout: 5)
            guard code == 200 else { return (nil, Self.statusText(code, data), code) }
            guard let parsed = JSONValue(parsing: data), parsed["ok"]?.bool == true else { return (nil, "it answered oddly", 0) }
            return (Status(endpoint: target, access: parsed["access"]?.bool), "", 200)
        } catch {
            return (nil, "nothing answers on 127.0.0.1:\(target.port)", 0)
        }
    }

    /// Starts the browser (a running one gets the request from its second instance, and asks the user to allow Vision)
    /// and waits until its agent server answers with access on.
    private func launchAndWait(_ app: URL) async throws -> Endpoint {
        // A concurrent call may have brought it up meanwhile.
        if let up = await probe().status, up.access != false {
            lock.withLock { endpoint = up.endpoint }
            return up.endpoint
        }
        var arguments = ["--agent-request=\(Self.client)"]
        if explicitProfile { arguments.append("--user-data-dir=\(file.deletingLastPathComponent().path)") }
        do {
            try launcher(app, arguments)
        } catch {
            throw BrowserFailure("Ludworks Browser is not reachable and could not be started (\(error.localizedDescription)). Start it yourself and turn on AI agent access: \(Self.accessHint).")
        }
        let started = Date()
        while true {
            let probe = await self.probe()
            if let status = probe.status, status.access != false {
                lock.withLock { endpoint = status.endpoint }
                return status.endpoint
            }
            if probe.code == 403 {
                throw BrowserFailure("Ludworks Browser refused Vision. Ask the user to allow it in \(Self.accessHint).")
            }
            if Date().timeIntervalSince(started) >= launchWait {
                if probe.status?.access == false {
                    throw BrowserFailure("Ludworks Browser is running, but AI agent access is off. Ask the user to turn it on in \(Self.accessHint), then try again.")
                }
                throw BrowserFailure("Ludworks Browser did not answer within \(Int(launchWait.rounded())) s. Ask the user to turn on AI agent access in \(Self.accessHint) (and to allow \"\(Self.client)\" when the browser asks), then try again.")
            }
            try await Task.sleep(nanoseconds: 500_000_000)
        }
    }

    /// `open -n -a <app> --args …`: a second instance hands its arguments to the running browser (or starts it).
    static func open(_ app: URL, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-n", "-a", app.path, "--args"] + arguments
        try process.run()
    }

    static func isAlive(_ pid: Int) -> Bool {
        guard pid > 0, pid <= Int(Int32.max) else { return false }
        // Signal 0 checks without sending anything; EPERM means it exists as another user's process.
        return kill(pid_t(pid), 0) == 0 || errno == EPERM
    }

    // MARK: Answers

    /// An MCP tool result: {content: [{type: "text", text} | {type: "image", data, mimeType}], isError}.
    static func parse(_ data: String) -> BrowserResult {
        guard let parsed = JSONValue(parsing: data), case .object = parsed else {
            return .fail("Ludworks Browser gave an answer that isn't a tool result.")
        }
        var parts: [BrowserPart] = []
        for item in parsed["content"]?.array ?? [] {
            switch item["type"]?.string {
            case "text":
                parts.append(BrowserPart(item["text"]?.string ?? ""))
            case "image":
                if let bytes = Data(base64Encoded: item["data"]?.string ?? "", options: .ignoreUnknownCharacters), !bytes.isEmpty {
                    let mime = item["mimeType"]?.string ?? ""
                    parts.append(BrowserPart(image: bytes, mimeType: mime.isEmpty ? "image/png" : mime))
                } else {
                    parts.append(BrowserPart("(an image that could not be read)"))
                }
            default:
                break
            }
        }
        return BrowserResult(content: parts, isError: parsed["isError"]?.bool == true)
    }

    /// What an answer other than 200 means; the browser explains it in {"error": "…"}.
    static func statusText(_ code: Int, _ body: String) -> String {
        var message = JSONValue(parsing: body)?["error"]?.string ?? ""
        if message.isEmpty {
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            message = trimmed.count > 300 ? String(trimmed.prefix(300)) + "…" : trimmed
        }
        if message.isEmpty { message = HTTPURLResponse.localizedString(forStatusCode: code) }
        switch code {
        case 401: return "Ludworks Browser did not accept Vision's access token: \(message)"
        case 403: return "Ludworks Browser refused the request: \(message)"
        default: return "Ludworks Browser: \(message) (HTTP \(code))"
        }
    }
}

/// Refuses every redirect, so the bearer token never follows one.
final class LudworksNoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
