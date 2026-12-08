import Foundation

// MARK: - Where a screenshot's pixels are on the screen
//
// `mouse` clicks in screen points (top-left origin). A screenshot is in pixels: a Retina capture has two per point,
// and the tools shrink it (1600 px on the long edge, 1280 for screen_watch) before the model sees it. A model that
// reads "the button is at (812, 430)" off the picture and clicks there misses — by a factor, and for a window or an
// area by the region's offset too, none of which it can see. That is one of the plainest ways a vision model fails at
// using the screen: it saw the right thing and clicked the wrong place.
//
// So each capture is recorded with the region of the screen it shows and its size in pixels, the tool prints that
// mapping, and `mouse` takes positions in the picture directly — `coordinates: "picture"` (pixels from its top-left
// corner) or `"normalized"` (0–1000 across and down: the convention several vision models ground in, the Qwen-VL
// family among them) — and converts them itself.

/// The region of the screen a picture shows, and the picture's own size.
public struct CaptureGeometry: Sendable, Equatable {
    /// How a position given to `mouse` is measured.
    public enum Space: String, Sendable, CaseIterable {
        /// Screen points, top-left origin (what `ui_tree` and `list_windows` report).
        case screen
        /// Pixels in the last screenshot, from its top-left corner.
        case picture
        /// 0–1000 across and down the last screenshot.
        case normalized

        /// The space a model named, with the spellings models use for each.
        public init?(named raw: String?) {
            let word = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch word {
            case "", "screen", "points", "point", "screen_points", "absolute": self = .screen
            case "picture", "image", "pixels", "pixel", "screenshot", "picture_pixels": self = .picture
            case "normalized", "normalised", "relative", "0-1000", "0–1000", "per_mille": self = .normalized
            default: return nil
            }
        }
    }

    /// What was captured ("main display", "Safari — Inbox", "region 0,0,800,600").
    public var label: String
    /// The region shown, in screen points.
    public var x: Double, y: Double, width: Double, height: Double
    /// The picture's size in pixels, as the model received it.
    public var pixelWidth: Int, pixelHeight: Int
    /// The window captured, if it was one: a click maps through where that window is now.
    public var windowID: UInt32?

    public init(label: String, x: Double, y: Double, width: Double, height: Double,
                pixelWidth: Int, pixelHeight: Int, windowID: UInt32? = nil) {
        self.label = label
        self.x = x
        self.y = y
        self.width = width
        self.height = height
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.windowID = windowID
    }

    /// Screen points per picture pixel, across and down.
    public var pointsPerPixelX: Double { width / Double(max(1, pixelWidth)) }
    public var pointsPerPixelY: Double { height / Double(max(1, pixelHeight)) }

    /// The screen point for a position measured in `space`.
    public func screenPoint(_ px: Double, _ py: Double, in space: Space) -> (x: Double, y: Double) {
        switch space {
        case .screen: return (px, py)
        case .picture: return (x + px * pointsPerPixelX, y + py * pointsPerPixelY)
        case .normalized: return (x + px / 1000 * width, y + py / 1000 * height)
        }
    }

    /// Whether a position measured in `space` lies on the picture (a screen position always counts).
    public func contains(_ px: Double, _ py: Double, in space: Space) -> Bool {
        switch space {
        case .screen: return true
        case .picture: return px >= 0 && py >= 0 && px <= Double(pixelWidth) && py <= Double(pixelHeight)
        case .normalized: return px >= 0 && py >= 0 && px <= 1000 && py <= 1000
        }
    }

    /// The same picture over the region its window covers now (moved or resized since the capture).
    public func over(x: Double, y: Double, width: Double, height: Double) -> CaptureGeometry {
        var copy = self
        copy.x = x
        copy.y = y
        copy.width = width
        copy.height = height
        return copy
    }

    /// The mapping, as the capture tools print it under the picture.
    public var mapping: String {
        "Picture: \(pixelWidth)×\(pixelHeight) px showing screen points x \(Self.number(x))–\(Self.number(x + width)), "
            + "y \(Self.number(y))–\(Self.number(y + height)) (1 px = \(Self.number(pointsPerPixelX, places: 2)) pt). "
            + "To click something you see in it, give `mouse` its position in this picture with "
            + "coordinates: \"picture\" (pixels from the top-left corner) or \"normalized\" (0–1000 across and down); "
            + "mouse converts to screen points."
    }

    /// Where a click lands: `(px, py)` measured in `space`, mapped through `capture` for picture positions. Fails
    /// with the message the tool returns when there is no capture to map through, or the position is off the picture.
    public static func target(_ px: Double, _ py: Double, in space: Space,
                              capture: CaptureGeometry?) -> Result<(x: Double, y: Double), TargetError> {
        guard space != .screen else { return .success((px, py)) }
        guard let capture else {
            return .failure(TargetError(message: "Error: coordinates \"\(space.rawValue)\" are measured in the last screenshot, and there is none yet. Take a screenshot first, or give screen points (coordinates: \"screen\")."))
        }
        guard capture.contains(px, py, in: space) else {
            let bounds = space == .picture ? "0–\(capture.pixelWidth) × 0–\(capture.pixelHeight) px" : "0–1000 × 0–1000"
            return .failure(TargetError(message: "Error: (\(number(px)), \(number(py))) is off the last screenshot (\(capture.label), \(bounds)). Check the position in the picture, or take a new screenshot."))
        }
        return .success(capture.screenPoint(px, py, in: space))
    }

    public struct TargetError: Error, Equatable, Sendable {
        public var message: String
    }

    /// An `area` argument ("x,y,width,height" in points), or nil when it isn't four numbers with a positive size.
    public static func area(_ text: String) -> (x: Double, y: Double, width: Double, height: Double)? {
        let parts = text.replacingOccurrences(of: " ", with: "").split(separator: ",").map { Double($0) }
        guard parts.count == 4, let x = parts[0], let y = parts[1], let w = parts[2], let h = parts[3],
              w > 0, h > 0 else { return nil }
        return (x, y, w, h)
    }

    /// A number as it reads best: whole numbers without a fraction.
    static func number(_ value: Double, places: Int = 0) -> String {
        if places == 0 || value == value.rounded() { return String(Int(value.rounded())) }
        return String(format: "%.\(places)f", value)
    }
}

/// The most recent screen capture, which `mouse` maps picture positions through. One for the app: there is one
/// screen and one pointer, so a click always means the picture most recently taken of it.
public final class CaptureMemory: @unchecked Sendable {
    public static let shared = CaptureMemory()

    private let lock = NSLock()
    private var last: CaptureGeometry?

    public init() {}

    public func record(_ geometry: CaptureGeometry) {
        lock.lock(); defer { lock.unlock() }
        last = geometry
    }

    public var latest: CaptureGeometry? {
        lock.lock(); defer { lock.unlock() }
        return last
    }
}
