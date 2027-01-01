import Foundation

/// The result of comparing one microphone chunk with recently played audio.
///
/// `delay` is the estimated playback-to-microphone delay in the host timebase
/// supplied to ``WandaEchoMatcher``. Positive delays mean that playback came first.
public struct WandaEchoMatch: Equatable, Sendable {
    /// Similarity in the range 0...1. Zero means that there was not enough evidence.
    public let score: Double
    public let delay: TimeInterval
    /// True only for sustained, echo-dominant audio which is safe to suppress.
    public let isEcho: Bool
    /// True for non-silent audio with enough evidence that it is not echo-dominant.
    public let hasUserAudio: Bool
    /// Diagnostics for tuning and host-level tests; no audio or transcript needs to be logged to inspect a decision.
    public let waveformCorrelation: Double
    public let spectralSimilarity: Double
    public let gainDeviation: Double
    public let referenceGain: Double
    public let candidateEcho: Bool
    public let stableObservations: Int
    public let residualRatio: Double
    public let residualRMS: Double

    public init(score: Double, delay: TimeInterval, isEcho: Bool, hasUserAudio: Bool,
                waveformCorrelation: Double = 0, spectralSimilarity: Double? = nil, gainDeviation: Double = 0,
                referenceGain: Double = 0, candidateEcho: Bool = false, stableObservations: Int = 0,
                residualRatio: Double = 0, residualRMS: Double = 0) {
        self.score = score
        self.delay = delay
        self.isEcho = isEcho
        self.hasUserAudio = hasUserAudio
        self.waveformCorrelation = waveformCorrelation
        self.spectralSimilarity = spectralSimilarity ?? score
        self.gainDeviation = gainDeviation
        self.referenceGain = referenceGain
        self.candidateEcho = candidateEcho
        self.stableObservations = stableObservations
        self.residualRatio = residualRatio
        self.residualRMS = residualRMS
    }

    public static let noEvidence = WandaEchoMatch(score: 0, delay: 0, isEcho: false, hasUserAudio: false)
}

/// A deterministic, value-type playback-reference echo matcher.
///
/// The matcher keeps at most 16 seconds of 16 kHz reference audio (15 seconds of
/// useful history plus a one-second stale tail). `startedAt` and `at` must use the
/// same monotonic host timebase, in seconds, and `at` is the timestamp of the
/// first microphone sample in the chunk. New reference audio replaces any old
/// reference at or after its start time; contiguous chunks are coalesced.
///
/// All mutable state is in the struct. A wrapper can protect one value with a lock
/// and use it from audio callbacks without sharing mutable global state.
public struct WandaEchoMatcher: Sendable {
    public static let processingSampleRate = 16_000
    public static let maximumReferenceDuration: TimeInterval = 16

    private static let frameSize = 320             // 20 ms
    private static let frameHop = 160              // 10 ms
    private static let maximumReferenceSamples = 16 * processingSampleRate
    private static let maximumDelaySteps = 64       // +/-640 ms, in 10 ms steps
    private static let maximumSequenceFrames = 8    // 90 ms including the window
    private static let minimumSequenceFrames = 4
    private static let minimumFrameRMS = 0.0005
    private static let maximumMicrophoneSamples = 6_400

    private struct SpectralFrame: Sendable {
        let startTick: Int64
        let rms: Double
        /// Mean-centred, unit-norm log-band spectrum. Gain changes do not alter it.
        let spectrum: [Double]
    }

    private struct ReferenceClip: Sendable {
        var startTick: Int64
        var samples: [Float]
        var frames: [SpectralFrame]

        var endTick: Int64 { startTick + Int64(samples.count) }
    }

    private struct Candidate {
        var lagSteps: Int
        var similarity: Double
        var goodFraction: Double
        var coverage: Double
        var gainDeviation: Double
        var referenceGain: Double

        var quality: Double { similarity * (0.7 + 0.3 * coverage) }
    }

    private var references: [ReferenceClip] = []
    private var microphoneSamples: [Float] = []
    private var microphoneStartTick: Int64 = 0
    private var nextMicrophoneFrameTick: Int64 = 0
    private var hasMicrophoneTimeline = false
    private var microphoneFrames: [SpectralFrame] = []
    private var previousCandidateDelay: TimeInterval = 0
    private var previousCandidateTick: Int64 = 0
    private var stableCandidateCount = 0
    private var echoHoldUntilTick: Int64 = 0
    private var confirmedDelay: TimeInterval = 0
    private var independentCandidateCount = 0
    private var previousIndependentTick: Int64 = 0
    private var independentUtterance = false

    public init() {}

    /// Total retained reference audio. This is bounded by `maximumReferenceDuration`.
    public var referenceDuration: TimeInterval {
        Double(references.reduce(0) { $0 + $1.samples.count }) / Double(Self.processingSampleRate)
    }

