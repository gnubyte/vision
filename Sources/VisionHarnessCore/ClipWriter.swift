import Foundation
import CoreGraphics
import CoreMedia
import CoreVideo
@preconcurrency import AVFoundation

/// A clip that couldn't be made or read, with what to do about it.
struct ClipError: Error, Sendable, Equatable {
    var message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Writing a clip
//
// Frames in, an H.264 .mp4 out: about 1280 pixels on the long side, no sound, small enough to keep every one. What
// feeds it only sends a frame when something on the screen changed, so a clip of something that stands still has one
// frame. Players and thumbnails take a clip's length from its frames, so the last one is written once more at the end.

/// The size a clip is recorded at.
enum ClipSize {
    static let longEdge = 1280.0

    /// `width` × `height` pixels, shrunk to at most `longEdge` on the long side (never enlarged), in even numbers: H.264
    /// takes no odd ones.
    static func fitted(width: Double, height: Double, longEdge: Double = ClipSize.longEdge) -> (width: Int, height: Int) {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return (64, 64) }
        let scale = min(1, longEdge / max(width, height))
        func even(_ value: Double) -> Int { max(64, Int((value * scale / 2).rounded()) * 2) }
        return (even(width), even(height))
    }
}

final class ClipWriter: @unchecked Sendable {
    static let framesPerSecond: Int32 = 30
    /// Plenty for a window at this size, and about half a megabyte a second at most.
    static let bitRate = 4_000_000

    private let file: URL
    private let lock = NSLock()
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    /// When the first frame was taken: the clip's zero.
    private var began: CMTime?
    /// The newest frame, and when it was (from the clip's zero).
    private var lastFrame: CVPixelBuffer?
    private var lastTime = CMTime.zero
    private var written = 0
    private var closed = false

    /// `live`: frames come as they happen, so one the encoder has no room for is dropped rather than waited for.
    init(to file: URL, width: Int, height: Int, live: Bool = true) throws {
        self.file = file
        do {
            writer = try AVAssetWriter(outputURL: file, fileType: .mp4)
        } catch {
            throw ClipError("couldn't start a video file: \(error.localizedDescription)")
        }
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: Self.bitRate,
            AVVideoExpectedSourceFrameRateKey: Int(Self.framesPerSecond),
            // A picture that stands alone every second, so looking up a moment in the clip is quick.
            AVVideoMaxKeyFrameIntervalKey: Int(Self.framesPerSecond),
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ]
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: compression,
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw ClipError("this Mac can't write H.264 video at \(width)×\(height)")
        }
        input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = live
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        guard writer.canAdd(input) else { throw ClipError("couldn't set up the video file") }
        writer.add(input)
        guard writer.startWriting() else {
            throw ClipError("couldn't write the video: \(writer.error?.localizedDescription ?? "unknown reason")")
        }
        writer.startSession(atSourceTime: .zero)
    }

    /// How many frames are in the clip so far.
    var frames: Int { lock.withLock { written } }

    /// Add a frame taken at `time` (on any clock, the same one throughout). Returns whether it is in the clip: one that
    /// came out of order, or that the encoder had no room for, isn't.
    @discardableResult
    func add(_ frame: CVPixelBuffer, at time: CMTime) -> Bool {
        lock.withLock {
            guard !closed, time.isNumeric, writer.status == .writing else { return false }
            let zero = began ?? time
            let at = CMTimeSubtract(time, zero)
            guard began == nil || CMTimeCompare(at, lastTime) > 0 else { return false }
            // (Appending when the input isn't ready is an exception, not an error.)
            guard input.isReadyForMoreMediaData, adaptor.append(frame, withPresentationTime: at) else {
                // Still the newest there is: it is what the end of the clip shows.
                if began != nil { lastFrame = frame }
                return false
            }
            began = zero
            lastTime = at
            lastFrame = frame
            written += 1
            return true
        }
    }

    /// Close the file. `end` (on the frames' clock) is when the recording stopped: the last frame is held until then.
    func finish(at end: CMTime? = nil) async throws {
        let ready = lock.withLock { () -> Bool in
            guard !closed else { return false }
            closed = true
            guard written > 0, let began, writer.status == .writing else {
                writer.cancelWriting()
                return false
            }
            let frame = CMTime(value: 1, timescale: Self.framesPerSecond)
            var last = CMTimeAdd(lastTime, frame)
            if let end, end.isNumeric { last = CMTimeMaximum(last, CMTimeSubtract(end, began)) }
            let hold = CMTimeSubtract(last, frame)
            if let lastFrame, CMTimeCompare(hold, lastTime) > 0, input.isReadyForMoreMediaData {
                _ = adaptor.append(lastFrame, withPresentationTime: hold)
            }
            lastFrame = nil
            input.markAsFinished()
            writer.endSession(atSourceTime: last)
            return true
        }
        guard ready else {
            try? FileManager.default.removeItem(at: file)
            throw ClipError(problem ?? "there was no picture to record")
        }
        await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
            writer.finishWriting { done.resume() }
        }
        guard writer.status == .completed else {
            try? FileManager.default.removeItem(at: file)
            throw ClipError(problem ?? "the video couldn't be finished")
        }
    }

    /// Give up on the clip and remove what there is of it.
    func cancel() {
        lock.withLock {
            guard !closed else { return }
            closed = true
            lastFrame = nil
            writer.cancelWriting()
        }
        try? FileManager.default.removeItem(at: file)
    }

    private var problem: String? {
        writer.error.map { "the video couldn't be written: \($0.localizedDescription)" }
    }
}

/// A clip drawn frame by frame instead of recorded: the pictures the app takes of itself (`--snapshot`) need one, and so
/// do the tests, where nothing on a screen may be recorded.
public enum DrawnClip {
    /// `draw` paints each frame, told which one it is (from 0), with the origin at the bottom left.
    public static func write(to file: URL, width: Int, height: Int, frames: Int,
                             draw: @escaping @Sendable (CGContext, Int) -> Void) async throws {
        let writer = try ClipWriter(to: file, width: width, height: height, live: false)
        for index in 0..<frames {
            guard let picture = buffer(width: width, height: height, index: index, draw: draw) else {
                writer.cancel()
                throw ClipError("couldn't draw a frame")
            }
            let time = CMTime(value: CMTimeValue(index), timescale: ClipWriter.framesPerSecond)
            // The encoder takes a few at a time. (Ten seconds for one of them is an encoder that has stopped.)
            var tries = 0
            while !writer.add(picture, at: time) {
                tries += 1
                guard tries < 2_000 else {
                    writer.cancel()
                    throw ClipError("the video encoder stopped taking frames")
                }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
        }
        try await writer.finish()
    }

    static func buffer(width: Int, height: Int, index: Int, draw: (CGContext, Int) -> Void) -> CVPixelBuffer? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var made: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &made)
        guard let made else { return nil }
        CVPixelBufferLockBaseAddress(made, [])
        defer { CVPixelBufferUnlockBaseAddress(made, []) }
        let layout = CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let context = CGContext(data: CVPixelBufferGetBaseAddress(made), width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(made), space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: layout) else { return nil }
        draw(context, index)
        return made
    }
}
