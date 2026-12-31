import SwiftUI

enum WandaOverlayMetrics {
    /// Room for two lines of action text and a safety control without becoming another workspace window.
    static let panelSize = NSSize(width: 536, height: 96)
}

/// Content of the native status panel. This view only draws the supplied snapshot and invokes explicit actions; it does
/// not inspect Wanda, other apps, the screen, or any input device.
struct WandaOverlayView: View {
    let presentation: WandaOverlayPresentation
    let onStop: (() -> Void)?
    let onInterrupt: (() -> Void)?
    let onOpen: (() -> Void)?

    private var tint: Color {
        if presentation.isControlling { return Theme.noticeTint }
        return switch presentation.phase {
        case .listening: Theme.errorTint
        case .speaking: Theme.accent
        case .working: Theme.accent
        case .idle: Color.secondary
        }
    }

    private var control: (title: String, help: String, action: () -> Void)? {
        switch presentation.control {
        case .stop:
            onStop.map { (presentation.control.title, presentation.control.help, $0) }
        case .stopListening:
            onStop.map { (presentation.control.title, presentation.control.help, $0) }
        case .interrupt:
            onInterrupt.map { (presentation.control.title, presentation.control.help, $0) }
        }
    }

    var body: some View {
        HStack(spacing: 12) {
            statusIcon

            VStack(alignment: .leading, spacing: 4) {
                Text(presentation.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                Text(presentation.detail)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            .accessibilityLabel(presentation.accessibilityText)

            Spacer(minLength: 0)

            if let onOpen {
                Button(action: onOpen) {
                    Label("Open Vision", systemImage: "macwindow")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .help("Bring Vision and Wanda forward")
                .accessibilityLabel("Bring Vision forward")
            }

            if let control {
                Button(control.title, action: control.action)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .fixedSize()
                    .tint(Theme.errorTint)
                    .help(control.help)
                    .accessibilityLabel(control.title)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(tint.opacity(0.48), lineWidth: 1)
        }
        .padding(10)
        .frame(width: WandaOverlayMetrics.panelSize.width, height: WandaOverlayMetrics.panelSize.height)
        .tint(Theme.accent)
    }

    private var statusIcon: some View {
        ZStack {
            Circle()
                .fill(tint.opacity(0.14))
            Circle()
                .strokeBorder(tint.opacity(0.42), lineWidth: 1)
            Image(systemName: presentation.symbolName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(tint)
                .symbolEffect(.pulse, options: .repeating, isActive: presentation.phase != .idle)
        }
        .frame(width: 38, height: 38)
        .accessibilityHidden(true)
    }
}
