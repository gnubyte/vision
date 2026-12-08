import Foundation

// MARK: - Phone apps in a workspace, and what the prompt says about testing them
//
// Vision for Windows finds the same kinds (Android, Flutter, React Native and Expo, Capacitor and Ionic, Kotlin
// Multiplatform, .NET MAUI, Iris, iOS) and says the same about testing them, for Android; on a Mac the iOS Simulator is
// there too, so each project also says how to build it for the simulator when it has an iOS side.

public enum MobileKind: String, Sendable, Equatable {
    case android, flutter, reactNative, expo, capacitor, kotlinMultiplatform, maui, iris, ios
}

/// A phone app in the workspace: what kind, where (relative to the workspace, "" for the workspace itself), its app
/// ids when the project says them, and how to build it for Android and for the iOS Simulator.
public struct MobileProject: Sendable, Equatable {
    public var kind: MobileKind
    public var folder: String
    /// The Android application id.
    public var appID: String?
    public var androidBuild: String?
    /// The APK the Android build writes.
    public var apk: String?
    /// The iOS bundle id.
    public var bundleID: String?
    public var iosBuild: String?
    /// The .app the simulator build writes.
    public var app: String?

    public init(kind: MobileKind, folder: String, appID: String? = nil, androidBuild: String? = nil, apk: String? = nil,
                bundleID: String? = nil, iosBuild: String? = nil, app: String? = nil) {
        self.kind = kind
        self.folder = folder
        self.appID = appID
        self.androidBuild = androidBuild
        self.apk = apk
        self.bundleID = bundleID
        self.iosBuild = iosBuild
        self.app = app
    }

    public var name: String {
        switch kind {
        case .android: return "Android app"
        case .flutter: return "Flutter app"
        case .reactNative: return "React Native app"
        case .expo: return "Expo (React Native) app"
        case .capacitor: return "Capacitor app"
        case .kotlinMultiplatform: return "Kotlin Multiplatform app"
        case .maui: return ".NET MAUI app"
        case .iris: return "Iris app"
        case .ios: return "iOS app"
        }
    }

    /// It runs on Android (every kind but a plain iOS project).
    public var runsOnAndroid: Bool { kind != .ios }
    /// It has an iOS side that can be built for the simulator here.
    public var runsOnIOS: Bool { kind == .ios || iosBuild != nil }
}

public enum MobileProjects {
    static let skipped: Set<String> = ["node_modules", "build", "dist", "out", "bin", "obj", "target", "pods",
                                       "deriveddata", "vendor", "venv"]