    public mutating func clear() {
        references.removeAll(keepingCapacity: false)
        stableCandidateCount = 0
        echoHoldUntilTick = 0
        confirmedDelay = 0
        independentCandidateCount = 0
        previousIndependentTick = 0
        independentUtterance = false
        resetMicrophoneTimeline()
    }

    public mutating func reset() {
        clear()
    }

    /// Adds reference playback, resampling linearly to 16 kHz when necessary.
    public mutating func addReference(samples: [Float], sampleRate: Int, startedAt: TimeInterval) {
        guard !samples.isEmpty, sampleRate > 0,
              let startTick = Self.tick(for: startedAt),
              let converted = Self.resample(samples, sampleRate: sampleRate),
              !converted.isEmpty else { return }

        let contiguousPlayback = references.last?.endTick == startTick
        overwriteReferences(startingAt: startTick)
        // Only a new playback is a new utterance boundary. Timed slices of one long reply are contiguous and must not
        // clear a user's sticky interruption halfway through it; checkpoint reset clears the ASR-side latch instead.
        if !contiguousPlayback { independentUtterance = false }

        if let last = references.last, last.endTick == startTick {
            let index = references.count - 1
            references[index].samples.append(contentsOf: converted)
            appendNewFrames(to: &references[index])
        } else {
            var clip = ReferenceClip(startTick: startTick, samples: converted, frames: [])
            appendNewFrames(to: &clip)
            references.append(clip)
        }

        trimReferences(cutoff: references.last!.endTick - Int64(Self.maximumReferenceSamples))
    }

