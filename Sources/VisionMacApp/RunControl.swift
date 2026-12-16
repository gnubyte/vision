import AppKit
import VisionHarnessCore

// MARK: - Runs

/// An automation's run while it works: what is needed to record how it ended (see `AppTransport.endAutomationRun`).
struct ActiveAutomationRun {
    let automationID: String
    /// Its row in the prompt ledger.
    let ledgerID: String
    let startedAt: Date
}

/// The end of a queue task's run as `AppTransport.work` waits for it: the run finishing, or Force Stop (or deleting
/// the chat) letting it go — after which the run itself may never finish. Ends once; waiting after that returns at once.
@MainActor
final class RunEnd {
    private var done = false
    /// Everyone waiting, each resumed exactly once by `finish` (a second waiter must not overwrite the first, whose
    /// task would then wait forever).
    private var waiters: [CheckedContinuation<Void, Never>] = []

    var isFinished: Bool { done }

    func finish() {
        guard !done else { return }
        done = true
        let waiting = waiters
        waiters = []
        for waiter in waiting { waiter.resume() }
    }

    func wait() async {
        guard !done else { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }
}

// MARK: - Chats that need the user

/// What the app shows outside its window when chats need the user (a permission prompt, an error nobody has seen):
/// the count on the Dock icon, and one bounce of it when the first one comes up while the app is in the background.
/// The menu-bar icon shows the same count (`TrayIcon`).
@MainActor
enum AttentionSignal {
    /// The Dock badge for `count` chats; nil clears it.
    static func badge(for count: Int) -> String? {
        count > 0 ? "\(count)" : nil
    }

    /// Bounce the Dock icon (once, informational) only when the first chat starts needing the user and the app isn't
    /// in front: a second one adds to the badge without asking again.
    static func shouldRequestAttention(old: Int, new: Int, appActive: Bool) -> Bool {
        old == 0 && new > 0 && !appActive
    }

    static func show(old: Int, new: Int) {
        guard let app = NSApp else { return }
        app.dockTile.badgeLabel = badge(for: new)
        if shouldRequestAttention(old: old, new: new, appActive: app.isActive) {
            app.requestUserAttention(.informationalRequest)
        }
    }
}

// MARK: - Quitting while agents work

/// Asking before a quit would cut off agents that are working.
@MainActor
enum QuitGuard {
    /// The quit comes from the system logging out, restarting or shutting down (the quit event's `kAEQuitReason`):
    /// that is never held up by a question. A quit from the user (⌘Q, the Dock, the menu bar) has no reason.
    nonisolated static func isSystemQuit(reason: OSType?) -> Bool {
        guard let reason else { return false }
        // Converted one by one: older SDKs import these constants as Int rather than OSType.
        let systemReasons: [OSType] = [OSType(kAELogOut), OSType(kAEReallyLogOut), OSType(kAEShowRestartDialog),
                                       OSType(kAERestart), OSType(kAEShowShutdownDialog), OSType(kAEShutDown)]
        return systemReasons.contains(reason)
    }

    /// The reason the quit being handled now gives, if any.
    static func currentReason() -> OSType? {
        reason(in: NSAppleEventManager.shared().currentAppleEvent)
    }

    /// The reason a quit event gives, if any.
    nonisolated static func reason(in event: NSAppleEventDescriptor?) -> OSType? {
        guard let event else { return nil }
        let keyword = AEKeyword(kAEQuitReason)
        // loginwindow sends it as an attribute holding a type code; read it as either kind of code, and as a
        // parameter too, so a quit from the system is never mistaken for the user's ⌘Q.
        guard let why = event.attributeDescriptor(forKeyword: keyword) ?? event.paramDescriptor(forKeyword: keyword)
        else { return nil }
        let code = why.typeCodeValue
        return code != 0 ? code : why.enumCodeValue
    }

    /// What the question says, for `chats` working and `backgroundAgents` working in other chats; nil when nothing
    /// is working and the app just quits.
    nonisolated static func message(chats: Int, backgroundAgents: Int) -> (title: String, detail: String)? {
        let total = chats + backgroundAgents
        guard total > 0 else { return nil }
        var parts: [String] = []
        if chats > 0 { parts.append(chats == 1 ? "1 chat is working" : "\(chats) chats are working") }
        if backgroundAgents > 0 {
            parts.append(backgroundAgents == 1 ? "1 background agent is working"
                         : "\(backgroundAgents) background agents are working")
        }
        let title = parts.joined(separator: " and ")
        let detail = "Quitting stops \(total == 1 ? "it" : "them") in the middle; each chat says where it was cut off "
            + "when \(AppIdentity.name) opens again. Keep Working hides the window and lets them finish — the brain in "
            + "the menu bar brings it back."
        return (title, detail)
    }

    enum Choice { case keepWorking, quit, cancel }

    /// Ask (the app comes to the front for it).
    static func ask(title: String, detail: String) -> Choice {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = detail
        alert.addButton(withTitle: "Keep Working")
        alert.addButton(withTitle: "Quit")
        let cancel = alert.addButton(withTitle: "Cancel")
        cancel.keyEquivalent = "\u{1b}"
        switch alert.runModal() {
        case .alertFirstButtonReturn: return .keepWorking
        case .alertSecondButtonReturn: return .quit
        default: return .cancel
        }
    }
}
