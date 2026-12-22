import SwiftUI
import AppKit
import VisionHarnessCore

/// Above the composer when a goal has just finished with something to look at: the offer to take a picture of it.
struct ScreenshotOfferBanner: View {
    @Environment(AppModel.self) private var model
    let offer: SessionVM.ScreenshotOffer
    let session: SessionVM

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "camera.viewfinder")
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
            Button("Take Screenshot") { model.transport.takeGoalScreenshot(session) }
                .controlSize(.small)
                .buttonStyle(.borderedProminent)
                .help("The agent opens the finished work, takes a picture of it and shows it here. The picture goes to the chat's model.")
            Button("Not Now") { model.transport.dismissScreenshotOffer(session) }
                .controlSize(.small)
        }
        .statusStrip(tint: Color.accentColor)
    }
}

/// The pictures of a goal's finished work, in the transcript. A click opens one full size in a popup.
struct WorkShotsCard: View {
    let shots: WorkShots
    @State private var enlarged: EnlargedImage?

    private var one: Bool { shots.pictures.count == 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "camera.viewfinder")
                    .foregroundStyle(.secondary)
                Text(one ? "Screenshot of the finished work" : "Screenshots of the finished work")
                    .font(.callout.weight(.semibold))
                Text("Click to enlarge")
                    .font(Theme.metaFont)
                    .foregroundStyle(.secondary)
            }
            .help(shots.goal)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    ForEach(Array(shots.pictures.enumerated()), id: \.offset) { index, picture in
                        let name = one ? "Finished work" : "Finished work \(index + 1)"
                        WorkShotThumbnail(picture: picture, name: name, height: one ? 300 : 200) {
                            enlarged = EnlargedImage(data: $0, name: name)
                        }
                    }
                }
            }
        }
        .padding(.leading, Theme.gutter)
        .sheet(item: $enlarged) { item in
            EnlargedImageSheet(item: item) { enlarged = nil }
        }
        .task {
            // Only for the app's own pictures of itself (`Snapshot`).
            guard Snapshot.opensWorkShot, let url = shots.pictures.first?.url, let data = await ImageSource.file(url).load() else { return }
            enlarged = EnlargedImage(data: data, name: "Finished work")
        }
    }
}

/// One of the pictures, read and decoded off the main thread at the size it is shown.
private struct WorkShotThumbnail: View {
    let picture: AttachmentReference
    let name: String
    let height: CGFloat
    let enlarge: (Data) -> Void

    @State private var image: NSImage?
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
            let decoded = await Task.detached(priority: .utility) {
                DecodedImage((try? Data(contentsOf: URL(fileURLWithPath: path))).flatMap {
                    ImageThumbnails.image(from: $0, maxEdge: edge)
                })
            }.value.image
            guard !Task.isCancelled else { return }
            image = decoded
            missing = decoded == nil
        }
    }
}