    /// The phone apps in a workspace: the workspace itself when it is one (its folders are then its parts, like a
    /// Flutter app's android and ios shells, not more apps — except for Iris, whose apps are files), else the folders
    /// directly in it. Reads only small, well-known files: it runs when a chat starts.
    public static func detect(_ workspace: URL) -> [MobileProject] {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: workspace.path, isDirectory: &isFolder), isFolder.boolValue else { return [] }
        var found: [MobileProject] = []
        if let root = probe(workspace, folder: workspace) {
            found.append(root)
            if root.kind != .iris { return found }
        }
        for folder in subfolders(workspace) {
            if let project = probe(workspace, folder: folder) { found.append(project) }
        }
        return found
    }

    static func subfolders(_ folder: URL) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names
            .filter { !$0.hasPrefix(".") && !skipped.contains($0.lowercased()) }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { folder.appendingPathComponent($0, isDirectory: true) }
            .filter { isDirectory($0) }
            .prefix(60)
            .map { $0 }
    }

    static func probe(_ workspace: URL, folder: URL) -> MobileProject? {
        let relative = folder.standardizedFileURL.path == workspace.standardizedFileURL.path ? "" : folder.lastPathComponent
        let inFolder = relative.isEmpty ? "" : "in \(relative): "
        let hasIOS = isDirectory(folder.appendingPathComponent("ios"))

        if let pubspec = read(folder, "pubspec.yaml"), isFlutter(pubspec) {
            return MobileProject(kind: .flutter, folder: relative,
                                 appID: gradleAppID(folder.appendingPathComponent("android/app")),
                                 androidBuild: inFolder + "flutter build apk --debug",
                                 apk: join(relative, "build/app/outputs/flutter-apk/app-debug.apk"),
                                 bundleID: hasIOS ? xcodeBundleID(folder.appendingPathComponent("ios/Runner.xcodeproj")) : nil,
                                 iosBuild: hasIOS ? inFolder + "flutter build ios --simulator --debug" : nil,
                                 app: hasIOS ? join(relative, "build/ios/iphonesimulator/Runner.app") : nil)
        }

        if let package = read(folder, "package.json") {
            let dependencies = self.dependencies(package)
            if dependencies.contains("expo") {
                return MobileProject(kind: .expo, folder: relative,
                                     appID: expoID(folder, platform: "android", key: "package")
                                        ?? gradleAppID(folder.appendingPathComponent("android/app")),
                                     androidBuild: inFolder + "npx expo run:android (start it with process_start: it keeps the Metro bundler running)",
                                     bundleID: expoID(folder, platform: "ios", key: "bundleIdentifier"),
                                     iosBuild: inFolder + "npx expo run:ios (start it with process_start: it keeps the Metro bundler running)")
            }
            if dependencies.contains("@capacitor/core") || capacitorConfig(folder) != nil {
                let id = capacitorAppID(folder)
                let ios = hasIOS || dependencies.contains("@capacitor/ios")
                return MobileProject(kind: .capacitor, folder: relative, appID: id,
                                     androidBuild: inFolder + "npm run build, npx cap sync android, then in android: ./gradlew assembleDebug",
                                     apk: join(relative, "android/app/build/outputs/apk/debug/app-debug.apk"),
                                     bundleID: ios ? id : nil,
                                     iosBuild: ios ? inFolder + "npm run build, npx cap sync ios, then xcodebuild -workspace ios/App/App.xcworkspace -scheme App -sdk iphonesimulator -configuration Debug -derivedDataPath ios/DerivedData build" : nil,
                                     app: ios ? join(relative, "ios/DerivedData/Build/Products/Debug-iphonesimulator/App.app") : nil)
            }
            if dependencies.contains("react-native") {
                return MobileProject(kind: .reactNative, folder: relative,
                                     appID: gradleAppID(folder.appendingPathComponent("android/app")),
                                     androidBuild: inFolder + "npx react-native run-android (with the Metro bundler running: npx react-native start, as a background process)",
                                     iosBuild: hasIOS ? inFolder + "npx react-native run-ios (with the Metro bundler running), after pod install in ios" : nil)
            }
        }

        if let maui = mauiFramework(folder) {
            return MobileProject(kind: .maui, folder: relative, appID: maui.appID,
                                 androidBuild: inFolder + "dotnet build -f \(maui.android)",
                                 apk: join(relative, "bin/Debug/\(maui.android)/\(maui.appID ?? "<app id>")-Signed.apk"),
                                 bundleID: maui.ios == nil ? nil : maui.appID,
                                 iosBuild: maui.ios.map { inFolder + "dotnet build -f \($0) (the .app is under bin/Debug/\($0)/iossimulator-arm64)" })
        }

        if let module = androidModule(folder) {
            let multiplatform = (read(folder, "build.gradle.kts") ?? "").lowercased().contains("multiplatform")
                || (read(folder.appendingPathComponent(module), "build.gradle.kts") ?? "").lowercased().contains("multiplatform")
            let runner = FileManager.default.fileExists(atPath: folder.appendingPathComponent("gradlew").path) ? "./gradlew" : "gradle"
            let apk = module == "." ? "build/outputs/apk/debug/\(folder.lastPathComponent)-debug.apk"
                : "\(module)/build/outputs/apk/debug/\(module)-debug.apk"
            let task = module == "." ? "assembleDebug" : ":\(module):assembleDebug"
            var project = MobileProject(kind: multiplatform ? .kotlinMultiplatform : .android, folder: relative,
                                        appID: gradleAppID(module == "." ? folder : folder.appendingPathComponent(module)),
                                        androidBuild: inFolder + "\(runner) \(task)", apk: join(relative, apk))
            // A Kotlin Multiplatform app's iOS side, as the wizard makes it.
            let iosApp = folder.appendingPathComponent("iosApp/iosApp.xcodeproj")
            if multiplatform, isDirectory(iosApp) {
                project.bundleID = xcodeBundleID(iosApp)
                project.iosBuild = inFolder + "xcodebuild -project iosApp/iosApp.xcodeproj -scheme iosApp -sdk iphonesimulator -configuration Debug -derivedDataPath build/ios build (the .app is in build/ios/Build/Products/Debug-iphonesimulator)"
            }
            return project
        }

        if !files(folder, ext: "iris").isEmpty {
            return MobileProject(kind: .iris, folder: relative, appID: "dev.iris.app",
                                 androidBuild: inFolder + "iris build app.iris --target web -o dist/app.html, then the Iris folder's mobile/android/build.ps1 -Html dist/app.html -Out dist/app.apk (PowerShell: pwsh)",
                                 apk: join(relative, "dist/app.apk"))
        }

        if let manifest = read(folder, "AndroidManifest.xml") {
            return MobileProject(kind: .android, folder: relative, appID: manifestPackage(manifest))
        }

        if let ios = iosProject(folder, relative: relative, inFolder: inFolder) { return ios }
        return nil
    }

    /// A native iOS app: an Xcode project or workspace, an XcodeGen project.yml, or a Swift package for iOS.
    static func iosProject(_ folder: URL, relative: String, inFolder: String) -> MobileProject? {
        let workspaces = folders(folder, ext: "xcworkspace")
        let projects = folders(folder, ext: "xcodeproj")
        if let project = projects.first ?? workspaces.first {
            let name = project.deletingPathExtension().lastPathComponent
            let flag = project.pathExtension == "xcworkspace" ? "-workspace" : "-project"
            // A CocoaPods workspace builds the app with its pods: prefer it to the project.
            let chosen = workspaces.first(where: { $0.deletingPathExtension().lastPathComponent == name }) ?? project
            let chosenFlag = chosen.pathExtension == "xcworkspace" ? "-workspace" : flag
            let bundle = projects.first.flatMap { xcodeBundleID($0) }
            return MobileProject(kind: .ios, folder: relative, bundleID: bundle,
                                 iosBuild: inFolder + "xcodebuild \(chosenFlag) \(chosen.lastPathComponent) -scheme \(name) -sdk iphonesimulator -configuration Debug -derivedDataPath build/DerivedData build (xcodebuild -list shows the schemes)",
                                 app: join(relative, "build/DerivedData/Build/Products/Debug-iphonesimulator/\(name).app"))
        }
        if let spec = read(folder, "project.yml"), spec.contains("iOS") {
            let name = yamlName(spec) ?? folder.lastPathComponent
            return MobileProject(kind: .ios, folder: relative,
                                 iosBuild: inFolder + "xcodegen generate, then xcodebuild -project \(name).xcodeproj -scheme \(name) -sdk iphonesimulator -configuration Debug -derivedDataPath build/DerivedData build",
                                 app: join(relative, "build/DerivedData/Build/Products/Debug-iphonesimulator/\(name).app"))
        }
        if let package = read(folder, "Package.swift"), package.contains(".iOS(") {
            return MobileProject(kind: .ios, folder: relative)
        }
        return nil
    }

    // MARK: Reading the projects

    static func isFlutter(_ pubspec: String) -> Bool {
        pubspec.components(separatedBy: .newlines).contains { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            return line == "flutter:" || line.replacingOccurrences(of: " ", with: "") == "sdk:flutter"
        }
    }

    /// The Gradle module that builds an Android app: "app" as Android Studio makes it, any direct subfolder whose
    /// build script applies the Android application plugin (a Kotlin Multiplatform "composeApp"), or the folder itself.
    static func androidModule(_ folder: URL) -> String? {
        let settings = ["settings.gradle", "settings.gradle.kts"].contains {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
        }
        guard settings || isAndroidApp(folder) else { return nil }
        // The modules before the folder itself: a project's own build script names the plugin too ("apply false").
        if isAndroidApp(folder.appendingPathComponent("app")) { return "app" }
        for sub in subfolders(folder) where isAndroidApp(sub) { return sub.lastPathComponent }
        return isAndroidApp(folder) ? "." : nil
    }

    static func isAndroidApp(_ folder: URL) -> Bool {
        guard let script = read(folder, "build.gradle.kts") ?? read(folder, "build.gradle") else { return false }
        return script.contains("com.android.application") || script.contains("android.application")
            || script.contains("androidApplication")
    }

    /// applicationId (else namespace) in a module's build script.
    static func gradleAppID(_ module: URL) -> String? {
        guard let script = read(module, "build.gradle.kts") ?? read(module, "build.gradle") else { return nil }
        return quotedValue(after: "applicationId", in: script) ?? quotedValue(after: "namespace", in: script)
    }

    /// The quoted value that follows `key` (with or without "=") on a line: applicationId "com.example" or
    /// applicationId = "com.example".
    static func quotedValue(after key: String, in text: String) -> String? {
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix(key) else { continue }
            var rest = line.dropFirst(key.count).trimmingCharacters(in: .whitespaces)
            if rest.hasPrefix("=") { rest = rest.dropFirst().trimmingCharacters(in: .whitespaces) }
            guard let quote = rest.first, quote == "\"" || quote == "'" else { continue }
            let body = rest.dropFirst()
            guard let end = body.firstIndex(of: quote) else { continue }
            let value = String(body[..<end])
            if isIdentifier(value) { return value }
        }
        return nil
    }

    static func isIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "_" || $0 == "-") }
    }

    static func manifestPackage(_ manifest: String) -> String? {
        guard let range = manifest.range(of: "package=\"") else { return nil }
        let rest = manifest[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        let value = String(rest[..<end])
        return isIdentifier(value) ? value : nil
    }

    static func dependencies(_ packageJSON: String) -> Set<String> {
        guard let root = try? JSONSerialization.jsonObject(with: Data(packageJSON.utf8)) as? [String: Any] else { return [] }
        var names = Set<String>()
        for group in ["dependencies", "devDependencies"] {
            if let deps = root[group] as? [String: Any] { names.formUnion(deps.keys) }
        }
        return names
    }

    /// expo.android.package or expo.ios.bundleIdentifier in app.json.
    static func expoID(_ folder: URL, platform: String, key: String) -> String? {
        guard let text = read(folder, "app.json"),
              let root = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let expo = root["expo"] as? [String: Any],
              let side = expo[platform] as? [String: Any],
              let value = side[key] as? String, isIdentifier(value) else { return nil }
        return value
    }

    static func capacitorConfig(_ folder: URL) -> String? {
        for name in ["capacitor.config.json", "capacitor.config.ts", "capacitor.config.js"] {
            if let text = read(folder, name) { return text }
        }
        return nil
    }

    /// appId in capacitor.config.* ("appId": "com.example.app", or appId: 'com.example.app').
    static func capacitorAppID(_ folder: URL) -> String? {
        guard let config = capacitorConfig(folder) else { return nil }
        for raw in config.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\"appId\"", with: "appId")
            guard line.hasPrefix("appId") else { continue }
            let rest = line.dropFirst("appId".count).trimmingCharacters(in: .whitespaces)
            guard rest.hasPrefix(":") else { continue }
            let value = rest.dropFirst().trimmingCharacters(in: CharacterSet(charactersIn: " \"',"))
            if isIdentifier(value) { return value }
        }
        return nil
    }

    /// A MAUI project's Android target framework (net9.0-android), its iOS one if it has it, and its ApplicationId.
    static func mauiFramework(_ folder: URL) -> (android: String, ios: String?, appID: String?)? {
        for project in files(folder, ext: "csproj") {
            guard let text = read(folder, project.lastPathComponent),
                  let android = framework(in: text, suffix: "-android") else { continue }
            var id: String?
            if let start = text.range(of: "<ApplicationId>"), let end = text.range(of: "</ApplicationId>"),
               start.upperBound <= end.lowerBound {
                let value = String(text[start.upperBound..<end.lowerBound]).trimmingCharacters(in: .whitespaces)
                if isIdentifier(value) { id = value }
            }
            return (android, framework(in: text, suffix: "-ios"), id)
        }
        return nil
    }

    /// A target framework like "net9.0-android" or "net8.0-ios" named in a project file.
    static func framework(in text: String, suffix: String) -> String? {
        var search = text.startIndex
        while let found = text.range(of: suffix, range: search..<text.endIndex) {
            // Walk back over the "net9.0" part.
            var start = found.lowerBound
            while start > text.startIndex {
                let before = text.index(before: start)
                let c = text[before]
                guard c.isASCII, c.isLetter || c.isNumber || c == "." else { break }
                start = before
            }
            let name = String(text[start..<found.upperBound])
            if name.hasPrefix("net"), name.count > suffix.count + 3 { return name }
            search = found.upperBound
        }
        return nil
    }

    /// The app's PRODUCT_BUNDLE_IDENTIFIER in an Xcode project (the first that isn't a test target's or a variable).
    static func xcodeBundleID(_ project: URL) -> String? {
        guard let text = read(project, "project.pbxproj", limit: 4 * 1024 * 1024) else { return nil }
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("PRODUCT_BUNDLE_IDENTIFIER"), let equals = line.firstIndex(of: "=") else { continue }
            let value = line[line.index(after: equals)...].trimmingCharacters(in: CharacterSet(charactersIn: " \";"))
            if isIdentifier(value), !value.hasSuffix("Tests"), !value.hasSuffix("UITests") { return value }
        }
        return nil
    }

    static func yamlName(_ spec: String) -> String? {
        for raw in spec.components(separatedBy: .newlines) where raw.hasPrefix("name:") {
            let value = raw.dropFirst("name:".count).trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            if isIdentifier(value) { return value }
        }
        return nil
    }

    // MARK: Files

    static func join(_ folder: String, _ path: String) -> String { folder.isEmpty ? path : folder + "/" + path }

    static func isDirectory(_ url: URL) -> Bool {
        var isFolder: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) && isFolder.boolValue
    }

    /// A small text file's contents, or nil (missing, too big or unreadable).
    static func read(_ folder: URL, _ name: String, limit: Int = 512 * 1024) -> String? {
        let url = folder.appendingPathComponent(name)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.intValue, size < limit,
              let data = try? Data(contentsOf: url) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func files(_ folder: URL, ext: String) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { $0.lowercased().hasSuffix("." + ext) }.sorted().prefix(20)
            .map { folder.appendingPathComponent($0) }
            .filter { !isDirectory($0) }
    }

    static func folders(_ folder: URL, ext: String) -> [URL] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return [] }
        return names.filter { $0.lowercased().hasSuffix("." + ext) }.sorted().prefix(5)
            .map { folder.appendingPathComponent($0, isDirectory: true) }
            .filter { isDirectory($0) }
    }
}

