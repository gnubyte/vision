import SwiftUI
import AppKit
import UniformTypeIdentifiers
import ImageIO
import Quartz
import VisionHarnessCore

// MARK: - Pictures, files and folders in the composer and in the messages you sent
//
// What waits in the box shows inside it, above the prompt, as cards: a picture as a square thumbnail (click to
// enlarge), a folder or file as a document tile with its type ("PDF", "DMG"), its name and its size (click to Quick
// Look); × on hover takes one off. ⌘V, the right-click Paste and a drop into the prompt take a picture (a screenshot,
// Preview's Copy, a browser's Copy Image) or files from Finder: a picture is attached, a folder becomes a folder card,
// any other file a file card linked by path (`ComposerLinks`). The message you send shows the same cards under its
// bubble; the message itself carries the links as lines with their absolute paths, which is what the model reads.
//
// A prompt brought back into the box (⌃↑, Prompt History ▸ Reuse, a draft after a relaunch, a message the agent never
// read) turns its pictures and files into lines too — "Attached image: /…/attachments/ab12…-shot.png" — so it is all
// text you can read and edit. While those lines are in the prompt the tray shows them as cards with a dashed outline,
// and sending makes each picture still on disk a picture of the message again.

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

/// Sizes and corners shared by every attachment card, in the composer and under a sent message.
enum AttachmentCard {
    /// A card's height in the composer: a picture is a square of it, a file or folder card is a row this tall.
    static let height: CGFloat = 64
    /// Under a sent message, a file card is a little smaller; pictures stay this square.
    static let compactHeight: CGFloat = 50
    static let corner: CGFloat = 12
    /// The widest a card's name runs before it is cut in the middle.
    static let nameWidth: CGFloat = 220
}

/// What waits to go out with the next message, inside the composer above the prompt: pictures as square thumbnails,
/// folders and files as cards with a document tile, the name and the size. Pictures and files the prompt's own text
/// names by path ("Attached image: /…", a recalled prompt) show too, with a dashed outline: × takes the line out of the
/// text. One row, as tall as a card, scrolling sideways when there are more than fit — so the box grows by one fixed
/// step when the tray appears, and never again while thumbnails load.
struct ComposerTray: View {
    @Binding var folders: [String]
    @Binding var fileLinks: [String]
    @Binding var attachments: [MessageAttachment]
    /// Pictures and files the prompt's text names (`ComposerLinks.referenced`).
    var referenced: [ComposerLink] = []
    /// Takes a referenced picture's or file's line out of the prompt.
    var onRemoveReference: (ComposerLink) -> Void = { _ in }
    @State private var enlarged: EnlargedImage?
    /// The cards' width, and the tray's: wider cards than tray fade out at the right edge, so the ones past it are
    /// seen to be there.
    @State private var contentWidth: CGFloat = 0
    @State private var trayWidth: CGFloat = 0
    private var overflows: Bool { contentWidth > trayWidth + 1 }
    /// How far the fade reaches in from the right edge.
    private static let fade: CGFloat = 28

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .center, spacing: 8) {
                ForEach(attachments.filter { $0.kind == .image }, id: \.trayID) { attachment in
                    ImageCard(source: .data(attachment.data), name: attachment.name,
                              onEnlarge: { enlarged = EnlargedImage(data: $0, name: attachment.name) },
                              onRemove: { attachments.removeAll { $0 == attachment } })
                }
                ForEach(referencedPictures, id: \.self) { link in
                    ImageCard(source: .file(URL(fileURLWithPath: link.path)),
                              name: AttachmentStore.attachedName(ofKeptFile: link.path), referencedPath: link.path,
                              onEnlarge: { enlarged = EnlargedImage(data: $0, name: link.name) },
                              onRemove: { onRemoveReference(link) })
                }
                ForEach(folders, id: \.self) { folder in
                    FileCard(name: ComposerLink.folder(folder).name, path: folder, isFolder: true,
                             note: "joins this chat with your message") {
                        folders.removeAll { $0 == folder }
                    }
                }
                ForEach(fileLinks, id: \.self) { file in
                    FileCard(name: ComposerLink.file(file).name, path: file,
                             note: "the message names it by its full path") {
                        fileLinks.removeAll { $0 == file }
                    }
                }
                ForEach(attachments.filter { $0.kind != .image }, id: \.trayID) { attachment in
                    FileCard(name: attachment.name, bytes: attachment.data.count, data: attachment.data,
                             note: "sent with your message") {
                        attachments.removeAll { $0 == attachment }
                    }
                }
                ForEach(referencedFiles, id: \.self) { link in
                    FileCard(name: AttachmentStore.attachedName(ofKeptFile: link.path), path: link.path,
                             referenced: true, note: "named in the prompt by its full path") {
                        onRemoveReference(link)
                    }
                }
            }
            // Room for the remove buttons, which sit over the cards' corners.
            .padding(.top, 7)
            .padding(.trailing, 7)
            .padding(.leading, 1)
            .padding(.bottom, 1)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
            // Scrolled to the end, the last card sits clear of the fade.
            .padding(.trailing, overflows ? Self.fade : 0)
        }
        .frame(height: AttachmentCard.height + 8)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { trayWidth = $0 }
        .mask {
            if overflows {
                LinearGradient(stops: [.init(color: .black, location: 0),
                                       .init(color: .black, location: max(0, 1 - Self.fade / max(trayWidth, 1))),
                                       .init(color: .clear, location: 1)],
                               startPoint: .leading, endPoint: .trailing)
            } else {
                Color.black
            }
        }
        .sheet(item: $enlarged) { item in
            EnlargedImageSheet(item: item) { enlarged = nil }
        }
    }

    private var referencedPictures: [ComposerLink] { referenced.filter { $0.kind == .image } }

    /// File lines the text names, less the ones a chip already shows.
    private var referencedFiles: [ComposerLink] {
        referenced.filter { $0.kind == .file && !fileLinks.contains($0.path) }
    }
}

