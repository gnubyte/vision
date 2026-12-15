import SwiftUI
import AppKit
import UniformTypeIdentifiers
import VisionHarnessCore

// MARK: - Pictures, files and folders in the composer and in the messages you sent
//
// What waits in the box shows above the prompt: pictures as small thumbnails (click to enlarge, × to take one off),
// linked folders and files as chips with their icon and name. ⌘V, the right-click Paste and a drop into the prompt take
// a picture (a screenshot, Preview's Copy, a browser's Copy Image) or files from Finder: a picture is attached, a folder
// becomes a folder chip, any other file a file chip (`ComposerLinks`). The message you send shows the same thumbnails
// and chips under its bubble; the message itself carries the links as lines with their absolute paths, which is what
// the model reads and what ⌃↑ brings back.

/// What a paste or a drop brought into the composer, besides text.
enum ComposerMedia {
    /// Files and folders, by URL.
    case files([URL])
    /// Picture data as the pasteboard had it (PNG, TIFF…).
    case image(Data)
}

/// Reading a pasteboard for the composer (`ComposerPaste` decides what it is).
@MainActor
enum ComposerPasteboard {
    /// The types the prompt reads besides text, so Paste is offered when the clipboard holds only a picture or a file.
    static let extraReadableTypes: [NSPasteboard.PasteboardType] = [
        .fileURL, .png, .tiff, NSPasteboard.PasteboardType(UTType.jpeg.identifier),
        NSPasteboard.PasteboardType(UTType.heic.identifier), NSPasteboard.PasteboardType(UTType.gif.identifier),
    ]

    /// What the pasteboard holds, decided without reading its data (for a drag still in the air).
    static func choice(_ pasteboard: NSPasteboard) -> ComposerPaste {
        ComposerPaste.choice(types: pasteboard.types?.map(\.rawValue) ?? [],
                             string: pasteboard.string(forType: .string))
    }

    /// The picture or the files the pasteboard holds, or nil when it is text (and the prompt should paste it).
    static func media(in pasteboard: NSPasteboard) -> ComposerMedia? {
        switch choice(pasteboard) {
        case .text:
            return nil
        case .files:
            let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                                              options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            return urls.isEmpty ? nil : .files(urls)
        case .image:
            for type in extraReadableTypes where type != .fileURL {
                if let data = pasteboard.data(forType: type) { return .image(data) }
            }
            return NSImage(pasteboard: pasteboard)?.tiffRepresentation.map(ComposerMedia.image)
        }
    }

    /// How a file from a paste or a drop joins the message.
    enum Role: Sendable { case folder, image, file }

    /// Each URL with how it joins: a folder, a picture (attached), or any other file (linked by path). Looks at the
    /// disk, so it runs off the main thread.
    nonisolated static func roles(of urls: [URL]) async -> [(url: URL, role: Role)] {
        await Task.detached(priority: .userInitiated) {
            urls.map { url in
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .contentTypeKey])
                // An app or a bundle is a file to the person who dragged it, not a folder to work in.
                if values?.isDirectory == true, values?.isPackage != true { return (url, .folder) }
                let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
                return (url, type?.conforms(to: .image) == true ? .image : .file)
            }
        }.value
    }
}

/// The prompt's text view: a picture or files pasted (⌘V, Edit ▸ Paste, the right-click Paste) or dropped onto it go
/// to `onMedia` instead of becoming text. A plain-text NSTextView doesn't read pictures at all, so on its own its Paste
/// stays greyed out with a screenshot on the clipboard and a dropped file turns into its path.
final class ComposerTextView: NSTextView {
    var onMedia: ((ComposerMedia) -> Void)?
    /// Sends the prompt, as Return does: voice input's "send it" and "send when I stop talking" use it.
    var onSubmit: (() -> Void)?

    /// The prompt that last had the keyboard focus, for voice input when the focus is elsewhere.
    static weak var lastFocused: ComposerTextView?

    override func becomeFirstResponder() -> Bool {
        let became = super.becomeFirstResponder()
        if became { Self.lastFocused = self }
        return became
    }

    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] {
        let own = super.readablePasteboardTypes
        guard onMedia != nil else { return own }
        return own + ComposerPasteboard.extraReadableTypes.filter { !own.contains($0) }
    }

    override func paste(_ sender: Any?) {
        if takeMedia(from: .general) { return }
        super.paste(sender)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsMedia(sender.draggingPasteboard) ? .copy : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        acceptsMedia(sender.draggingPasteboard) ? .copy : super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        if takeMedia(from: sender.draggingPasteboard) { return true }
        return super.performDragOperation(sender)
    }

    private func acceptsMedia(_ pasteboard: NSPasteboard) -> Bool {
        isEditable && onMedia != nil && ComposerPasteboard.choice(pasteboard) != .text
    }

    func takeMedia(from pasteboard: NSPasteboard) -> Bool {
        guard isEditable, let onMedia, let media = ComposerPasteboard.media(in: pasteboard) else { return false }
        onMedia(media)
        return true
    }
}

