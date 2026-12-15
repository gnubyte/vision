import Foundation
import Observation

/// One open file. The buffer keeps the text the user is editing and the text
/// last seen on disk, which is what lets the editor tell "the agent changed
/// this underneath me" apart from "I have unsaved edits".
@MainActor
@Observable
public final class EditorBuffer: Identifiable {
    /// A guard against loading a 200 MB log into a text view.
    public nonisolated static let maxEditableBytes = 8 * 1024 * 1024

    public let url: URL
    /// The text being edited. The editor does not copy its whole document in here on every keystroke: it marks the
    /// buffer edited (`noteEdited`) and hands the text over a moment later, or the moment anything needs it (a save,
    /// a disk change, a tab switch) — call `flushPendingEdits()` before reading it for those.
    ///
    /// Setting it from anywhere but the editor bumps `reloadToken`, so an editor showing the buffer takes the new text.
    public var text: String {
        didSet {
            if !takingEditorText {
                reloadToken &+= 1
                // The undo history describes the text as it was. The editor clears it when it shows the reload, but
                // a buffer in a background tab is not shown: its stale actions would replay at the wrong offsets
                // after a tab switch.
                undoManager.removeAllActions()
            }
            updateDirty()
        }
    }
    /// The contents as of the last load or save.
    public private(set) var savedText: String {
        didSet { updateDirty() }
    }
    /// Set when the file changed on disk while the buffer had unsaved edits.
    public var diskConflict = false
    public let language: Language
    /// Bumped to force the text view to take `text` even when it thinks it is
    /// already current (used after a reload).
    public private(set) var reloadToken = 0
    /// Where the caret is ("Ln 12, Col 4" in code mode's status bars). The editor keeps it current as the selection
    /// moves.
    public var caret = Caret(line: 1, column: 1)
    /// Whether the text differs from the file as last loaded or saved. Stored, not computed: it is read by every
    /// tab, tree row and status bar, and comparing two whole documents on each read was the cost of a keystroke.
    public private(set) var isDirty = false

    /// Per-file editor state, kept so switching tabs comes back to the same place with the file's own undo history.
    @ObservationIgnored public let undoManager = UndoManager()
    @ObservationIgnored public var viewSelection = NSRange(location: 0, length: 0)
    /// The first character on screen when the editor last showed this file.
    @ObservationIgnored public var viewTopCharacter = 0

    /// What the editor gives us for the current text when edits are pending (see `text`).
    @ObservationIgnored private var pendingText: (() -> String?)?
    @ObservationIgnored private var takingEditorText = false
    /// Bumped per asynchronous disk read, so a slow read never lands after a newer one.
    @ObservationIgnored private var diskReadGeneration = 0

    public nonisolated var id: String { url.path }
    public nonisolated var name: String { url.lastPathComponent }

    public convenience init?(url: URL) {
        guard let contents = Self.readContents(of: url) else { return nil }
        self.init(url: url, contents: contents)
    }

    /// A buffer over contents already read (see `readContents(of:)`, which can run off the main actor).
    public init(url: URL, contents: String) {
        self.url = url
        self.text = contents
        self.savedText = contents
        self.language = Language.detect(for: url)
    }

    /// The file's text, or nil when it is too big or not UTF-8.
    public nonisolated static func readContents(of url: URL) -> String? {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size = (attributes?[.size] as? Int) ?? 0
        guard size <= EditorBuffer.maxEditableBytes else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    private func updateDirty() {
        // `==` on strings that share storage (a reload, a save) returns at once.
        let dirty = text != savedText
        if dirty != isDirty { isDirty = dirty }
    }

    // MARK: - Edits from the editor

    /// The editor changed the text; `current` reads it when it is needed. Cheap: called on every keystroke.
    public func noteEdited(_ current: @escaping () -> String?) {
        pendingText = current
        if !isDirty { isDirty = true }
    }

    /// Take the editor's text now, if it has edits not yet handed over.
    public func flushPendingEdits() {
        guard let pending = pendingText else { return }
        pendingText = nil
        guard let current = pending() else { return }
        takingEditorText = true
        text = current
        takingEditorText = false
        // Typing back to the saved text leaves nothing to save.
        updateDirty()
    }

    public var hasPendingEdits: Bool { pendingText != nil }

    // MARK: - Disk

    public func save() throws {
        flushPendingEdits()
        // A disk read already in flight may predate this write: it must not land over the text just saved.
        diskReadGeneration &+= 1
        try text.write(to: url, atomically: true, encoding: .utf8)
        savedText = text
        diskConflict = false
    }

    /// Take the on-disk contents, discarding unsaved edits.
    public func reloadFromDisk() {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return }
        diskReadGeneration &+= 1
        pendingText = nil
        text = contents
        savedText = contents
        diskConflict = false
    }

    /// Called when the watcher reports this file changed.
    /// A clean buffer silently follows the file; a dirty one raises a conflict
    /// so unsaved work is never thrown away without asking.
    public func externalChangeDetected() {
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return }
        applyExternalContents(contents)
    }

    /// `externalChangeDetected`, with the file read off the main actor.
    public func externalChangeDetectedAsync() async {
        let url = url
        diskReadGeneration &+= 1
        let generation = diskReadGeneration
        let contents = await Task.detached(priority: .utility) {
            try? String(contentsOf: url, encoding: .utf8)
        }.value
        guard let contents, generation == diskReadGeneration else { return }
        applyExternalContents(contents)
    }

    /// The file now holds `contents`.
    public func applyExternalContents(_ contents: String) {
        flushPendingEdits()
        guard contents != text else {
            // Only touch observed state when something changed: every disk event for an open file used to
            // re-render the editor.
            if contents != savedText { savedText = contents }
            return
        }
        if isDirty {
            if !diskConflict { diskConflict = true }
        } else {
            text = contents
            savedText = contents
        }
    }

    public func keepMine() {
        flushPendingEdits()
        diskConflict = false
        // Re-baseline against disk so the buffer stays "dirty" against it.
        savedText = (try? String(contentsOf: url, encoding: .utf8)) ?? savedText
    }

    /// A caret position, both counted from 1. The column counts UTF-16 units, as the text view (and VS Code) do.
    public struct Caret: Equatable, Sendable {
        public var line: Int
        public var column: Int

        public init(line: Int, column: Int) {
            self.line = line
            self.column = column
        }

        /// The caret at `offset` (a UTF-16 offset, as `NSTextView.selectedRange()` gives it) into `text`; an offset
        /// past the end is the end. (The editor uses a `LineStartIndex` instead, which does not walk the text.)
        public static func at(_ offset: Int, in text: String) -> Caret {
            var line = 1
            var column = 1
            var seen = 0
            for unit in text.utf16 {
                guard seen < offset else { break }
                if unit == 0x0A {
                    line += 1
                    column = 1
                } else {
                    column += 1
                }
                seen += 1
            }
            return Caret(line: line, column: column)
        }
    }
}