extension MessageAttachment {
    /// Identity in a list without hashing the bytes on every redraw.
    var trayID: String { "\(name)|\(data.count)|\(data.suffix(256).hashValue)" }
}

// MARK: - The cards

/// A picture as a square thumbnail card: click to enlarge, right-click to copy, save or find it, × on hover (when
/// given) to take it off. Decoded off the main thread at the size it is shown, and remembered for the next redraw.
/// A picture the prompt names by path (`referencedPath`) has a dashed outline; one that isn't there any more shows a
/// broken picture with the path in its tooltip.
struct ImageCard: View {
    let source: ImageSource
    let name: String
    var side: CGFloat = AttachmentCard.height
    var referencedPath: String? = nil
    var onEnlarge: (Data) -> Void
    var onRemove: (() -> Void)? = nil
    @State private var thumbnail: NSImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            Theme.surface
            if let thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFill()
            } else if failed {
                VStack(spacing: 3) {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.system(size: 17))
                    Text(path == nil ? "Can't show" : "Missing")
                        .font(.system(size: 9.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
            } else {
                Image(systemName: "photo")
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: AttachmentCard.corner, style: .continuous))
        .overlay(CardOutline(referenced: referencedPath != nil))
        .overlay(alignment: .bottomLeading) {
            if referencedPath != nil, thumbnail != nil {
                Image(systemName: "link")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(3.5)
                    .background(Color.black.opacity(0.55), in: Circle())
                    .padding(4)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: AttachmentCard.corner, style: .continuous))
        .onTapGesture { enlarge() }
        .contextMenu { menu }
        .help(help)
        .cardChrome(label: (referencedPath != nil ? "Picture named in the prompt, " : "Picture ") + name,
                    activate: enlarge, onRemove: onRemove)
        .task(id: sourceKey) { await load() }
    }

    private var path: String? {
        if case .file(let url) = source { return url.path }
        return nil
    }

    private var help: String {
        if failed, let path { return "Not found: \(path)" }
        if let referencedPath {
            return "\(referencedPath)\nNamed in the prompt — sent as a picture with it. Click to enlarge."
        }
        return "\(name) — click to enlarge, right-click to copy or save"
    }

    @ViewBuilder
    private var menu: some View {
        if !failed {
            Button("Enlarge") { enlarge() }
            Button("Copy Image") {
                Task { @MainActor in if let data = await source.load() { ImageClipboard.copy(data) } }
            }
            Button("Save Image…") {
                Task { @MainActor in if let data = await source.load() { ImageClipboard.save(data, suggestedName: name) } }
            }
        }
        if let path {
            Divider()
            if !failed {
                Button("Quick Look") { QuickLookPreview.shared.show(URL(fileURLWithPath: path)) }
                Button("Reveal in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            }
            Button("Copy Path") { CardActions.copy(path) }
        }
        if let onRemove {
            Divider()
            Button("Remove", action: onRemove)
        }
    }

    /// What the thumbnail is of, cheap to compare on every redraw (comparing the bytes themselves is not).
    private var sourceKey: String {
        switch source {
        case .data(let data): return "\(data.count)|\(data.suffix(256).hashValue)|\(side)"
        case .file(let url): return "\(url.path)|\(side)"
        }
    }

    private func enlarge() {
        guard !failed else { return }
        Task { @MainActor in
            if let data = await source.load() { onEnlarge(data) }
        }
    }

    private func load() async {
        let key = sourceKey
        if let cached = CardThumbnails.cache.object(forKey: key as NSString) {
            thumbnail = cached
            failed = false
            return
        }
        let source = source
        let pixels = Int(side * 2)
        let small = await Task.detached(priority: .utility) { () -> Data? in
            switch source {
            case .data(let data): return ImageThumbnails.make(from: data, maxEdge: pixels)
            // Straight from the file: ImageIO reads what the thumbnail needs, not the whole picture into memory.
            case .file(let url): return CardThumbnails.make(fromFile: url, maxEdge: pixels)
            }
        }.value
        guard !Task.isCancelled else { return }
        if let small, let image = NSImage(data: small) {
            CardThumbnails.cache.setObject(image, forKey: key as NSString)
            thumbnail = image
            failed = false
        } else {
            thumbnail = nil
            failed = true
        }
    }
}

/// Thumbnails already decoded, so a card scrolled back into view (or redrawn) doesn't decode its picture again.
@MainActor
enum CardThumbnails {
    static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 300
        return cache
    }()

    /// A small JPEG of the picture file at `url`, at most `maxEdge` pixels on its long side; nil when it isn't there
    /// or isn't a picture.
    nonisolated static func make(fromFile url: URL, maxEdge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }
}

