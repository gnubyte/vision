import SwiftUI
import AppKit
import VisionHarnessCore

// MARK: - Text view

/// A code editor backed by `NSTextView`: monospaced, line-numbered, syntax
/// highlighted, with tab-to-spaces and live external reload.
///
/// SwiftUI updates are kept cheap because they come often (every caret move re-renders the status bar above): the
/// update reads only which buffer is shown and its `reloadToken`, never its text, and touches the text view only for
/// what actually changed — a different file, a reload, the font, wrapping, the gutter. Each buffer keeps its own
/// selection, scroll position and undo history across tab switches.
struct CodeEditorView: NSViewRepresentable {
    let buffer: EditorBuffer
    var fontSize: Double
    var wraps: Bool
    var showsLineNumbers: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = !wraps
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Theme.editorBackgroundNS

        // Build the text system by hand: an NSTextView created with a zero
        // frame lays out into a zero-width container and draws nothing, so the
        // container and the frame are both given a real size up front.
        let contentSize = scrollView.contentSize
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        // Lay out only what is on screen: with contiguous layout, any question about the end of a long file (its
        // height, a line near the bottom) laid out everything before it.
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: contentSize.width,
                                                     height: CGFloat.greatestFiniteMagnitude))
        layoutManager.addTextContainer(container)

        let textView = EditorTextView(
            frame: NSRect(origin: .zero, size: NSSize(width: max(contentSize.width, 400),
                                                      height: max(contentSize.height, 300))),
            textContainer: container
        )
        storage.delegate = textView
        textView.delegate = context.coordinator
        textView.isRichText = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.textContainerInset = NSSize(width: LineNumberRuler.thickness + 6, height: 8)
        textView.isVerticallyResizable = true
        textView.minSize = NSSize(width: 0, height: contentSize.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        // Set once: these never change with the file.
        textView.drawsBackground = true
        textView.backgroundColor = Theme.editorBackgroundNS
        textView.insertionPointColor = .labelColor

        scrollView.documentView = textView
        context.coordinator.attach(textView: textView, scrollView: scrollView)

        if showsLineNumbers {
            // Order matters: the scroll view only insets its content view for
            // the ruler when it tiles, and it tiles off `hasVerticalRuler`.
            scrollView.hasVerticalRuler = true
            scrollView.verticalRulerView = LineNumberRuler(textView: textView)
            scrollView.rulersVisible = true
            scrollView.tile()
        }
        update(context: context)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        update(context: context)
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.detach()
    }

    /// Without this the scroll view reports its *document's* size — thousands
    /// of points for a long file — and SwiftUI squeezes the tab bar and status
    /// bar to nothing trying to fit it. The editor takes whatever it is given.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 400, height: proposal.height ?? 300)
    }

    private func update(context: Context) {
        let coordinator = context.coordinator
        guard let textView = coordinator.textView, let scrollView = coordinator.scrollView else { return }

        let fontChanged = coordinator.fontSize != fontSize
        if fontChanged {
            coordinator.fontSize = fontSize
            let font = NSFont.monospacedSystemFont(ofSize: fontSize, weight: .regular)
            textView.font = font
            (scrollView.verticalRulerView as? LineNumberRuler)?.font = font
        }

        // Only the buffer's identity and its reload token are read here (see the type's comment).
        let token = buffer.reloadToken
        if coordinator.buffer !== buffer {
            coordinator.show(buffer)
        } else {
            if coordinator.loadedToken != token { coordinator.reloadFromBuffer() }
            // Setting the font took the comments' italics off the whole text; a reload in the same update that found
            // nothing changed would leave them off until an edit.
            if fontChanged { textView.applyBaseAttributes() }
        }

        if coordinator.showsLineNumbers != showsLineNumbers {
            coordinator.showsLineNumbers = showsLineNumbers
            // The ruler overlays the scroll view's left edge rather than reserving
            // space, so the text is inset past it by hand.
            let leftInset = (showsLineNumbers ? LineNumberRuler.thickness : 0) + 6
            if abs(textView.textContainerInset.width - leftInset) > 0.5 {
                textView.textContainerInset = NSSize(width: leftInset, height: 8)
            }
            if showsLineNumbers, scrollView.verticalRulerView == nil {
                scrollView.hasVerticalRuler = true
                scrollView.verticalRulerView = LineNumberRuler(textView: textView)
            }
            if scrollView.rulersVisible != showsLineNumbers {
                scrollView.rulersVisible = showsLineNumbers
                scrollView.tile()
            }
        }

        if coordinator.wraps != wraps || fontChanged {
            coordinator.wraps = wraps
            coordinator.layOut()
        }
    }

    /// Put the document back at its top-left corner.
    static func scrollToStart(_ scrollView: NSScrollView) {
        scrollView.contentView.scroll(to: .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        scrollView.verticalRulerView?.needsDisplay = true
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        /// The buffer the text view is showing.
        private(set) var buffer: EditorBuffer?
        weak var textView: EditorTextView?
        weak var scrollView: NSScrollView?
        var loadedToken = -1
        var fontSize: Double = -1
        var wraps: Bool?
        var showsLineNumbers: Bool?
        private var flushWork: DispatchWorkItem?
        private var caretScheduled = false
        private var observers: [NSObjectProtocol] = []

        func attach(textView: EditorTextView, scrollView: NSScrollView) {
            self.textView = textView
            self.scrollView = scrollView
            let clip = scrollView.contentView
            clip.postsBoundsChangedNotifications = true
            clip.postsFrameChangedNotifications = true
            // Scrolling colours what comes into view (it used to stay plain until the next keystroke).
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak textView] _ in
                MainActor.assumeIsolated { textView?.scheduleHighlight(after: 0.05) }
            })
            observers.append(NotificationCenter.default.addObserver(
                forName: NSView.frameDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.layOut() }
            })
        }

        func detach() {
            if let buffer {
                saveViewState(of: buffer)
                buffer.flushPendingEdits()
            }
            flushWork?.cancel()
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
            observers = []
        }

        /// Show `next` in the text view: hand the current buffer's edits back, remember where it was, and put the
        /// next one's text, selection and scroll position in place.
        func show(_ next: EditorBuffer) {
            guard let textView else { return }
            if let previous = buffer {
                textView.breakUndoCoalescing()
                saveViewState(of: previous)
                previous.flushPendingEdits()
            }
            flushWork?.cancel()
            // Another editor may still hold edits to `next` it has not handed over (during a layout switch the new
            // editor can be made before the old one is dismantled): take them before reading its text.
            next.flushPendingEdits()
            buffer = next
            loadedToken = next.reloadToken
            textView.language = next.language
            textView.string = next.text
            textView.applyBaseAttributes()
            let length = textView.textStorage?.length ?? 0
            let selection = next.viewSelection
            let location = min(selection.location, length)
            textView.setSelectedRange(NSRange(location: location, length: min(selection.length, length - location)))
            restoreScroll(topCharacter: min(next.viewTopCharacter, length))
            scheduleCaret()
        }

        /// The buffer took new text from outside the editor (the agent, a reload from disk). Replace only the span
        /// that differs, so the scroll position, the caret and the colours around it survive.
        func reloadFromBuffer() {
            guard let buffer, let textView, let storage = textView.textStorage else { return }
            loadedToken = buffer.reloadToken
            flushWork?.cancel()
            let new = buffer.text as NSString
            if let diff = TextDiff.changedRange(from: storage.mutableString, to: new) {
                var selection = textView.selectedRange()
                let delta = diff.new.length - diff.old.length
                storage.beginEditing()
                storage.replaceCharacters(in: diff.old, with: new.substring(with: diff.new))
                storage.endEditing()
                if selection.location >= NSMaxRange(diff.old) {
                    selection.location += delta
                } else if NSMaxRange(selection) > diff.old.location {
                    selection = NSRange(location: min(selection.location, NSMaxRange(diff.new)), length: 0)
                }
                selection.location = min(selection.location, storage.length)
                selection.length = min(selection.length, storage.length - selection.location)
                textView.setSelectedRange(selection)
                if textView.language.hasSyntax {
                    textView.textEdited()
                } else {
                    textView.applyBaseAttributes(in: NSRange(location: diff.new.location,
                                                             length: diff.new.length))
                }
            }
            // Its actions describe the text as it was.
            buffer.undoManager.removeAllActions()
            scrollView?.verticalRulerView?.needsDisplay = true
            scheduleCaret()
        }

        /// Fit the text view to the clip view for the wrapping mode (on a mode or font change, and when the pane
        /// resizes).
        func layOut() {
            guard let textView, let scrollView, let wraps else { return }
            let size = scrollView.contentSize
            scrollView.hasHorizontalScroller = !wraps
            if wraps {
                // Wrapping: the container follows the view's width, and the view
                // follows the clip view.
                textView.isHorizontallyResizable = false
                textView.autoresizingMask = [.width]
                textView.textContainer?.widthTracksTextView = true
                textView.textContainer?.containerSize = NSSize(width: size.width,
                                                               height: CGFloat.greatestFiniteMagnitude)
                textView.minSize = NSSize(width: 0, height: size.height)
                if abs(textView.frame.width - size.width) > 0.5 {
                    textView.setFrameSize(NSSize(width: size.width, height: textView.frame.height))
                }
            } else {
                // Not wrapping: the container is unbounded and the view grows to
                // the longest line, which is what gives us horizontal scrolling. It
                // never gets narrower than the pane.
                let switching = textView.isHorizontallyResizable == false
                textView.isHorizontallyResizable = true
                textView.autoresizingMask = []
                textView.textContainer?.widthTracksTextView = false
                textView.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                                               height: CGFloat.greatestFiniteMagnitude)
                textView.minSize = NSSize(width: size.width, height: size.height)
                if switching { textView.sizeToFit() }
                if textView.frame.width < size.width {
                    textView.setFrameSize(NSSize(width: size.width, height: textView.frame.height))
                }
            }
            if textView.frame.height < size.height {
                textView.setFrameSize(NSSize(width: textView.frame.width, height: size.height))
            }
        }

        private func saveViewState(of buffer: EditorBuffer) {
            guard let textView, let layoutManager = textView.layoutManager,
                  let container = textView.textContainer else { return }
            buffer.viewSelection = textView.selectedRange()
            let glyphs = layoutManager.glyphRange(forBoundingRect: textView.visibleRect, in: container)
            buffer.viewTopCharacter = glyphs.length == 0 && glyphs.location == 0
                ? 0
                : layoutManager.characterIndexForGlyph(at: glyphs.location)
        }

        /// Scroll so `topCharacter`'s line is at the top — after the scroll view has tiled (it re-tiles once the
        /// ruler appears, which otherwise leaves the document scrolled a gutter's width to the right).
        private func restoreScroll(topCharacter: Int) {
            guard let scrollView else { return }
            Self.scroll(scrollView, textView: textView, to: topCharacter)
            DispatchQueue.main.async { [weak self, weak scrollView] in
                guard let self, let scrollView else { return }
                Self.scroll(scrollView, textView: self.textView, to: topCharacter)
            }
        }

        private static func scroll(_ scrollView: NSScrollView, textView: EditorTextView?, to character: Int) {
            guard character > 0, let textView, let layoutManager = textView.layoutManager,
                  (textView.textStorage?.length ?? 0) > character else {
                CodeEditorView.scrollToStart(scrollView)
                return
            }
            let glyph = layoutManager.glyphIndexForCharacter(at: character)
            let fragment = layoutManager.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            scrollView.contentView.scroll(to: NSPoint(x: 0, y: fragment.minY))
            scrollView.reflectScrolledClipView(scrollView.contentView)
            scrollView.verticalRulerView?.needsDisplay = true
        }

        // MARK: NSTextViewDelegate

        /// Each file keeps its own undo history: ⌘Z after a tab switch must not replay another file's edits here.
        func undoManager(for view: NSTextView) -> UndoManager? {
            buffer?.undoManager
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? EditorTextView, let buffer else { return }
            // Mark the buffer edited now (cheap); hand the text over once typing pauses, or when something needs it.
            buffer.noteEdited { [weak textView] in textView?.string }
            scheduleFlush()
            textView.textEdited()
            scrollView?.verticalRulerView?.needsDisplay = true
        }

        /// The caret moved (typing, a click, the arrow keys): the status bar's "Ln, Col" follows, once per run-loop
        /// turn, from the line index rather than a walk of the document.
        func textViewDidChangeSelection(_ notification: Notification) {
            scheduleCaret()
        }

        /// (Never written during a SwiftUI update: the caret is observed state.)
        private func scheduleCaret() {
            guard !caretScheduled else { return }
            caretScheduled = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.caretScheduled = false
                    self.publishCaret()
                }
            }
        }

        private func publishCaret() {
            guard let textView, let buffer else { return }
            let caret = textView.lineIndex.caret(at: textView.selectedRange().location)
            if buffer.caret != caret { buffer.caret = caret }
        }

        private func scheduleFlush() {
            flushWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.buffer?.flushPendingEdits() }
            }
            flushWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }
}

