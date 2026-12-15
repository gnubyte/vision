import XCTest
@testable import VisionMacApp

/// The parts of Settings ▸ Computer ▸ Permissions that don't need macOS to answer: the tccutil commands,
/// the System Settings addresses, and the once-only "ask after relaunch" note.
final class PermissionsCenterTests: XCTestCase {
    func testTccutilResetsEachServiceForTheBundle() {
        XCTAssertEqual(PermissionsCenter.tccArguments(.screenRecording, bundleID: "com.example.app"),
                       ["reset", "ScreenCapture", "com.example.app"])
        XCTAssertEqual(PermissionsCenter.tccArguments(.accessibility, bundleID: "com.example.app"),
                       ["reset", "Accessibility", "com.example.app"])
        XCTAssertEqual(PermissionsCenter.tccArguments(.automation, bundleID: "com.example.app"),
                       ["reset", "AppleEvents", "com.example.app"])
    }

    func testTheManualCommandCoversAllThree() {
        XCTAssertEqual(PermissionsCenter.manualResetCommand(bundleID: "com.example.app"),
                       "/usr/bin/tccutil reset ScreenCapture com.example.app && "
                       + "/usr/bin/tccutil reset Accessibility com.example.app && "
                       + "/usr/bin/tccutil reset AppleEvents com.example.app")
    }

    func testSettingsAddressesTryTheNewPaneThenTheOldOne() {
        let urls = PrivacyPermission.screenRecording.settingsURLs.map(\.absoluteString)
        XCTAssertEqual(urls, [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
        ])
        XCTAssertTrue(PrivacyPermission.accessibility.settingsURLs[0].absoluteString.hasSuffix("Privacy_Accessibility"))
        XCTAssertTrue(PrivacyPermission.automation.settingsURLs[0].absoluteString.hasSuffix("Privacy_Automation"))
    }

    func testTheRelaunchNoteIsReadOnce() throws {
        let suite = "vision-permissions-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        XCTAssertFalse(PermissionsCenter.consumeRequestFlag(defaults: defaults))
        defaults.set(true, forKey: PermissionsCenter.requestOnLaunchKey)
        XCTAssertTrue(PermissionsCenter.consumeRequestFlag(defaults: defaults))
        XCTAssertFalse(PermissionsCenter.consumeRequestFlag(defaults: defaults), "asks once, then clears the note")
    }
}