/// A folder or a file as a card: a tile (a document outline with the file's type on it — "PDF", "DMG", "SWIFT" — or a
/// folder), then the name and, under it, the size or "Folder". Click to Quick Look it; right-click to open, reveal or
/// copy its path; × on hover (when given) to take it off. Sizes of files on disk are read off the main thread.
struct FileCard: View {
    let name: String
    /// Where it is on disk (a linked file or folder, a kept attachment); nil for bytes only in memory.
    var path: String? = nil
    var isFolder = false
    /// The size when it is already known (an attachment's bytes).
    var bytes: Int? = nil
    /// The bytes of a file waiting in the composer, for Quick Look.
    var data: Data? = nil
    /// Named by a line in the prompt's text rather than a chip: a dashed outline.
    var referenced = false
    var compact = false
    var note: String? = nil
    var onRemove: (() -> Void)? = nil
    @State private var info: LinkedFileInfo?

    var body: some View {
        HStack(spacing: compact ? 8 : 10) {
            DocumentTile(name: name, isFolder: isFolder || info?.isFolder == true, missing: info?.exists == false,
                         height: height - (compact ? 12 : 16))
            VStack(alignment: .leading, spacing: compact ? 1 : 2) {
                Text(name)
                    .font(.system(size: compact ? 12 : 13))
                    .foregroundStyle(info?.exists == false ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 3) {
                    if referenced {
                        Image(systemName: "link").font(.system(size: 8.5, weight: .semibold))
                    }
                    Text(secondary)
                        .lineLimit(1)
                }
                .font(.system(size: compact ? 10.5 : 11))
                .foregroundStyle(info?.exists == false ? AnyShapeStyle(Theme.errorTint) : AnyShapeStyle(.secondary))
            }
            .frame(maxWidth: AttachmentCard.nameWidth, alignment: .leading)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.leading, compact ? 6 : 8)
        .padding(.trailing, compact ? 12 : 14)
        .frame(height: height)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: AttachmentCard.corner, style: .continuous))
        .overlay(CardOutline(referenced: referenced))
        .contentShape(RoundedRectangle(cornerRadius: AttachmentCard.corner, style: .continuous))
        .onTapGesture { preview() }
        .contextMenu { menu }
        .help(help)
        .cardChrome(label: "\(isFolder ? "Folder" : "File") \(name), \(secondary)", activate: preview,
                    onRemove: onRemove)
        .task(id: path) {
            guard let path else { return }
            info = await LinkedFileInfo.read(path)
        }
    }

    private var height: CGFloat { compact ? AttachmentCard.compactHeight : AttachmentCard.height }

    private var secondary: String {
        if info?.exists == false { return "Not found" }
        if isFolder || info?.isFolder == true { return info?.packageKind ?? "Folder" }
        if let size = bytes ?? info?.bytes { return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file) }
        if let kind = info?.packageKind { return kind }
        return path == nil ? "File" : " "
    }

    private var help: String {
        let where_ = path ?? name
        if info?.exists == false { return "Not found: \(where_)" }
        return where_ + (note.map { " — \($0)" } ?? "") + "\nClick to Quick Look"
    }

    private var canPreview: Bool { info?.exists != false && (path != nil || data != nil) }

    private func preview() {
        guard canPreview else { return }
        if let path {
            QuickLookPreview.shared.show(URL(fileURLWithPath: path))
        } else if let data {
            QuickLookPreview.shared.show(data: data, name: name)
        }
    }

    @ViewBuilder
    private var menu: some View {
        if canPreview {
            Button("Quick Look") { preview() }
        }
        if let path, info?.exists != false {
            Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
            Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
        }
        if let path {
            Button("Copy Path") { CardActions.copy(path) }
        }
        if let onRemove {
            Divider()
            Button("Remove", action: onRemove)
        }
    }
}

