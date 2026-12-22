import SwiftUI
import VisionHarnessCore

/// Shared visual tokens. Everything the app draws pulls its colours, metrics,
/// and fonts from here so the chat, the editor, and the terminal read as one
/// tool rather than three.
enum Theme {
    // MARK: Metrics

    static let corner: CGFloat = 8
    static let rowSpacing: CGFloat = 18
    /// Indent of the cards under a reply. The transcript reads as a conversation, not a log: replies are plain text
    /// with no marker column, so the cards line up with the text.
    static let gutter: CGFloat = 0
    static let contentPadding: CGFloat = 20
    static let maxTranscriptWidth: CGFloat = 760
    /// The composer card and the user's bubbles: soft, rounded shapes.
    static let composerCorner: CGFloat = 18
    static let bubbleCorner: CGFloat = 16

    // MARK: Colours

    // Every colour below follows the chosen colour theme (`ThemeStore.current`, Settings ▸ Themes) and the window's
    // appearance. They are dynamic: AppKit asks for the value each time it draws, so a theme change shows on the next
    // redraw (RootView rebuilds the window's views when the theme changes, to make that happen at once).

    /// The canvas the chat sits on.
    static let canvas = themed(\.canvas)
    /// The composer card (a step up from the canvas).
    static let raised = themed(\.raised)
    /// The user's messages.
    static let userBubble = themed(\.userBubble)
    /// The send button, the gauge, links and selections in the chat.
    static let accent = themed(\.accent)
    /// Text and glyphs on the accent.
    static let onAccent = themed(\.onAccent)

    /// The text colour: the theme's own when it has one, else the system's.
    static var text: Color { ThemeStore.current.text == nil ? .primary : themed(\.textOrClear) }

    static let userTint = accent
    static let assistantTint = Color.secondary
    static let noticeTint = Color.orange
    static let errorTint = Color.red
    static let successTint = Color.green

    /// Card fill that stays legible on both appearances.
    static var surface: Color { Color.primary.opacity(0.045) }
    static var surfaceStrong: Color { Color.primary.opacity(0.075) }
    static var hairline: Color { Color.primary.opacity(0.10) }

    /// A colour of the current theme, for the window's appearance.
    static func themed(_ swatch: KeyPath<AppTheme, AppTheme.Swatch>) -> Color {
        Color(nsColor: themedNS(swatch))
    }

