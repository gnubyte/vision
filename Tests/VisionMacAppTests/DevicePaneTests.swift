import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// The Device pane: where a click on the shown screen lands on the device.
@MainActor
final class DevicePaneTests: XCTestCase {

    func testTheScreenIsFittedAndCentred() {
        let frame = DevicePane.fitted(CGSize(width: 1080, height: 2400), in: CGSize(width: 320, height: 400))
        XCTAssertEqual(frame.minX, 70, accuracy: 0.001)
        XCTAssertEqual(frame.minY, 0, accuracy: 0.001)
        XCTAssertEqual(frame.width, 180, accuracy: 0.001)
        XCTAssertEqual(frame.height, 400, accuracy: 0.001)
        let wide = DevicePane.fitted(CGSize(width: 2400, height: 1080), in: CGSize(width: 320, height: 400))
        XCTAssertEqual(wide.width, 320, accuracy: 0.001)
        XCTAssertEqual(wide.height, 144, accuracy: 0.001)
        XCTAssertEqual(wide.minY, 128, accuracy: 0.001)
        XCTAssertEqual(DevicePane.fitted(.zero, in: CGSize(width: 320, height: 400)), CGRect(x: 0, y: 0, width: 320, height: 400))
    }

    func testAClickBecomesADevicePixel() throws {
        let frame = CGRect(x: 70, y: 0, width: 180, height: 400)
        let pixels = CGSize(width: 1080, height: 2400)
        let middle = try XCTUnwrap(DevicePane.devicePoint(CGPoint(x: 160, y: 200), in: frame, pixels: pixels))
        XCTAssertEqual(middle.x, 540)
        XCTAssertEqual(middle.y, 1200)
        let corner = try XCTUnwrap(DevicePane.devicePoint(CGPoint(x: 70, y: 0), in: frame, pixels: pixels))
        XCTAssertEqual(corner.x, 0)
        XCTAssertEqual(corner.y, 0)
        XCTAssertNil(DevicePane.devicePoint(CGPoint(x: 10, y: 10), in: frame, pixels: pixels), "beside the screen")
        // The end of a swipe that left the picture stays on the screen's edge.
        let outside = try XCTUnwrap(DevicePane.devicePoint(CGPoint(x: 400, y: 500), in: frame, pixels: pixels, clamped: true))
        XCTAssertEqual(outside.x, 1079)
        XCTAssertEqual(outside.y, 2399)
        XCTAssertNil(DevicePane.devicePoint(CGPoint(x: 100, y: 100), in: frame, pixels: .zero))
    }

    func testThePickersLabelSaysWhatTheDeviceIs() {
        let booted = DeviceInfo(id: "A", name: "iPhone 16", platform: .ios, kind: .simulator, state: "Booted", os: "iOS 18.2")
        XCTAssertEqual(DevicePane.label(booted), "iPhone 16 — iOS 18.2")
        let off = DeviceInfo(id: "avd:Tablet", name: "Tablet", platform: .android, kind: .emulator, state: "stopped")
        XCTAssertEqual(DevicePane.label(off), "Tablet — Android (off)")
        let phone = DeviceInfo(id: "R5", name: "R5", platform: .android, kind: .phone, state: "unauthorized")
        XCTAssertTrue(DevicePane.label(phone).contains("Allow USB debugging"), DevicePane.label(phone))
    }
}
