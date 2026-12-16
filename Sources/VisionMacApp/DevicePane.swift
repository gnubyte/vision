import SwiftUI
import AppKit
import VisionHarnessCore

/// The Device pane (View → Show Device, ⇧⌘D, or the phone in the toolbar): a simulator's, emulator's or phone's screen,
/// live while the pane is open. Click the screen to tap it, drag on it to swipe. The picker chooses the device — it
/// follows the one the agent is using until you pick one — and starts or stops it. A crash since the app was last
/// launched shows in red above the screen, and the device's log is a click away. While the pane is open, every chat
/// has the device tools.
struct DevicePane: View {
    @Environment(AppModel.self) private var model
    @State private var devices: [DeviceInfo] = []
    /// The device shown (nil until there is one).
    @State private var shownID: String?
    /// The user chose the device: the pane stops following the agent's.
    @State private var pinned = false
    /// The latest picture of the screen. A reference read only by the screen area, so a new frame each second
    /// redraws the picture and not the picker, the buttons and the log.
    @State private var picture = DevicePicture()
    @State private var status: String?
    @State private var working = false
    @State private var crashes: [DeviceCrash] = []
    @State private var dismissedCrashes: Set<String> = []
    @State private var showLog = false
    @State private var logText = ""
    /// Taps here go through the Simulator window with the Mac's mouse (no idb or AXe).
    @State private var tapsMoveMouse = false
    @State private var lastListed = Date.distantPast
    @State private var lastCrashCheck = Date.distantPast

    static let width: CGFloat = 340

