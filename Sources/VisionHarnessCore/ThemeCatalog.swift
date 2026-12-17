import Foundation

// MARK: - Colour themes

/// One colour theme for the app: the canvas the chat sits on, the composer card, the user's bubbles, the accent, the
/// editor's ground, and — for the louder ones — the sidebar, the text colour and the typeface.
///
/// Colours are 0xRRGGBB. A theme that follows the system (`appearance == .system`) has a light and a dark value for
/// each; the others look the same whatever macOS is set to, and set the window's appearance to match.
public struct AppTheme: Identifiable, Hashable, Sendable {
    public enum Appearance: String, Sendable { case system, light, dark }

    /// The typeface the chat's text takes (code stays monospaced in every theme).
    public enum Typeface: String, Sendable { case standard, rounded, monospaced, serif }

    /// A colour for light and for dark. Fixed-appearance themes use the same value twice.
    public struct Swatch: Hashable, Sendable {
        public let light: UInt32
        public let dark: UInt32
        public init(light: UInt32, dark: UInt32) { self.light = light; self.dark = dark }
        public init(_ both: UInt32) { self.init(light: both, dark: both) }
        public func value(dark isDark: Bool) -> UInt32 { isDark ? dark : light }
    }

    /// How far from a plain tool a theme goes, 1 (calm) to 5 (unhinged).
    public enum Wildness: Int, CaseIterable, Comparable, Sendable {
        case calm = 1, mellow, bold, wild, unhinged

        public var label: String {
            switch self {
            case .calm: "Calm"
            case .mellow: "Mellow"
            case .bold: "Bold"
            case .wild: "Wild"
            case .unhinged: "Unhinged"
            }
        }

        public var blurb: String {
            switch self {
            case .calm: "Quiet colours for long days of work."
            case .mellow: "A little character, still easy on the eyes."
            case .bold: "Strong colour with real contrast."
            case .wild: "Loud palettes, tinted text, softer type."
            case .unhinged: "Everything changes. Not for screen-sharing with your manager."
            }
        }

        public static func < (a: Wildness, b: Wildness) -> Bool { a.rawValue < b.rawValue }
    }

    public let id: String
    public let name: String
    public let blurb: String
    public let wildness: Wildness
    public let appearance: Appearance
    public let canvas: Swatch
    public let raised: Swatch
    public let userBubble: Swatch
    public let accent: Swatch
    /// Text and glyphs drawn on the accent (the New Chat button, the send button).
    public let onAccent: Swatch
    public let editor: Swatch
    /// The sidebar's fill; nil keeps the system's translucent sidebar.
    public let sidebar: Swatch?
    /// The text colour; nil keeps the system's.
    public let text: Swatch?
    public let typeface: Typeface

    public init(id: String, name: String, blurb: String, wildness: Wildness, appearance: Appearance,
                canvas: Swatch, raised: Swatch, userBubble: Swatch, accent: Swatch, onAccent: Swatch = Swatch(0xFFFFFF),
                editor: Swatch, sidebar: Swatch? = nil, text: Swatch? = nil, typeface: Typeface = .standard) {
        self.id = id
        self.name = name
        self.blurb = blurb
        self.wildness = wildness
        self.appearance = appearance
        self.canvas = canvas
        self.raised = raised
        self.userBubble = userBubble
        self.accent = accent
        self.onAccent = onAccent
        self.editor = editor
        self.sidebar = sidebar
        self.text = text
        self.typeface = typeface
    }

    /// Whether the theme draws dark when the system is set to `systemIsDark`.
    public func isDark(systemIsDark: Bool) -> Bool {
        switch appearance {
        case .system: systemIsDark
        case .light: false
        case .dark: true
        }
    }
}

/// The themes the app ships, calmest first.
public enum ThemeCatalog {
    public static let defaultID = "vision"

    public static var `default`: AppTheme { all[0] }

    /// The theme with this id, or the default for an unknown one (a theme renamed or removed since it was chosen).
    public static func theme(_ id: String?) -> AppTheme {
        all.first { $0.id == id } ?? `default`
    }