// MARK: - The tray above the prompt

/// What waits to go out with the next message, above the prompt: picture thumbnails, then folder and file chips.
struct ComposerTray: View {
    @Binding var folders: [String]
    @Binding var fileLinks: [String]
    @Binding var attachments: [MessageAttachment]
    @State private var enlarged: EnlargedImage?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 8) {
                ForEach(attachments.filter { $0.kind == .image }, id: \.trayID) { attachment in
                    MediaThumbnail(source: .data(attachment.data), name: attachment.name,
                                   onEnlarge: { enlarged = EnlargedImage(data: $0, name: attachment.name) },
                                   onRemove: { attachments.removeAll { $0 == attachment } })
                }
                ForEach(folders, id: \.self) { folder in
                    LinkChip(link: .folder(folder), note: "joins this chat with your message") {
                        folders.removeAll { $0 == folder }
                    }
                }
                ForEach(fileLinks, id: \.self) { file in
                    LinkChip(link: .file(file), note: "the message names it by its full path") {
                        fileLinks.removeAll { $0 == file }
                    }
                }
                ForEach(attachments.filter { $0.kind != .image }, id: \.trayID) { attachment in
                    LinkChip(name: attachment.name, icon: LinkChip.icon(forFileNamed: attachment.name),
                             help: "\(attachment.name) — sent with your message") {
                        attachments.removeAll { $0 == attachment }
                    }
                }
            }
            // Room for the thumbnails' remove buttons, which sit over their corners.
            .padding(.top, 5)
            .padding(.trailing, 5)
            .padding(.bottom, 2)
        }
        .sheet(item: $enlarged) { item in
            EnlargedImageSheet(item: item) { enlarged = nil }
        }
    }
}

private extension MessageAttachment {
    /// Identity in a list without hashing the bytes on every redraw.
    var trayID: String { "\(name)|\(data.count)|\(data.suffix(256).hashValue)" }
}

/// A picture as a small rounded thumbnail: click to enlarge, right-click to copy or save, × (when given) to take it off.
/// Decoded off the main thread at the size it is shown.
struct MediaThumbnail: View {
    static let side: CGFloat = 56

    let source: ImageSource
    let name: String
    var onEnlarge: (Data) -> Void
    var onRemove: (() -> Void)? = nil
    @State private var thumbnail: NSImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface)
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: failed ? "photo.badge.exclamationmark" : "photo")
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: Self.side, height: Self.side)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline))
        .contentShape(Rectangle())
        .onTapGesture { enlarge() }
        .imageMenu(source, name: name, enlarge: onEnlarge)
        .overlay(alignment: .topTrailing) {
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, Color.black.opacity(0.6))
                }
                .buttonStyle(.plain)
                .offset(x: 5, y: -5)
                .help("Remove \(name)")
                .accessibilityLabel("Remove \(name)")
            }
        }
        .help("\(name) — click to enlarge, right-click to copy or save")
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Picture \(name)")
        .task(id: sourceKey) { await load() }
    }

    /// What the thumbnail is of, cheap to compare on every redraw (comparing the bytes themselves is not).
    private var sourceKey: String {
        switch source {
        case .data(let data): return "\(data.count)|\(data.suffix(256).hashValue)"
        case .file(let url): return url.path
        }
    }

    private func enlarge() {
        Task { @MainActor in
            if let data = await source.load() { onEnlarge(data) }
        }
    }

    private func load() async {
        let source = source
        let pixels = Int(Self.side * 2)
        let small = await Task.detached(priority: .utility) { () -> Data? in
            guard let data = await source.load() else { return nil }
            return ImageThumbnails.make(from: data, maxEdge: pixels)
        }.value
        guard !Task.isCancelled else { return }
        if let small, let image = NSImage(data: small) {
            thumbnail = image
        } else {
            failed = true
        }
    }
}

/// A folder or a file as a chip: its icon and name, the full path on hover and in the right-click menu, and × (when
/// given) to take it off.
struct LinkChip: View {
    let name: String
    let icon: NSImage
    let help: String
    var path: String? = nil
    var onRemove: (() -> Void)? = nil