/// What a card says about a linked file or folder, read off the disk (never on the main thread).
struct LinkedFileInfo: Sendable, Equatable {
    var exists: Bool
    var isFolder: Bool
    var bytes: Int?
    /// For a bundle (an app, a package): what Finder calls it, shown in place of a size.
    var packageKind: String?

    static func read(_ path: String) async -> LinkedFileInfo {
        await Task.detached(priority: .utility) {
            let url = URL(fileURLWithPath: path)
            guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey, .fileSizeKey,
                                                                 .localizedTypeDescriptionKey]) else {
                return LinkedFileInfo(exists: false, isFolder: false, bytes: nil, packageKind: nil)
            }
            let directory = values.isDirectory == true
            let package = directory && values.isPackage == true
            return LinkedFileInfo(exists: true, isFolder: directory && !package, bytes: values.fileSize,
                                  packageKind: package ? values.localizedTypeDescription : nil)
        }.value
    }
}

/// A file's tile: a document outline with its type in capitals at the bottom left ("DMG", "PDF", "SWIFT"), or a
/// folder.
struct DocumentTile: View {
    let name: String
    let isFolder: Bool
    var missing = false
    let height: CGFloat

    var body: some View {
        let width = (height * 0.8).rounded()
        Group {
            if isFolder {
                Image(systemName: "folder.fill")
                    .font(.system(size: height * 0.6))
                    .foregroundStyle(Theme.accent.opacity(0.85))
                    .frame(width: width, height: height)
            } else {
                ZStack(alignment: .bottomLeading) {
                    DocumentOutline(fold: width * 0.3)
                        .fill(Theme.raised)
                    DocumentOutline(fold: width * 0.3)
                        .stroke(Color.primary.opacity(0.35), style: StrokeStyle(lineWidth: 1, lineJoin: .round))
                    if missing {
                        Image(systemName: "questionmark")
                            .font(.system(size: height * 0.3, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if !label.isEmpty {
                        Text(label)
                            .font(.system(size: max(7.5, height * 0.2), weight: .heavy))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.6)
                            .padding(.leading, 4)
                            .padding(.trailing, 2)
                            .padding(.bottom, 4)
                    }
                }
                .frame(width: width, height: height)
            }
        }
        .accessibilityHidden(true)
    }

    /// The type in capitals: the extension, at most five letters.
    private var label: String {
        let ext = (name as NSString).pathExtension
        return ext.count <= 5 ? ext.uppercased() : String(ext.prefix(4)).uppercased()
    }
}

/// A sheet of paper with its top right corner folded down.
struct DocumentOutline: Shape {
    var fold: CGFloat

    func path(in rect: CGRect) -> Path {
        let r: CGFloat = 3
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + r, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - fold, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + fold))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        // The fold.
        path.move(to: CGPoint(x: rect.maxX - fold, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - fold, y: rect.minY + fold))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + fold))
        return path
    }
}