    /// The themes of one level of wildness, in catalog order.
    public static func themes(_ wildness: AppTheme.Wildness) -> [AppTheme] {
        all.filter { $0.wildness == wildness }
    }

    /// Themes whose name, blurb or level matches every word of `query` (the quick picker's search).
    public static func search(_ query: String) -> [AppTheme] {
        let words = query.lowercased().split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return all }
        return all.filter { theme in
            let haystack = "\(theme.name) \(theme.blurb) \(theme.wildness.label)".lowercased()
            return words.allSatisfy { haystack.contains($0) }
        }
    }

    typealias S = AppTheme.Swatch

    public static let all: [AppTheme] = [
        // MARK: Calm
        AppTheme(id: "vision", name: "Vision", blurb: "Warm paper by day, warm charcoal by night. The default.",
                 wildness: .calm, appearance: .system,
                 canvas: S(light: 0xFAF9F5, dark: 0x262624), raised: S(light: 0xFFFFFF, dark: 0x30302E),
                 userBubble: S(light: 0xF0EEE6, dark: 0x1F1E1D), accent: S(0xD97757),
                 editor: S(light: 0xFFFFFF, dark: 0x1F1E1D)),
        AppTheme(id: "paper", name: "Paper", blurb: "Crisp white with a blue accent. Always light.",
                 wildness: .calm, appearance: .light,
                 canvas: S(0xFFFFFF), raised: S(0xF6F6F4), userBubble: S(0xEDEDEA), accent: S(0x2F6FEB),
                 editor: S(0xFFFFFF), text: S(0x1D1D1F)),
        AppTheme(id: "graphite", name: "Graphite", blurb: "Neutral cool greys with a soft blue. Always dark.",
                 wildness: .calm, appearance: .dark,
                 canvas: S(0x1E1F22), raised: S(0x2A2C30), userBubble: S(0x2F3238), accent: S(0x8AB4F8),
                 onAccent: S(0x0B1A33), editor: S(0x18191B), sidebar: S(0x1A1B1E)),

        // MARK: Mellow
        AppTheme(id: "fjord", name: "Fjord", blurb: "Arctic slate and frost blue.",
                 wildness: .mellow, appearance: .dark,
                 canvas: S(0x2E3440), raised: S(0x3B4252), userBubble: S(0x434C5E), accent: S(0x88C0D0),
                 onAccent: S(0x1B2430), editor: S(0x292E39), sidebar: S(0x272C36), text: S(0xECEFF4)),
        AppTheme(id: "dune", name: "Dune", blurb: "Sun-bleached sand with a mustard accent.",
                 wildness: .mellow, appearance: .light,
                 canvas: S(0xFDF6E3), raised: S(0xFFFBEF), userBubble: S(0xEEE8D5), accent: S(0xB58900),
                 editor: S(0xFDF6E3), sidebar: S(0xF3EBD3), text: S(0x4A3F2A)),
        AppTheme(id: "evergreen", name: "Evergreen", blurb: "A pine forest after dark.",
                 wildness: .mellow, appearance: .dark,
                 canvas: S(0x1B2620), raised: S(0x24332B), userBubble: S(0x2C3F34), accent: S(0x7FD1A0),
                 onAccent: S(0x0B2416), editor: S(0x16201B), sidebar: S(0x17211C), text: S(0xE3EFE6)),

        // MARK: Bold
        AppTheme(id: "abyss", name: "Abyss", blurb: "Deep-sea navy lit by electric cyan.",
                 wildness: .bold, appearance: .dark,
                 canvas: S(0x0F1A2B), raised: S(0x17263D), userBubble: S(0x1D3150), accent: S(0x3DD5F3),
                 onAccent: S(0x04212A), editor: S(0x0B1422), sidebar: S(0x0C1624), text: S(0xDCE9F7)),
        AppTheme(id: "nightshade", name: "Nightshade", blurb: "Vampire purple with a lavender glow.",
                 wildness: .bold, appearance: .dark,
                 canvas: S(0x282A36), raised: S(0x343746), userBubble: S(0x44475A), accent: S(0xBD93F9),
                 onAccent: S(0x1D1030), editor: S(0x21222C), sidebar: S(0x21222C), text: S(0xF8F8F2)),
        AppTheme(id: "mint-soda", name: "Mint Soda", blurb: "Fizzy mint, rounded letters.",
                 wildness: .bold, appearance: .light,
                 canvas: S(0xEFFBF5), raised: S(0xFFFFFF), userBubble: S(0xCFF5E3), accent: S(0x00A67E),
                 editor: S(0xF6FEFA), sidebar: S(0xE0F7EC), text: S(0x113B2E), typeface: .rounded),

        // MARK: Wild
        AppTheme(id: "ember", name: "Ember", blurb: "Glowing coals: rust, smoke and flame orange.",
                 wildness: .wild, appearance: .dark,
                 canvas: S(0x1C1210), raised: S(0x2A1A16), userBubble: S(0x3A211A), accent: S(0xFF6B35),
                 editor: S(0x160D0B), sidebar: S(0x160E0C), text: S(0xFBE3D6)),
        AppTheme(id: "bubblegum", name: "Bubblegum", blurb: "Hot pink everything. Pop!",
                 wildness: .wild, appearance: .light,
                 canvas: S(0xFFE4F1), raised: S(0xFFF2F8), userBubble: S(0xFFC2E0), accent: S(0xFF1493),
                 editor: S(0xFFF0F7), sidebar: S(0xFFD6EA), text: S(0x5B0A3A), typeface: .rounded),
        AppTheme(id: "neon-sunset", name: "Neon Sunset", blurb: "A synth-soaked drive at dusk.",
                 wildness: .wild, appearance: .dark,
                 canvas: S(0x241734), raised: S(0x2F1F45), userBubble: S(0x3E2760), accent: S(0xFF2E97),
                 editor: S(0x1C1129), sidebar: S(0x1A0F27), text: S(0xF9D9FF)),

        // MARK: Unhinged
        AppTheme(id: "phosphor", name: "Phosphor", blurb: "A green-screen terminal from 1983. Everything is monospaced.",
                 wildness: .unhinged, appearance: .dark,
                 canvas: S(0x050A05), raised: S(0x0B160B), userBubble: S(0x0F2410), accent: S(0x33FF66),
                 onAccent: S(0x002B0D), editor: S(0x030703), sidebar: S(0x040904), text: S(0x7CFF9B),
                 typeface: .monospaced),
        AppTheme(id: "acid", name: "Acid", blurb: "Ultraviolet and radioactive lime.",
                 wildness: .unhinged, appearance: .dark,
                 canvas: S(0x14001F), raised: S(0x22003A), userBubble: S(0x3A005E), accent: S(0xC6FF00),
                 onAccent: S(0x1A0026), editor: S(0x0E0016), sidebar: S(0x1B0030), text: S(0xE6FF7A),
                 typeface: .rounded),
        AppTheme(id: "vapor", name: "Vapor", blurb: "Mall fountains, marble busts and pink serif type.",
                 wildness: .unhinged, appearance: .dark,
                 canvas: S(0x2B1B4A), raised: S(0x3A2563), userBubble: S(0x4B2F7A), accent: S(0x00F0FF),
                 onAccent: S(0x1B0F33), editor: S(0x231540), sidebar: S(0x22143D), text: S(0xFFB3E6),
                 typeface: .serif),
    ]

    // MARK: Contrast (WCAG), for the tests and the picker

    /// The contrast ratio between two 0xRRGGBB colours, 1 to 21.
    public static func contrast(_ a: UInt32, _ b: UInt32) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    static func luminance(_ hex: UInt32) -> Double {
        func channel(_ shift: UInt32) -> Double {
            let c = Double((hex >> shift) & 0xFF) / 255
            return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
    }
}