// MARK: - The prompt's part about testing on a device

/// Said plainly, like `WorkingRules`: a 30B-class model builds, sees it compile and stops there unless told to run it.
/// Vision for Windows says the same about Android with the same tool names.
public enum DeviceRules {
    public static let header = "--- Testing on a device ---"

    public static let steps = """
        - Check a change on a device, not only by building it. device_list shows the simulators, emulators and phones; \
        device_start starts an iOS simulator or an Android emulator.
        - Install the build with device_install and start it with device_launch, then read device_logs: a crash there means \
        it does not work, whatever the build said.
        - Look with device_screenshot, or device_ui for exact text and [ref=N] numbers to tap; act with device_tap, \
        device_type and device_key; look again after each action.
        - Say it works only after you saw it work on the device. If you could not run it there, say so.
        """

    /// The block, or nil when the workspace has no phone app.
    public static func block(for projects: [MobileProject]) -> String? {
        let shown = projects.prefix(3)
        guard !shown.isEmpty else { return nil }
        var lines = [header]
        lines += shown.map { "- " + describe($0) }
        lines.append(steps)
        return lines.joined(separator: "\n")
    }

    /// "This workspace is a Flutter app (app id com.example.todo). Build it for Android: flutter build apk --debug,
    /// which writes build/app/outputs/flutter-apk/app-debug.apk. For the iOS Simulator: …"
    public static func describe(_ project: MobileProject) -> String {
        let place = project.folder.isEmpty ? "This workspace is" : "\(project.folder) is"
        var text = "\(place) \(article(project.name)) \(project.name)"
        var ids: [String] = []
        if let appID = project.appID { ids.append(project.runsOnIOS && project.bundleID != appID ? "Android app id \(appID)" : "app id \(appID)") }
        if let bundleID = project.bundleID, bundleID != project.appID { ids.append("iOS bundle id \(bundleID)") }
        if !ids.isEmpty { text += " (" + ids.joined(separator: ", ") + ")" }
        text += "."
        if let build = project.androidBuild {
            text += " Build it for Android: \(build)" + (project.apk.map { ", which writes \($0)." } ?? ".")
        }
        if let build = project.iosBuild {
            text += " For the iOS Simulator: \(build)" + (project.app.map { ", which writes \($0)." } ?? ".")
        } else if project.kind == .ios {
            text += " Build it for the iOS Simulator with xcodebuild -sdk iphonesimulator."
        } else if project.kind == .iris {
            text += " (Its iOS shell has never been built: test it on Android.)"
        }
        return text
    }

    static func article(_ name: String) -> String {
        guard let first = name.first else { return "a" }
        return "AEIOU".contains(first.uppercased()) ? "an" : "a"
    }
}
