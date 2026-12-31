import AppKit
import SwiftUI

/// The activity Wanda's persistent indicator should present. `idle` is never visible, even if a caller leaves an
/// action or tool name on the state. The explicit phases avoid guessing from activity text and make voice, model work,
/// and actual tool work unambiguous to the integration layer.
enum WandaOverlayPhase: String, Equatable, Sendable {
    case idle
    case listening
    case speaking
    case working
}

/// A snapshot of Wanda's activity. Text is trimmed once on input so blank tool names cannot accidentally make the
/// indicator claim that computer control is underway.
struct WandaOverlayState: Equatable, Sendable {
    let phase: WandaOverlayPhase
    /// Current human-readable status, such as "Clicking the Save button" while working or "Listening on this Mac"
    /// while listening. When omitted, each visible phase has a useful fallback.
    let action: String?
    /// The Engine's current tool name. Its display label and icon use the same `Theme` vocabulary as Wanda's transcript.
    let toolName: String?

    init(phase: WandaOverlayPhase, action: String? = nil, toolName: String? = nil) {
        self.phase = phase
        self.action = Self.nonEmpty(action)
        self.toolName = Self.nonEmpty(toolName)
    }

    static let hidden = WandaOverlayState(phase: .idle)

    static func listening(_ action: String? = nil) -> WandaOverlayState {
        WandaOverlayState(phase: .listening, action: action)
    }

    static func speaking(_ action: String? = nil) -> WandaOverlayState {
        WandaOverlayState(phase: .speaking, action: action)
    }

    static func working(toolName: String? = nil, action: String? = nil) -> WandaOverlayState {
        WandaOverlayState(phase: .working, action: action, toolName: toolName)
    }

    private static func nonEmpty(_ text: String?) -> String? {
        guard let trimmed = text?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }
}

/// The safety control appropriate to the visible phase. The controller deliberately uses separate stop and interrupt
/// callbacks: stopping work/listening and interrupting speech do not have to have the same hands-free semantics.
enum WandaOverlayControl: String, Equatable, Sendable {
    case stop
    case interrupt
    case stopListening

    var title: String {
        switch self {
        case .stop: "Stop"
        case .interrupt: "Interrupt"
        case .stopListening: "Stop Listening"
        }
    }

    var help: String {
        switch self {
        case .stop: "Stop Wanda's work and computer control"
        case .interrupt: "Interrupt Wanda's spoken reply"
        case .stopListening: "Stop Wanda listening"
        }
    }
}

/// Everything the view needs, with no AppKit objects or runtime lookups. Kept separate from the input state so wording,
/// visibility, tool labelling, and control selection can be tested without creating a window.
struct WandaOverlayPresentation: Equatable, Sendable {
    let phase: WandaOverlayPhase
    let title: String
    let detail: String
    let symbolName: String
    let control: WandaOverlayControl
    let isControlling: Bool

    var accessibilityText: String { "\(title). \(detail)" }
}

/// A tiny reducer owned by the panel controller. Keeping `hidden` as a real transition makes an idle update and an
/// explicit `hide()` obey exactly the same rule, and lets a later update show the indicator again.
struct WandaOverlayModel: Equatable, Sendable {
    private(set) var state: WandaOverlayState = .hidden

    var isVisible: Bool { presentation != nil }

    var presentation: WandaOverlayPresentation? {
        let state = state
        switch state.phase {
        case .idle:
            return nil
        case .listening:
            return WandaOverlayPresentation(
                phase: .listening,
                title: "Wanda is listening",
                detail: state.action ?? "Speak naturally · pause to send",
                symbolName: "waveform",
                control: .stopListening,
                isControlling: false)
        case .speaking:
            return WandaOverlayPresentation(
                phase: .speaking,
                title: "Wanda is speaking",
                detail: state.action ?? "Interrupt to take back control",
                symbolName: "speaker.wave.2.fill",
                control: .interrupt,
                isControlling: false)
        case .working:
            let toolLabel = state.toolName.map(Theme.toolLabel)
            let parts = [toolLabel, state.action].compactMap { $0 }
            return WandaOverlayPresentation(
                phase: .working,
                title: toolLabel == nil ? "Wanda is working" : "Wanda is controlling your Mac",
                detail: parts.isEmpty ? "Working on your request…" : parts.joined(separator: " · "),
                symbolName: state.toolName.map(Theme.toolIcon) ?? "sparkles",
                control: .stop,
                isControlling: toolLabel != nil)
        }
    }

