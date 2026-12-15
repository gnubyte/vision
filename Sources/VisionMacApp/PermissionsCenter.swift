import SwiftUI
import AppKit
import ApplicationServices
import CoreGraphics
import CoreServices
@preconcurrency import AVFoundation
@preconcurrency import Speech
import VisionHarnessCore

// MARK: - macOS privacy permissions, and asking for them again
//
// macOS keys its privacy grants (Screen Recording, Accessibility, Automation,
// and the Microphone and Speech Recognition that voice input uses)
// to the app's code signature. A build signed ad hoc gets a new signature every
// time, so after reinstalling one, System Settings still lists Vision as
// allowed while the new build is refused — and toggling the switch doesn't
// help, because the entry belongs to the old signature. The fix is to delete
// the stale entries (`tccutil reset <service> <bundle id>`) and let the new
// build ask afresh.
//
// Settings ▸ Computer lists each permission with its state and a button into
// the right pane of System Settings. "Reset & Re-request" runs tccutil for all
// of them, notes that the next launch should ask, and reopens the app; the new
// process asks for Screen Recording and Accessibility once (the Microphone and
// Speech Recognition ask the next time voice input starts, or from "Ask Now").
// If tccutil fails, an alert gives the Terminal command to run by hand.

/// A privacy permission the agent's computer-use tools, or voice input, depend on.
enum PrivacyPermission: String, CaseIterable, Identifiable, Sendable {
    case screenRecording, accessibility, automation, microphone, speechRecognition

    var id: String { rawValue }

    var title: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .automation: "Automation"
        case .microphone: "Microphone"
        case .speechRecognition: "Speech Recognition"
        }
    }

    var detail: String {
        switch self {
        case .screenRecording: "Screenshots of the screen and other apps' windows."
        case .accessibility: "Clicking, typing and reading other apps' controls."
        case .automation: "Scripting other apps (Apple Events), such as System Events and Terminal."
        case .microphone: "Hearing you for voice input (⇧⌘S)."
        case .speechRecognition: "Turning what you say into text, on this Mac or with Apple's servers."
        }
    }

    var systemImage: String {
        switch self {
        case .screenRecording: "rectangle.dashed.badge.record"
        case .accessibility: "accessibility"
        case .automation: "gearshape.2"
        case .microphone: "mic"
        case .speechRecognition: "waveform"
        }
    }

    /// The service name `tccutil` knows it by.
    var tccService: String {
        switch self {
        case .screenRecording: "ScreenCapture"
        case .accessibility: "Accessibility"
        case .automation: "AppleEvents"
        case .microphone: "Microphone"
        case .speechRecognition: "SpeechRecognition"
        }
    }

    /// The pane of System Settings ▸ Privacy & Security it lives in.
    var settingsAnchor: String {
        switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .automation: "Privacy_Automation"
        case .microphone: "Privacy_Microphone"
        case .speechRecognition: "Privacy_SpeechRecognition"
        }
    }

    /// Whether the app can show macOS's own prompt for it now (the others are granted in System Settings).
    var askableInApp: Bool { self == .microphone || self == .speechRecognition }

    /// The pane's address, newest form first; the older form opens it on systems before Ventura.
    var settingsURLs: [URL] {
        [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?\(settingsAnchor)",
            "x-apple.systempreferences:com.apple.preference.security?\(settingsAnchor)",
        ].compactMap(URL.init(string:))
    }
}

/// Where a permission stands for this build.
enum PermissionState: Equatable, Sendable {
    case granted, denied, notDetermined, unknown

    var label: String {
        switch self {
        case .granted: "Allowed"
        case .denied: "Not allowed"
        case .notDetermined: "Not asked yet"
        case .unknown: "Unknown"
        }
    }

    var tint: Color {
        switch self {
        case .granted: .green
        case .denied: .red
        case .notDetermined: .orange
        case .unknown: .secondary
        }
    }
}

@MainActor
@Observable
final class PermissionsCenter {
    static let shared = PermissionsCenter()

    private(set) var states: [PrivacyPermission: PermissionState] = [:]
    private(set) var resetting = false
    /// Set when tccutil refused: the Terminal command to run by hand.
    var manualCommand: String?
    /// Set when the reset worked but this copy can't reopen itself (not running from an .app).
    var relaunchByHand = false

    /// The UserDefaults key the reset leaves for the next launch.
    nonisolated static let requestOnLaunchKey = "Vision.permissions.requestOnLaunch"

    nonisolated static var bundleID: String { Bundle.main.bundleIdentifier ?? AppIdentity.bundleIdentifier }

    // MARK: Reading

