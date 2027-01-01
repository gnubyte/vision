import Foundation

/// Text rules for a continuous voice conversation. These deliberately do not depend on audio frameworks, so barge-in
/// and echo behavior can be tested without a microphone.
public enum WandaConversation {
    public enum Utterance: Equatable, Sendable {
        case ignore
        case stop
        case submit(String)
    }

    /// Strip an optional wake phrase and recognize the local controls that must work even while a model is busy.
    public static func utterance(_ raw: String, spoken: String? = nil) -> Utterance {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isEcho(text, spoken: spoken) else { return .ignore }
        let lower = normalized(text)
        if ["stop", "stop wanda", "wanda stop", "hey wanda stop", "pause", "pause wanda", "wanda pause",
            "cancel", "cancel wanda", "wanda cancel", "wait", "wait wanda", "wanda wait"].contains(lower) {
            return .stop
        }
        for prefix in ["hey wanda", "okay wanda", "ok wanda", "wanda"] {
            guard lower == prefix || lower.hasPrefix(prefix + " ") else { continue }
            text = String(text.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasPrefix(",") || text.hasPrefix(":") { text = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines) }
            break
        }
        return text.isEmpty ? .ignore : .submit(text)
    }

    /// A new non-echo partial freezes computer work immediately; the final utterance is submitted after the pause.
    /// Requiring two words (apart from an explicit stop) avoids cancelling a click on a single uncertain ASR token.
    public static func shouldInterrupt(partial: String, spoken: String?, busy: Bool) -> Bool {
        guard busy, !isEcho(partial, spoken: spoken) else { return false }
        if case .stop = utterance(partial) { return true }
        return words(partial).count >= 2
    }

    /// Acoustic echo cancellation is the first line of defense. This textual check is the second: short fragments of
    /// the answer currently playing must not become new user requests when microphone/headset routing is imperfect.
    public static func isEcho(_ raw: String, spoken: String?) -> Bool {
        let heard = normalized(raw)
        guard heard.count > 1, let spoken else { return false }
        let output = normalized(spoken)
        guard !output.isEmpty else { return false }
        if output.contains(heard) { return true }
        let incoming = words(heard)
        guard !incoming.isEmpty else { return true }
        // Compare against a bounded recent-output window. A long answer should not make every common future sentence
        // look like an echo merely because its words occurred somewhere much earlier.
        let recent = words(output).suffix(48)
        let overlap = incoming.filter { recent.contains($0) }.count
        if incoming.count >= 2 && Double(overlap) / Double(incoming.count) >= 0.86 { return true }
        // Acoustic playback often produces a one-letter misrecognition ("TTX" for "TTS"). Match an ordered, bounded
        // window with at most one small token error instead of letting that exact self-fragment become a request.
        return fuzzyWindowMatch(incoming, in: Array(recent))
    }

    private static func fuzzyWindowMatch(_ incoming: [String], in output: [String]) -> Bool {
        guard incoming.count >= 2, incoming.count <= 8, output.count >= incoming.count else { return false }
        let allowedEdits = incoming.count <= 4 ? 1 : 2
        for start in 0...(output.count - incoming.count) {
            var edits = 0
            for (index, heard) in incoming.enumerated() {
                let expected = output[start + index]
                if heard == expected { continue }
                guard heard.count >= 3, expected.count >= 3 else { edits = allowedEdits + 1; break }
                let distance = editDistance(heard, expected)
                let tokenLimit = max(heard.count, expected.count) >= 6 ? 2 : 1
                if distance > tokenLimit { edits = allowedEdits + 1; break }
                edits += distance
                if edits > allowedEdits { break }
            }
            if edits <= allowedEdits { return true }
        }
        return false
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let left = Array(a), right = Array(b)
        var previous = Array(0...right.count)
        for (i, x) in left.enumerated() {
            var current = [i + 1] + Array(repeating: 0, count: right.count)
            for (j, y) in right.enumerated() {
                current[j + 1] = min(min(previous[j + 1] + 1, current[j] + 1), previous[j] + (x == y ? 0 : 1))
            }
            previous = current
        }
        return previous[right.count]
    }

    /// Keep the just-finished reply available through the pending-ASR-checkpoint window. Otherwise the final echoed
    /// clause can arrive after playback clears its text and be mistaken for a new user request.
    public static func echoReference(current: String?, recent: String?, endedAt: Date?, now: Date = .now,
                                     maximumAge: TimeInterval = 12) -> String? {
        if let current, !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return current }
        guard let recent, let endedAt, now.timeIntervalSince(endedAt) >= 0,
              now.timeIntervalSince(endedAt) <= maximumAge else { return nil }
        return recent
    }

    // A neural end-of-turn prediction can fire on a brief inter-word pause. Treat it as a hint and require 900 ms of
    // actual audio quiet before committing, rather than letting that prediction or a single noise burst submit early.
    private static let neuralEndOfTurnAudioQuiet: TimeInterval = 0.9
    // Without a usable neural prediction, 2.2 s of audio quiet is long enough to commit even while ASR revises text.
    private static let fallbackAudioQuiet: TimeInterval = 2.2
    // Conversely, continuous background noise must not hold a request forever: commit after 10 s without text changes.
    private static let fallbackTranscriptQuiet: TimeInterval = 10

    /// Checkpoint only with text and sustained quiet. Neural EOT still needs `neuralEndOfTurnAudioQuiet`; the audio and
    /// transcript fallbacks are independent so either ASR revisions or a noisy microphone cannot block submission.
    public static func shouldCheckpoint(hasText: Bool, endOfTurnReady: Bool,
                                        audioQuiet: TimeInterval, transcriptQuiet: TimeInterval) -> Bool {
        guard hasText else { return false }
        let neuralEndOfTurn = endOfTurnReady && audioQuiet >= neuralEndOfTurnAudioQuiet
        return neuralEndOfTurn || audioQuiet >= fallbackAudioQuiet || transcriptQuiet >= fallbackTranscriptQuiet
    }

    /// Short chunks let a warm local TTS begin speaking before the rest of the answer has been synthesized. Split at
    /// sentence/clause boundaries where possible, and never return an empty audio request.
    public static func speechChunks(_ text: String, maxCharacters: Int = 150) -> [String] {
        let limit = max(40, maxCharacters)
        let clean = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return [] }
        var chunks: [String] = []
        var remaining = Substring(clean)
        while !remaining.isEmpty {
            if remaining.count <= limit {
                chunks.append(String(remaining).trimmingCharacters(in: .whitespacesAndNewlines))
                break
            }
            let prefix = remaining.prefix(limit + 1)
            var split = prefix.lastIndex(where: { ".!?;".contains($0) })
            if split == nil || prefix.distance(from: prefix.startIndex, to: split!) < limit / 2 {
                split = prefix.lastIndex(where: { ",:".contains($0) })
            }
            if split == nil || prefix.distance(from: prefix.startIndex, to: split!) < limit / 3 {
                split = prefix.lastIndex(of: " ")
            }
            let index = split ?? prefix.index(prefix.startIndex, offsetBy: limit)
            // Keep punctuation with the clause it terminates; only separator whitespace is discarded.
            let end = ".!?;,:".contains(remaining[index]) ? remaining.index(after: index) : index
            let part = remaining[..<end].trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty { chunks.append(String(part)) }
            remaining = remaining[end...].drop(while: { $0 == " " })
        }
        return chunks.filter { !$0.isEmpty }
    }

    private static func normalized(_ text: String) -> String {
        words(text).joined(separator: " ")
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber) }.map(String.init)
    }
}