    mutating func update(_ newState: WandaOverlayState) {
        // Do not retain stale action text across an idle boundary; an idle update and `hide()` are the same transition.
        state = newState.phase == .idle ? .hidden : newState
    }

    mutating func hide() {
        state = .hidden
    }
}

/// Owns Wanda's always-available status panel. It neither activates Vision nor observes the screen or microphone;
/// the integration layer supplies explicit activity snapshots and safety actions.
@MainActor
final class WandaOverlayController {
    static let shared = WandaOverlayController()

    private var model = WandaOverlayModel()
    private var panel: NSPanel?
    private var hostingView: NSHostingView<WandaOverlayView>?
    private var stopAction: (() -> Void)?
    private var interruptAction: (() -> Void)?
    private var openAction: (() -> Void)?

    /// Install or clear the controls independently of activity updates. `stop` handles work and listening; `interrupt`
    /// handles speech. A missing safety callback omits its button rather than installing a no-op. `open` is optional and
    /// should select Wanda and bring Vision's main window forward.
    func setActions(stop: (() -> Void)? = nil,
                    interrupt: (() -> Void)? = nil,
                    open: (() -> Void)? = nil) {
        stopAction = stop
        interruptAction = interrupt
        openAction = open
        render()
    }

    /// Show or update the indicator. Passing `.idle`/`.hidden` is equivalent to `hide()`. Existing action callbacks are
    /// retained, so high-frequency state updates need only supply the new value.
    func update(_ state: WandaOverlayState) {
        model.update(state)
        guard let presentation = model.presentation else {
            hidePanel()
            return
        }
        if panel == nil { makePanel(presentation: presentation) }
        render()
        guard let panel else { return }
        // Preserve a user's drag placement while updates arrive. A fresh presentation starts on the display currently
        // under the pointer, which is normally the display where the user is working in another app.
        if !panel.isVisible { placeAtTopOfCurrentScreen(panel) }
        panel.orderFrontRegardless()
    }

    /// Remove the indicator without stopping Wanda or changing either application's activation. A later `update` shows
    /// it again. Stopping work belongs to the explicitly installed `stop`/`interrupt` callbacks.
    func hide() {
        model.hide()
        hidePanel()
    }

    private func render() {
        guard let presentation = model.presentation else { return }
        hostingView?.rootView = WandaOverlayView(
            presentation: presentation,
            onStop: stopAction,
            onInterrupt: interruptAction,
            onOpen: openAction)
    }

    private func makePanel(presentation: WandaOverlayPresentation) {
        let size = WandaOverlayMetrics.panelSize
        let panel = NSPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false)
        panel.title = "Wanda Status"
        panel.level = .statusBar
        panel.isFloatingPanel = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        panel.isMovableByWindowBackground = true
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .utilityWindow
        // Normal and full-screen apps cannot cover the status. Mouse events remain enabled for Stop, Interrupt, and Open
        // Vision; unlike MachineGlow this is an action surface, not a click-through border.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.ignoresMouseEvents = false

        let hostingView = NSHostingView(rootView: WandaOverlayView(
            presentation: presentation,
            onStop: stopAction,
            onInterrupt: interruptAction,
            onOpen: openAction))
        hostingView.frame = NSRect(origin: .zero, size: size)
        hostingView.autoresizingMask = [.width, .height]
        panel.contentView = hostingView
        panel.contentMinSize = size
        panel.contentMaxSize = size
        self.panel = panel
        self.hostingView = hostingView
    }

    private func placeAtTopOfCurrentScreen(_ panel: NSPanel) {
        let pointer = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }) ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let size = panel.frame.size
        let origin = NSPoint(x: visible.midX - size.width / 2,
                             y: visible.maxY - size.height - 12)
        panel.setFrameOrigin(origin)
    }

    private func hidePanel() {
        panel?.orderOut(nil)
    }
}
