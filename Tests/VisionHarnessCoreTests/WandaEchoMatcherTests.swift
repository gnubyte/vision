import Foundation
import XCTest
@testable import VisionHarnessCore

final class WandaEchoMatcherTests: XCTestCase {
    private let sampleRate = 16_000

    func testExactAttenuatedEchoWithTwentyMillisecondChunks() {
        let reference = voiced(duration: 1.20, sampleRate: sampleRate, baseFrequency: 125, seed: 11)
        let delay = 0.120
        let microphone = delayed(reference, delay: delay, gain: 0.15, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()

        let beforeReference = matcher.match(
            microphone: Array(microphone.prefix(320)), sampleRate: sampleRate, at: 100
        )
        XCTAssertFalse(beforeReference.isEcho)

        matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 100)
        let results = feed(microphone, chunkMilliseconds: [20], start: 100, matcher: &matcher)

        XCTAssertEqual(results.count, microphone.count / 320)
        XCTAssertTrue(results.prefix(6).allSatisfy { !$0.isEcho })
        guard let echo = results.last(where: { $0.isEcho }) else {
            return XCTFail("No sustained echo match: \(results.map { ($0.score, $0.delay) })")
        }
        XCTAssertTrue(results.last?.isEcho == true)
        XCTAssertFalse(echo.hasUserAudio)
        XCTAssertEqual(echo.delay, delay, accuracy: 0.003)
        XCTAssertGreaterThan(echo.score, 0.85)
    }

    func testReferenceMatchesWithFourHundredEightyMillisecondClockMismatch() {
        let reference = voiced(duration: 1.10, sampleRate: sampleRate, baseFrequency: 145, seed: 22)
        // +480 ms timestamp disagreement plus 120 ms acoustic delay = +600 ms lag.
        let delay = 0.600
        let microphone = delayed(reference, delay: delay, gain: 0.22, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 200)
        let results = feed(microphone, chunkMilliseconds: [40, 60, 20, 100], start: 200, matcher: &matcher)

        guard let echo = results.last(where: { $0.isEcho }) else {
            return XCTFail("No echo match inside timing search window")
        }
        XCTAssertEqual(echo.delay, delay, accuracy: 0.004)
        XCTAssertTrue(results.last?.isEcho == true)
    }

    func testNegativeTimingOffsetAlsoMatches() {
        let reference = voiced(duration: 0.90, sampleRate: sampleRate, baseFrequency: 135, seed: 23)
        // A -720 ms clock disagreement and +120 ms acoustic delay produce -600 ms.
        let apparentDelay = -0.600
        var microphone = [Float](repeating: 0, count: sampleRate + 8_000)
        let referenceStart = 1_920 // Echo appears after 120 ms on the leading microphone clock.
        for index in reference.indices where referenceStart + index < microphone.count {
            microphone[referenceStart + index] = reference[index] * 0.18
        }
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 250)
        let results = feed(microphone, chunkMilliseconds: [50], start: 250 - 0.720, matcher: &matcher)

