import SwiftUI
import AppKit
import VisionHarnessCore

/// Above the composer when a turn or a goal left something to look at and no picture of it: the offer to take one.
struct ScreenshotOfferBanner: View {
    @Environment(AppModel.self) private var model
    let offer: SessionVM.ScreenshotOffer
    let session: SessionVM

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: offer.moves ? "video" : "camera.viewfinder")
                .foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 1) {
                Text("Want to see the result?")
                    .font(.system(size: 11, weight: .semibold))
                Text(offer.reason.line)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer(minLength: 6)
            Button(offer.button) { model.transport.takeGoalScreenshot(session) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .help(offer.moves
                      ? "The agent opens the work, records a few seconds of it and shows the video here. Some frames of it go to the chat's model."
                      : "The agent opens the work, takes a picture of it and shows it here. The picture goes to the chat's model.")
            Button("Not Now") { model.transport.dismissScreenshotOffer(session) }
                .controlSize(.small)
        }
        .statusStrip(tint: Color.accentColor)
    }
}

/// Pictures and clips of the work, in the transcript. A click opens one full size in a popup.
struct WorkShotsCard: View {
    let shots: WorkShots
    @Environment(EnlargedPicture.self) private var enlarged: EnlargedPicture?

    private var one: Bool { shots.pictures.count == 1 }
    private var clips: Int { shots.pictures.filter(\.isClip).count }

    /// What the card holds: "Screenshot of localhost:3000", "Videos of…", "Screenshots and video of…".
    static func title(pictures: Int, clips: Int, of what: String) -> String {
        var parts: [String] = []
        if pictures > 0 { parts.append(pictures == 1 ? "Screenshot" : "Screenshots") }
        if clips > 0 {
            let word = clips == 1 ? "video" : "videos"
            parts.append(parts.isEmpty ? word.capitalized : word)
        }
        return parts.joined(separator: " and ") + " of " + what
    }

    /// What a click does.
    private var hint: String {
        if clips == 0 { return "Click to enlarge" }
        return clips == shots.pictures.count ? "Click to play" : "Click to enlarge or play"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: clips == shots.pictures.count ? "video" : "camera.viewfinder")
                    .foregroundStyle(.secondary)
                Text(Self.title(pictures: shots.pictures.count - clips, clips: clips, of: shots.what))
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(hint)
                    .font(Theme.metaFont)
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            .help(shots.goal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(shots.pictures.enumerated()), id: \.offset) { index, picture in
                        let name = one ? "Finished work" : "Finished work \(index + 1)"
                        if picture.isClip {
                            ClipThumbnail(clip: picture, name: name, height: one ? 300 : 200,
                                          maxWidth: Theme.maxTranscriptWidth - 40) {
                                enlarged?.item = EnlargedImage(clip: $0, name: name)
                            }
                        } else {
                            WorkShotThumbnail(picture: picture, name: name, height: one ? 300 : 200) {
                                enlarged?.item = EnlargedImage(data: $0, name: name)
                            }
                        }
                    }
                }
            }
        }
        .padding(.leading, Theme.gutter)
    }
}

/// One of the pictures, read and decoded off the main thread at the size it is shown.
private struct WorkShotThumbnail: View {
    let picture: AttachmentReference
    let name: String
    let height: CGFloat
    let enlarge: (Data) -> Void

    @State private var image: NSImage?
    /// A GIF: it plays in the popup.
    @State private var plays = false
    /// The kept file is gone (the app's data was moved or cleaned).
    @State private var missing = false

    var body: some View {
        Group {
            if let image, let url = picture.path.map({ URL(fileURLWithPath: $0) }) {
                Button {
                    Task { @MainActor in if let data = await ImageSource.file(url).load() { enlarge(data) } }
                } label: {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .overlay { if plays { PlayMark(height: height) } }
                        .frame(maxWidth: Theme.maxTranscriptWidth - 40, maxHeight: height, alignment: .leading)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
                        .overlay(RoundedRectangle(cornerRadius: Theme.corner).strokeBorder(Theme.hairline))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .imageMenu(.file(url), name: name, enlarge: enlarge)
                .help("Click to enlarge, right-click to copy or save")
                .accessibilityLabel("\(name), enlarge")
            } else {
                RoundedRectangle(cornerRadius: Theme.corner)
                    .fill(Theme.surface)
                    .frame(width: height * 1.6, height: height)
                    .overlay {
                        if missing {
                            Text("This picture is no longer on this Mac.")
                                .font(Theme.metaFont)
                                .foregroundStyle(.secondary)
                        }
                    }
            }
        }
        .task(id: picture.path) {
            guard let path = picture.path else { missing = true; return }
            // Twice the height, for a Retina screen, and wide enough for a wide window.
            let edge = Int(height * 2 * 2)
            let read = await Task.detached(priority: .userInitiated) { () -> (still: DecodedImage, plays: Bool) in
                guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return (DecodedImage(nil), false) }
                return (DecodedImage(ImageThumbnails.image(from: data, maxEdge: edge)), ImageThumbnails.isAnimated(data))
            }.value
            guard !Task.isCancelled else { return }
            image = read.still.image
            plays = read.plays
            missing = read.still.image == nil
        }
    }
}