/// A card's edge: a hairline, or dashed for a picture or file the prompt names by path.
struct CardOutline: View {
    var referenced = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: AttachmentCard.corner, style: .continuous)
        if referenced {
            shape.strokeBorder(Color.primary.opacity(0.28), style: StrokeStyle(lineWidth: 1, dash: [4, 3]))
        } else {
            shape.strokeBorder(Theme.hairline, lineWidth: 1)
        }
    }
}

@MainActor
enum CardActions {
    static func copy(_ path: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(path, forType: .string)
    }
}

private struct CardChrome: ViewModifier {
    let label: String
    let activate: () -> Void
    let onRemove: (() -> Void)?
    @State private var hovering = false

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topTrailing) {
                if let onRemove, hovering {
                    Button(action: onRemove) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 15))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.black.opacity(0.7))
                            .background(Circle().fill(Theme.raised).padding(2))
                    }
                    .buttonStyle(.plain)
                    .offset(x: 6, y: -6)
                    .help("Remove")
                    .transition(.opacity)
                }
            }
            .onHover { inside in
                withAnimation(.easeOut(duration: 0.12)) { hovering = inside }
            }
            // One element for VoiceOver and Full Keyboard Access, with Remove as an action of its own, so taking a
            // card off never depends on hovering it.
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { activate() }
            .accessibilityActions {
                if let onRemove { Button("Remove", action: onRemove) }
            }
    }
}

private extension View {
    func cardChrome(label: String, activate: @escaping () -> Void, onRemove: (() -> Void)?) -> some View {
        modifier(CardChrome(label: label, activate: activate, onRemove: onRemove))
    }
}

// MARK: - Quick Look

/// The Quick Look panel for a card's file. Quick Look asks the responder chain who controls its panel, so this
/// responder hangs at the end of the window's chain and answers for the files it was asked to show.
@MainActor
final class QuickLookPreview: NSResponder {
    static let shared = QuickLookPreview()
    private var items: [URL] = []

    func show(_ url: URL) {
        items = [url]
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow, let panel = QLPreviewPanel.shared() else {
            NSWorkspace.shared.open(url)
            return
        }
        install(in: window)
        if panel.isVisible {
            panel.updateController()
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    /// Bytes only in memory (a file waiting in the composer): written to a temporary file first, off the main thread.
    func show(data: Data, name: String) {
        Task { @MainActor in
            let url = await Task.detached(priority: .userInitiated) { () -> URL? in
                let folder = FileManager.default.temporaryDirectory
                    .appendingPathComponent("VisionQuickLook", isDirectory: true)
                    .appendingPathComponent(UUID().uuidString, isDirectory: true)
                let url = folder.appendingPathComponent(name.isEmpty ? "Attachment" : name)
                do {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                    return url
                } catch {
                    return nil
                }
            }.value
            if let url { show(url) }
        }
    }

    private func install(in window: NSWindow) {
        var responder: NSResponder = window
        while let next = responder.nextResponder {
            if next === self { return }
            responder = next
        }
        responder.nextResponder = self
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { true }

    // (Quick Look calls these on the main thread.)
    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = self }
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        MainActor.assumeIsolated { panel.dataSource = nil }
    }
}

extension QuickLookPreview: @preconcurrency QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { items.count }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        items[index] as NSURL
    }
}

// MARK: - Lines in the prompt that name pictures and files

