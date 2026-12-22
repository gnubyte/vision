import XCTest
import CoreGraphics
import VideoToolbox
@testable import VisionHarnessCore

/// A small H.264 clip for the app's tests: a white square crossing a dark picture.
enum DrawnClips {
    /// Skips the test on a machine that has no H.264 encoder at all; any other failure is one.
    static func make(at file: URL, width: Int = 320, height: Int = 200, frames: Int = 30) async throws {
        do {
            try await DrawnClip.write(to: file, width: width, height: height, frames: frames) { context, index in
                context.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.2, alpha: 1))
                context.fill(CGRect(x: 0, y: 0, width: width, height: height))
                context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
                context.fill(CGRect(x: 20 + index * 6, y: 60, width: 60, height: 60))
            }
        } catch {
            var session: VTCompressionSession?
            let status = VTCompressionSessionCreate(allocator: nil, width: 320, height: 200, codecType: kCMVideoCodecType_H264,
                                                    encoderSpecification: nil, imageBufferAttributes: nil,
                                                    compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                    compressionSessionOut: &session)
            if let session { VTCompressionSessionInvalidate(session) }
            if status != noErr { throw XCTSkip("this Mac has no H.264 encoder (\(status))") }
            throw error
        }
    }
}
