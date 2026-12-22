import Foundation
import CoreGraphics
import CoreMedia
import CoreText
import ImageIO
@preconcurrency import AVFoundation

// MARK: - A clip, as a model can look at it
//
// Models take pictures, not videos. So what a model gets of a clip is a few of its frames in order, in one picture (one,
// because a local model may take only a handful of pictures in a request), each with its number and time, and in words
// which of them differ. The words matter as much: "nothing moved between any two frames" is what a stuck game looks
// like, and a small model, or one without vision, reads that more surely than it compares six pictures.

/// A clip's length and size.
public struct ClipInfo: Sendable, Equatable {
    public var seconds: Double
    /// In pixels, the way it is shown (a phone's video is often stored on its side).
    public var width: Int
    public var height: Int

    public init(seconds: Double, width: Int, height: Int) {
        self.seconds = seconds
        self.width = width
        self.height = height
    }

    /// "4.5 s", "12 s", "2:05".
    public var length: String { Self.length(seconds) }

    public static func length(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 360_000 else { return "" }
        if seconds < 9.95 { return String(format: "%.1f s", seconds) }
        let whole = Int(seconds.rounded())
        return whole < 60 ? "\(whole) s" : String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

/// One frame of a clip. (A decoded picture that nothing changes is safe to hand to another thread.)
public struct ClipFrame: @unchecked Sendable {
    public let at: Double
    public let image: CGImage

    public init(at: Double, image: CGImage) {
        self.at = at
        self.image = image
    }
}

/// What a card shows of a clip before it is played: its first frame and its length.
public struct ClipPoster: Sendable {
    public let frame: ClipFrame
    public let info: ClipInfo
}

public enum ClipReader {
    /// The kinds of file a clip is kept and played as.
    public static let playable: Set<String> = ["mp4", "mov", "m4v"]

    public static func isClip(_ name: String) -> Bool {
        playable.contains((name as NSString).pathExtension.lowercased())
    }

    /// The length and size of a video file, or why it can't be shown.
    static func info(of file: URL) async -> Result<ClipInfo, ClipError> {
        let asset = AVURLAsset(url: file)
        do {
            let duration = try await asset.load(.duration)
            guard let track = try await asset.loadTracks(withMediaType: .video).first else {
                return .failure(ClipError("\(file.lastPathComponent) has no picture in it"))
            }
            let (size, turn) = try await track.load(.naturalSize, .preferredTransform)
            let shown = CGRect(origin: .zero, size: size).applying(turn)
            let seconds = duration.isNumeric ? CMTimeGetSeconds(duration) : 0
            guard seconds > 0, shown.width >= 1, shown.height >= 1 else {
                return .failure(ClipError("\(file.lastPathComponent) is empty"))
            }
            return .success(ClipInfo(seconds: seconds, width: Int(shown.width.rounded()), height: Int(shown.height.rounded())))
        } catch {
            return .failure(ClipError("\(file.lastPathComponent) can't be read as a video: \(error.localizedDescription)"))
        }
    }

    /// The first frame and the length, for a card. Nil when the file is gone or can't be played.
    public static func poster(of file: URL, maxEdge: Int) async -> ClipPoster? {
        guard case .success(let info) = await Self.info(of: file),
              let first = await frames(of: file, at: [0], maxEdge: maxEdge).first else { return nil }
        return ClipPoster(frame: first, info: info)
    }

    /// The frames at these times, as far as they can be read.
    static func frames(of file: URL, at times: [Double], maxEdge: Int) async -> [ClipFrame] {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: file))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxEdge, height: maxEdge)
        // The frame that is on screen at that moment, not the nearest one that is quick to find.
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        // (A phone's video can begin a moment after its own zero. Then the nearest frame there is.)
        let nearest = AVAssetImageGenerator(asset: generator.asset)
        nearest.appliesPreferredTrackTransform = true
        nearest.maximumSize = generator.maximumSize
        nearest.requestedTimeToleranceBefore = .positiveInfinity
        nearest.requestedTimeToleranceAfter = .positiveInfinity
        var found: [ClipFrame] = []
        for time in times {
            if Task.isCancelled { break }
            let wanted = CMTime(seconds: time, preferredTimescale: 600)
            if let taken = try? await generator.image(at: wanted) {
                found.append(ClipFrame(at: time, image: taken.image))
            } else if let taken = try? await nearest.image(at: wanted) {
                found.append(ClipFrame(at: time, image: taken.image))
            }
        }
        return found
    }

    /// How many frames of a clip this long the model gets.
    static func frameCount(seconds: Double) -> Int { seconds < 1.5 ? 4 : seconds <= 8 ? 6 : 9 }

    /// `count` moments spread over the clip, the first at its start and the last just before its end.
    static func times(seconds: Double, count: Int) -> [Double] {
        guard count > 1, seconds > 0 else { return [0] }
        let last = max(0, seconds - 0.05)
        return (0..<count).map { last * Double($0) / Double(count - 1) }
    }

    // MARK: A GIF

    /// The frames of an animated GIF (evenly picked, `count` at most) and its length. Nil when it isn't one, or has only
    /// one picture.
    static func gif(_ data: Data, count: Int? = nil) -> (info: ClipInfo, frames: [ClipFrame])? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              (CGImageSourceGetType(source) as String?) == "com.compuserve.gif" else { return nil }
        let total = CGImageSourceGetCount(source)
        guard total > 1 else { return nil }
        var starts: [Double] = []
        var length = 0.0
        for index in 0..<total {
            starts.append(length)
            let all = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
            let own = all?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
            let delay = (own?[kCGImagePropertyGIFUnclampedDelayTime] as? Double) ?? (own?[kCGImagePropertyGIFDelayTime] as? Double) ?? 0.1
            // (As browsers play it: a delay next to nothing means "not said".)
            length += delay < 0.011 ? 0.1 : delay
        }
        var frames: [ClipFrame] = []
        var used: Set<Int> = []
        for time in times(seconds: length, count: count ?? frameCount(seconds: length)) {
            let index = starts.lastIndex { $0 <= time } ?? 0
            guard used.insert(index).inserted, let image = CGImageSourceCreateImageAtIndex(source, index, nil) else { continue }
            frames.append(ClipFrame(at: starts[index], image: image))
        }
        guard let first = frames.first else { return nil }
        return (ClipInfo(seconds: length, width: first.image.width, height: first.image.height), frames)
    }

    // MARK: One picture of several frames

    /// How the frames are laid out in one picture.
    struct Layout: Equatable {
        var columns: Int
        var rows: Int
        var cellWidth: Int
        var cellHeight: Int
        var width: Int { columns * cellWidth + (columns + 1) * ClipReader.space }
        var height: Int { rows * (cellHeight + ClipReader.caption) + (rows + 1) * ClipReader.space }
    }

    static let space = 6
    static let caption = 26

    /// The grid that shows `count` frames of this shape largest in a picture of `edge` pixels at most either way.
    static func layout(count: Int, width: Int, height: Int, edge: Int = 1600) -> Layout {
        let count = max(1, count), width = max(1, width), height = max(1, height)
        var best = Layout(columns: 1, rows: count, cellWidth: 1, cellHeight: 1)
        for columns in 1...count {
            let rows = (count + columns - 1) / columns
            let roomWide = Double(edge - (columns + 1) * space) / Double(columns)
            let roomHigh = Double(edge - (rows + 1) * space) / Double(rows) - Double(caption)
            // Never larger than the frame itself: there is nothing more to see in it.
            let scale = min(1, min(roomWide / Double(width), roomHigh / Double(height)))
            guard scale > 0 else { continue }
            let next = Layout(columns: columns, rows: rows, cellWidth: max(1, Int(Double(width) * scale)),
                              cellHeight: max(1, Int(Double(height) * scale)))
            // (Small frames fit in many ways: the most compact one, not a long strip.)
            let isTighter = max(next.width, next.height) < max(best.width, best.height)
            if next.cellWidth > best.cellWidth || (next.cellWidth == best.cellWidth && isTighter) { best = next }
        }
        return best
    }

    /// The frames in one JPEG, in order, left to right and top to bottom, each under its number and time.
    static func sheet(_ frames: [ClipFrame], edge: Int = 1600) -> Data? {
        guard let first = frames.first else { return nil }
        let grid = layout(count: frames.count, width: first.image.width, height: first.image.height, edge: edge)
        guard let context = CGContext(data: nil, width: grid.width, height: grid.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        context.setFillColor(CGColor(red: 0.12, green: 0.12, blue: 0.13, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: grid.width, height: grid.height))
        context.interpolationQuality = .high
        for (index, frame) in frames.enumerated() {
            let left = space + (index % grid.columns) * (grid.cellWidth + space)
            let top = space + (index / grid.columns) * (grid.cellHeight + caption + space)
            // (CoreGraphics counts up from the bottom.)
            let words = "\(index + 1)   \(String(format: "%.1f", frame.at)) s"
            draw(words, at: CGPoint(x: left + 4, y: grid.height - top - caption + 8), in: context)
            let place = CGRect(x: left, y: grid.height - top - caption - grid.cellHeight,
                               width: grid.cellWidth, height: grid.cellHeight)
            context.draw(frame.image, in: place)
        }
        return context.makeImage().flatMap { jpeg($0) }
    }

    private static func draw(_ text: String, at point: CGPoint, in context: CGContext) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 16, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
        context.textPosition = point
        CTLineDraw(line, context)
    }

    static func jpeg(_ image: CGImage, quality: Double = 0.85) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output as CFMutableData, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        let options: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        return CGImageDestinationFinalize(destination) ? output as Data : nil
    }

    // MARK: What moved

    /// Which frames look different from the one before them: one answer for each pair, in order.
    static func changes(_ frames: [ClipFrame]) -> [Bool] {
        let maps = frames.map { brightness($0.image) }
        return zip(maps, maps.dropFirst()).map { differs($0, $1) }
    }

    private static let mapWidth = 64
    private static let mapHeight = 64

    /// The picture's brightness on a coarse grid. Coarse on purpose: a compressed still differs from frame to frame in
    /// single pixels, a ball crossing the screen changes a whole square.
    static func brightness(_ image: CGImage) -> [UInt8] {
        var map = [UInt8](repeating: 0, count: mapWidth * mapHeight)
        map.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress, width: mapWidth, height: mapHeight, bitsPerComponent: 8,
                                          bytesPerRow: mapWidth, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: mapWidth, height: mapHeight))
        }
        return map
    }

    static func differs(_ a: [UInt8], _ b: [UInt8], by step: Int = 6) -> Bool {
        zip(a, b).contains { abs(Int($0) - Int($1)) > step }
    }

    /// What `changes` found, in words.
    static func movement(_ changes: [Bool]) -> String {
        guard !changes.isEmpty else { return "" }
        if !changes.contains(true) {
            return "Movement: none. All \(changes.count + 1) frames look the same, so if something should be moving, it isn't."
        }
        if !changes.contains(false) { return "Movement: every frame differs from the one before it." }
        let still = changes.enumerated().filter { !$0.element }.map { "\($0.offset + 1)–\($0.offset + 2)" }
        return "Movement: some. Nothing changed between frames \(still.joined(separator: ", ")); it did between the others."
    }
}
