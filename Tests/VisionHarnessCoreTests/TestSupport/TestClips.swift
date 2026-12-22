import XCTest
import CoreGraphics
import ImageIO
import VideoToolbox
@testable import VisionHarnessCore

/// Small videos and GIFs drawn for the tests: a white square on dark blue that crosses the picture, or stands still.
enum TestClips {
    static func folder() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("vision-clip-tests-\(UUID().uuidString)", isDirectory: true)
    }

    /// An H.264 clip at 30 frames a second. Skips the test on a machine that has no H.264 encoder at all; any other
    /// failure is one.
    @discardableResult
    static func make(in folder: URL, name: String = "clip.mp4", frames: Int = 30, width: Int = 320, height: Int = 200,
                     moving: Bool = true) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(name)
        do {
            try await DrawnClip.write(to: file, width: width, height: height, frames: frames) { context, index in
                draw(in: context, width: width, height: height, at: moving ? 20 + index * 6 : 20)
            }
        } catch {
            try skipWithoutEncoder()
            throw error
        }
        return file
    }

    static func draw(in context: CGContext, width: Int, height: Int, at x: Int) {
        context.setFillColor(CGColor(red: 0.05, green: 0.05, blue: 0.2, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: x, y: height / 3, width: 60, height: 60))
    }

    static func skipWithoutEncoder() throws {
        var session: VTCompressionSession?
        let status = VTCompressionSessionCreate(allocator: nil, width: 320, height: 200, codecType: kCMVideoCodecType_H264,
                                                encoderSpecification: nil, imageBufferAttributes: nil,
                                                compressedDataAllocator: nil, outputCallback: nil, refcon: nil,
                                                compressionSessionOut: &session)
        if let session { VTCompressionSessionInvalidate(session) }
        if status != noErr { throw XCTSkip("this Mac has no H.264 encoder (\(status))") }
    }

    static func image(width: Int = 320, height: Int = 200, at x: Int = 20) -> CGImage {
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        draw(in: context, width: width, height: height, at: x)
        return context.makeImage()!
    }

    /// An animated GIF, `delay` seconds a picture.
    static func gif(pictures: Int, delay: Double = 0.2) -> Data {
        let data = NSMutableData()
        let destination = CGImageDestinationCreateWithData(data as CFMutableData, "com.compuserve.gif" as CFString, pictures, nil)!
        let timing: [CFString: Any] = [kCGImagePropertyGIFDelayTime: delay]
        let properties: [CFString: Any] = [kCGImagePropertyGIFDictionary: timing]
        for index in 0..<pictures {
            CGImageDestinationAddImage(destination, image(at: 20 + index * 40), properties as CFDictionary)
        }
        _ = CGImageDestinationFinalize(destination)
        return data as Data
    }
}