    /// Compares a microphone chunk and retains a short history so that 20--100 ms
    /// callbacks are judged as a sequence rather than as isolated correlations.
    public mutating func match(
        microphone: [Float],
        sampleRate: Int,
        at: TimeInterval
    ) -> WandaEchoMatch {
        let rawRMS = Self.rms(microphone)
        guard !microphone.isEmpty, sampleRate > 0,
              let startTick = Self.tick(for: at),
              let converted = Self.resample(microphone, sampleRate: sampleRate),
              !converted.isEmpty else {
            return WandaEchoMatch(
                score: 0, delay: 0, isEcho: false,
                hasUserAudio: references.isEmpty && rawRMS >= Self.minimumFrameRMS
            )
        }

        ingestMicrophone(converted, startTick: startTick)
        trimReferences(cutoff: startTick + Int64(converted.count) - Int64(Self.maximumReferenceSamples))

        guard !references.isEmpty else {
            stableCandidateCount = 0
            let endTick = startTick + Int64(converted.count)
            return WandaEchoMatch(
                score: 0, delay: 0, isEcho: false,
                hasUserAudio: independentAudioWithoutCandidate(at: endTick, rawRMS: rawRMS)
            )
        }

        let sequence = microphoneFrames.suffix(Self.maximumSequenceFrames)
        let activeFrames = sequence.filter { $0.rms >= Self.minimumFrameRMS }
        guard activeFrames.count >= Self.minimumSequenceFrames else {
            let endTick = startTick + Int64(converted.count)
            return heldEchoMatch(at: endTick, rawRMS: rawRMS, score: 0) ?? WandaEchoMatch(
                score: 0, delay: 0, isEcho: false, hasUserAudio: independentUtterance)
        }

        var best: Candidate?
        for lagSteps in -Self.maximumDelaySteps...Self.maximumDelaySteps {
            var similarities: [Double] = []
            var gainDifferences: [Double] = []
            similarities.reserveCapacity(activeFrames.count)
            gainDifferences.reserveCapacity(activeFrames.count)

            for microphoneFrame in activeFrames {
                let referenceTick = microphoneFrame.startTick - Int64(lagSteps * Self.frameHop)
                guard let referenceFrame = referenceFrame(at: referenceTick),
                      referenceFrame.rms >= Self.minimumFrameRMS else { continue }
                similarities.append(Self.spectralSimilarity(microphoneFrame, referenceFrame))
                gainDifferences.append(log(max(microphoneFrame.rms, 1e-12) / max(referenceFrame.rms, 1e-12)))
            }

            guard similarities.count >= Self.minimumSequenceFrames else { continue }
            let coverage = Double(similarities.count) / Double(activeFrames.count)
            guard coverage >= 0.5 else { continue }

            let similarity = similarities.reduce(0, +) / Double(similarities.count)
            let goodFraction = Double(similarities.filter { $0 >= 0.68 }.count) / Double(similarities.count)
            let meanGain = gainDifferences.reduce(0, +) / Double(gainDifferences.count)
            let gainDeviation = sqrt(gainDifferences.reduce(0) {
                let difference = $1 - meanGain
                return $0 + difference * difference
            } / Double(gainDifferences.count))
            let candidate = Candidate(
                lagSteps: lagSteps,
                similarity: similarity,
                goodFraction: goodFraction,
                coverage: coverage,
                gainDeviation: gainDeviation,
                referenceGain: exp(meanGain)
            )
            if best == nil || candidate.quality > best!.quality {
                best = candidate
            }
        }

        guard let best else {
            let endTick = startTick + Int64(converted.count)
            return heldEchoMatch(at: endTick, rawRMS: rawRMS, score: 0) ?? WandaEchoMatch(
                score: 0, delay: 0, isEcho: false,
                hasUserAudio: independentAudioWithoutCandidate(at: endTick, rawRMS: rawRMS)
            )
        }

        let spectralDelay = Double(best.lagSteps) * Double(Self.frameHop) / Double(Self.processingSampleRate)
        var delay = spectralDelay
        var waveformCorrelation = 0.0
        var residualRatio = 0.0
        var residualRMS = 0.0
        // Waveform matching is both a fine delay search and an explained-residual
        // check. It is unnecessary for clearly unrelated spectral sequences.
        if best.similarity >= 0.55 {
            let waveform = bestWaveformMatch(around: spectralDelay)
            waveformCorrelation = waveform.correlation
            residualRatio = waveform.residualRatio
            residualRMS = waveform.residualRMS
            if waveform.correlation >= 0.42 {
                delay = waveform.delay
            }
        }

        let sustained = best.goodFraction >= 0.65 && best.coverage >= 0.6
        let meanGain = best.referenceGain
        // A substantially louder independent speaker changes both the spectral sequence and the playback-to-mic gain.
        // Do not suppress that mixture merely because the quieter reference is still visible in it.
        let echoDominatesEnergy = meanGain <= 1.8
        let explainedByWaveform = best.similarity >= 0.70 && waveformCorrelation >= 0.42 && echoDominatesEnergy
        // A moderate room/codec filter can weaken sample-phase correlation while preserving log-band shapes. Keep a
        // small amount of waveform evidence, but do not demand near-studio phase coherence from a real room.
        let explainedBySpectrum = best.similarity >= 0.84 &&
            best.goodFraction >= 0.75 && best.gainDeviation <= 0.8 && waveformCorrelation >= 0.12 && echoDominatesEnergy
        let hasEchoEvidence = sustained && (explainedByWaveform || explainedBySpectrum)

        // Periodic speech can correlate strongly for one analysis window by chance. Require the same physical delay
        // on three viable observations within 750 ms, but do not let a brief quiet/reverberant packet between those
        // observations erase an otherwise consistent acoustic match. Independent audio below still releases at once.
        let candidateTick = startTick + Int64(converted.count)
        if hasEchoEvidence {
            let isStable = stableCandidateCount > 0 && abs(delay - previousCandidateDelay) <= 0.035 &&
                candidateTick - previousCandidateTick <= Int64(Self.processingSampleRate * 3 / 4)
            stableCandidateCount = isStable ? stableCandidateCount + 1 : 1
            previousCandidateDelay = delay
            previousCandidateTick = candidateTick
        } else if candidateTick - previousCandidateTick > Int64(Self.processingSampleRate * 3 / 4) {
            stableCandidateCount = 0
        }
        // Independent evidence must persist for four observations. A single quiet phoneme, gain spike or room/codec
        // tail is not a new user; real barge-in still releases the hold in roughly 80–100 ms.
        // Residual energy after subtracting the aligned reference detects a normal-volume user over an established
        // echo. Absolute mic/playback gain is not a valid barge-in test: the user need not be louder than the speakers.
        let residualIndependent = residualRatio >= 0.78 && residualRMS >= 0.008 &&
            waveformCorrelation < 0.35 && best.similarity < 0.88
        let spectrallyIndependent = best.similarity < 0.48 && rawRMS >= 0.002
        if residualIndependent || spectrallyIndependent {
            independentCandidateCount = candidateTick - previousIndependentTick <= Int64(Self.processingSampleRate / 4)
                ? independentCandidateCount + 1 : 1
            previousIndependentTick = candidateTick
        } else {
            independentCandidateCount = 0
        }
        let independentAudio = independentUtterance || independentCandidateCount >= 4
        if independentCandidateCount >= 4 { independentUtterance = true }
        let confirmedEcho = hasEchoEvidence && stableCandidateCount >= 3 && !independentAudio
        let renewsEstablishedEcho = hasEchoEvidence && echoHoldUntilTick > 0 && !independentAudio &&
            candidateTick - echoHoldUntilTick <= Int64(Self.processingSampleRate / 2) &&
            abs(delay - confirmedDelay) <= 0.08
        if confirmedEcho || renewsEstablishedEcho {
            // Cover both room reverberation and the ASR checkpoint tail. Once established, nearby matches at the same
            // physical delay renew the hold; they need not repeatedly win a fresh three-frame confirmation contest.
            echoHoldUntilTick = candidateTick + Int64(Self.processingSampleRate * 3 / 2)
            if confirmedEcho { confirmedDelay = delay }
        } else if independentAudio {
            echoHoldUntilTick = 0
            stableCandidateCount = 0
        }
        let heldEcho = candidateTick <= echoHoldUntilTick && !independentAudio && best.coverage >= 0.35
        let isEcho = confirmedEcho || heldEcho
        if heldEcho { delay = confirmedDelay }
        let score = min(1, max(0, best.similarity * best.coverage))

        return WandaEchoMatch(
            score: score,
            delay: delay,
            isEcho: isEcho,
            // During and after a confirmed acoustic/ASR tail, only sustained independent evidence flips the utterance
            // to user. Ambient non-silent noise must not manufacture a request after playback ends.
            hasUserAudio: !isEcho && rawRMS >= Self.minimumFrameRMS &&
                (independentAudio || echoHoldUntilTick == 0),
            waveformCorrelation: waveformCorrelation,
            spectralSimilarity: best.similarity,
            gainDeviation: best.gainDeviation,
            referenceGain: best.referenceGain,
            candidateEcho: hasEchoEvidence,
            stableObservations: stableCandidateCount,
            residualRatio: residualRatio,
            residualRMS: residualRMS
        )
    }

