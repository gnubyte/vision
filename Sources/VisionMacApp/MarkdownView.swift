import SwiftUI
import VisionHarnessCore

/// Renders markdown blocks. Everything stays selectable.
struct MarkdownView: View {
    let source: String
    /// Tool cards and results are already code; skip block parsing for them.
    var monospaced = false
    /// Throttle re-parsing to ~3×/second while `source` changes rapidly
    /// (streaming). A long reply re-parsed per delta is O(n²) on the main
    /// thread and freezes the whole window; a third of a second of lag on the
    /// last bubble is invisible. Settled text is always parsed exactly.
    var throttled = false

    var body: some View {
        if monospaced {
            Text(source)
                .font(Theme.codeFont).fontDesign(.monospaced)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            // One view for the reply's whole life, streaming or settled: when the stream ends the blocks already on
            // screen stay (their layout, a code block's "copied" tick, a selection) instead of being rebuilt.
            MarkdownBody(source: source, live: throttled)
        }
    }
}

/// When the streaming bubble may parse again, and which parse is still wanted. A reference kept in `@State` and
/// never observed: its bookkeeping changes many times a second and must not redraw anything.
@MainActor
final class MarkdownParsePacer {
    /// The fewest seconds between two parses of a streaming reply.
    static let interval: TimeInterval = 0.3

    /// The newest text seen (a parse already waiting picks it up when it runs).
    var latest = ""
    /// The text the blocks on screen were parsed from.
    var parsed = ""
    /// A parse is scheduled or running.
    var pending = false
    var lastParsedAt = Date.distantPast
    /// Bumped to drop parses still in flight (the stream ended, the view is going).
    private(set) var generation = 0

    /// How long to wait before the next parse, from `now`.
    func delay(now: Date) -> TimeInterval {
        max(0, Self.interval - now.timeIntervalSince(lastParsedAt))
    }

    func cancel() {
        generation += 1
        pending = false
    }
}

/// A reply's blocks. Settled text is parsed once (`Markdown.parseCached`); while it streams the text is parsed off the
/// main thread at most every `MarkdownParsePacer.interval`, and the body shows the blocks parsed last. Partial texts
/// never go into the shared caches: no one asks for them again, and they would push settled messages out.
private struct MarkdownBody: View {
    let source: String
    let live: Bool
    @State private var liveBlocks: [MarkdownBlock] = []
    @State private var liveParsed = false
    @State private var pacer = MarkdownParsePacer()

    var body: some View {
        MarkdownBlocks(blocks: shown, liveTail: live)
            .equatable()
            // Back on screen mid-stream (a lazy row scrolled away cancels its parse): catch up with the text now
            // rather than show the old blocks until the next chunk, which may be a while.
            .onAppear { if live, !liveParsed || pacer.parsed != source { showNow(source) } }
            .onChange(of: source) { _, text in if live { schedule(text) } }
            .onChange(of: live) { _, isLive in
                if isLive { showNow(source) } else { pacer.cancel() }
            }
            .onDisappear { pacer.cancel() }
    }

    private var shown: [MarkdownBlock] {
        guard live else { return Markdown.parseCached(source) }
        // (Before the first parse lands — the view just appeared mid-stream — parse here rather than flash empty.)
        return liveParsed ? liveBlocks : Markdown.parse(source)
    }

    private func showNow(_ text: String) {
        pacer.cancel()
        liveBlocks = Markdown.parse(text)
        liveParsed = true
        pacer.latest = text
        pacer.parsed = text
        pacer.lastParsedAt = Date()
    }