    static func themedNS(_ swatch: KeyPath<AppTheme, AppTheme.Swatch>) -> NSColor {
        NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            return nsColor(ThemeStore.current[keyPath: swatch].value(dark: isDark))
        }
    }

    /// 0xRRGGBB as an sRGB colour.
    static func nsColor(_ hex: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                green: CGFloat((hex >> 8) & 0xFF) / 255,
                blue: CGFloat(hex & 0xFF) / 255,
                alpha: 1)
    }

    static func color(_ hex: UInt32) -> Color { Color(nsColor: nsColor(hex)) }

    // MARK: Fonts

    static func mono(_ size: CGFloat) -> Font { .system(size: size, design: .monospaced) }
    static var codeFont: Font { .system(.callout, design: .monospaced) }
    static var metaFont: Font { .system(size: 11) }
    /// 10.5pt: the small print under a bubble or inside a card (a steer's state, a masked chip, a phase's steps).
    static var captionFont: Font { .system(size: 10.5) }
    /// 10pt: the time and figures under a message.
    static var stampFont: Font { .system(size: 10) }
    /// 9.5pt monospaced: the times beside a phase's steps and evidence.
    static var microMono: Font { .system(size: 9.5, design: .monospaced) }
    /// 10pt semibold: small badges (a subagent's type, a phase name).
    static var badgeFont: Font { .system(size: 10, weight: .semibold) }
    /// A small glyph beside a row's label (a tool's icon, a card's symbol).
    static var glyphFont: Font { .system(size: 11) }
    /// The disclosure chevron on an expandable row.
    static var chevronFont: Font { .system(size: 9, weight: .semibold) }
    /// The side of the slot a row's spinner, chevron or status mark sits in: the same whether it spins or not, so
    /// a row keeps its height when its work finishes.
    static let statusSlot: CGFloat = 14

    // MARK: Tool vocabulary

    /// SF Symbol for a tool call, so a transcript is scannable at a glance.
    static func toolIcon(_ name: String) -> String {
        switch name {
        case "read_file", "read_many_files": return "doc.text"
        case "write_file": return "square.and.pencil"
        case "edit": return "pencil.line"
        case "list_directory": return "folder"
        case "glob": return "doc.text.magnifyingglass"
        case "grep": return "text.magnifyingglass"
        case "run_shell_command": return "terminal"
        case "web_fetch": return "globe"
        case "todo_write": return "checklist"
        case "agent": return "person.2"
        case "delegate": return "person.3"
        case "exit_plan_mode": return "list.clipboard"
        case "use_skill": return "graduationcap"
        case "propose_skill": return "graduationcap.fill"
        case "screenshot": return "camera.viewfinder"
        case "list_windows": return "macwindow.on.rectangle"
        case "screen_watch": return "eye"
        case "record_video": return "video"
        case "ui_tree": return "list.bullet.indent"
        case "mouse": return "cursorarrow.click"
        case "keyboard": return "keyboard"
        case "focus_app": return "macwindow"
        case "view_image": return "photo"
        case "inspect_process": return "stethoscope"
        case "process_start", "process_read", "process_write", "process_stop", "process_list": return "gearshape.2"
        case "elevenlabs_speech": return "waveform"
        case "meshy_generate_3d": return "cube"
        default: return "wrench.and.screwdriver"
        }
    }

    /// Human label for a tool call.
    static func toolLabel(_ name: String) -> String {
        switch name {
        case "read_file": return "Read"
        case "read_many_files": return "Read files"
        case "write_file": return "Write"
        case "edit": return "Edit"
        case "list_directory": return "List"
        case "glob": return "Find files"
        case "grep": return "Search"
        case "run_shell_command": return "Run"
        case "web_fetch": return "Fetch"
        case "todo_write": return "Plan"
        case "agent": return "Subagent"
        case "delegate": return "Subagents"
        case "exit_plan_mode": return "Present plan"
        case "use_skill": return "Skill"
        case "propose_skill": return "Propose skill"
        case "screenshot": return "Screenshot"
        case "list_windows": return "Windows"
        case "screen_watch": return "Watch screen"
        case "record_video": return "Video"
        case "ui_tree": return "UI tree"
        case "mouse": return "Mouse"
        case "keyboard": return "Keyboard"
        case "focus_app": return "Focus app"
        case "view_image": return "View image"
        case "inspect_process": return "Inspect process"
        case "process_start": return "Start process"
        case "process_read": return "Read output"
        case "process_write": return "Send input"
        case "process_stop": return "Stop process"
        case "process_list": return "Processes"
        case "browser_navigate": return "Browse"
        case "browser_snapshot": return "Page snapshot"
        case "browser_find": return "Find on page"
        case "browser_read": return "Read page"
        case "browser_click": return "Browser click"
        case "browser_type": return "Browser type"
        case "browser_fill_form": return "Fill form"
        case "browser_select_option": return "Choose option"
        case "browser_press_key": return "Browser key"
        case "browser_hover": return "Browser hover"
        case "browser_scroll": return "Browser scroll"
        case "browser_drag": return "Browser drag"
        case "browser_screenshot": return "Page screenshot"
        case "browser_wait_for": return "Wait for page"
        case "browser_evaluate": return "Run page script"
        case "browser_console_messages": return "Page console"
        case "browser_network_requests": return "Page network"
        case "browser_handle_dialog": return "Answer dialog"
        case "browser_file_upload": return "Upload file"
        case "browser_fill_login": return "Browser sign-in"
        case "browser_tabs": return "Browser tabs"
        case "browser_downloads": return "Browser downloads"
        case "browser_resize": return "Resize viewport"
        case "browser_batch": return "Browser batch"
        case "elevenlabs_speech": return "Speech"
        case "meshy_generate_3d": return "3D model"
        default: return name
        }
    }
}

extension PermissionPreset {
    var label: String {
        switch self {
        case .workspaceWrite: "Workspace write"
        case .plan: "Plan only"
        case .fullAccess: "Full access"
        }
    }

