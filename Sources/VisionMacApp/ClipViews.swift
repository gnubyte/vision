import SwiftUI
import AppKit
import AVKit
import UniformTypeIdentifiers
import VisionHarnessCore

// MARK: - Clips in the chat
//
// A clip (`record_video`) shows as its first frame with a play mark and its length. A click opens the same popup a
// picture opens in, with a player that starts at once and goes round. The file stays where the chat keeps it and is
// read from there: nothing of it is held in memory by the transcript.

/// The mark on a still that says a click plays it.
struct PlayMark: View {
    /// How tall the still may be.
    let height: CGFloat

    var body: some View {
        Image(systemName: "play.fill")
            .font(.system(size: max(14, height * 0.09), weight: .semibold))
            .foregroundStyle(.white)
            .padding(max(10, height * 0.06))
            .background(.black.opacity(0.55), in: Circle())
            .accessibilityHidden(true)
    }
}

/// A clip's first frame on a card. A click opens the player.
struct ClipThumbnail: View {
    let clip: AttachmentReference
    let name: String
    let height: CGFloat
    let maxWidth: CGFloat
    let play: (URL) -> Void

    @State private var image: NSImage?
    @State private var length = ""
    /// Why there is nothing to play.
    @State private var problem: String?

    var body: some View {
        Group {
            if let image, let path = clip.path {
                let file = URL(fileURLWithPath: path)
                Button { play(file) } label: { still(image) }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("Play") { play(file) }
                        Button("Save Video…") { ClipFile.save(file, suggestedName: clip.name) }
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                    }
                    .help("Click to play, right-click to save")
                    .accessibilityLabel("\(name), video, \(length), play")
            } else {
                RoundedRectangle(cornerRadius: Theme.corner)
                    .fill(Theme.surface)
                    .frame(width: height * 1.6, height: height)
                    .overlay {
                        if let problem {
                            Text(problem)
                                .font(Theme.metaFont)
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .task(id: clip.path) {
            guard let file = clip.url else { problem = ClipFile.gone; return }
            // Twice the height, for a Retina screen, and wide enough for a wide window.
            let edge = Int(height * 2 * 2)
            let poster = await Task.detached(priority: .userInitiated) { await ClipReader.poster(of: file, maxEdge: edge) }.value
            guard !Task.isCancelled else { return }
            guard let poster else { problem = ClipFile.unreadable; return }
            let picture = poster.frame.image
            image = NSImage(cgImage: picture, size: NSSize(width: picture.width, height: picture.height))
            length = poster.info.length
            problem = nil
        }
    }

    private func still(_ image: NSImage) -> some View {
        Image(nsImage: image)
            .resizable()
            .scaledToFit()
            .overlay { PlayMark(height: height) }
            .overlay(alignment: .bottomTrailing) {
                Text(length)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(8)
            }
            .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
            .frame(maxWidth: maxWidth, maxHeight: height, alignment: .leading)
            .contentShape(Rectangle())
    }
}

/// The clips a tool made, on its card.
struct ToolClipStrip: View {
    let clips: [AttachmentReference]
    @Environment(EnlargedPicture.self) private var enlarged: EnlargedPicture?

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(Array(clips.enumerated()), id: \.offset) { _, clip in
                    ClipThumbnail(clip: clip, name: (clip.name as NSString).deletingPathExtension, height: 150, maxWidth: 420) {
                        enlarged?.item = EnlargedImage(clip: $0, name: clip.name)
                    }
                }
            }
        }
        .padding(.top, 6)
    }
}

/// Saving a clip somewhere else.
@MainActor
enum ClipFile {
    static let gone = "This video is no longer on this Mac."
    static let unreadable = "This video can't be played."

    /// Ask where, then copy the file there (off the main thread).
    static func save(_ file: URL, suggestedName: String) {
        let panel = NSSavePanel()
        let ext = file.pathExtension.lowercased()
        var base = (suggestedName as NSString).deletingPathExtension
        if base.isEmpty { base = "Video" }
        panel.nameFieldStringValue = base + "." + ext
        if let type = UTType(filenameExtension: ext) { panel.allowedContentTypes = [type] }
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let target = panel.url else { return }
        Task.detached(priority: .userInitiated) { copy(file, over: target) }
    }