    private var hub: DeviceHub { model.transport.deviceHub }
    private var shown: DeviceInfo? { devices.first { $0.id == shownID } }
    private var visibleCrash: DeviceCrash? { crashes.last { !dismissedCrashes.contains(Self.key($0)) } }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let crash = visibleCrash { crashBanner(crash) }
            screenArea
            Divider()
            footer
            if showLog {
                Divider()
                logArea
            }
        }
        .frame(width: Self.width)
        .background(Theme.canvas)
        .task { await refreshLoop() }
    }

    // MARK: Parts

    private var header: some View {
        HStack(spacing: 8) {
            Image(systemName: "iphone")
                .foregroundStyle(.secondary)
            Picker("Device", selection: Binding(
                get: { shownID ?? "" },
                set: { id in
                    shownID = id.isEmpty ? nil : id
                    pinned = true
                    picture.clear()
                    status = nil
                })) {
                if devices.isEmpty { Text("No devices").tag("") }
                ForEach(devices) { device in
                    Text(Self.label(device)).tag(device.id)
                }
            }
            .labelsHidden()
            .frame(maxWidth: .infinity)
            if let device = shown, device.kind != .phone {
                if device.isRunning {
                    Button("Stop") { stop(device) }
                        .disabled(working)
                        .help("Shut down \(device.name)")
                } else {
                    Button("Start") { start(device) }
                        .disabled(working)
                        .help("Start \(device.name) and wait until it has booted")
                }
            }
            Button {
                Task { await reloadDevices() }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(.borderless)
            .help("Look for devices again")
            Button {
                model.toggleDevicePane()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(.borderless)
            .help("Close the Device pane (⇧⌘D)")
        }
        .controlSize(.small)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func crashBanner(_ crash: DeviceCrash) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label("\(crash.app) crashed", systemImage: "exclamationmark.octagon.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(.red)
            Text(crash.reason)
                .font(.caption)
                .lineLimit(4)
                .textSelection(.enabled)
            HStack {
                Button("Show Log") {
                    showLog = true
                    loadLog()
                }
                Button("Copy Report") { copy(crash.report) }
                Spacer()
                Button("Dismiss") { dismissedCrashes.insert(Self.key(crash)) }
            }
            .controlSize(.small)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.red.opacity(0.12))
    }

    private var screenArea: some View {
        DeviceScreenArea(picture: picture, touch: touch) { placeholder }
    }

    @ViewBuilder
    private var placeholder: some View {
        VStack(spacing: 8) {
            Image(systemName: "iphone.slash")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            if let device = shown {
                if device.isRunning {
                    Text("Waiting for \(device.name)'s screen…")
                } else if device.kind == .phone {
                    Text("\(device.name): \(device.stateHelp ?? device.state)")
                } else {
                    Text("\(device.name) isn't running.")
                    Button("Start") { start(device) }
                        .disabled(working)
                }
            } else {
                Text(devices.isEmpty
                     ? "No simulator, emulator or phone. Xcode brings the iOS Simulator; Android Studio brings emulators."
                     : "Choose a device above.")
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
        .multilineTextAlignment(.center)
        .padding()
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let device = shown, device.isRunning {
                    Button {
                        press(device, "home")
                    } label: {
                        Label("Home", systemImage: "house")
                    }
                    if device.platform == .android {
                        Button {
                            press(device, "back")
                        } label: {
                            Label("Back", systemImage: "chevron.backward")
                        }
                    }
                }
                Spacer()
                if working { ProgressView().controlSize(.small) }
                Button(showLog ? "Hide Log" : "Log") {
                    showLog.toggle()
                    if showLog { loadLog() }
                }
            }
            .controlSize(.small)
            if let status {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .textSelection(.enabled)
            } else if tapsMoveMouse, shown?.isRunning == true {
                Text("Clicks here tap through the Simulator window with your mouse. AXe (brew install cameroncooke/axe/axe) taps directly.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    private var logArea: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Log")
                    .font(.caption.weight(.semibold))
                Spacer()
                Button("Refresh") { loadLog() }
                    .controlSize(.small)
            }
            ScrollView {
                Text(logText.isEmpty ? "Reading…" : logText)
                    .font(.system(size: 10, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 200)
        }
        .padding(10)
    }

    // MARK: Keeping it current

    private func refreshLoop() async {
        // Screenshots one after another, a second apart; further apart while they fail (2, 4, 8 then 16 s).
        var failures = 0
        while !Task.isCancelled {
            // Nothing is read while Vision isn't the app in front (the loop stops with the pane: it is its task).
            guard NSApplication.shared.isActive else {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                continue
            }
            let now = Date()
            if now.timeIntervalSince(lastListed) > 10 || (devices.isEmpty && now.timeIntervalSince(lastListed) > 3) {
                await reloadDevices()
            }
            // Follow the device the agent uses, until the user picks one.
            if !pinned, let active = await hub.activeDeviceID(), active != shownID, devices.contains(where: { $0.id == active }) {
                shownID = active
                picture.clear()
            }
            if shownID == nil || !devices.contains(where: { $0.id == shownID }) {
                shownID = devices.first(where: { $0.isRunning })?.id ?? devices.first?.id
            }
            if let device = shown, device.isRunning {
                failures = await capture(device) ? 0 : min(failures + 1, 4)
                // (Each written only when it changed: an equal write still redraws the pane, every second.)
                let movesMouse = await hub.usesSimulatorWindow(device)
                if movesMouse != tapsMoveMouse { tapsMoveMouse = movesMouse }
                if now.timeIntervalSince(lastCrashCheck) > 4 {
                    lastCrashCheck = now
                    let found = await hub.recentCrashes(device.id)
                    if found != crashes { crashes = found }
                }
            } else {
                picture.clear()
                if !crashes.isEmpty { crashes = [] }
                failures = 0
            }
            let seconds = UInt64(1) << UInt64(failures)
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
        }
    }

    private func reloadDevices() async {
        lastListed = Date()
        let found = await hub.list()
        if found != devices { devices = found }
    }

    /// A fresh picture of the screen, decoded at the pane's size (a phone's full screenshot is several times larger);
    /// taps still map to the device's own pixels. Whether it worked.
    @discardableResult
    private func capture(_ device: DeviceInfo) async -> Bool {
        switch await hub.look(device) {
        case .success(let shot):
            guard shownID == device.id else { return true }
            // Decoded off the main thread: a phone's full screenshot took tens of milliseconds each second, a hitch
            // in whatever chat was streaming or being typed in.
            let png = shot.png
            let edge = Self.pictureEdge
            let image = await Task.detached(priority: .utility) {
                DecodedImage(ImageThumbnails.image(from: png, maxEdge: edge) ?? NSImage(data: png))
            }.value.image
            guard shownID == device.id else { return true }
            picture.show(image, pixels: CGSize(width: shot.width, height: shot.height))
            return true
        case .failure(let error):
            if shownID == device.id { status = error.message }
            return false
        }
    }

    /// The longest side the pane's picture is decoded at: enough for its width on a Retina screen.
    static let pictureEdge = 1400

    // MARK: Acting

    /// A click (or a drag) on the picture: a tap (or a swipe) at the same place on the device.
    private func touch(from start: CGPoint, to end: CGPoint, in frame: CGRect) {
        let pixels = picture.pixels
        guard let device = shown, device.isRunning, !working, picture.image != nil,
              let a = Self.devicePoint(start, in: frame, pixels: pixels),
              let b = Self.devicePoint(end, in: frame, pixels: pixels, clamped: true) else { return }
        let dx = Double(end.x - start.x), dy = Double(end.y - start.y)
        let moved = (dx * dx + dy * dy).squareRoot() > 6
        working = true
        Task {
            let result: Result<String, DeviceError>
            if moved {
                result = await hub.swipe(device, from: .devicePixel(x: a.x, y: a.y), to: .devicePixel(x: b.x, y: b.y), seconds: 0.3)
            } else {
                result = await hub.tap(device, target: .devicePixel(x: a.x, y: a.y))
            }
            working = false
            if case .failure(let error) = result { status = error.message } else { status = nil }
            await capture(device)
        }
    }

    private func press(_ device: DeviceInfo, _ key: String) {
        Task {
            let result = await hub.key(device, key: key)
            if case .failure(let error) = result { status = error.message } else { status = nil }
            await capture(device)
        }
    }

    private func start(_ device: DeviceInfo) {
        working = true
        status = "Starting \(device.name)…"
        Task {
            let result = await hub.start(name: device.id, headless: nil)
            working = false
            switch result {
            case .success(let text): status = text
            case .failure(let error): status = error.message
            }
            pinned = false
            await reloadDevices()
        }
    }

    private func stop(_ device: DeviceInfo) {
        working = true
        status = "Stopping \(device.name)…"
        Task {
            let result = await hub.stop(device)
            working = false
            switch result {
            case .success(let text): status = text
            case .failure(let error): status = error.message
            }
            picture.clear()
            await reloadDevices()
        }
    }

    private func loadLog() {
        guard let device = shown, device.isRunning else {
            logText = "No device is running."
            return
        }
        logText = ""
        Task {
            switch await hub.logs(device, appID: nil, level: nil, lines: 150) {
            case .success(let text): logText = text
            case .failure(let error): logText = error.message
            }
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Geometry

    static func label(_ device: DeviceInfo) -> String {
        var text = device.name
        if let os = device.os { text += " — \(os)" } else { text += " — \(device.platform.label)" }
        if !device.isRunning { text += device.kind == .phone ? " (\(device.stateHelp ?? device.state))" : " (off)" }
        return text
    }

    static func key(_ crash: DeviceCrash) -> String { crash.app + "|" + crash.time + "|" + crash.reason }

    /// Where a picture of `image` pixels sits in `container` when it is fitted inside it, centred.
    nonisolated static func fitted(_ image: CGSize, in container: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, container.width > 0, container.height > 0 else {
            return CGRect(origin: .zero, size: container)
        }
        let scale = min(container.width / image.width, container.height / image.height)
        let size = CGSize(width: image.width * scale, height: image.height * scale)
        return CGRect(x: (container.width - size.width) / 2, y: (container.height - size.height) / 2,
                      width: size.width, height: size.height)
    }

    /// A point on the shown picture as the device's pixel; nil outside the picture (unless `clamped`, for the end of
    /// a swipe that left it).
    nonisolated static func devicePoint(_ point: CGPoint, in frame: CGRect, pixels: CGSize,
                                        clamped: Bool = false) -> (x: Double, y: Double)? {
        guard frame.width > 0, frame.height > 0, pixels.width > 0, pixels.height > 0 else { return nil }
        if !clamped, !frame.contains(point) { return nil }
        let fx = min(max((point.x - frame.minX) / frame.width, 0), 1)
        let fy = min(max((point.y - frame.minY) / frame.height, 0), 1)
        let x = min(Double(fx * pixels.width), Double(pixels.width) - 1)
        let y = min(Double(fy * pixels.height), Double(pixels.height) - 1)
        return (x.rounded(.down), y.rounded(.down))
    }
}

/// The Device pane's latest picture of the screen and its size in device pixels.
@MainActor @Observable
final class DevicePicture {
    private(set) var image: NSImage?
    /// The screen's size in device pixels (the picture's size).
    private(set) var pixels = CGSize.zero

    func show(_ image: NSImage?, pixels: CGSize) {
        self.image = image
        self.pixels = pixels
    }

    func clear() {
        if image != nil { image = nil }
    }
}

/// The screen in the Device pane: the picture fitted and centred, or the placeholder; a click taps it, a drag
/// swipes. A view of its own, so a new picture redraws this and nothing else in the pane.
private struct DeviceScreenArea<Placeholder: View>: View {
    let picture: DevicePicture
    let touch: (CGPoint, CGPoint, CGRect) -> Void
    @ViewBuilder let placeholder: () -> Placeholder

    var body: some View {
        GeometryReader { proxy in
            let frame = DevicePane.fitted(picture.pixels, in: proxy.size)
            ZStack {
                if let screen = picture.image {
                    Image(nsImage: screen)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: frame.width, height: frame.height)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.corner))
                        .position(x: frame.midX, y: frame.midY)
                } else {
                    placeholder()
                        .frame(width: proxy.size.width, height: proxy.size.height)
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                touch(value.startLocation, value.location, frame)
            })
        }
        .frame(minHeight: 260)
        .padding(10)
    }
}