    var detail: String {
        switch self {
        case .workspaceWrite:
            "Reads anywhere. Writes and commands inside the project run without asking; outside it, the agent asks."
        case .plan:
            "Research only. Every write and every shell command asks first, and the agent is told to produce a plan instead of changing things."
        case .fullAccess:
            "Never asks: writes, commands, plugins, devices, vault credentials and paid integrations all go ahead. Only use this for a project you would hand the keys to."
        }
    }

    var icon: String {
        switch self {
        case .workspaceWrite: "shield.lefthalf.filled"
        case .plan: "list.clipboard"
        case .fullAccess: "exclamationmark.shield.fill"
        }
    }

    var tint: Color {
        switch self {
        case .workspaceWrite: Theme.accent
        case .plan: .purple
        case .fullAccess: .red
        }
    }
}

extension ProviderProfile.Kind {
    var label: String {
        switch self {
        case .ollama: "Ollama"
        case .lmStudio: "LM Studio"
        case .openAICompat: "OpenAI-compatible server"
        case .openAI: "OpenAI"
        case .openRouter: "OpenRouter"
        case .bedrock: "Amazon Bedrock"
        case .guardian: "Guardian"
        }
    }

    var icon: String {
        switch self {
        case .ollama, .lmStudio: "desktopcomputer"
        case .openAICompat: "server.rack"
        case .openAI, .openRouter: "cloud"
        case .bedrock: "cloud.bolt"
        case .guardian: "shield.lefthalf.filled"
        }
    }
}

extension TodoItem.Status {
    var icon: String {
        switch self {
        case .pending: "circle"
        case .inProgress: "circle.lefthalf.filled"
        case .completed: "checkmark.circle.fill"
        }
    }

    var tint: Color {
        switch self {
        case .pending: .secondary
        case .inProgress: Theme.accent
        case .completed: .green
        }
    }
}

extension FileChange.Kind {
    var label: String {
        switch self {
        case .created: "new"
        case .modified: "changed"
        case .deleted: "deleted"
        }
    }

    var tint: Color {
        switch self {
        case .created: .green
        case .modified: Theme.accent
        case .deleted: .red
        }
    }
}

// MARK: - Small shared views

/// A rounded card with the app's standard fill.
struct Card<Content: View>: View {
    var fill: Color = Theme.surface
    var padding: CGFloat = 10
    @ViewBuilder var content: Content

    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(fill, in: RoundedRectangle(cornerRadius: Theme.corner))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.corner)
                    .strokeBorder(Theme.hairline, lineWidth: 1)
            )
    }
}

/// The look every bar above the composer shares (a model switching, the folders and worktree, a goal, subagents,
/// voice input, the prompt being recalled): one fill, one corner, one hairline, one padding, the meta font. `tint`
/// colours the fill faintly for a bar that wants attention.
struct StatusStripStyle: ViewModifier {
    var tint: Color?

    func body(content: Content) -> some View {
        content
            .font(Theme.metaFont)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(tint.map { $0.opacity(0.08) } ?? Theme.surface,
                        in: RoundedRectangle(cornerRadius: Theme.corner, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: Theme.corner, style: .continuous)
                .strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

extension View {
    /// Styled as one of the bars above the composer (see `StatusStripStyle`).
    func statusStrip(tint: Color? = nil) -> some View {
        modifier(StatusStripStyle(tint: tint))
    }
}

/// A row's small spinner, in the same square a finished row's mark takes (`Theme.statusSlot`). `scaleEffect` would
/// shrink the drawing but not the space, so a running row stood taller than a finished one and jumped when it ended.
struct StatusSpinner: View {
    var body: some View {
        ProgressView()
            .controlSize(.mini)
            .frame(width: Theme.statusSlot, height: Theme.statusSlot)
    }
}

/// Centred "nothing here yet" state with an optional action.
struct EmptyStateView<Actions: View>: View {
    let icon: String
    let title: String
    let message: String
    @ViewBuilder var actions: Actions

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.tertiary)
            Text(title).font(.title3.weight(.semibold))
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            actions.padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(40)
    }
}

extension EmptyStateView where Actions == EmptyView {
    init(icon: String, title: String, message: String) {
        self.init(icon: icon, title: title, message: message) { EmptyView() }
    }
}

extension View {
    /// Copy-to-pasteboard helper used by code blocks, chips, and tool output.
    func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
}

extension Date {
    /// "14:32" — used for transcript timestamps.
    var clockLabel: String {
        Self.clockFormatter.string(from: self)
    }

