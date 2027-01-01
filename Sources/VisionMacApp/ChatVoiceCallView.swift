import SwiftUI

/// Code mode's chat-scoped call controls. The controller owns audio; this view only reflects the visible chat.
struct ChatVoiceCallButton: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        let voice = model.chatVoice
        let active = voice.isActive(for: session.id)
        Button {
            if active { voice.stop() } else { voice.start(in: session) }
        } label: {
            Image(systemName: active ? "phone.down.fill" : "phone.fill")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(active ? Theme.accent : Color.secondary)
                .frame(width: 22, height: 22)
        }
        .buttonStyle(.plain)
        .help(active ? "End Wanda call in this chat" : "Start a hands-free Wanda call in this project chat")
        .accessibilityLabel(active ? "End Wanda call" : "Start Wanda call in this chat")
    }
}

struct ChatVoiceCallBar: View {
    @Environment(AppModel.self) private var model
    let session: SessionVM

    var body: some View {
        let voice = model.chatVoice
        if voice.isActive(for: session.id) {
            HStack(spacing: 9) {
                Image(systemName: "waveform")
                    .foregroundStyle(Theme.accent)
                VStack(alignment: .leading, spacing: 2) {
                    Text(voice.statusLine)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                    if !voice.heard.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(voice.heard)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    } else {
                        Text(voice.fullDuplex ? "Hands-free in this chat · talk to interrupt" : "Voice call in this chat")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 6)
                Button(voice.isMuted ? "Unmute" : "Mute Mic") { voice.toggleMute() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel(voice.isMuted ? "Unmute microphone" : "Mute microphone")
                Button("End Call") { voice.stop() }
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .accessibilityLabel("End Wanda call")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .background(Theme.raised, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.accent.opacity(0.25)))
            .padding(.bottom, 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Wanda call in this chat")
        }
    }
}