extension Language {
    /// Whether the highlighter has anything to colour (plain text is set once and left alone).
    var hasSyntax: Bool { !keywords.isEmpty || lineComment != nil || !quotes.isEmpty }
}

/// `NSTextView` with syntax highlighting and editor-shaped key handling.
final class EditorTextView: NSTextView, @preconcurrency NSTextStorageDelegate {
    var language: Language = .plain
    /// Where each line starts, patched on every edit; the caret and the gutter read line numbers from it.
    private(set) var lineIndex = LineStartIndex()
    private var highlightWork: DispatchWorkItem?
    /// Characters coloured since the last edit, so scrolling back over them costs nothing.
    private var highlighted = IndexSet()

    private var baseFont: NSFont { font ?? NSFont.monospacedSystemFont(ofSize: 13, weight: .regular) }

    /// Soft tabs, because mixing them into an agent-edited file is a mess.
    override func insertTab(_ sender: Any?) {
        insertText("    ", replacementRange: selectedRange())
    }

    /// Keep the previous line's indentation on Return.
    override func insertNewline(_ sender: Any?) {
        // `mutableString` rather than `string`: the latter copies the whole document.
        let text: NSString = textStorage?.mutableString ?? (string as NSString)
        let lineRange = text.lineRange(for: NSRange(location: selectedRange().location, length: 0))
        let line = text.substring(with: lineRange)
        let indent = String(line.prefix { $0 == " " || $0 == "\t" })
        super.insertNewline(sender)
        if !indent.isEmpty { insertText(indent, replacementRange: selectedRange()) }
    }