    private func schedule(_ text: String) {
        pacer.latest = text
        guard !pacer.pending else { return }
        pacer.pending = true
        let delay = pacer.delay(now: Date())
        let generation = pacer.generation
        Task { @MainActor in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
            guard generation == pacer.generation else { return }
            let text = pacer.latest
            let blocks = await Task.detached(priority: .userInitiated) { Markdown.parse(text) }.value
            guard generation == pacer.generation else { return }
            liveBlocks = blocks
            liveParsed = true
            pacer.parsed = text
            pacer.lastParsedAt = Date()
            pacer.pending = false
            // More text came while that parse ran: it gets its turn (the stream may have paused, sending no more).
            if pacer.latest != text { schedule(pacer.latest) }
        }
    }
}

/// A parsed document's blocks, top to bottom. Each block is known by its place in the document, not by its text: the
/// paragraph still streaming keeps its view while it grows, and two identical blocks (two rules, a repeated line)
/// never share an identity. Equatable, so a redraw that brings the same blocks (the streaming bubble between two
/// parses, a row redrawn for something else) stops here.
private struct MarkdownBlocks: View, Equatable {
    let blocks: [MarkdownBlock]
    /// The last block is still being written: its inline text isn't cached (see `MarkdownBody`).
    var liveTail = false

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
                BlockView(block: block, cached: !(liveTail && index == blocks.count - 1))
                    .equatable()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct BlockView: View, Equatable {
    let block: MarkdownBlock
    /// Whether the inline text goes through `Markdown.inlineCached` (everything but a streaming reply's last block).
    var cached = true

    private func inline(_ text: String) -> AttributedString {
        cached ? Markdown.inlineCached(text) : Markdown.inline(text)
    }

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(inline(text))
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .heading(let level, let text):
            Text(inline(text))
                .font(headingFont(level))
                .bold()
                .textSelection(.enabled)
                .padding(.top, level <= 2 ? 4 : 2)
                .frame(maxWidth: .infinity, alignment: .leading)

        case .code(let language, let text):
            CodeBlock(language: language, text: text)

        case .listItem(let marker, let text, let depth):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(marker)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(inline(text))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, CGFloat(depth) * 16)
            .frame(maxWidth: .infinity, alignment: .leading)

        case .quote(let text):
            HStack(spacing: 8) {
                Rectangle().fill(.secondary.opacity(0.4)).frame(width: 3)
                Text(inline(text))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

        case .table(let header, let rows):
            TableBlock(header: header, rows: rows, cached: cached)

        case .rule:
            Divider().padding(.vertical, 2)
        }
    }

    private func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: .title2
        case 2: .title3
        case 3: .headline
        default: .body
        }
    }
}

/// A fenced code block with a language tag and copy affordance.
private struct CodeBlock: View {
    let language: String?
    let text: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if let language {
                    Text(language)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    copyToPasteboard(text)
                    copied = true
                    Task {
                        try? await Task.sleep(nanoseconds: 1_200_000_000)
                        copied = false
                    }
                } label: {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Copy")
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)

            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(Theme.codeFont).fontDesign(.monospaced)
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(Theme.surfaceStrong, in: RoundedRectangle(cornerRadius: Theme.corner))
    }
}

/// A pipe table. Columns size to their content and the whole grid scrolls
/// sideways rather than squeezing the transcript.
private struct TableBlock: View {
    let header: [String]
    let rows: [[String]]
    var cached = true

    private func inline(_ text: String) -> AttributedString {
        cached ? Markdown.inlineCached(text) : Markdown.inline(text)
    }

    private var columnCount: Int {
        max(header.count, rows.map(\.count).max() ?? 0)
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 6) {
                GridRow {
                    ForEach(0..<columnCount, id: \.self) { column in
                        Text(inline(header.indices.contains(column) ? header[column] : ""))
                            .font(.callout.weight(.semibold))
                    }
                }
                Divider().gridCellColumns(columnCount)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(0..<columnCount, id: \.self) { column in
                            Text(inline(row.indices.contains(column) ? row[column] : ""))
                                .font(.callout)
                        }
                    }
                }
            }
            .textSelection(.enabled)
            .padding(10)
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: Theme.corner))
    }
}