    /// "2m ago", "yesterday" — used in the sidebar.
    var relativeLabel: String {
        let seconds = Date.now.timeIntervalSince(self)
        if seconds < 60 { return "just now" }
        if seconds < 3600 { return "\(Int(seconds / 60))m ago" }
        if seconds < 86_400 { return "\(Int(seconds / 3600))h ago" }
        if seconds < 172_800 { return "yesterday" }
        return Self.dayMonthFormatter.string(from: self)
    }

    // Made once: a DateFormatter is costly to build, and these labels are drawn for every row of a list.
    // (DateFormatter is thread-safe for formatting.)
    private static let clockFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm"
        return f
    }()
    private static let dayMonthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM"
        return f
    }()
}

// MARK: - code-mode tokens

extension Theme {
    /// The editor's and the terminal's ground (the theme's `editor`): in the default theme white in light and a warm
    /// near-black in dark, so code mode reads as part of the same tool as the chat's canvas.
    static let editorBackgroundNS = themedNS(\.editor)
    static let editorBackground = Color(nsColor: editorBackgroundNS)
    /// One height for the file tree's header, the editor's tab bar and the terminal's header, so the dividers under
    /// them line up across the split.
    static let paneHeaderHeight: CGFloat = 30
    static var paneHeaderFont: Font { .system(size: 11) }
}

// MARK: - The colour theme in use

/// The colour theme the window draws with (Settings ▸ Themes). Read by the dynamic colours in `Theme` each time
/// AppKit draws, so it is a plain locked value rather than something SwiftUI observes; `AppConfig.themeID` is the
/// observed setting, and sets this.
enum ThemeStore {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var stored: AppTheme = ThemeCatalog.default
    /// The appearance the last applied theme asked for (nil: none applied yet).
    @MainActor private static var appliedAppearance: AppTheme.Appearance?

    static var current: AppTheme {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); stored = newValue; lock.unlock() }
    }

    /// Make `theme` the one in use: the colours, and the appearance of every window (a light or dark theme looks the
    /// same whatever macOS is set to; the default follows it).
    @MainActor
    static func apply(_ theme: AppTheme) {
        current = theme
        // A theme that follows the system leaves the app's appearance alone unless a fixed one set it (so launching
        // in the default theme changes nothing).
        let previous = appliedAppearance
        appliedAppearance = theme.appearance
        switch theme.appearance {
        case .system:
            if let previous, previous != .system { NSApp.appearance = nil }
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
        // The title bar and toolbar sit on the window's own background.
        for window in NSApp.windows where window.canBecomeMain {
            window.backgroundColor = Theme.themedNS(\.canvas)
        }
    }
}

extension AppTheme.Typeface {
    /// The design the chat's text takes in this typeface.
    var design: Font.Design {
        switch self {
        case .standard: .default
        case .rounded: .rounded
        case .monospaced: .monospaced
        case .serif: .serif
        }
    }
}

extension View {
    /// The window's content in the current colour theme: its typeface, its text colour (when it has one), the accent
    /// on controls, and the sidebar's fill. `id` is the theme's id (the caller rebuilds on change).
    func themed(_ theme: AppTheme) -> some View {
        modifier(ThemedContent(theme: theme))
    }
}

private struct ThemedContent: ViewModifier {
    let theme: AppTheme

    func body(content: Content) -> some View {
        let tinted = content
            .fontDesign(theme.typeface.design)
            .tint(Theme.accent)
        if theme.text != nil {
            tinted.foregroundStyle(Theme.themed(\.textOrClear))
        } else {
            tinted
        }
    }
}

extension AppTheme {
    /// The text colour, for `Theme.themed` (a theme without one never asks for it).
    var textOrClear: Swatch { text ?? Swatch(0x808080) }
    /// The sidebar fill, for `Theme.themed`.
    var sidebarOrCanvas: Swatch { sidebar ?? canvas }
}