    /// Read every permission's state. Off the main thread: the Automation
    /// check talks to the Apple Events daemon and can take a moment.
    func refresh() async {
        let read = await Task.detached(priority: .userInitiated) { () -> [PrivacyPermission: PermissionState] in
            [
                .screenRecording: CGPreflightScreenCaptureAccess() ? .granted : .denied,
                .accessibility: AXIsProcessTrusted() ? .granted : .denied,
                .automation: Self.automationState(),
                .microphone: Self.state(of: AVCaptureDevice.authorizationStatus(for: .audio)),
                .speechRecognition: Self.state(of: SFSpeechRecognizer.authorizationStatus()),
            ]
        }.value
        states = read
    }

    nonisolated static func state(of status: AVAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .granted
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    nonisolated static func state(of status: SFSpeechRecognizerAuthorizationStatus) -> PermissionState {
        switch status {
        case .authorized: .granted
        case .denied, .restricted: .denied
        case .notDetermined: .notDetermined
        @unknown default: .unknown
        }
    }

    /// Show macOS's prompt for the Microphone or Speech Recognition (both, as voice input needs both), then read
    /// the states again.
    func ask(_ permission: PrivacyPermission) async {
        guard permission.askableInApp else { return }
        _ = await DictationController.authorize()
        await refresh()
    }

    /// Automation is granted per target app; System Events (or Finder, which
    /// is always running) stands in for "can this app send Apple Events".
    nonisolated static func automationState() -> PermissionState {
        for target in ["com.apple.systemevents", "com.apple.finder"] {
            let status = probeAutomation(of: target, ask: false)
            switch status {
            case 0: return .granted                    // noErr
            case -1743: return .denied                 // errAEEventNotPermitted
            case -1744: return .notDetermined          // errAEEventWouldRequireUserConsent
            default: continue                          // procNotFound (-600): not running; try the next
            }
        }
        return .unknown
    }

    nonisolated private static func probeAutomation(of bundleID: String, ask: Bool) -> OSStatus {
        var target = AEAddressDesc()
        let created: OSErr = bundleID.withCString { pointer in
            AECreateDesc(DescType(typeApplicationBundleID), pointer, strlen(pointer), &target)
        }
        guard created == noErr else { return OSStatus(created) }
        defer { AEDisposeDesc(&target) }
        return AEDeterminePermissionToAutomateTarget(&target, AEEventClass(typeWildCard), AEEventID(typeWildCard), ask)
    }

    // MARK: Opening System Settings

    static func openSettings(for permission: PrivacyPermission) {
        for url in permission.settingsURLs where NSWorkspace.shared.open(url) { return }
    }

    // MARK: Reset & re-request

    /// tccutil's arguments to forget one service's grant for this app.
    nonisolated static func tccArguments(_ permission: PrivacyPermission, bundleID: String) -> [String] {
        ["reset", permission.tccService, bundleID]
    }

    /// The same reset, as one line to paste into Terminal.
    nonisolated static func manualResetCommand(bundleID: String) -> String {
        PrivacyPermission.allCases
            .map { (["/usr/bin/tccutil"] + tccArguments($0, bundleID: bundleID)).joined(separator: " ") }
            .joined(separator: " && ")
    }

    /// Forget this app's grants, leave a note for the next launch to ask
    /// again, and reopen the app. tccutil runs off the main thread.
    func resetAndRequest() async {
        guard !resetting else { return }
        resetting = true
        defer { resetting = false }
        let bundleID = Self.bundleID
        let failures = await Task.detached(priority: .userInitiated) { () -> [String] in
            PrivacyPermission.allCases.compactMap { permission in
                let result = Self.run("/usr/bin/tccutil", Self.tccArguments(permission, bundleID: bundleID))
                return result.code == 0 ? nil : "\(permission.tccService): \(result.output)"
            }
        }.value
        guard failures.isEmpty else {
            manualCommand = Self.manualResetCommand(bundleID: bundleID)
            return
        }
        UserDefaults.standard.set(true, forKey: Self.requestOnLaunchKey)
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else {
            // `swift run` and the like: there's no app to reopen.
            relaunchByHand = true
            return
        }
        // The relauncher starts only once the quit is certain (`relaunchIfPending`, from applicationWillTerminate):
        // a quit called off over unsaved editor changes must not leave a second copy running beside this one.
        Self.pendingRelaunchPath = bundlePath
        NSApp.terminate(nil)
        // Still here: the quit was called off.
        Self.pendingRelaunchPath = nil
        relaunchByHand = true
    }

    /// The app to reopen once this one has quit, set by `resetAndRequest` just before it quits.
    static var pendingRelaunchPath: String?

    /// The app is quitting: start the relauncher a reset asked for. Returns whether it started.
    @discardableResult
    static func relaunchIfPending() -> Bool {
        guard let bundlePath = pendingRelaunchPath else { return false }
        pendingRelaunchPath = nil
        return launchDetached("/bin/sh", ["-c", "sleep 0.7; /usr/bin/open -n \"$0\"", bundlePath])
    }

    /// At launch: if the last run reset the permissions, ask for them once now.
    static func requestAfterRelaunchIfNeeded(defaults: UserDefaults = .standard) {
        guard consumeRequestFlag(defaults: defaults) else { return }
        // Give the window a moment, so the prompts land over the app rather than before it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            _ = CGRequestScreenCaptureAccess()
            // kAXTrustedCheckOptionPrompt's value; the global itself isn't concurrency-safe to read.
            _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        }
    }

