import SwiftUI
import AppKit
import ImageIO
import UniformTypeIdentifiers
import VisionHarnessCore

/// Small JPEG copies of what a tool captured, for the transcript. The model
/// gets the full-size image; the UI only needs enough to recognise it, and a
/// long debugging session must not hold hundreds of full screenshots.
enum ImageThumbnails {
    static func make(from data: Data, maxEdge: Int = 720) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// What a tool's card keeps of a picture: a small copy, or a GIF as it is, for the popup to play (unless it is huge).
    static func card(from data: Data) -> Data {
        if data.count < 12_000_000, isAnimated(data) { return data }
        return make(from: data) ?? data
    }

    /// A picture as a card keeps it that the chat puts there by itself, after every turn: sharp in the popup, and a tenth of
    /// what the capture of a large screen takes. A small one stays as it is, and so does a GIF, which plays.
    static func forCard(_ picture: MessageAttachment) -> MessageAttachment {
        let data = picture.data
        guard data.count > 1_000_000, !isAnimated(data), let smaller = onWhite(data, maxEdge: 2_000),
              smaller.count < data.count else { return picture }
        let name = (picture.name as NSString).deletingPathExtension + ".jpg"
        return MessageAttachment(kind: .image, name: name, data: smaller)
    }

    /// The picture as a JPEG of at most `maxEdge` pixels on its long side. What is see-through (the corners of a window)
    /// becomes white: a JPEG would make it black.
    private static func onWhite(_ data: Data, maxEdge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              let context = CGContext(data: nil, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let whole = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(whole)
        context.draw(image, in: whole)
        let out = NSMutableData()
        guard let drawn = context.makeImage(),
              let dest = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(dest, drawn, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        return CGImageDestinationFinalize(dest) ? out as Data : nil
    }

    /// Whether it is a GIF with more than one picture in it.
    static func isAnimated(_ data: Data) -> Bool {
        guard data.starts(with: Array("GIF8".utf8)), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return false }
        return CGImageSourceGetCount(source) > 1
    }

    /// The picture decoded at most `maxEdge` pixels on its long side (ImageIO decodes it at that size, without the
    /// full-size bitmap), shown at that pixel size.
    static func image(from data: Data, maxEdge: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

struct EnlargedImage: Identifiable {
    let id = UUID()
    let data: Data
    var name: String
    /// A clip instead of a picture: the file to play.
    let clip: URL?

    init(data: Data, name: String = "Image") {
        self.data = data
        self.name = name
        clip = nil
    }

    init(clip: URL, name: String) {
        data = Data()
        self.name = name
        self.clip = clip
    }
}

/// The picture a chat shows large in a popup. The chat holds it, and presents the popup (`enlargesPictures`), not the
/// row whose picture was clicked: the transcript makes rows as they come into view and lets them go again, and a row
/// that is let go takes a popup of its own with it.
@MainActor @Observable
final class EnlargedPicture {
    var item: EnlargedImage?
}

private struct EnlargesPictures: ViewModifier {
    @State private var picture = EnlargedPicture()

    func body(content: Content) -> some View {
        @Bindable var picture = picture
        content
            .environment(picture)
            .sheet(item: $picture.item) { item in
                if let clip = item.clip {
                    ClipSheet(file: clip, name: item.name) { picture.item = nil }
                } else {
                    EnlargedImageSheet(item: item) { picture.item = nil }
                }
            }
    }
}

extension View {
    /// Pictures in this view open large in a popup over it: they set the `EnlargedPicture` it puts in the environment.
    func enlargesPictures() -> some View { modifier(EnlargesPictures()) }
}

/// Copying a picture to the clipboard and saving it to a file — the right-click menu on every picture in the chat
/// (a tool's screenshots, the pictures you sent) and the enlarged view's buttons.
@MainActor
enum ImageClipboard {
    /// The picture's own type ("public.png", "public.jpeg"…), read from its bytes.
    nonisolated static func type(of data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        return type as String
    }

    /// The picture on the clipboard as itself and as TIFF, so an app that wants either can paste it.
    static func copy(_ data: Data) {
        let item = NSPasteboardItem()
        if let type = type(of: data) { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
        if let tiff = NSImage(data: data)?.tiffRepresentation { item.setData(tiff, forType: .tiff) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([item])
    }

    /// Ask where, then write the bytes there as they are (off the main thread).
    static func save(_ data: Data, suggestedName: String) {
        let panel = NSSavePanel()
        let type = type(of: data).flatMap { UTType($0) }
        let ext = type?.preferredFilenameExtension ?? "png"
        var base = (suggestedName as NSString).deletingPathExtension
        if base.isEmpty { base = "Image" }
        panel.nameFieldStringValue = base + "." + ext
        if let type { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task.detached(priority: .userInitiated) { try? data.write(to: url, options: .atomic) }
    }
}

/// Where a picture's bytes are: in memory (a tool's capture, a picture waiting in the composer) or kept on disk (one a
/// sent message carried). Read when an action needs them, never on the main thread.
enum ImageSource: Hashable, Sendable {
    case data(Data)
    case file(URL)

    func load() async -> Data? {
        switch self {
        case .data(let data): return data
        case .file(let url): return await Task.detached(priority: .userInitiated) { try? Data(contentsOf: url) }.value
        }
    }
}

extension View {
    /// Right-click on a picture: Copy Image, Save Image…, and Enlarge when `enlarge` is given.
    func imageMenu(_ source: ImageSource, name: String, enlarge: ((Data) -> Void)? = nil) -> some View {
        contextMenu {
            Button("Copy Image") {
                Task { @MainActor in if let data = await source.load() { ImageClipboard.copy(data) } }
            }
            Button("Save Image…") {
                Task { @MainActor in if let data = await source.load() { ImageClipboard.save(data, suggestedName: name) } }
            }
            if let enlarge {
                Divider()
                Button("Enlarge") {
                    Task { @MainActor in if let data = await source.load() { enlarge(data) } }
                }
            }
        }
    }
}

/// A picture at full size in a sheet, with Copy, Save… and Done. The sheet opens as large as the picture, as far as
/// the screen has room for it.
struct EnlargedImageSheet: View {
    let item: EnlargedImage
    let done: () -> Void

    /// What the buttons, the spacing and the padding take beside the picture.
    static let chrome = CGSize(width: 28, height: 70)
    static let smallest = CGSize(width: 640, height: 420)
    /// What it opens at for a small picture, which is then shown larger than it is.
    static let usual = CGSize(width: 900, height: 640)

    /// How the sheet opens for one picture.
    struct Fit: Equatable {
        var size: CGSize
        /// A picture so tall that fitting it whole would leave a sliver (a full-length page): shown as wide as there
        /// is room for, and scrolled. A phone's or a tablet's screen is tall too, but is looked at whole.
        var scrolls: Bool
    }

    /// The sheet for a picture of `pixels`, on a screen with `screen` points to give: the picture's own size when
    /// that fits (a pixel a point), as large as fits when it doesn't, and never smaller than `usual` if that fits.
    static func fit(_ pixels: CGSize, on screen: CGSize) -> Fit {
        let most = CGSize(width: max(smallest.width, screen.width * 0.9), height: max(smallest.height, screen.height * 0.85))
        let room = CGSize(width: most.width - chrome.width, height: most.height - chrome.height)
        let wide = min(1, room.width / max(1, pixels.width))
        let tall = min(1, room.height / max(1, pixels.height))
        // (The tallest phone screens are about 2.4 times as high as they are wide.)
        let scrolls = tall < wide / 2 && pixels.height > pixels.width * 2.8
        let scale = scrolls ? wide : min(wide, tall)
        return Fit(size: CGSize(
            width: max(min(usual.width, most.width), (pixels.width * scale + chrome.width).rounded()),
            height: min(most.height, max(min(usual.height, most.height), (pixels.height * scale + chrome.height).rounded()))),
                   scrolls: scrolls)
    }

    private var pixels: CGSize {
        ImageSize.dimensions(of: item.data).map { CGSize(width: $0.width, height: $0.height) } ?? CGSize(width: 872, height: 570)
    }

    var body: some View {
        let pixels = self.pixels
        let fit = Self.fit(pixels, on: (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size
                           ?? CGSize(width: 1440, height: 860))
        let fitted = fit.size
        VStack(spacing: 10) {
            if ImageThumbnails.isAnimated(item.data) {
                PlayingPicture(data: item.data)
                    .imageMenu(.data(item.data), name: item.name)
            } else if let image = NSImage(data: item.data) {
                if fit.scrolls {
                    ScrollView(.vertical) {
                        Image(nsImage: image).resizable().scaledToFit()
                            .frame(maxWidth: pixels.width)
                            .imageMenu(.data(item.data), name: item.name)
                            .frame(maxWidth: .infinity)
                    }
                } else {
                    Image(nsImage: image).resizable().scaledToFit()
                        .imageMenu(.data(item.data), name: item.name)
                }
            }
            HStack {
                Button("Copy") { ImageClipboard.copy(item.data) }
                Button("Save…") { ImageClipboard.save(item.data, suggestedName: item.name) }
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        // (A size of its own, not a range: given one, a sheet opens at the smallest it allows, whatever the ideal is.)
        .frame(width: fitted.width, height: fitted.height)
    }
}

/// A row of screenshot thumbnails on a tool card.
struct ToolImageStrip: View {
    let images: [Data]
    @Environment(EnlargedPicture.self) private var enlarged: EnlargedPicture?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(images.enumerated()), id: \.offset) { index, data in
                    ToolFrameThumbnail(data: data)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
                        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
                        .onTapGesture { enlarged?.item = EnlargedImage(data: data, name: "Frame \(index + 1)") }
                        .imageMenu(.data(data), name: "Frame \(index + 1)") {
                            enlarged?.item = EnlargedImage(data: $0, name: "Frame \(index + 1)")
                        }
                        .help("Frame \(index + 1) of \(images.count) — click to enlarge, right-click to copy or save")
                }
            }
        }
        .padding(.top, 6)
    }
}

/// One captured frame, 150 points tall. Decoded off the main thread at the size it is shown, once (kept in a small
/// cache, so a card scrolled away and back doesn't decode it again); a quiet placeholder of the same height until
/// then. Decoding in `body` ran a JPEG decode on the main thread every time the card redrew.
private struct ToolFrameThumbnail: View {
    let data: Data
    @State private var image: NSImage?

    static let height: CGFloat = 150

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .scaledToFit()
                    .overlay { if ImageThumbnails.isAnimated(data) { PlayMark(height: Self.height) } }
            } else {
                Rectangle()
                    .fill(Theme.surface)
                    .aspectRatio(16 / 10, contentMode: .fit)
            }
        }
        .frame(height: Self.height)
        .task(id: ToolThumbnailCache.key(data)) {
            let key = ToolThumbnailCache.key(data)
            if let hit = ToolThumbnailCache.image(for: key) {
                image = hit
                return
            }
            let data = data
            // Enough pixels for the height on a Retina screen, and for a wide frame's width.
            // (A picture ImageIO can't thumbnail is decoded whole, as the strip always did, rather than never.)
            let decoded = await Task.detached(priority: .utility) {
                DecodedImage(ImageThumbnails.image(from: data, maxEdge: 600) ?? NSImage(data: data))
            }.value.image
            guard !Task.isCancelled, let decoded else { return }
            ToolThumbnailCache.insert(decoded, for: key)
            image = decoded
        }
    }
}

/// Decoded tool-card thumbnails, by a cheap fingerprint of their bytes (the length, and the first and last bytes).
@MainActor
enum ToolThumbnailCache {
    private static let cache: NSCache<NSNumber, NSImage> = {
        let cache = NSCache<NSNumber, NSImage>()
        cache.countLimit = 120
        return cache
    }()

    nonisolated static func key(_ data: Data) -> Int { data.byteFingerprint }

    static func image(for key: Int) -> NSImage? { cache.object(forKey: NSNumber(value: key)) }

    static func insert(_ image: NSImage, for key: Int) { cache.setObject(image, forKey: NSNumber(value: key)) }

    /// Forget every decoded thumbnail (memory is tight; a card on screen decodes its picture again).
    static func removeAll() { cache.removeAllObjects() }
}

/// A picture decoded off the main thread, handed back to it. `NSImage` is only `Sendable` in newer SDKs (Swift 6.1's
/// refuses to send it); a freshly decoded image that nothing else holds is safe to hand over.
struct DecodedImage: @unchecked Sendable {
    let image: NSImage?
    init(_ image: NSImage?) { self.image = image }
}

extension Data {
    /// A cheap identity for a picture's bytes: its length and its first 64 and last 256 bytes, hashed byte by byte.
    /// (Not `Data`'s own hash: on the Foundation in macOS 14 and 15 that reads only the first 80 bytes, so hashing
    /// `suffix(256)` never reached the end and two pictures differing there shared a thumbnail.)
    nonisolated var byteFingerprint: Int {
        var hasher = Hasher()
        hasher.combine(count)
        prefix(64).withUnsafeBytes { hasher.combine(bytes: $0) }
        suffix(256).withUnsafeBytes { hasher.combine(bytes: $0) }
        return hasher.finalize()
    }
}