    /// Copy `file` to `target`, in place of what is there. (By way of a neighbour, so a copy that fails half-way leaves
    /// what was there.)
    @discardableResult
    nonisolated static func copy(_ file: URL, over target: URL) -> Bool {
        let files = FileManager.default
        let partial = target.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString)-\(target.lastPathComponent)")
        do {
            try files.copyItem(at: file, to: partial)
            if files.fileExists(atPath: target.path) {
                _ = try files.replaceItemAt(target, withItemAt: partial)
            } else {
                try files.moveItem(at: partial, to: target)
            }
            return true
        } catch {
            try? files.removeItem(at: partial)
            return false
        }
    }
}

/// A clip in a sheet, playing round and round, with Save… and Done. The sheet opens as large as the clip, as far as the
/// screen has room for it.
struct ClipSheet: View {
    let file: URL
    let name: String
    let done: () -> Void

    /// Known a moment after the sheet opens; until then it is as large as for an ordinary window.
    @State private var pixels = CGSize(width: 1280, height: 800)
    @State private var problem: String?

    var body: some View {
        let screen = (NSApp.keyWindow?.screen ?? NSScreen.main)?.visibleFrame.size ?? CGSize(width: 1440, height: 860)
        let size = Self.size(for: pixels, on: screen)
        VStack(spacing: 10) {
            if let problem {
                Text(problem)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                LoopingPlayer(file: file)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
            }
            HStack {
                Button("Save…") { ClipFile.save(file, suggestedName: name) }
                    .disabled(problem == ClipFile.gone)
                Spacer()
                Button("Done", action: done).keyboardShortcut(.defaultAction)
            }
        }
        .padding(14)
        .frame(width: size.width, height: size.height)
        .task(id: file) {
            let file = self.file
            guard let poster = await Task.detached(operation: { await ClipReader.poster(of: file, maxEdge: 64) }).value else {
                problem = FileManager.default.fileExists(atPath: file.path) ? ClipFile.unreadable : ClipFile.gone
                return
            }
            pixels = CGSize(width: poster.info.width, height: poster.info.height)
        }
    }

    /// The popup for a clip of `pixels`: a picture's, but for one thing. A clip is never scrolled, however tall.
    static func size(for pixels: CGSize, on screen: CGSize) -> CGSize {
        let tallest = pixels.width * 2.8
        return EnlargedImageSheet.fit(CGSize(width: pixels.width, height: min(pixels.height, tallest)), on: screen).size
    }
}

/// macOS's own video player, going round. (AVKit's view rather than SwiftUI's `VideoPlayer`, which crashes in an app
/// that isn't built by Xcode.)
struct LoopingPlayer: NSViewRepresentable {
    let file: URL

    @MainActor
    final class Coordinator {
        var player: AVQueuePlayer?
        var looper: AVPlayerLooper?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .inline
        view.videoGravity = .resizeAspect
        view.showsFullScreenToggleButton = true
        let player = AVQueuePlayer()
        context.coordinator.looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: file))
        context.coordinator.player = player
        view.player = player
        player.play()
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {}

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        coordinator.player?.pause()
        coordinator.looper?.disableLooping()
        coordinator.looper = nil
        coordinator.player = nil
        view.player = nil
    }
}

/// A GIF, playing. (SwiftUI's `Image` shows only its first picture.)
struct PlayingPicture: NSViewRepresentable {
    let data: Data

    func makeNSView(context: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        view.animates = true
        view.isEditable = false
        view.image = NSImage(data: data)
        // It fills the room it is given, whatever the picture's own size.
        for axis in [NSLayoutConstraint.Orientation.horizontal, .vertical] {
            view.setContentHuggingPriority(.defaultLow, for: axis)
            view.setContentCompressionResistancePriority(.defaultLow, for: axis)
        }
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {}
}