    private mutating func independentAudioWithoutCandidate(at tick: Int64, rawRMS: Double) -> Bool {
        guard rawRMS >= Self.minimumFrameRMS else {
            independentCandidateCount = 0
            return false
        }
        if independentUtterance { echoHoldUntilTick = 0; return true }
        // Before any echo exists there is nothing to release: preserve ordinary listening behavior.
        guard echoHoldUntilTick != 0 else { return true }
        guard rawRMS >= 0.002 else {
            independentCandidateCount = 0
            return false
        }
        independentCandidateCount = tick - previousIndependentTick <= Int64(Self.processingSampleRate / 4)
            ? independentCandidateCount + 1 : 1
        previousIndependentTick = tick
        guard independentCandidateCount >= 6 else { return false }
        independentUtterance = true
        echoHoldUntilTick = 0
        stableCandidateCount = 0
        return true
    }

    private func heldEchoMatch(at tick: Int64, rawRMS: Double, score: Double) -> WandaEchoMatch? {
        // Early exits have no spectral candidate to prove independent speech. Only low-energy/short ambiguous frames
        // inherit a confirmed hold; a strong new sound fails open until the full matcher can evaluate it.
        guard tick <= echoHoldUntilTick, rawRMS < 0.002 else { return nil }
        return WandaEchoMatch(score: score, delay: confirmedDelay, isEcho: true, hasUserAudio: false,
                              stableObservations: stableCandidateCount)
    }

    // MARK: - Reference and microphone timelines

    private static func tick(for time: TimeInterval) -> Int64? {
        guard time.isFinite else { return nil }
        let value = time * Double(processingSampleRate)
        guard value.isFinite, value >= Double(Int64.min), value <= Double(Int64.max) else { return nil }
        return Int64(value.rounded())
    }

    private mutating func overwriteReferences(startingAt tick: Int64) {
        var retained: [ReferenceClip] = []
        retained.reserveCapacity(references.count)
        for var clip in references {
            if clip.endTick <= tick {
                retained.append(clip)
            } else if clip.startTick < tick {
                let count = Int(tick - clip.startTick)
                clip.samples = Array(clip.samples.prefix(count))
                clip.frames.removeAll { $0.startTick + Int64(Self.frameSize) > tick }
                if !clip.samples.isEmpty {
                    retained.append(clip)
                }
            }
        }
        references = retained
    }

    private func appendNewFrames(to clip: inout ReferenceClip) {
        var frameIndex = clip.frames.count
        while frameIndex * Self.frameHop + Self.frameSize <= clip.samples.count {
            let offset = frameIndex * Self.frameHop
            let frame = Self.makeFrame(
                Array(clip.samples[offset..<(offset + Self.frameSize)]),
                startTick: clip.startTick + Int64(offset)
            )
            clip.frames.append(frame)
            frameIndex += 1
        }
    }

    private mutating func trimReferences(cutoff: Int64) {
        while let first = references.first, first.endTick <= cutoff {
            references.removeFirst()
        }
        guard var first = references.first, first.startTick < cutoff else { return }

        // Trim whole hops so existing frame timestamps and indices remain valid.
        let needed = cutoff - first.startTick
        let hop = Int64(Self.frameHop)
        let dropped = ((needed + hop - 1) / hop) * hop
        guard dropped < Int64(first.samples.count) else {
            references.removeFirst()
            return
        }
        let sampleCount = Int(dropped)
        first.samples.removeFirst(sampleCount)
        first.frames.removeFirst(min(first.frames.count, sampleCount / Self.frameHop))
        first.startTick += dropped
        references[0] = first
    }