        guard let echo = results.last(where: { $0.isEcho }) else {
            return XCTFail("No echo match for negative clock offset")
        }
        XCTAssertEqual(echo.delay, apparentDelay, accuracy: 0.004)
    }

    func testIndependentSpeechLikeAudioAllowsUser() {
        let reference = voiced(duration: 1.1, sampleRate: sampleRate, baseFrequency: 115, seed: 31)
        let user = voiced(duration: 1.1, sampleRate: sampleRate, baseFrequency: 225, seed: 97)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 300)
        let results = feed(user, chunkMilliseconds: [100, 20, 40], start: 300, matcher: &matcher)

        XCTAssertFalse(results.contains { $0.isEcho }, "False echoes: \(results.filter { $0.isEcho })")
        XCTAssertTrue(results.last?.hasUserAudio == true)
    }

    func testLouderIndependentUserMixedWithEchoIsNotSuppressed() {
        let reference = voiced(duration: 1.15, sampleRate: sampleRate, baseFrequency: 130, seed: 41)
        let user = voiced(duration: 1.4, sampleRate: sampleRate, baseFrequency: 235, seed: 83)
        let echo = delayed(reference, delay: 0.120, gain: 0.15, sampleRate: sampleRate)
        var microphone = [Float](repeating: 0, count: max(echo.count, user.count))
        for index in microphone.indices {
            microphone[index] = (index < echo.count ? echo[index] : 0) + (index < user.count ? user[index] * 2.2 : 0)
        }
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 400)
        let results = feed(microphone, chunkMilliseconds: [20, 40, 100, 60], start: 400, matcher: &matcher)

        XCTAssertFalse(results.contains { $0.isEcho }, "False echoes: \(results.filter { $0.isEcho })")
        XCTAssertTrue(results.last?.hasUserAudio == true, "Last result: \(String(describing: results.last))")
    }

    func testSilenceNoiseShortChunksAndBoundedReference() {
        let reference = voiced(duration: 0.8, sampleRate: sampleRate, baseFrequency: 120, seed: 51)
        var silenceMatcher = WandaEchoMatcher()
        silenceMatcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 500)
        let silence = feed(
            [Float](repeating: 0, count: 8_000), chunkMilliseconds: [20],
            start: 500, matcher: &silenceMatcher
        )
        XCTAssertTrue(silence.allSatisfy { !$0.isEcho && !$0.hasUserAudio })

        var noiseMatcher = WandaEchoMatcher()
        noiseMatcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 500)
        let noise = noiseSignal(count: 8_000, seed: 5150, amplitude: 0.08)
        let noiseResults = feed(noise, chunkMilliseconds: [20, 100], start: 500, matcher: &noiseMatcher)
        XCTAssertFalse(noiseResults.contains { $0.isEcho })

        var shortMatcher = WandaEchoMatcher()
        shortMatcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 500)
        let short = shortMatcher.match(
            microphone: Array(reference.prefix(80)), sampleRate: sampleRate, at: 500
        )
        XCTAssertFalse(short.isEcho)
        XCTAssertFalse(short.hasUserAudio)

        var boundedMatcher = WandaEchoMatcher()
        boundedMatcher.addReference(
            samples: [Float](repeating: 0, count: sampleRate * 32),
            sampleRate: sampleRate,
            startedAt: 0
        )
        XCTAssertLessThanOrEqual(boundedMatcher.referenceDuration, WandaEchoMatcher.maximumReferenceDuration)
        XCTAssertGreaterThan(boundedMatcher.referenceDuration, 15.9)
        boundedMatcher.clear()
        XCTAssertEqual(boundedMatcher.referenceDuration, 0)
    }

    func testWAVDecodingPCM16MonoStereoAndFloat32() throws {
        let monoSamples: [Int16] = [0, 32_767, -32_768, 16_384]
        let mono = try XCTUnwrap(WandaEchoMatcher.samples(fromWAV: wavPCM16(
            channels: 1, sampleRate: 24_000, samples: monoSamples
        )))
        XCTAssertEqual(mono.sampleRate, 24_000)
        XCTAssertEqual(mono.samples.count, 4)
        XCTAssertEqual(mono.samples[0], 0, accuracy: 0.00001)
        XCTAssertEqual(mono.samples[1], 32_767.0 / 32_768, accuracy: 0.00001)
        XCTAssertEqual(mono.samples[2], -1, accuracy: 0.00001)
        XCTAssertEqual(mono.samples[3], 0.5, accuracy: 0.00001)

        let stereo = try XCTUnwrap(WandaEchoMatcher.samples(fromWAV: wavPCM16(
            channels: 2, sampleRate: 48_000,
            samples: [32_767, -32_767, 16_384, 16_384, -32_768, 0]
        )))
        XCTAssertEqual(stereo.sampleRate, 48_000)
        XCTAssertEqual(stereo.samples.count, 3)
        XCTAssertEqual(stereo.samples[0], 0, accuracy: 0.00001)
        XCTAssertEqual(stereo.samples[1], 0.5, accuracy: 0.00001)
        XCTAssertEqual(stereo.samples[2], -0.5, accuracy: 0.00001)

        let floats: [Float] = [0.25, 0.75, -0.5, 0.5, 1.0, -1.0]
        let floatWAV = try XCTUnwrap(WandaEchoMatcher.samples(fromWAV: wavFloat32(
            channels: 2, sampleRate: 44_100, samples: floats
        )))
        XCTAssertEqual(floatWAV.sampleRate, 44_100)
        XCTAssertEqual(floatWAV.samples, [0.5, 0, 0])

        XCTAssertNil(WandaEchoMatcher.samples(fromWAV: Data()))
        XCTAssertNil(WandaEchoMatcher.samples(fromWAV: Data("not a wave".utf8)))
        XCTAssertNil(WandaEchoMatcher.samples(fromWAV: wavPCM16(
            channels: 1, sampleRate: 24_000, samples: [1, 2, 3], truncated: true
        )))
        XCTAssertNil(WandaEchoMatcher.samples(fromWAV: wavPCM16(
            channels: 1, sampleRate: 24_000, samples: [1, 2], bits: 8
        )))
    }

    func testMultiChunkReferenceLateTailAndResampledReference() {
        let reference = voiced(duration: 0.92, sampleRate: sampleRate, baseFrequency: 140, seed: 61)
        let split = 5_920 // 370 ms, also an exact 10 ms frame-hop boundary.
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: Array(reference[..<split]), sampleRate: sampleRate, startedAt: 600)
        matcher.addReference(
            samples: Array(reference[split...]), sampleRate: sampleRate,
            startedAt: 600 + Double(split) / Double(sampleRate)
        )
        let microphone = delayed(reference, delay: 0.080, gain: 0.22, sampleRate: sampleRate)
        let results = feed(microphone, chunkMilliseconds: [20, 100, 40, 60, 20, 80], start: 600, matcher: &matcher)

        XCTAssertTrue(results.last?.isEcho == true)
        XCTAssertEqual(results.last?.delay ?? -1, 0.080, accuracy: 0.003)

        // Pocket/Kitten WAV playback is 24 kHz PCM16; matching still occurs at 16 kHz.
        let reference24 = voiced(duration: 0.85, sampleRate: 24_000, baseFrequency: 155, seed: 62)
        let reference16 = linearResample(reference24, from: 24_000, to: 16_000)
        let microphone24 = delayed(reference16, delay: 0.060, gain: 0.20, sampleRate: 16_000)
        var resampledMatcher = WandaEchoMatcher()
        resampledMatcher.addReference(samples: reference24, sampleRate: 24_000, startedAt: 650)
        let resampledResults = feed(
            microphone24, chunkMilliseconds: [20, 40, 100], start: 650, matcher: &resampledMatcher
        )
        XCTAssertTrue(resampledResults.last?.isEcho == true)
        XCTAssertEqual(resampledResults.last?.delay ?? -1, 0.060, accuracy: 0.004)
    }

    func testModestLinearRoomFilteringStillMatches() {
        let reference = voiced(duration: 0.95, sampleRate: sampleRate, baseFrequency: 150, seed: 71)
        var filtered = [Float](repeating: 0, count: reference.count)
        for index in reference.indices {
            filtered[index] = 0.72 * reference[index]
                + (index >= 1 ? 0.22 * reference[index - 1] : 0)
                + (index >= 2 ? 0.06 * reference[index - 2] : 0)
        }
        let microphone = delayed(filtered, delay: 0.170, gain: 0.25, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 700)
        let results = feed(microphone, chunkMilliseconds: [30, 20, 100], start: 700, matcher: &matcher)
        XCTAssertTrue(results.last?.isEcho == true)
    }

    func testNewReferenceReplacesOldPlayback() {
        let old = voiced(duration: 0.8, sampleRate: sampleRate, baseFrequency: 110, seed: 81)
        let replacement = voiced(duration: 0.8, sampleRate: sampleRate, baseFrequency: 245, seed: 82)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: old, sampleRate: sampleRate, startedAt: 800)
        matcher.addReference(samples: replacement, sampleRate: sampleRate, startedAt: 800)
        let oldResults = feed(
            delayed(old, delay: 0.1, gain: 0.2, sampleRate: sampleRate),
            chunkMilliseconds: [40], start: 800, matcher: &matcher
        )
        XCTAssertFalse(oldResults.contains { $0.isEcho }, "False echoes: \(oldResults.filter { $0.isEcho })")

        var replacementMatcher = WandaEchoMatcher()
        replacementMatcher.addReference(samples: old, sampleRate: sampleRate, startedAt: 800)
        replacementMatcher.addReference(samples: replacement, sampleRate: sampleRate, startedAt: 800)
        let replacementResults = feed(
            delayed(replacement, delay: 0.1, gain: 0.2, sampleRate: sampleRate),
            chunkMilliseconds: [40], start: 800, matcher: &replacementMatcher
        )
        XCTAssertTrue(replacementResults.last?.isEcho == true)
    }

    func testEchoHoldSpansReverberantFramesAndIndependentAudioReleasesIt() {
        let reference = voiced(duration: 1.8, sampleRate: sampleRate, baseFrequency: 135, seed: 91)
        let echo = delayed(reference, delay: 0.12, gain: 0.15, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 100)
        let established = feed(Array(echo.prefix(11_200)), chunkMilliseconds: [20], start: 100, matcher: &matcher)
        XCTAssertTrue(established.last?.isEcho == true)

        // A much weaker reverberant passage need not pass fresh waveform thresholds on every packet. The confirmed
        // acoustic hold covers it without changing the established delay or inventing independent user audio.
        let weak = echo[11_200..<14_400].map { $0 * 0.001 }
        let held = feed(weak, chunkMilliseconds: [20], start: 100.7, matcher: &matcher)
        XCTAssertTrue(held.last?.isEcho == true, "Last held result: \(String(describing: held.last))")
        XCTAssertEqual(held.last?.delay ?? 0, 0.12, accuracy: 0.005)

        let user = voiced(duration: 0.5, sampleRate: sampleRate, baseFrequency: 315, seed: 92).map { $0 * 2.5 }
        let interruption = feed(user, chunkMilliseconds: [20], start: 100.9, matcher: &matcher)
        XCTAssertTrue(interruption.contains { !$0.isEcho && $0.hasUserAudio })
        XCTAssertFalse(interruption.last?.isEcho == true)
    }

    func testNormalVolumeUserCanInterruptAnAlreadyEstablishedEcho() {
        let reference = voiced(duration: 1.6, sampleRate: sampleRate, baseFrequency: 130, seed: 41)
        let user = voiced(duration: 1.0, sampleRate: sampleRate, baseFrequency: 235, seed: 83)
        let echo = delayed(reference, delay: 0.120, gain: 0.15, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 400)
        let established = feed(Array(echo.prefix(11_200)), chunkMilliseconds: [20], start: 400, matcher: &matcher)
        XCTAssertTrue(established.last?.isEcho == true)

        var mixed = Array(echo[11_200..<min(echo.count, 11_200 + user.count)])
        for index in mixed.indices { mixed[index] += user[index] }
        let interruption = feed(mixed, chunkMilliseconds: [20], start: 400.7, matcher: &matcher)
        guard let releaseIndex = interruption.firstIndex(where: { !$0.isEcho && $0.hasUserAudio }) else {
            return XCTFail("ordinary user+echo was entirely suppressed: \(interruption.filter { $0.isEcho }.count)/\(interruption.count)")
        }
        XCTAssertTrue(interruption[releaseIndex...].allSatisfy { !$0.isEcho && $0.hasUserAudio },
                      "echo renewal re-entered suppression after independent user evidence")
    }

    func testContiguousPlaybackSliceDoesNotResetAUsersInterruption() {
        let reference = voiced(duration: 1.0, sampleRate: sampleRate, baseFrequency: 130, seed: 41)
        let first = Array(reference.prefix(8_000)), second = Array(reference[8_000...])
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: first, sampleRate: sampleRate, startedAt: 400)
        let firstEcho = delayed(first, delay: 0.12, gain: 0.15, sampleRate: sampleRate)
        let established = feed(firstEcho, chunkMilliseconds: [20], start: 400, matcher: &matcher)
        XCTAssertTrue(established.last?.isEcho == true)
        let user = voiced(duration: 0.5, sampleRate: sampleRate, baseFrequency: 235, seed: 83)
        let released = feed(user, chunkMilliseconds: [20], start: 400.5, matcher: &matcher)
        XCTAssertTrue(released.last?.hasUserAudio == true)

        // Registering the next timed slice of the same reply is not a new utterance.
        matcher.addReference(samples: second, sampleRate: sampleRate, startedAt: 400.5)
        let following = feed(second, chunkMilliseconds: [20], start: 401, matcher: &matcher)
        XCTAssertTrue(following.allSatisfy { !$0.isEcho && $0.hasUserAudio })
    }

    func testNoCandidateIndependentReleaseAlsoSticksForTheUtterance() {
        let reference = voiced(duration: 0.9, sampleRate: sampleRate, baseFrequency: 135, seed: 111)
        let echo = delayed(reference, delay: 0.12, gain: 0.15, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 100)
        let established = feed(Array(echo.prefix(11_200)), chunkMilliseconds: [20], start: 100, matcher: &matcher)
        XCTAssertTrue(established.last?.isEcho == true)

        // After the reference has ended there is no candidate to correlate. Six independent observations release the
        // hold here. A later out-of-order matching packet must not re-enter suppression in that same utterance.
        let independent = noiseSignal(count: 3_840, seed: 112, amplitude: 0.08)
        let released = feed(independent, chunkMilliseconds: [20], start: 102, matcher: &matcher)
        XCTAssertTrue(released.last?.hasUserAudio == true, "release decisions: \(released)")
        let lateEcho = feed(Array(echo[11_200...]), chunkMilliseconds: [20], start: 100.7, matcher: &matcher)
        XCTAssertTrue(lateEcho.allSatisfy { !$0.isEcho && $0.hasUserAudio }, "late decisions: \(lateEcho)")
    }

    func testBriefAmbientNoiseAfterEchoDoesNotCreateUserEvidence() {
        let reference = voiced(duration: 1.2, sampleRate: sampleRate, baseFrequency: 145, seed: 101)
        let echo = delayed(reference, delay: 0.12, gain: 0.16, sampleRate: sampleRate)
        var matcher = WandaEchoMatcher()
        matcher.addReference(samples: reference, sampleRate: sampleRate, startedAt: 100)
        let established = feed(Array(echo.prefix(9_600)), chunkMilliseconds: [20], start: 100, matcher: &matcher)
        XCTAssertTrue(established.last?.isEcho == true)

        let ambient = noiseSignal(count: 960, seed: 102, amplitude: 0.004)
        let tail = feed(ambient, chunkMilliseconds: [20], start: 100.6, matcher: &matcher)
        XCTAssertTrue(tail.allSatisfy { !$0.hasUserAudio },
                      "Ambient tail flipped to user: \(tail.filter { $0.hasUserAudio })")
    }

    // MARK: - Deterministic fixtures

    private func feed(
        _ samples: [Float],
        chunkMilliseconds: [Int],
        start: TimeInterval,
        matcher: inout WandaEchoMatcher
    ) -> [WandaEchoMatch] {
        var results: [WandaEchoMatch] = []
        var offset = 0
        var chunkIndex = 0
        while offset < samples.count {
            let count = min(
                samples.count - offset,
                chunkMilliseconds[chunkIndex % chunkMilliseconds.count] * sampleRate / 1_000
            )
            let at = start + Double(offset) / Double(sampleRate)
            results.append(matcher.match(
                microphone: Array(samples[offset..<(offset + count)]),
                sampleRate: sampleRate,
                at: at
            ))
            offset += count
            chunkIndex += 1
        }
        return results
    }

    private func voiced(
        duration: TimeInterval,
        sampleRate: Int,
        baseFrequency: Double,
        seed: UInt64
    ) -> [Float] {
        var generator = WandaEchoSeededGenerator(seed: seed)
        var result: [Float] = []
        let count = Int(duration * Double(sampleRate))
        result.reserveCapacity(count)
        for index in 0..<count {
            let t = Double(index) / Double(sampleRate)
            let phase = 2 * Double.pi * (
                baseFrequency * t
                    + 5.5 * sin(2 * Double.pi * 1.15 * t)
                    + 1.8 * sin(2 * Double.pi * 2.7 * t)
            )
            let envelope = 0.62 + 0.22 * sin(2 * Double.pi * 2.1 * t + 0.3)
                + 0.12 * sin(2 * Double.pi * 5.3 * t)
            let harmonics = 0.54 * sin(phase) + 0.25 * sin(2 * phase + 0.2)
                + 0.14 * sin(3 * phase + 0.7) + 0.08 * sin(5 * phase + 1.1)
                + 0.045 * sin(7 * phase + 0.4)
            let breath = 0.035 * Double(generator.nextSignedFloat())
            result.append(Float(envelope * (harmonics + breath)))
        }
        let rms = sqrt(result.reduce(0.0) { $0 + Double($1) * Double($1) } / Double(result.count))
        return result.map { Float(Double($0) * 0.20 / rms) }
    }

    private func noiseSignal(count: Int, seed: UInt64, amplitude: Float) -> [Float] {
        var generator = WandaEchoSeededGenerator(seed: seed)
        return (0..<count).map { _ in amplitude * generator.nextSignedFloat() }
    }

    private func delayed(
        _ source: [Float],
        delay: TimeInterval,
        gain: Float,
        sampleRate: Int
    ) -> [Float] {
        let delaySamples = Int((delay * Double(sampleRate)).rounded())
        var result = [Float](repeating: 0, count: source.count + delaySamples)
        for index in source.indices {
            result[index + delaySamples] = source[index] * gain
        }
        return result
    }

    private func linearResample(_ source: [Float], from sourceRate: Int, to destinationRate: Int) -> [Float] {
        let count = Int((Double(source.count) * Double(destinationRate) / Double(sourceRate)).rounded())
        return (0..<count).map { index in
            let position = Double(index) * Double(sourceRate) / Double(destinationRate)
            let lower = min(source.count - 1, Int(position))
            let upper = min(source.count - 1, lower + 1)
            let fraction = Float(position - Double(lower))
            return source[lower] + (source[upper] - source[lower]) * fraction
        }
    }

    private func wavPCM16(
        channels: UInt16,
        sampleRate: UInt32,
        samples: [Int16],
        truncated: Bool = false,
        bits: UInt16 = 16
    ) -> Data {
        var payload: [UInt8] = []
        for sample in samples {
            let value = UInt16(bitPattern: sample)
            payload.append(UInt8(value & 0xff))
            payload.append(UInt8(value >> 8))
        }
        return wav(format: 1, channels: channels, sampleRate: sampleRate, bits: bits, payload: payload, truncated: truncated)
    }

    private func wavFloat32(channels: UInt16, sampleRate: UInt32, samples: [Float]) -> Data {
        var payload: [UInt8] = []
        for sample in samples {
            let value = sample.bitPattern
            payload.append(UInt8(value & 0xff))
            payload.append(UInt8((value >> 8) & 0xff))
            payload.append(UInt8((value >> 16) & 0xff))
            payload.append(UInt8(value >> 24))
        }
        return wav(format: 3, channels: channels, sampleRate: sampleRate, bits: 32, payload: payload, truncated: false)
    }

    private func wav(
        format: UInt16,
        channels: UInt16,
        sampleRate: UInt32,
        bits: UInt16,
        payload: [UInt8],
        truncated: Bool
    ) -> Data {
        let blockAlign = UInt16(channels * (bits / 8))
        var bytes: [UInt8] = []
        bytes.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + payload.count), to: &bytes)
        bytes.append(contentsOf: Array("WAVE".utf8))
        bytes.append(contentsOf: Array("fmt ".utf8))
        append32(16, to: &bytes)
        append16(format, to: &bytes)
        append16(channels, to: &bytes)
        append32(sampleRate, to: &bytes)
        append32(sampleRate * UInt32(blockAlign), to: &bytes)
        append16(blockAlign, to: &bytes)
        append16(bits, to: &bytes)
        bytes.append(contentsOf: Array("data".utf8))
        append32(UInt32(payload.count + (truncated ? 2 : 0)), to: &bytes)
        bytes.append(contentsOf: payload)
        return Data(bytes)
    }

    private func append16(_ value: UInt16, to bytes: inout [UInt8]) {
        bytes.append(UInt8(value & 0xff))
        bytes.append(UInt8(value >> 8))
    }

    private func append32(_ value: UInt32, to bytes: inout [UInt8]) {
        bytes.append(UInt8(value & 0xff))
        bytes.append(UInt8((value >> 8) & 0xff))
        bytes.append(UInt8((value >> 16) & 0xff))
        bytes.append(UInt8(value >> 24))
    }
}

private struct WandaEchoSeededGenerator {
    var state: UInt64

    init(seed: UInt64) {
        state = seed &* 0x9E3779B97F4A7C15
    }

    mutating func nextSignedFloat() -> Float {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let value = Float((state >> 40) & 0xFF_FFFF) / Float(0x7F_FFFF)
        return value - 1
    }
}