    // MARK: Line index

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        lineIndex.apply(editedRange: editedRange, changeInLength: delta, in: textStorage.mutableString)
    }

    // MARK: Highlighting

    /// Plain font and colour over `range` (the whole text by default), and for what is typed next. Done once per
    /// file, font or appearance — never per keystroke, which used to re-lay-out the whole document.
    func applyBaseAttributes(in range: NSRange? = nil) {
        guard let storage = textStorage else { return }
        let attributes: [NSAttributedString.Key: Any] = [.font: baseFont, .foregroundColor: NSColor.labelColor]
        let full = NSRange(location: 0, length: storage.length)
        let target = range.map { NSIntersectionRange($0, full) } ?? full
        if target.length > 0 {
            storage.beginEditing()
            storage.setAttributes(attributes, range: target)
            storage.endEditing()
        }
        typingAttributes = attributes
        if range == nil {
            highlighted = IndexSet()
            scheduleHighlight(after: 0)
        }
    }

    /// The text changed: what was coloured may be stale.
    func textEdited() {
        highlighted = IndexSet()
        scheduleHighlight()
    }

    func scheduleHighlight(after delay: TimeInterval = 0.08) {
        guard language.hasSyntax else { return }
        highlightWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.highlightVisible() }
        }
        highlightWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    func rehighlightAll() {
        highlighted = IndexSet()
        highlightVisible()
    }

    /// Colour what is on screen, plus a screenful either side so scrolling
    /// does not reveal uncoloured text — skipping what is already coloured.
    private func highlightVisible() {
        guard language.hasSyntax,
              let storage = textStorage, let layoutManager, let container = textContainer else { return }
        let visible = visibleRect
        let padded = NSRect(x: visible.origin.x, y: max(0, visible.origin.y - visible.height),
                            width: visible.width, height: visible.height * 3)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: padded, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        var range = charRange.length == 0
            ? NSRange(location: 0, length: min(storage.length, 20_000))
            : charRange
        range = storage.mutableString.lineRange(for: range)
        guard range.length > 0 else { return }
        let missing = IndexSet(integersIn: range.location..<NSMaxRange(range)).subtracting(highlighted)
        guard let first = missing.first, let last = missing.last else { return }
        let span = NSRange(location: first, length: last - first + 1)
        SyntaxHighlighter.apply(to: storage, language: language, range: span, font: baseFont,
                                appearance: effectiveAppearance)
        highlighted.insert(integersIn: span.location..<NSMaxRange(span))
    }

    override func viewDidEndLiveResize() {
        super.viewDidEndLiveResize()
        scheduleHighlight()
    }

    /// The palette's blended colours are fixed per appearance: recolour on a light/dark switch.
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        highlighted = IndexSet()
        scheduleHighlight(after: 0)
    }
}