    init(name: String, icon: NSImage, help: String, path: String? = nil, onRemove: (() -> Void)? = nil) {
        self.name = name
        self.icon = icon
        self.help = help
        self.path = path
        self.onRemove = onRemove
    }

    init(link: ComposerLink, note: String? = nil, onRemove: (() -> Void)? = nil) {
        self.init(name: link.name,
                  icon: link.kind == .folder ? Self.folderIcon : Self.icon(forFileNamed: link.name),
                  help: link.path + (note.map { " — \($0)" } ?? ""),
                  path: link.path, onRemove: onRemove)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(nsImage: icon)
                .resizable()
                .frame(width: 18, height: 18)
            Text(name)
                .font(Theme.mono(11))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 220, alignment: .leading)
                .fixedSize(horizontal: true, vertical: false)
            if let onRemove {
                Button(action: onRemove) {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove \(name)")
                .accessibilityLabel("Remove \(name)")
            }
        }
        .padding(.leading, 6)
        .padding(.trailing, onRemove == nil ? 9 : 6)
        .padding(.vertical, 5)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
        .help(help)
        .contextMenu {
            if let path {
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(path, forType: .string)
                }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
        }
    }

    /// Icons by type, not by file: Finder's icon for the kind, without reading the disk.
    static let folderIcon = NSWorkspace.shared.icon(for: .folder)

    static func icon(forFileNamed name: String) -> NSImage {
        let ext = (name as NSString).pathExtension
        return NSWorkspace.shared.icon(for: ext.isEmpty ? .data : (UTType(filenameExtension: ext) ?? .data))
    }
}

// MARK: - Under a sent message

/// The pictures, files and links a message you sent carried, under its bubble: the same thumbnails and chips the
/// composer showed.
struct SentMedia: View {
    let links: [ComposerLink]
    let attachments: [AttachmentReference]
    @State private var enlarged: EnlargedImage?

    var body: some View {
        TrailingFlow(spacing: 6) {
            ForEach(attachments.filter(\.isImage)) { file in
                if let path = file.path {
                    MediaThumbnail(source: .file(URL(fileURLWithPath: path)), name: file.name,
                                   onEnlarge: { enlarged = EnlargedImage(data: $0, name: file.name) })
                }
            }
            ForEach(attachments.filter { !$0.isImage }) { file in
                LinkChip(name: file.name, icon: LinkChip.icon(forFileNamed: file.name),
                         help: "\(file.name) — sent with this message")
            }
            ForEach(links, id: \.self) { link in
                LinkChip(link: link)
            }
        }
        .sheet(item: $enlarged) { item in
            EnlargedImageSheet(item: item) { enlarged = nil }
        }
    }
}

/// Wraps its items onto as many lines as they need, each line against the right edge (under a bubble on the right).
struct TrailingFlow: Layout {
    var spacing: CGFloat = 6

    private func rows(_ subviews: Subviews, width: CGFloat) -> [[(index: Int, size: CGSize)]] {
        var rows: [[(index: Int, size: CGSize)]] = [[]]
        var x: CGFloat = 0
        for (index, subview) in subviews.enumerated() {
            let size = subview.sizeThatFits(.unspecified)
            if x + size.width > width, !(rows.last?.isEmpty ?? true) {
                rows.append([])
                x = 0
            }
            rows[rows.count - 1].append((index, size))
            x += size.width + spacing
        }
        return rows
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let all = rows(subviews, width: proposal.width ?? .infinity)
        let widest = all.map { row in row.map(\.size.width).reduce(0, +) + spacing * CGFloat(max(row.count - 1, 0)) }.max() ?? 0
        let height = all.map { $0.map(\.size.height).max() ?? 0 }.reduce(0, +) + spacing * CGFloat(max(all.count - 1, 0))
        return CGSize(width: min(widest, proposal.width ?? widest), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(subviews, width: bounds.width) {
            let rowWidth = row.map(\.size.width).reduce(0, +) + spacing * CGFloat(max(row.count - 1, 0))
            let rowHeight = row.map(\.size.height).max() ?? 0
            var x = bounds.maxX - rowWidth
            for item in row {
                subviews[item.index].place(at: CGPoint(x: x, y: y + (rowHeight - item.size.height) / 2),
                                           proposal: ProposedViewSize(item.size))
                x += item.size.width + spacing
            }
            y += rowHeight + spacing
        }
    }
}