/// Reads which pictures and files the prompt names ("Attached image: /…"), a moment after typing stops, off the main
/// thread — so a long pasted text isn't read line by line on every keystroke. A text that can't name any (no
/// "Attached " in it) is answered at once.
@MainActor
final class ComposerReferences {
    private var task: Task<Void, Never>?
    private var lastText: String?

    func update(_ text: String, apply: @escaping @MainActor ([ComposerLink]) -> Void) {
        guard text != lastText else { return }
        lastText = text
        task?.cancel()
        guard ComposerLinks.mayName(text) else {
            apply([])
            return
        }
        task = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            guard !Task.isCancelled else { return }
            let links = await Task.detached(priority: .userInitiated) { ComposerLinks.referenced(in: text) }.value
            guard !Task.isCancelled else { return }
            apply(links)
        }
    }
}

/// The pictures a prompt names by path, read for sending: each one still on disk becomes a picture of the message
/// again (PNG, JPEG, GIF and WebP as they are; anything else re-encoded to PNG); the paths that aren't there, or
/// aren't pictures, are listed so the chat can say they went as text only.
enum ReferencedPictures {
    struct Loaded: Sendable {
        var attachments: [MessageAttachment] = []
        var missing: [String] = []
    }

    static func load(_ paths: [String]) async -> Loaded {
        await Task.detached(priority: .userInitiated) {
            var loaded = Loaded()
            for path in paths {
                // The type from the file's first bytes, so a big file that isn't a picture isn't read whole.
                let url = URL(fileURLWithPath: path)
                guard let header = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetType(header) != nil,
                      let data = try? Data(contentsOf: url),
                      let type = ImageClipboard.type(of: data) else {
                    loaded.missing.append(path)
                    continue
                }
                var name = AttachmentStore.attachedName(ofKeptFile: path)
                let asIs: Set<String> = ["public.png", "public.jpeg", "com.compuserve.gif", "org.webmproject.webp"]
                if asIs.contains(type) {
                    loaded.attachments.append(MessageAttachment(kind: .image, name: name, data: data))
                } else if let png = NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]) {
                    name = (name as NSString).deletingPathExtension + ".png"
                    loaded.attachments.append(MessageAttachment(kind: .image, name: name, data: png))
                } else {
                    loaded.missing.append(path)
                }
            }
            return loaded
        }.value
    }
}

// MARK: - Under a sent message

/// The pictures, files and links a message you sent carried, under its bubble: the same cards the composer showed,
/// a little more compact and without ×. A picture its text names by path ("Attached image: /…") shows once, whether
/// it also travelled as a picture or not.
struct SentMedia: View {
    let links: [ComposerLink]
    let attachments: [AttachmentReference]
    @State private var enlarged: EnlargedImage?

    var body: some View {
        // A line whose picture or file also travelled kept (the same path, or the copy a typed path was sent as)
        // shows once, as the kept one.
        let lines = links.filter { link in !attachments.contains { ComposerLinks.covers(link, $0) } }
        TrailingFlow(spacing: 6) {
            ForEach(attachments.filter(\.isImage)) { file in
                if let path = file.path {
                    ImageCard(source: .file(URL(fileURLWithPath: path)), name: file.name,
                              onEnlarge: { enlarged = EnlargedImage(data: $0, name: file.name) })
                } else {
                    FileCard(name: file.name, bytes: file.bytes, compact: true, note: "sent with this message")
                }
            }
            ForEach(lines.filter { $0.kind == .image }, id: \.self) { link in
                ImageCard(source: .file(URL(fileURLWithPath: link.path)),
                          name: AttachmentStore.attachedName(ofKeptFile: link.path),
                          onEnlarge: { enlarged = EnlargedImage(data: $0, name: link.name) })
            }
            ForEach(attachments.filter { !$0.isImage }) { file in
                FileCard(name: file.name, path: file.path, bytes: file.bytes, compact: true,
                         note: "sent with this message")
            }
            ForEach(lines.filter { $0.kind != .image }, id: \.self) { link in
                FileCard(name: link.kind == .folder ? link.name : AttachmentStore.attachedName(ofKeptFile: link.path),
                         path: link.path, isFolder: link.kind == .folder, compact: true)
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
