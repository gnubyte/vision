import Foundation
import os

// MARK: - The unified log
//
// What the app writes to the system log (Console.app, `log show --predicate 'subsystem == "com.503cm.vision.mac"'`),
// so a report like "it froze after six hours" or "a chat stopped answering overnight" can be traced afterwards. Only
// the moments that matter go here — a failure, a retry, a stop, a wake, a write that didn't land — never anything
// per token or per tool call, and never what the user or the model wrote: chat ids and short reasons only, and the
// reasons marked private where they could carry a path or a server's words.

public enum Log {
    public static let subsystem = AppIdentity.bundleIdentifier

    /// Chats: turns that failed or were stopped, naming, eviction from memory.
    public static let session = Logger(subsystem: subsystem, category: "session")
    /// Model requests: retries, streams cancelled after a wake.
    public static let network = Logger(subsystem: subsystem, category: "network")
    /// Commands and background agents the chats started.
    public static let process = Logger(subsystem: subsystem, category: "process")
    /// Files that couldn't be written or read back.
    public static let persistence = Logger(subsystem: subsystem, category: "persistence")
    /// The app as a whole: sleep and wake, memory pressure, a main thread that stopped answering, hang reports.
    public static let lifecycle = Logger(subsystem: subsystem, category: "lifecycle")
}
