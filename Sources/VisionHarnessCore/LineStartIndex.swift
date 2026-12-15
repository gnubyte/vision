import Foundation

/// Where each line of a document starts, as UTF-16 offsets (what `NSRange` and `NSTextView` count in).
///
/// The editor needs "which line is offset N on" on every caret move and every gutter redraw. Walking the text from
/// the top each time is O(document); this index answers in O(log lines) and is patched in place on each edit, so a
/// keystroke costs the length of the edit, not the length of the file. Lines break at "\n" only, as
/// `EditorBuffer.Caret` counts them.
public struct LineStartIndex: Equatable, Sendable {
    /// Ascending; always starts with 0.
    public private(set) var starts: [Int] = [0]

    public init() {}

    public init(_ text: NSString) {
        rebuild(text)
    }

    public var lineCount: Int { starts.count }

    public mutating func rebuild(_ text: NSString) {
        starts = [0]
        Self.scanNewlines(in: text, range: NSRange(location: 0, length: text.length)) { starts.append($0 + 1) }
    }

    /// Patch the index after an edit. `range` is the edited span in the *new* text (as
    /// `NSTextStorage.editedRange` gives it) and `delta` the change in length.
    public mutating func apply(editedRange range: NSRange, changeInLength delta: Int, in text: NSString) {
        let location = max(0, min(range.location, text.length))
        let newEnd = min(text.length, location + range.length)
        let oldEnd = newEnd - delta
        // Lines starting at or before the edit are untouched (their break lies before it).
        let keep = Self.upperBound(starts, location)
        // Lines that started inside the replaced span are gone; the ones after it move by `delta`.
        let firstAfter = Self.upperBound(starts, oldEnd)
        var patched = Array(starts[0..<keep])
        patched.reserveCapacity(starts.count + 8)
        Self.scanNewlines(in: text, range: NSRange(location: location, length: newEnd - location)) {
            patched.append($0 + 1)
        }
        if firstAfter < starts.count {
            for start in starts[firstAfter...] { patched.append(start + delta) }
        }
        starts = patched
    }

    /// The 0-based line containing `offset` (an offset past the end is on the last line).
    public func line(containing offset: Int) -> Int {
        max(0, Self.upperBound(starts, offset) - 1)
    }

    /// The UTF-16 offset the 0-based `line` starts at.
    public func start(ofLine line: Int) -> Int {
        starts[max(0, min(line, starts.count - 1))]
    }

    /// The caret (both from 1) at `offset`.
    public func caret(at offset: Int) -> EditorBuffer.Caret {
        let line = line(containing: offset)
        return EditorBuffer.Caret(line: line + 1, column: max(0, offset - starts[line]) + 1)
    }

    /// Index of the first element greater than `value`.
    private static func upperBound(_ array: [Int], _ value: Int) -> Int {
        var low = 0
        var high = array.count
        while low < high {
            let mid = (low + high) / 2
            if array[mid] <= value { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Calls `found` with the offset of each "\n" in `range`, reading the string in chunks (no Swift copy of it).
    private static func scanNewlines(in text: NSString, range: NSRange, _ found: (Int) -> Void) {
        guard range.length > 0 else { return }
        let chunk = 4096
        var buffer = [unichar](repeating: 0, count: chunk)
        var position = range.location
        let end = NSMaxRange(range)
        while position < end {
            let length = min(chunk, end - position)
            buffer.withUnsafeMutableBufferPointer { pointer in
                text.getCharacters(pointer.baseAddress!, range: NSRange(location: position, length: length))
                for i in 0..<length where pointer[i] == 0x0A { found(position + i) }
            }
            position += length
        }
    }
}

/// The span two versions of a text differ in: what is left after their common prefix and suffix.
/// Replacing just that span keeps the scroll position, the caret and the colours of everything around it.
public enum TextDiff {
    /// nil when the texts are equal. Never splits a surrogate pair.
    public static func changedRange(from old: NSString, to new: NSString) -> (old: NSRange, new: NSRange)? {
        let oldLength = old.length
        let newLength = new.length
        let limit = min(oldLength, newLength)
        var prefix = 0
        while prefix < limit, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
        if prefix == oldLength, prefix == newLength { return nil }
        // Back off a split surrogate pair.
        if prefix > 0, prefix < limit, UTF16.isLeadSurrogate(old.character(at: prefix - 1)) { prefix -= 1 }
        var suffix = 0
        while suffix < limit - prefix,
              old.character(at: oldLength - 1 - suffix) == new.character(at: newLength - 1 - suffix) {
            suffix += 1
        }
        if suffix > 0, suffix < limit - prefix, UTF16.isTrailSurrogate(old.character(at: oldLength - suffix)) {
            suffix -= 1
        }
        return (NSRange(location: prefix, length: oldLength - prefix - suffix),
                NSRange(location: prefix, length: newLength - prefix - suffix))
    }
}
