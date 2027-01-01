import Foundation
import XCTest
import VisionHarnessCore
@testable import VisionMacApp

@MainActor
final class WandaEchoAudioTests: XCTestCase {
    func testPlaybackEchoBecomesEqualLengthSilenceWithoutDroppingFrames() throws {
        let audio = WandaEchoAudio()
        let reference = signal(count: 16_000, frequency: 140, seed: 11)
        audio.registerPlayback(wav: wav(reference), startedAt: 100)
        // Registration deliberately decodes and extracts features off the caller's thread.
        Thread.sleep(forTimeInterval: 0.25)
        let echo = delayed(reference, frames: 1_920, gain: 0.15)
        var sawSilence = false
        var checked = 0
        for offset in stride(from: 0, to: echo.count, by: 320) {
            let chunk = Array(echo[offset..<min(offset + 320, echo.count)])
            let input = floats(chunk)
            let result = audio.filterMicrophone(input, at: 100 + Double(offset) / 16_000)
            XCTAssertEqual(result.audio.count, input.count)
            checked += 1
            if result.match.isEcho {
                sawSilence = true
                XCTAssertEqual(audio.currentSpeechDecision, .echo, "The decision must change before PCM is pushed")
                XCTAssertTrue(result.audio.allSatisfy { $0 == 0 })
            }
        }
        XCTAssertGreaterThan(checked, 40)
        XCTAssertTrue(sawSilence, "The actual playback reference never suppressed its delayed microphone echo")
        audio.resetSpeechDecision()
        XCTAssertEqual(audio.currentSpeechDecision, .unknown)
    }

    func testIndependentAudioPassesThroughUnchanged() {
        let audio = WandaEchoAudio()
        let reference = signal(count: 16_000, frequency: 120, seed: 21)
        audio.registerPlayback(wav: wav(reference), startedAt: 200)
        Thread.sleep(forTimeInterval: 0.25)
        let user = signal(count: 16_000, frequency: 275, seed: 99)
        for offset in stride(from: 0, to: user.count, by: 320) {
            let chunk = Array(user[offset..<min(offset + 320, user.count)])
            let input = floats(chunk)
            let result = audio.filterMicrophone(input, at: 200 + Double(offset) / 16_000)
            XCTAssertEqual(result.audio, input)
            XCTAssertFalse(result.match.isEcho)
        }
    }

    func testCheckpointDecisionIsCapturedBeforeLaterPlaybackCanChangeIt() throws {
        let audio = WandaEchoAudio()
        let reference = signal(count: 16_000, frequency: 140, seed: 11)
        let independent = signal(count: 3_200, frequency: 290, seed: 12)
        let initial = audio.filterMicrophone(floats(independent), at: 90)
        XCTAssertTrue(initial.match.hasUserAudio)
        XCTAssertTrue(audio.hasUserEvidenceForCheckpoint)
        audio.captureCheckpointDecision(for: 7)

        audio.registerPlayback(wav: wav(reference), startedAt: 100)
        Thread.sleep(forTimeInterval: 0.25)
        let echo = delayed(reference, frames: 1_920, gain: 0.15)
        var sawEcho = false
        for offset in stride(from: 0, to: echo.count, by: 320) {
            let chunk = Array(echo[offset..<min(offset + 320, echo.count)])
            let result = audio.filterMicrophone(floats(chunk), at: 100 + Double(offset) / 16_000)
            if result.match.isEcho { sawEcho = true }
        }
        XCTAssertTrue(sawEcho)
        XCTAssertTrue(audio.hasUserEvidenceForCheckpoint, "sticky user evidence must also permit checkpoint arming")
        XCTAssertEqual(audio.consumeCheckpointDecision(for: 7), .user,
                       "a real user checkpoint must not become echo after later playback starts")
        audio.resetSpeechDecision()
        XCTAssertFalse(audio.hasUserEvidenceForCheckpoint)
    }

    func testNewestIndependentOrEchoEvidenceAlwaysChangesTheUtteranceDecision() {
        let echo = WandaEchoMatch(score: 0.9, delay: 0.1, isEcho: true, hasUserAudio: false)
        let user = WandaEchoMatch(score: 0.2, delay: 0, isEcho: false, hasUserAudio: true)
        XCTAssertEqual(WandaAudioSpeechDecision.unknown.incorporating(echo), .echo)
        XCTAssertEqual(WandaAudioSpeechDecision.user.incorporating(echo), .echo)
        XCTAssertEqual(WandaAudioSpeechDecision.echo.incorporating(user), .user)
        XCTAssertEqual(WandaAudioSpeechDecision.unknown.incorporating(.noEvidence), .unknown)
    }

    private func signal(count: Int, frequency: Double, seed: UInt32) -> [Float] {
        var state = seed
        return (0..<count).map { index -> Float in
            state = state &* 1_664_525 &+ 1_013_904_223
            let noise = Float((state >> 8) & 0xff) / 255.0 - 0.5
            let time = Double(index) / 16_000.0
            let fundamental = 0.11 * sin(2.0 * Double.pi * frequency * time)
            let second = 0.055 * sin(2.0 * Double.pi * frequency * 2.03 * time)
            let third = 0.035 * sin(2.0 * Double.pi * frequency * 3.91 * time)
            return Float(fundamental + second + third) + noise * 0.012
        }
    }

    private func delayed(_ input: [Float], frames: Int, gain: Float) -> [Float] {
        [Float](repeating: 0, count: frames) + input.map { $0 * gain }
    }

    private func floats(_ samples: [Float]) -> Data {
        samples.withUnsafeBytes { Data($0) }
    }

    private func wav(_ samples: [Float]) -> Data {
        let pcm = samples.map { UInt16(bitPattern: Int16(max(-1, min(1, $0)) * 32_767)) }
        let byteCount = pcm.count * 2
        var data = Data()
        func append(_ text: String) { data.append(contentsOf: text.utf8) }
        func u32(_ value: Int) {
            let bits = UInt32(value)
            withUnsafeBytes(of: bits.littleEndian) { data.append(contentsOf: $0) }
        }
        func u16(_ value: Int) {
            let bits = UInt16(value)
            withUnsafeBytes(of: bits.littleEndian) { data.append(contentsOf: $0) }
        }
        append("RIFF"); u32(36 + byteCount); append("WAVEfmt "); u32(16)
        u16(1); u16(1); u32(16_000); u32(32_000); u16(2); u16(16)
        append("data"); u32(byteCount)
        pcm.withUnsafeBytes { data.append(contentsOf: $0) }
        return data
    }
}