    private mutating func resetMicrophoneTimeline() {
        microphoneSamples.removeAll(keepingCapacity: false)
        microphoneFrames.removeAll(keepingCapacity: false)
        microphoneStartTick = 0
        nextMicrophoneFrameTick = 0
        hasMicrophoneTimeline = false
        previousCandidateDelay = 0
        previousCandidateTick = 0
        stableCandidateCount = 0
    }

    private mutating func ingestMicrophone(_ samples: [Float], startTick proposedStart: Int64) {
        var startTick = proposedStart
        var newSamples = samples[...]
        if hasMicrophoneTimeline {
            let expected = microphoneStartTick + Int64(microphoneSamples.count)
            if abs(startTick - expected) <= 2 {
                startTick = expected
            }
            if startTick >= microphoneStartTick, startTick < expected {
                let overlap = Int(expected - startTick)
                if overlap >= newSamples.count { return }
                newSamples = newSamples.dropFirst(overlap)
                startTick = expected
            }
            if startTick != expected {
                resetMicrophoneTimeline()
            }
        }

        if !hasMicrophoneTimeline {
            hasMicrophoneTimeline = true
            microphoneStartTick = startTick
            nextMicrophoneFrameTick = startTick
        }
        microphoneSamples.append(contentsOf: newSamples)

        let endTick = microphoneStartTick + Int64(microphoneSamples.count)
        while nextMicrophoneFrameTick + Int64(Self.frameSize) <= endTick {
            let offset = Int(nextMicrophoneFrameTick - microphoneStartTick)
            let frame = Self.makeFrame(
                Array(microphoneSamples[offset..<(offset + Self.frameSize)]),
                startTick: nextMicrophoneFrameTick
            )
            microphoneFrames.append(frame)
            nextMicrophoneFrameTick += Int64(Self.frameHop)
        }
        if microphoneFrames.count > 12 {
            microphoneFrames.removeFirst(microphoneFrames.count - 12)
        }
        if microphoneSamples.count > Self.maximumMicrophoneSamples {
            let dropped = microphoneSamples.count - Self.maximumMicrophoneSamples
            microphoneSamples.removeFirst(dropped)
            microphoneStartTick += Int64(dropped)
        }
    }

    private func referenceFrame(at tick: Int64) -> SpectralFrame? {
        guard !references.isEmpty else { return nil }
        var low = 0
        var high = references.count
        while low < high {
            let middle = low + (high - low) / 2
            if references[middle].startTick <= tick {
                low = middle + 1
            } else {
                high = middle
            }
        }

        var best: SpectralFrame?
        var bestDistance = Int64.max
        for index in [low - 1, low] where references.indices.contains(index) {
            let clip = references[index]
            guard !clip.frames.isEmpty else { continue }
            let relative = Double(tick - clip.startTick)
            let frameIndex = Int((relative / Double(Self.frameHop)).rounded())
            guard clip.frames.indices.contains(frameIndex) else { continue }
            let frame = clip.frames[frameIndex]
            let distance = abs(frame.startTick - tick)
            if distance <= Int64(Self.frameHop / 2 + 2), distance < bestDistance {
                best = frame
                bestDistance = distance
            }
        }
        return best
    }

    private func referenceSample(at tick: Int64) -> Float? {
        guard !references.isEmpty else { return nil }
        var low = 0
        var high = references.count
        while low < high {
            let middle = low + (high - low) / 2
            if references[middle].startTick <= tick {
                low = middle + 1
            } else {
                high = middle
            }
        }
        let index = low - 1
        guard references.indices.contains(index) else { return nil }
        let clip = references[index]
        let sampleIndex = tick - clip.startTick
        guard sampleIndex >= 0, sampleIndex < Int64(clip.samples.count) else { return nil }
        return clip.samples[Int(sampleIndex)]
    }

    // MARK: - Matching primitives

