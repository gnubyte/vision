import XCTest
@testable import VisionHarnessCore

/// Finding the phone apps in a workspace, and what the prompt then says about testing on a device.
final class MobileProjectTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("mobile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
    }

    /// Write files under `folder` (relative paths, folders made as needed).
    private func write(_ files: [String: String], in folder: URL? = nil) throws {
        let base = folder ?? root!
        for (path, text) in files {
            let url = base.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    private func only() throws -> MobileProject {
        let found = MobileProjects.detect(root)
        XCTAssertEqual(found.count, 1, "\(found)")
        return try XCTUnwrap(found.first)
    }

    static let pbxproj = """
        buildSettings = {
            INFOPLIST_FILE = Runner/Info.plist;
            PRODUCT_BUNDLE_IDENTIFIER = "$(PRODUCT_BUNDLE_IDENTIFIER_BASE)";
        };
        buildSettings = {
            PRODUCT_BUNDLE_IDENTIFIER = com.example.todo.RunnerTests;
        };
        buildSettings = {
            PRODUCT_BUNDLE_IDENTIFIER = com.example.todo;
        };
        """

    // MARK: Kinds

    func testAFlutterApp() throws {
        try write([
            "pubspec.yaml": "name: todo\ndependencies:\n  flutter:\n    sdk: flutter\n",
            "android/app/build.gradle": "android {\n    defaultConfig {\n        applicationId \"com.example.todo\"\n        applicationIdSuffix \".debug\"\n    }\n}\n",
            "ios/Runner.xcodeproj/project.pbxproj": Self.pbxproj,
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .flutter)
        XCTAssertEqual(project.folder, "")
        XCTAssertEqual(project.appID, "com.example.todo")
        XCTAssertEqual(project.bundleID, "com.example.todo", "the app's, not its tests' or a variable")
        XCTAssertEqual(project.androidBuild, "flutter build apk --debug")
        XCTAssertEqual(project.apk, "build/app/outputs/flutter-apk/app-debug.apk")
        XCTAssertEqual(project.iosBuild, "flutter build ios --simulator --debug")
        XCTAssertEqual(project.app, "build/ios/iphonesimulator/Runner.app")
        XCTAssertTrue(project.runsOnAndroid)
        XCTAssertTrue(project.runsOnIOS)
    }

    func testAnAndroidStudioProject() throws {
        try write([
            "settings.gradle.kts": "rootProject.name = \"Notes\"\ninclude(\":app\")\n",
            "build.gradle.kts": "plugins {\n    alias(libs.plugins.android.application) apply false\n}\n",
            "gradlew": "#!/bin/sh\n",
            "app/build.gradle.kts": "plugins {\n    id(\"com.android.application\")\n}\nandroid {\n    namespace = \"com.example.notes.app\"\n    defaultConfig {\n        applicationId = \"com.example.notes\"\n    }\n}\n",
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .android)
        XCTAssertEqual(project.appID, "com.example.notes", "applicationId before namespace")
        XCTAssertEqual(project.androidBuild, "./gradlew :app:assembleDebug")
        XCTAssertEqual(project.apk, "app/build/outputs/apk/debug/app-debug.apk")
        XCTAssertFalse(project.runsOnIOS)
    }

    func testAKotlinMultiplatformAppWithItsIOSSide() throws {
        try write([
            "settings.gradle.kts": "include(\":composeApp\")\n",
            "build.gradle.kts": "plugins {\n    alias(libs.plugins.kotlinMultiplatform) apply false\n}\n",
            "composeApp/build.gradle.kts": "plugins {\n    alias(libs.plugins.kotlinMultiplatform)\n    alias(libs.plugins.androidApplication)\n}\nandroid {\n    namespace = \"org.example.kmp\"\n}\n",
            "iosApp/iosApp.xcodeproj/project.pbxproj": "PRODUCT_BUNDLE_IDENTIFIER = org.example.kmp.iosApp;\n",
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .kotlinMultiplatform)
        XCTAssertEqual(project.appID, "org.example.kmp")
        XCTAssertEqual(project.androidBuild, "gradle :composeApp:assembleDebug")
        XCTAssertEqual(project.bundleID, "org.example.kmp.iosApp")
        XCTAssertTrue(project.iosBuild?.contains("-project iosApp/iosApp.xcodeproj -scheme iosApp -sdk iphonesimulator") == true,
                      project.iosBuild ?? "nil")
    }

    func testAnExpoApp() throws {
        try write([
            "package.json": #"{"name":"shop","dependencies":{"expo":"~52.0.0","react-native":"0.76.0"}}"#,
            "app.json": #"{"expo":{"name":"Shop","android":{"package":"com.example.shop"},"ios":{"bundleIdentifier":"com.example.Shop"}}}"#,
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .expo)
        XCTAssertEqual(project.appID, "com.example.shop")
        XCTAssertEqual(project.bundleID, "com.example.Shop")
        XCTAssertTrue(project.androidBuild?.hasPrefix("npx expo run:android") == true)
        XCTAssertTrue(project.iosBuild?.hasPrefix("npx expo run:ios") == true)
    }

    func testACapacitorApp() throws {
        try write([
            "package.json": #"{"dependencies":{"@capacitor/core":"^6.0.0","@capacitor/ios":"^6.0.0"},"devDependencies":{"@capacitor/cli":"^6.0.0"}}"#,
            "capacitor.config.ts": "const config: CapacitorConfig = {\n  appId: 'com.example.cap',\n  appName: 'Cap',\n};\n",
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .capacitor)
        XCTAssertEqual(project.appID, "com.example.cap")
        XCTAssertEqual(project.bundleID, "com.example.cap")
        XCTAssertEqual(project.apk, "android/app/build/outputs/apk/debug/app-debug.apk")
        XCTAssertTrue(project.iosBuild?.contains("npx cap sync ios") == true)
        XCTAssertEqual(project.app, "ios/DerivedData/Build/Products/Debug-iphonesimulator/App.app")
    }

    func testAReactNativeApp() throws {
        try write([
            "package.json": #"{"dependencies":{"react":"18.3.1","react-native":"0.76.0"}}"#,
            "android/app/build.gradle": "android {\n    defaultConfig {\n        applicationId 'com.rnapp'\n    }\n}\n",
            "ios/Podfile": "platform :ios, '15.0'\n",
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .reactNative)
        XCTAssertEqual(project.appID, "com.rnapp")
        XCTAssertTrue(project.iosBuild?.contains("npx react-native run-ios") == true)
    }

    func testAMAUIApp() throws {
        try write([
            "Shop.csproj": """
            <Project Sdk="Microsoft.NET.Sdk">
              <PropertyGroup>
                <TargetFrameworks>net9.0-android;net9.0-ios;net9.0-maccatalyst</TargetFrameworks>
                <ApplicationId>com.companyname.shop</ApplicationId>
              </PropertyGroup>
            </Project>
            """,
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .maui)
        XCTAssertEqual(project.appID, "com.companyname.shop")
        XCTAssertEqual(project.androidBuild, "dotnet build -f net9.0-android")
        XCTAssertEqual(project.apk, "bin/Debug/net9.0-android/com.companyname.shop-Signed.apk")
        XCTAssertTrue(project.iosBuild?.hasPrefix("dotnet build -f net9.0-ios") == true, project.iosBuild ?? "nil")
    }

    func testAnXcodeProjectAndItsPodsWorkspace() throws {
        try write([
            "MyApp.xcodeproj/project.pbxproj": "PRODUCT_BUNDLE_IDENTIFIER = com.example.MyAppTests;\nPRODUCT_BUNDLE_IDENTIFIER = com.example.MyApp;\n",
            "MyApp.xcworkspace/contents.xcworkspacedata": "<Workspace version = \"1.0\"></Workspace>\n",
        ])
        let project = try only()
        XCTAssertEqual(project.kind, .ios)
        XCTAssertEqual(project.bundleID, "com.example.MyApp")
        XCTAssertEqual(project.iosBuild, "xcodebuild -workspace MyApp.xcworkspace -scheme MyApp -sdk iphonesimulator -configuration Debug -derivedDataPath build/DerivedData build (xcodebuild -list shows the schemes)")
        XCTAssertEqual(project.app, "build/DerivedData/Build/Products/Debug-iphonesimulator/MyApp.app")
        XCTAssertFalse(project.runsOnAndroid)
        XCTAssertTrue(project.runsOnIOS)
    }

    func testAnXcodeGenProjectInAFolder() throws {
        try write(["iOS/project.yml": "name: Vision\noptions:\n  bundleIdPrefix: dev.vision\ntargets:\n  Vision:\n    type: application\n    platform: iOS\n"])
        try write(["Package.swift": "// swift-tools-version: 6.0\nlet package = Package(name: \"Lib\", platforms: [.macOS(.v14)])\n"])
        let project = try only()
        XCTAssertEqual(project.kind, .ios)
        XCTAssertEqual(project.folder, "iOS")
        XCTAssertEqual(project.iosBuild, "in iOS: xcodegen generate, then xcodebuild -project Vision.xcodeproj -scheme Vision -sdk iphonesimulator -configuration Debug -derivedDataPath build/DerivedData build")
        XCTAssertEqual(project.app, "iOS/build/DerivedData/Build/Products/Debug-iphonesimulator/Vision.app")
    }

    func testIrisAppsAreFiles() throws {
        try write(["todo.iris": "app Todo\n", "notes/notes.iris": "app Notes\n"])
        let found = MobileProjects.detect(root)
        XCTAssertEqual(found.map(\.kind), [.iris, .iris])
        XCTAssertEqual(found.map(\.folder), ["", "notes"])
        XCTAssertEqual(found[0].appID, "dev.iris.app")
        XCTAssertEqual(found[1].apk, "notes/dist/app.apk")
        XCTAssertTrue(found[1].androidBuild?.hasPrefix("in notes: iris build app.iris") == true)
    }

    func testAppsInSubfoldersButNotInDependencies() throws {
        try write(["mobile/pubspec.yaml": "dependencies:\n  flutter:\n    sdk: flutter\n",
                   "server/main.go": "package main\n",
                   "node_modules/some-lib/package.json": #"{"dependencies":{"react-native":"0.76.0"}}"#,
                   "node_modules/package.json": #"{"dependencies":{"react-native":"0.76.0"}}"#])
        let project = try only()
        XCTAssertEqual(project.kind, .flutter)
        XCTAssertEqual(project.folder, "mobile")
        XCTAssertEqual(project.androidBuild, "in mobile: flutter build apk --debug")
        XCTAssertEqual(project.apk, "mobile/build/app/outputs/flutter-apk/app-debug.apk")
        XCTAssertNil(project.iosBuild, "no ios folder")
    }

    func testNothingMobileIsNothing() throws {
        try write(["README.md": "hello\n", "src/main.swift": "print(1)\n", "package.json": #"{"dependencies":{"react":"18.3.1"}}"#])
        XCTAssertTrue(MobileProjects.detect(root).isEmpty)
        XCTAssertTrue(MobileProjects.detect(root.appendingPathComponent("missing")).isEmpty)
        XCTAssertNil(DeviceRules.block(for: []))
    }

    // MARK: Reading the files

    func testQuotedValues() {
        XCTAssertEqual(MobileProjects.quotedValue(after: "applicationId", in: "  applicationId = \"com.a.b\"\n"), "com.a.b")
        XCTAssertEqual(MobileProjects.quotedValue(after: "applicationId", in: "applicationId 'com.a.b'"), "com.a.b")
        XCTAssertNil(MobileProjects.quotedValue(after: "applicationId", in: "applicationId = flavor.id"))
        XCTAssertNil(MobileProjects.quotedValue(after: "applicationId", in: "applicationIdSuffix \".debug\""))
        XCTAssertEqual(MobileProjects.manifestPackage(#"<manifest xmlns:android="x" package="com.old.style">"#), "com.old.style")
        XCTAssertEqual(MobileProjects.framework(in: "<TargetFramework>net8.0-android</TargetFramework>", suffix: "-android"), "net8.0-android")
        XCTAssertNil(MobileProjects.framework(in: "<TargetFramework>net8.0</TargetFramework>", suffix: "-android"))
    }

    // MARK: The prompt

    func testThePromptSaysHowToBuildAndTestEachApp() {
        let flutter = MobileProject(kind: .flutter, folder: "", appID: "com.example.todo",
                                    androidBuild: "flutter build apk --debug", apk: "build/app/outputs/flutter-apk/app-debug.apk",
                                    bundleID: "com.example.todo", iosBuild: "flutter build ios --simulator --debug",
                                    app: "build/ios/iphonesimulator/Runner.app")
        XCTAssertEqual(DeviceRules.describe(flutter),
                       "This workspace is a Flutter app (app id com.example.todo). Build it for Android: flutter build apk --debug, which writes build/app/outputs/flutter-apk/app-debug.apk. For the iOS Simulator: flutter build ios --simulator --debug, which writes build/ios/iphonesimulator/Runner.app.")

        let expo = MobileProject(kind: .expo, folder: "app", appID: "com.example.shop", androidBuild: "in app: npx expo run:android",
                                 bundleID: "com.example.Shop", iosBuild: "in app: npx expo run:ios")
        XCTAssertEqual(DeviceRules.describe(expo),
                       "app is an Expo (React Native) app (Android app id com.example.shop, iOS bundle id com.example.Shop). Build it for Android: in app: npx expo run:android. For the iOS Simulator: in app: npx expo run:ios.")

        let ios = MobileProject(kind: .ios, folder: "")
        XCTAssertEqual(DeviceRules.describe(ios), "This workspace is an iOS app. Build it for the iOS Simulator with xcodebuild -sdk iphonesimulator.")

        let iris = MobileProject(kind: .iris, folder: "", appID: "dev.iris.app", androidBuild: "iris build", apk: "dist/app.apk")
        XCTAssertTrue(DeviceRules.describe(iris).hasSuffix("(Its iOS shell has never been built: test it on Android.)"))

        let block = DeviceRules.block(for: [flutter, expo, ios, iris])
        let lines = block?.components(separatedBy: "\n") ?? []
        XCTAssertEqual(lines.first, "--- Testing on a device ---")
        XCTAssertEqual(lines.filter { $0.hasPrefix("- This workspace") || $0.hasPrefix("- app is") }.count, 3, "at most three apps")
        XCTAssertTrue(block?.contains("device_logs") == true)
        XCTAssertTrue(block?.hasSuffix("If you could not run it there, say so.") == true, block ?? "nil")
    }
}