    /// True once after a reset asked for it; clears the note.
    nonisolated static func consumeRequestFlag(defaults: UserDefaults) -> Bool {
        guard defaults.bool(forKey: requestOnLaunchKey) else { return false }
        defaults.removeObject(forKey: requestOnLaunchKey)
        return true
    }

    // MARK: Processes

    nonisolated private static func run(_ path: String, _ arguments: [String]) -> (code: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            return (127, error.localizedDescription)
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Start a process that outlives this one (the relauncher).
    nonisolated private static func launchDetached(_ path: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            return true
        } catch {
            return false
        }
    }
}

// MARK: - Settings ▸ Computer

/// The Computer tab of Settings: what the computer-use tools are allowed to do.
struct ComputerSettings: View {
    var body: some View {
        Form {
            PermissionsSection()
        }
        .formStyle(.grouped)
    }
}

/// Each permission with its state, a way into System Settings, and the reset.
struct PermissionsSection: View {
    @State private var center = PermissionsCenter.shared
    @State private var confirmReset = false

    var body: some View {
        Section {
            ForEach(PrivacyPermission.allCases) { permission in
                let state = center.states[permission] ?? .unknown
                HStack(alignment: .center, spacing: 10) {
                    Circle()
                        .fill(state.tint)
                        .frame(width: 8, height: 8)
                        .help(state.label)
                    Image(systemName: permission.systemImage)
                        .frame(width: 18)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(permission.title)
                            Text(state.label).font(.caption).foregroundStyle(state.tint)
                        }
                        Text(permission.detail).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if permission.askableInApp, state == .notDetermined {
                        Button("Ask Now") { Task { await center.ask(permission) } }
                            .controlSize(.small)
                    }
                    Button("Open System Settings") { PermissionsCenter.openSettings(for: permission) }
                        .controlSize(.small)
                }
            }
            HStack {
                Button(center.resetting ? "Resetting…" : "Reset & Re-request…") { confirmReset = true }
                    .disabled(center.resetting)
                Button("Check Again") { Task { await center.refresh() } }
                Spacer()
            }
        } header: {
            Text("Permissions")
        } footer: {
            Text("macOS ties these to the app's signature, so after reinstalling a build System Settings can show \(AppIdentity.name) as allowed while the new copy is refused. Reset & Re-request clears \(AppIdentity.name)'s entries with tccutil, reopens it, and lets macOS ask again.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .task { await center.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await center.refresh() }
        }
        .confirmationDialog("Reset \(AppIdentity.name)'s permissions?", isPresented: $confirmReset) {
            Button("Reset and Reopen") { Task { await center.resetAndRequest() } }
        } message: {
            Text("Screen Recording, Accessibility, Automation, the Microphone and Speech Recognition are cleared for \(AppIdentity.name), which then quits and reopens. macOS asks for Screen Recording and Accessibility again right away; Automation asks the next time an app is scripted, and the Microphone and Speech Recognition the next time you use voice input.")
        }
        .alert("Couldn't reset the permissions", isPresented: Binding(
            get: { center.manualCommand != nil }, set: { if !$0 { center.manualCommand = nil } })) {
            Button("Copy Command") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(center.manualCommand ?? "", forType: .string)
                center.manualCommand = nil
            }
            Button("OK", role: .cancel) { center.manualCommand = nil }
        } message: {
            Text("tccutil refused. Run this in Terminal, then quit and reopen \(AppIdentity.name):\n\n\(center.manualCommand ?? "")")
        }
        .alert("Permissions reset", isPresented: $center.relaunchByHand) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Quit \(AppIdentity.name) and open it again; it will ask for Screen Recording and Accessibility when it starts.")
        }
    }
}