    private func bestWaveformMatch(around delay: TimeInterval) -> (correlation: Double, delay: TimeInterval,
                                                                   residualRatio: Double, residualRMS: Double) {
        guard microphoneSamples.count >= Self.frameSize * 2 else { return (0, delay, 0, 0) }
        let centerTick = Int64((delay * Double(Self.processingSampleRate)).rounded())
        let maximumTick = Int64(Self.maximumDelaySteps * Self.frameHop)
        let coarseRadius = 12 * Self.processingSampleRate / 1_000 // 12 ms
        var bestCorrelation = 0.0
        var bestTick = centerTick

        // Four-sample (0.25 ms) coarse steps followed by sample-accurate refinement.
        for offset in stride(from: -coarseRadius, through: coarseRadius, by: 4) {
            let candidate = min(maximumTick, max(-maximumTick, centerTick + Int64(offset)))
            let correlation = waveformCorrelation(delayTicks: candidate)
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestTick = candidate
            }
        }
        let refinementCenter = bestTick
        for offset in -4...4 {
            let candidate = min(maximumTick, max(-maximumTick, refinementCenter + Int64(offset)))
            let correlation = waveformCorrelation(delayTicks: candidate)
            if correlation > bestCorrelation {
                bestCorrelation = correlation
                bestTick = candidate
            }
        }
        let residual = waveformResidual(delayTicks: bestTick)
        return (bestCorrelation, Double(bestTick) / Double(Self.processingSampleRate),
                residual.ratio, residual.rms)
    }

    /// Least-squares residual after removing a short acoustic echo-path estimate. Several delayed copies of the exact
    /// playback model direct sound and early room reflections; an independent speaker remains in the residual instead
    /// of being rejected merely for not being louder than the speakers.
    private func waveformResidual(delayTicks: Int64) -> (ratio: Double, rms: Double) {
        let count = min(3_200, microphoneSamples.count)
        let microphoneStart = microphoneSamples.count - count
        let tapOffsets: [Int64] = [0, 16, 32, 64, 128, 256, 512, 1024] // 0, 1, 2, 4, 8, 16, 32, 64 ms
        var microphone: [Double] = []
        var taps = tapOffsets.map { _ in [Double]() }
        microphone.reserveCapacity(count)
        for tap in taps.indices { taps[tap].reserveCapacity(count) }

        for index in microphoneStart..<microphoneSamples.count {
            let tick = microphoneStartTick + Int64(index)
            let sample = Double(microphoneSamples[index])
            guard sample.isFinite else { continue }
            var values: [Double] = []
            values.reserveCapacity(tapOffsets.count)
            for tap in tapOffsets {
                guard let reference = referenceSample(at: tick - delayTicks - tap), reference.isFinite else { break }
                values.append(Double(reference))
            }
            guard values.count == tapOffsets.count else { continue }
            microphone.append(sample)
            for tap in taps.indices { taps[tap].append(values[tap]) }
        }
        guard microphone.count >= count * 3 / 4, microphone.count >= Self.frameSize else { return (0, 0) }
        let valid = microphone.count

        func centered(_ values: [Double]) -> [Double] {
            let mean = values.reduce(0, +) / Double(values.count)
            return values.map { $0 - mean }
        }
        microphone = centered(microphone)
        for tap in taps.indices { taps[tap] = centered(taps[tap]) }
        let referenceEnergy = taps[0].reduce(0) { $0 + $1 * $1 }
        let microphoneEnergy = microphone.reduce(0) { $0 + $1 * $1 }
        guard referenceEnergy > 1e-12, microphoneEnergy > 1e-12 else { return (0, 0) }

        var matrix = Array(repeating: Array(repeating: 0.0, count: tapOffsets.count), count: tapOffsets.count)
        var right = Array(repeating: 0.0, count: tapOffsets.count)
        for row in taps.indices {
            for column in taps.indices {
                matrix[row][column] = zip(taps[row], taps[column]).reduce(0) { $0 + $1.0 * $1.1 }
            }
            right[row] = zip(taps[row], microphone).reduce(0) { $0 + $1.0 * $1.1 }
        }
        let regularization = referenceEnergy / Double(valid) * 0.0001
        for index in matrix.indices { matrix[index][index] += regularization }

        // Gaussian elimination with partial pivoting. The system is only 8x8, so this remains a bounded real-time cost.
        for pivot in matrix.indices {
            var largest = pivot
            for row in (pivot + 1)..<matrix.count where abs(matrix[row][pivot]) > abs(matrix[largest][pivot]) {
                largest = row
            }
            if largest != pivot {
                matrix.swapAt(largest, pivot)
                right.swapAt(largest, pivot)
            }
            let divisor = matrix[pivot][pivot]
            guard abs(divisor) > 1e-12 else { return (0, 0) }
            for row in matrix.indices where row != pivot {
                let factor = matrix[row][pivot] / divisor
                for column in pivot..<matrix.count { matrix[row][column] -= factor * matrix[pivot][column] }
                right[row] -= factor * right[pivot]
            }
        }
        var weights = Array(repeating: 0.0, count: tapOffsets.count)
        for index in weights.indices { weights[index] = right[index] / matrix[index][index] }

        var residualEnergy = 0.0
        for index in microphone.indices {
            var estimate = 0.0
            for tap in taps.indices { estimate += weights[tap] * taps[tap][index] }
            let residual = microphone[index] - estimate
            residualEnergy += residual * residual
        }
        let residualRMS = sqrt(max(0, residualEnergy) / Double(valid))
        let referenceRMS = sqrt(referenceEnergy / Double(valid))
        return (residualRMS / max(referenceRMS, 1e-9), residualRMS)
    }

    private func waveformCorrelation(delayTicks: Int64) -> Double {
        let count = min(3_200, microphoneSamples.count) // Up to 200 ms.
        let microphoneStart = microphoneSamples.count - count
        var sumMic = 0.0
        var sumReference = 0.0
        var sumMicSquared = 0.0
        var sumReferenceSquared = 0.0
        var sumProduct = 0.0
        var valid = 0

        for index in microphoneStart..<microphoneSamples.count {
            let tick = microphoneStartTick + Int64(index)
            guard let referenceValue = referenceSample(at: tick - delayTicks) else { continue }
            let microphone = Double(microphoneSamples[index])
            guard microphone.isFinite, referenceValue.isFinite else { continue }
            let reference = Double(referenceValue)
            sumMic += microphone
            sumReference += reference
            sumMicSquared += microphone * microphone
            sumReferenceSquared += reference * reference
            sumProduct += microphone * reference
            valid += 1
        }
        guard valid >= count * 3 / 4, valid >= Self.frameSize else { return 0 }

        // One-pass covariance avoids allocating a temporary sample-pair array in
        // every candidate search. The windows are small enough for Double sums.
        let inverseCount = 1.0 / Double(valid)
        let cross = sumProduct - sumMic * sumReference * inverseCount
        let microphoneEnergy = sumMicSquared - sumMic * sumMic * inverseCount
        let referenceEnergy = sumReferenceSquared - sumReference * sumReference * inverseCount
        guard microphoneEnergy > 1e-12, referenceEnergy > 1e-12 else { return 0 }
        return min(1, max(0, abs(cross) / sqrt(microphoneEnergy * referenceEnergy)))
    }

    private static func spectralSimilarity(_ lhs: SpectralFrame, _ rhs: SpectralFrame) -> Double {
        guard lhs.spectrum.count == rhs.spectrum.count, !lhs.spectrum.isEmpty else { return 0 }
        let dot = zip(lhs.spectrum, rhs.spectrum).reduce(0) { $0 + $1.0 * $1.1 }
        return min(1, max(0, dot))
    }

    // MARK: - Deterministic audio primitives

    private static let lowestBin = 2
    private static let highestBin = 160
    private static let bandEdges = [2, 3, 4, 5, 6, 8, 11, 14, 18, 24, 32, 42, 55, 72, 95, 125, 161]

    private static let analysisCosines: [Double] = {
        (lowestBin...highestBin).flatMap { bin in
            (0..<frameSize).map { index in
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(frameSize - 1))
                return window * cos(2 * Double.pi * Double(bin * index) / Double(frameSize))
            }
        }
    }()

    private static let analysisSines: [Double] = {
        (lowestBin...highestBin).flatMap { bin in
            (0..<frameSize).map { index in
                let window = 0.5 - 0.5 * cos(2 * Double.pi * Double(index) / Double(frameSize - 1))
                return window * sin(2 * Double.pi * Double(bin * index) / Double(frameSize))
            }
        }
    }()

    private static func makeFrame(_ samples: [Float], startTick: Int64) -> SpectralFrame {
        precondition(samples.count == frameSize)
        let energy = rms(samples)
        guard energy >= 1e-10 else {
            return SpectralFrame(startTick: startTick, rms: 0, spectrum: Array(repeating: 0, count: bandEdges.count - 1))
        }

        var powers = Array(repeating: 0.0, count: bandEdges.count - 1)
        for bin in lowestBin...highestBin {
            let tableOffset = (bin - lowestBin) * frameSize
            var real = 0.0
            var imaginary = 0.0
            for index in 0..<frameSize {
                let sample = Double(samples[index].isFinite ? samples[index] : 0)
                real += sample * analysisCosines[tableOffset + index]
                imaginary -= sample * analysisSines[tableOffset + index]
            }
            let power = real * real + imaginary * imaginary
            var band = 0
            for edgeIndex in 0..<(bandEdges.count - 1) where bin >= bandEdges[edgeIndex] && bin < bandEdges[edgeIndex + 1] {
                band = edgeIndex
                break
            }
            powers[band] += power
        }
        let total = powers.reduce(0, +)
        guard total > 1e-20 else {
            return SpectralFrame(startTick: startTick, rms: energy, spectrum: Array(repeating: 0, count: powers.count))
        }
        var spectrum = powers.map { log($0 / total + 1e-6) }
        let mean = spectrum.reduce(0, +) / Double(spectrum.count)
        spectrum = spectrum.map { $0 - mean }
        let norm = sqrt(spectrum.reduce(0) { $0 + $1 * $1 })
        if norm > 1e-12 {
            spectrum = spectrum.map { $0 / norm }
        }
        return SpectralFrame(startTick: startTick, rms: energy, spectrum: spectrum)
    }

    private static func rms(_ samples: [Float]) -> Double {
        guard !samples.isEmpty else { return 0 }
        let energy = samples.reduce(0.0) { partial, sample in
            let value = sample.isFinite ? Double(sample) : 0
            return partial + value * value
        }
        return sqrt(energy / Double(samples.count))
    }

    private static func resample(_ samples: [Float], sampleRate: Int) -> [Float]? {
        guard !samples.isEmpty, sampleRate > 0 else { return nil }
        if sampleRate == processingSampleRate {
            return samples.map { $0.isFinite ? $0 : 0 }
        }
        let outputDouble = (Double(samples.count) * Double(processingSampleRate) / Double(sampleRate)).rounded()
        guard outputDouble.isFinite, outputDouble >= 1, outputDouble <= Double(Int.max) else { return nil }
        let outputCount = Int(outputDouble)
        var output: [Float] = []
        output.reserveCapacity(outputCount)
        let ratio = Double(sampleRate) / Double(processingSampleRate)
        for index in 0..<outputCount {
            let position = Double(index) * ratio
            let lower = min(samples.count - 1, Int(position))
            let upper = min(samples.count - 1, lower + 1)
            let fraction = position - Double(lower)
            let first = Double(samples[lower].isFinite ? samples[lower] : 0)
            let second = Double(samples[upper].isFinite ? samples[upper] : 0)
            output.append(Float(first + (second - first) * fraction))
        }
        return output
    }

    // MARK: - RIFF/WAVE

    /// Decodes little-endian RIFF PCM16 or IEEE float32 WAV data and downmixes
    /// multiple channels by averaging. The original sample rate is returned.
    public static func samples(fromWAV data: Data) -> (samples: [Float], sampleRate: Int)? {
        let bytes = [UInt8](data)
        guard bytes.count >= 12,
              string(bytes, 0, 4) == "RIFF",
              string(bytes, 8, 4) == "WAVE" else { return nil }
        let riffEnd = 8 + Int(uint32(bytes, 4))
        guard riffEnd >= 12, riffEnd <= bytes.count else { return nil }

        var format: (kind: Int, channels: Int, sampleRate: Int, blockAlign: Int, bits: Int)?
        var audioData: (offset: Int, count: Int)?
        var offset = 12
        while offset + 8 <= riffEnd {
            let identifier = string(bytes, offset, 4)
            let count = Int(uint32(bytes, offset + 4))
            let payload = offset + 8
            let paddedCount = count + (count & 1)
            guard count >= 0, paddedCount >= 0, paddedCount <= riffEnd - payload else { return nil }

            if identifier == "fmt " {
                guard count >= 16 else { return nil }
                let kind = Int(uint16(bytes, payload))
                let channels = Int(uint16(bytes, payload + 2))
                let sampleRate = Int(uint32(bytes, payload + 4))
                let blockAlign = Int(uint16(bytes, payload + 12))
                let bits = Int(uint16(bytes, payload + 14))
                format = (kind, channels, sampleRate, blockAlign, bits)
            } else if identifier == "data", audioData == nil {
                audioData = (payload, count)
            }
            offset = payload + paddedCount
        }

        guard let format, let audioData,
              (format.kind == 1 || format.kind == 3),
              format.channels > 0, format.channels <= 64,
              format.sampleRate > 0,
              (format.kind == 1 && format.bits == 16) || (format.kind == 3 && format.bits == 32) else { return nil }
        let bytesPerSample = format.bits / 8
        guard format.blockAlign == format.channels * bytesPerSample,
              audioData.count % format.blockAlign == 0 else { return nil }
        let frameCount = audioData.count / format.blockAlign
        var result: [Float] = []
        result.reserveCapacity(frameCount)

        for frame in 0..<frameCount {
            var mixed = 0.0
            for channel in 0..<format.channels {
                let position = audioData.offset + frame * format.blockAlign + channel * bytesPerSample
                if format.kind == 1 {
                    let unsigned = Int(uint16(bytes, position))
                    let signed = unsigned >= 32_768 ? unsigned - 65_536 : unsigned
                    mixed += Double(signed) / 32_768
                } else {
                    mixed += Double(Float(bitPattern: uint32(bytes, position)))
                }
            }
            result.append(Float(mixed / Double(format.channels)))
        }
        return (result, format.sampleRate)
    }

    private static func string(_ bytes: [UInt8], _ offset: Int, _ count: Int) -> String {
        String(decoding: bytes[offset..<(offset + count)], as: UTF8.self)
    }

    private static func uint16(_ bytes: [UInt8], _ offset: Int) -> UInt16 {
        UInt16(bytes[offset]) | UInt16(bytes[offset + 1]) << 8
    }

    private static func uint32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        UInt32(bytes[offset]) |
            UInt32(bytes[offset + 1]) << 8 |
            UInt32(bytes[offset + 2]) << 16 |
            UInt32(bytes[offset + 3]) << 24
    }
}
