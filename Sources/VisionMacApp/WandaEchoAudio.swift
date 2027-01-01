import Foundation
import QuartzCore
import VisionHarnessCore

/// The microphone decision for the current utterance. This is deliberately separate from recognized text: tinyASR
/// callbacks arrive after the audio that produced them, and playback may already have moved on or stopped.
enum WandaAudioSpeechDecision: Equatable, Sendable {
    case unknown
    case echo
    case user

    func incorporating(_ match: WandaEchoMatch) -> Self {
        // A previous ambiguous/noisy packet must not veto a later confirmed echo for the whole utterance. Conversely,
        // the first independent packet after an echo immediately restores barge-in.
        if match.isEcho { return .echo }
        if match.hasUserAudio { return .user }
        return self
    }
}

struct WandaEchoFilteredAudio: Sendable {
    let audio: Data
    let match: WandaEchoMatch
}

/// Shares the exact local-playback signal with the microphone's serial ASR queue. Reference decoding and feature
/// extraction happen off the main actor; matching happens off the real-time tap. No audio or transcript is logged.
final class WandaEchoAudio: @unchecked Sendable {
    static let shared = WandaEchoAudio()

    private let lock = NSLock()
    private let referenceQueue = DispatchQueue(label: "vision.wanda.echo-reference", qos: .userInitiated)
    private var matcher = WandaEchoMatcher()
    private var playbackSequence: UInt64 = 0
    private var lastMatch = WandaEchoMatch.noEvidence
    private var lastMatchAt = TimeInterval.nan
    private var speechDecision: WandaAudioSpeechDecision = .unknown
    private var utteranceHadUserAudio = false
    private var checkpointDecisions: [Int: WandaAudioSpeechDecision] = [:]

    /// Register only after AVAudioPlayer has actually started. `startedAt` and microphone timestamps share
    /// CACurrentMediaTime's monotonic clock. A newer player or Stop invalidates a decode that is still queued.
    func registerPlayback(wav: Data, startedAt: TimeInterval) {
        let sequence = lock.withLock { () -> UInt64 in
            playbackSequence &+= 1
            return playbackSequence
        }
        referenceQueue.async { [weak self] in
            guard let self, let decoded = WandaEchoMatcher.samples(fromWAV: wav) else { return }
            // A reply can be much longer than the matcher's 16-second acoustic history. Arm eight-second slices just
            // before they play instead of dropping the beginning of a long WAV or retaining an unbounded future clip.
            let sliceFrames = decoded.sampleRate * 8
            for offset in stride(from: 0, to: decoded.samples.count, by: sliceFrames) {
                let end = min(offset + sliceFrames, decoded.samples.count)
                let samples = Array(decoded.samples[offset..<end])
                let sliceStartedAt = startedAt + Double(offset) / Double(decoded.sampleRate)
                let lead = max(0, Double(offset) / Double(decoded.sampleRate) - 1)
                self.referenceQueue.asyncAfter(deadline: .now() + lead) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock {
                        guard self.playbackSequence == sequence else { return }
                        self.matcher.addReference(samples: samples, sampleRate: decoded.sampleRate,
                                                  startedAt: sliceStartedAt)
                        self.lastMatch = .noEvidence
                        self.lastMatchAt = .nan
                    }
                }
            }
        }
    }

    /// Stop invalidates pending registration but retains already-played samples for the short acoustic/ASR tail.
    /// Their own timestamps make them ineligible once the speaker output and timing tolerance have passed.
    func finishPlayback() {
        lock.withLock { playbackSequence &+= 1 }
    }

    /// Filter on the serial local-audio queue. Echo-only frames become an equal number of zero samples so tinyASR's
    /// timeline is never compressed. Mixed/unmatched/unknown frames pass through unchanged for real barge-in.
    func filterMicrophone(_ pcmFloat32: Data, at firstSampleAt: TimeInterval) -> WandaEchoFilteredAudio {
        let count = pcmFloat32.count / MemoryLayout<Float>.size
        guard count > 0, pcmFloat32.count % MemoryLayout<Float>.size == 0 else {
            return WandaEchoFilteredAudio(audio: pcmFloat32, match: .noEvidence)
        }
        let samples: [Float] = pcmFloat32.withUnsafeBytes { bytes in
            (0..<count).map { index in
                let bits = bytes.loadUnaligned(fromByteOffset: index * 4, as: UInt32.self)
                return Float(bitPattern: UInt32(littleEndian: bits))
            }
        }
        let match = lock.withLock { () -> WandaEchoMatch in
            let result = matcher.match(microphone: samples, sampleRate: WandaEchoMatcher.processingSampleRate,
                                       at: firstSampleAt)
            lastMatch = result
            lastMatchAt = CACurrentMediaTime()
            speechDecision = speechDecision.incorporating(result)
            if speechDecision == .user { utteranceHadUserAudio = true }
            return result
        }
        return WandaEchoFilteredAudio(audio: match.isEcho ? Data(repeating: 0, count: pcmFloat32.count) : pcmFloat32,
                                      match: match)
    }

    /// Updated under the same lock as the PCM match, before tinyASR receives those samples. A checkpoint therefore
    /// cannot observe the main actor's older decision merely because its callback was scheduled first.
    var currentSpeechDecision: WandaAudioSpeechDecision {
        lock.withLock { speechDecision }
    }

    /// Sticky user evidence is consulted when arming a checkpoint too, not only after it has been captured. Otherwise
    /// a reconfirmed echo tail could prevent a genuine user's release-to-talk/automatic checkpoint from ever existing.
    var hasUserEvidenceForCheckpoint: Bool {
        lock.withLock { utteranceHadUserAudio }
    }

    /// Called on the serial audio queue immediately before `LocalASRClient.checkpoint()`. User evidence is sticky for
    /// this utterance: later playback cannot turn a genuine user checkpoint into echo after it has been queued.
    func captureCheckpointDecision(for serial: Int) {
        lock.withLock {
            checkpointDecisions[serial] = utteranceHadUserAudio ? .user : speechDecision
        }
    }

    func consumeCheckpointDecision(for serial: Int) -> WandaAudioSpeechDecision? {
        lock.withLock { checkpointDecisions.removeValue(forKey: serial) }
    }

    func resetSpeechDecision() {
        lock.withLock {
            speechDecision = .unknown
            utteranceHadUserAudio = false
            checkpointDecisions.removeAll()
        }
    }

    /// The most recent audio decision is only a short-lived supplement to the utterance latch in DictationController.
    /// It must not outlive the acoustic tail and accidentally veto a later user request.
    var recentMatch: WandaEchoMatch {
        lock.withLock {
            guard lastMatchAt.isFinite, CACurrentMediaTime() - lastMatchAt <= 0.75 else { return .noEvidence }
            return lastMatch
        }
    }

    /// A new microphone engine gets a new clock/timeline. Playback which starts afterwards registers a new reference.
    func reset() {
        lock.withLock {
            playbackSequence &+= 1
            matcher.clear()
            lastMatch = .noEvidence
            lastMatchAt = .nan
            speechDecision = .unknown
            utteranceHadUserAudio = false
            checkpointDecisions.removeAll()
        }
    }
}
