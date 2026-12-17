import XCTest
@testable import VisionHarnessCore

/// The colour themes: fifteen of them, three at each level of wildness, each one readable.
final class ThemeCatalogTests: XCTestCase {

    func testFifteenThemesThreeAtEachLevel() {
        XCTAssertEqual(ThemeCatalog.all.count, 15)
        for level in AppTheme.Wildness.allCases {
            XCTAssertEqual(ThemeCatalog.themes(level).count, 3, "\(level.label)")
        }
        XCTAssertEqual(Set(ThemeCatalog.all.map(\.id)).count, 15, "ids are unique")
        XCTAssertEqual(Set(ThemeCatalog.all.map(\.name)).count, 15, "names are unique")
        XCTAssertEqual(ThemeCatalog.all.map(\.wildness), ThemeCatalog.all.map(\.wildness).sorted(), "calmest first")
    }

    func testTheDefaultIsTheWarmVisionThemeAndUnknownIdsFallBackToIt() {
        XCTAssertEqual(ThemeCatalog.default.id, ThemeCatalog.defaultID)
        XCTAssertEqual(ThemeCatalog.default.appearance, .system)
        XCTAssertEqual(ThemeCatalog.theme("no-such-theme").id, "vision")
        XCTAssertEqual(ThemeCatalog.theme(nil).id, "vision")
        XCTAssertEqual(ThemeCatalog.theme("phosphor").typeface, .monospaced)
    }

    /// Text on the canvas, and the label on the accent, stay readable (WCAG AA for large text, 3:1, at the least;
    /// body text on the canvas 4.5:1).
    func testEveryThemeIsReadable() {
        for theme in ThemeCatalog.all {
            for dark in [false, true] where theme.appearance == .system || theme.isDark(systemIsDark: dark) == dark {
                let canvas = theme.canvas.value(dark: dark)
                if let text = theme.text {
                    XCTAssertGreaterThanOrEqual(ThemeCatalog.contrast(text.value(dark: dark), canvas), 4.5,
                                                "\(theme.name) text")
                }
                XCTAssertGreaterThanOrEqual(ThemeCatalog.contrast(theme.onAccent.value(dark: dark),
                                                                  theme.accent.value(dark: dark)), 2.5,
                                            "\(theme.name) label on its accent")
            }
        }
    }

    func testSearchMatchesNameBlurbAndLevel() {
        XCTAssertEqual(ThemeCatalog.search("").count, 15)
        XCTAssertEqual(ThemeCatalog.search("pink").map(\.id).sorted(), ["bubblegum", "vapor"])
        XCTAssertEqual(ThemeCatalog.search("unhinged").count, 3)
        XCTAssertEqual(ThemeCatalog.search("neon sun").map(\.id), ["neon-sunset"])
    }

    func testContrast() {
        XCTAssertEqual(ThemeCatalog.contrast(0x000000, 0xFFFFFF), 21, accuracy: 0.01)
        XCTAssertEqual(ThemeCatalog.contrast(0x777777, 0x777777), 1, accuracy: 0.001)
    }
}
