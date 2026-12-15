import SwiftUI
import AppKit
@preconcurrency import AVFoundation
import VisionHarnessCore

// MARK: - Reading replies aloud
//
// The speaker under a reply (or its right-click Read Aloud) speaks it with the system voice; "Read replies aloud"
// (Settings ▸ General ▸ Voice) speaks each reply in the chat you're looking at when its turn ends. Markdown is
// turned into plain sentences first (`SpeechText`): code blocks become "code block", links their words. Speech
// stops when you send a prompt, start voice input, press ⌘. or click the speaker again.

enum ReadAloudSettings {
    static let readRepliesKey = "Vision.speech.readReplies"
    static let rateKey = "Vision.speech.rate"

    static var readReplies: Bool { UserDefaults.standard.bool(forKey: readRepliesKey) }
    /// 0.5 is the system's normal pace (AVSpeechUtteranceDefaultSpeechRate).
    static var rate: Float {
        let value = UserDefaults.standard.double(forKey: rateKey)
        return value > 0 ? Float(min(max(value, 0.3), 0.7)) : AVSpeechUtteranceDefaultSpeechRate
    }
}

@MainActor
@Observable
final class SpeechReader {
    static let shared = SpeechReader()

    /// What is being read (the reply's markdown), nil when quiet.
    private(set) var speaking: String?

    var isSpeaking: Bool { speaking != nil }

    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private let delegate = Delegate()

    private init() {
        synthesizer.delegate = delegate
        delegate.onDone = { [weak self] in self?.speaking = nil }
    }

    /// Read `markdown` aloud, replacing anything being read.
    func speak(_ markdown: String) {
        let text = SpeechText.plain(fromMarkdown: markdown)
        stop()
        guard !text.isEmpty, !DictationController.shared.isActive else { return }
        let utterance = AVSpeechUtterance(string: text)
        utterance.rate = ReadAloudSettings.rate
        speaking = markdown
        synthesizer.speak(utterance)
    }

    /// Read it, or stop if it's the one being read.
    func toggle(_ markdown: String) {
        if speaking == markdown { stop() } else { speak(markdown) }
    }

    func stop() {
        guard speaking != nil || synthesizer.isSpeaking else { return }
        speaking = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// A turn in the chat on screen ended: with "Read replies aloud" on, read its last answer.
    func turnEnded(in session: SessionVM) {
        guard ReadAloudSettings.readReplies,
              let reply = session.entries.last(where: { $0.message != nil })?.message,
              reply.role == .assistant, !reply.text.isEmpty else { return }
        speak(reply.text)
    }

    /// The synthesizer's callbacks, which arrive on its own thread.
    private final class Delegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
        var onDone: (@MainActor () -> Void)?

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
            done()
        }

        func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
            done()
        }

        private func done() {
            let onDone = onDone
            Task { @MainActor in onDone?() }
        }
    }
}

/// The speaker under a reply: reads it aloud, or stops.
struct ReadAloudButton: View {
    let text: String
    @State private var reader = SpeechReader.shared

    var body: some View {
        let speaking = reader.speaking == text
        Button {
            reader.toggle(text)
        } label: {
            Image(systemName: speaking ? "stop.circle.fill" : "speaker.wave.2")
                .font(.system(size: 10))
                .foregroundStyle(speaking ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.tertiary))
                .symbolEffect(.variableColor.iterative, isActive: speaking)
        }
        .buttonStyle(.plain)
        .help(speaking ? "Stop reading (⌘.)" : "Read aloud")
        .accessibilityLabel(speaking ? "Stop reading aloud" : "Read aloud")
    }
}
