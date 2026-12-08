import XCTest
@testable import VisionHarnessCore

/// A position the model reads off a screenshot, clicked where it is on the screen.
final class ScreenGeometryTests: XCTestCase {
    /// A 1440×900-point display captured at 2880×1800 and shrunk to 1600×1000.
    private let display = CaptureGeometry(label: "main display", x: 0, y: 0, width: 1440, height: 900,
                                          pixelWidth: 1600, pixelHeight: 1000)
    /// An 800×600-point window at (100, 50), captured at 2× (1600×1200, already within the long edge).
    private let window = CaptureGeometry(label: "Safari — Inbox", x: 100, y: 50, width: 800, height: 600,
                                         pixelWidth: 1600, pixelHeight: 1200, windowID: 42)

    private func point(_ result: Result<(x: Double, y: Double), CaptureGeometry.TargetError>,
                       file: StaticString = #filePath, line: UInt = #line) -> (x: Double, y: Double)? {
        switch result {
        case .success(let point): return point
        case .failure(let error): XCTFail(error.message, file: file, line: line); return nil
        }
    }

    func testAPicturePositionIsScaledToScreenPoints() throws {
        let p = try XCTUnwrap(point(CaptureGeometry.target(800, 500, in: .picture, capture: display)))
        XCTAssertEqual(p.x, 720, accuracy: 0.001)
        XCTAssertEqual(p.y, 450, accuracy: 0.001)
        let n = try XCTUnwrap(point(CaptureGeometry.target(500, 500, in: .normalized, capture: display)))
        XCTAssertEqual(n.x, 720, accuracy: 0.001)
        XCTAssertEqual(n.y, 450, accuracy: 0.001)
    }

    func testAWindowCaptureAddsWhereTheWindowIs() throws {
        let p = try XCTUnwrap(point(CaptureGeometry.target(400, 300, in: .picture, capture: window)))
        XCTAssertEqual(p.x, 300, accuracy: 0.001, "100 + 400 px × 0.5 pt")
        XCTAssertEqual(p.y, 200, accuracy: 0.001, "50 + 300 px × 0.5 pt")
        // The window moved after the screenshot: the same spot in the picture is where the window is now.
        let moved = window.over(x: 300, y: 80, width: 800, height: 600)
        let q = try XCTUnwrap(point(CaptureGeometry.target(400, 300, in: .picture, capture: moved)))
        XCTAssertEqual(q.x, 500, accuracy: 0.001)
        XCTAssertEqual(q.y, 230, accuracy: 0.001)
    }

    func testScreenPointsPassThroughWithOrWithoutAPicture() throws {
        let p = try XCTUnwrap(point(CaptureGeometry.target(12, 34, in: .screen, capture: nil)))
        XCTAssertEqual(p.x, 12)
        XCTAssertEqual(p.y, 34)
    }

    func testPicturePositionsNeedAScreenshotAndMustBeOnIt() {
        guard case .failure(let none) = CaptureGeometry.target(10, 10, in: .picture, capture: nil) else {
            return XCTFail("mapped without a screenshot")
        }
        XCTAssertTrue(none.message.contains("Take a screenshot first"), none.message)
        guard case .failure(let off) = CaptureGeometry.target(1700, 10, in: .picture, capture: display) else {
            return XCTFail("clicked off the picture")
        }
        XCTAssertTrue(off.message.contains("off the last screenshot (main display, 0–1600 × 0–1000 px)"), off.message)
        guard case .failure = CaptureGeometry.target(500, 1200, in: .normalized, capture: display) else {
            return XCTFail("normalized positions stop at 1000")
        }
    }

    func testTheMappingTellsTheModelHowToClick() {
        let text = display.mapping
        XCTAssertTrue(text.hasPrefix("Picture: 1600×1000 px showing screen points x 0–1440, y 0–900 (1 px = 0.90 pt)."), text)
        XCTAssertTrue(text.contains("coordinates: \"picture\""))
        XCTAssertTrue(text.contains("\"normalized\" (0–1000 across and down)"))
        XCTAssertTrue(window.mapping.contains("x 100–900, y 50–650 (1 px = 0.50 pt)"), window.mapping)
    }

    func testTheSpacesModelsName() {
        XCTAssertEqual(CaptureGeometry.Space(named: nil), .screen)
        XCTAssertEqual(CaptureGeometry.Space(named: " Points "), .screen)
        XCTAssertEqual(CaptureGeometry.Space(named: "image"), .picture)
        XCTAssertEqual(CaptureGeometry.Space(named: "pixels"), .picture)
        XCTAssertEqual(CaptureGeometry.Space(named: "0-1000"), .normalized)
        XCTAssertEqual(CaptureGeometry.Space(named: "relative"), .normalized)
        XCTAssertNil(CaptureGeometry.Space(named: "inches"))
    }

    func testAnAreaIsFourNumbersWithASize() throws {
        let area = try XCTUnwrap(CaptureGeometry.area("100, 200, 800, 600"))
        XCTAssertEqual(area.x, 100)
        XCTAssertEqual(area.y, 200)
        XCTAssertEqual(area.width, 800)
        XCTAssertEqual(area.height, 600)
        XCTAssertNil(CaptureGeometry.area("10,20,30"))
        XCTAssertNil(CaptureGeometry.area("0,0,0,10"))
        XCTAssertNil(CaptureGeometry.area("a,b,c,d"))
    }

    func testTheLastCaptureIsRemembered() {
        let memory = CaptureMemory()
        XCTAssertNil(memory.latest)
        memory.record(display)
        memory.record(window)
        XCTAssertEqual(memory.latest, window)
    }
}