/// Line-number gutter.
final class LineNumberRuler: NSRulerView {
    /// Gutter width. The editor insets its text by this much.
    static let thickness: CGFloat = 44

    var font: NSFont = .monospacedSystemFont(ofSize: 11, weight: .regular) {
        didSet {
            normalAttributes[.font] = font
            currentAttributes[.font] = font
            needsDisplay = true
        }
    }
    private lazy var normalAttributes: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: NSColor.tertiaryLabelColor,
    ]
    private lazy var currentAttributes: [NSAttributedString.Key: Any] = [
        .font: font, .foregroundColor: NSColor.labelColor,
    ]

    init(textView: NSTextView) {
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = Self.thickness
        reservedThicknessForMarkers = 0
        reservedThicknessForAccessoryView = 0
        if let editorFont = textView.font { font = editorFont }
        // AppKit does not clip subviews by default, and a ruler whose frame is
        // wider than its rule paints straight over the editor and the tab bar.
        clipsToBounds = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(redraw),
            name: NSView.boundsDidChangeNotification,
            object: textView.enclosingScrollView?.contentView
        )
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func redraw() { needsDisplay = true }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let textView = clientView as? EditorTextView,
              let layoutManager = textView.layoutManager,
              let container = textView.textContainer,
              let storage = textView.textStorage else { return }

        // Paint only the gutter itself, never the area the text occupies.
        let gutter = rect.intersection(NSRect(x: 0, y: rect.minY,
                                              width: ruleThickness, height: rect.height))
        Theme.editorBackgroundNS.setFill()
        gutter.fill()
        NSColor.separatorColor.setFill()
        NSRect(x: ruleThickness - 1, y: gutter.minY, width: 1, height: gutter.height).fill()

        // Read the storage in place (`string` copies the document) and take the first line's number from the
        // line index rather than counting every line above it.
        let text: NSString = storage.mutableString
        let index = textView.lineIndex
        let visible = textView.visibleRect
        let glyphRange = layoutManager.glyphRange(forBoundingRect: visible, in: container)
        let charRange = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)

        var lineNumber = index.line(containing: charRange.location) + 1
        let inset = textView.textContainerInset.height
        let originY = convert(NSPoint.zero, from: textView).y
        let currentLine = index.line(containing: min(textView.selectedRange().location, text.length)) + 1

        var position = index.start(ofLine: lineNumber - 1)
        while position <= NSMaxRange(charRange), position <= text.length {
            let lineRange = text.lineRange(for: NSRange(location: position, length: 0))
            let fragment = layoutManager.lineFragmentRect(
                forGlyphAt: layoutManager.glyphIndexForCharacter(at: lineRange.location),
                effectiveRange: nil
            )
            let label = "\(lineNumber)" as NSString
            let attributes = lineNumber == currentLine ? currentAttributes : normalAttributes
            let size = label.size(withAttributes: attributes)
            let y = fragment.minY + originY + inset + (fragment.height - size.height) / 2
            label.draw(at: NSPoint(x: ruleThickness - size.width - 8, y: y), withAttributes: attributes)

            lineNumber += 1
            let next = NSMaxRange(lineRange)
            if next <= position { break }
            position = next
        }
    }
}
