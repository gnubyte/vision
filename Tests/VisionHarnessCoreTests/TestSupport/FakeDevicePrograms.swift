import Foundation
@testable import VisionHarnessCore

/// Stands in for xcrun, adb, idb, AXe and sips in the device tests. A test sets the answer to each command line — the
/// program's name and its arguments, joined with spaces ("adb -s emulator-5554 shell input tap 10 20") — and every
/// call is recorded. A command nobody expected fails, so a wrong argument shows up as a failed step.
final class FakeDevicePrograms: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: [DeviceCommandResult]] = [:]
    private var screens: [String: (width: Int, height: Int)] = [:]
    private var calls: [String] = []
    /// The scratch folders handed to hubs (screenshots land there): removed when the fake goes.
    private var scratchFolders: [URL] = []

    deinit {
        for folder in scratchFolders { try? FileManager.default.removeItem(at: folder) }
    }

    /// Answer `command` with these results, one per call; the last one repeats.
    func answer(_ command: String, _ results: DeviceCommandResult...) {
        lock.lock(); defer { lock.unlock() }
        answers[command] = results
    }

    func answer(_ command: String, text: String) {
        answer(command, .text(text))
    }

    /// A command that writes a screenshot to the path it ends with (`simctl io … screenshot --type=png PATH`): it
    /// writes a PNG of this size there.
    func screenshot(_ commandPrefix: String, width: Int, height: Int) {
        lock.lock(); defer { lock.unlock() }
        screens[commandPrefix] = (width, height)
    }

    /// Every command line run so far, in order.
    var commands: [String] {
        lock.lock(); defer { lock.unlock() }
        return calls
    }

    var runner: DeviceCommandRunner {
        { [self] program, arguments, _, _ in
            self.respond(program, arguments)
        }
    }

    func respond(_ program: String, _ arguments: [String]) -> DeviceCommandResult {
        let name = URL(fileURLWithPath: program).lastPathComponent
        if name == "sips" { return shrink(arguments) }
        let command = ([name] + arguments).joined(separator: " ")
        lock.lock()
        calls.append(command)
        var result: DeviceCommandResult?
        if let queue = answers[command], let first = queue.first {
            result = first
            if queue.count > 1 { answers[command] = Array(queue.dropFirst()) }
        }
        let screen = screens.first { command.hasPrefix($0.key) }?.value
        lock.unlock()
        if let screen, let path = arguments.last {
            do {
                try Self.pngHeader(width: screen.width, height: screen.height).write(to: URL(fileURLWithPath: path))
            } catch {
                return DeviceCommandResult(status: 1, error: "couldn't write \(path): \(error)")
            }
            return result ?? .text("")
        }
        return result ?? DeviceCommandResult(status: 1, error: "not expected: \(command)")
    }

    /// `sips -Z LONG IN --out OUT`: OUT gets a PNG header of IN's size scaled to LONG on its long edge.
    private func shrink(_ arguments: [String]) -> DeviceCommandResult {
        guard arguments.count == 5, arguments[0] == "-Z", arguments[3] == "--out", let long = Int(arguments[1]),
              let data = try? Data(contentsOf: URL(fileURLWithPath: arguments[2])),
              let size = DeviceParsers.pngSize(data) else {
            return DeviceCommandResult(status: 1, error: "sips: unexpected \(arguments)")
        }
        let edge = Double(max(size.width, size.height))
        let width = Int((Double(size.width) * Double(long) / edge).rounded())
        let height = Int((Double(size.height) * Double(long) / edge).rounded())
        do {
            try Self.pngHeader(width: width, height: height).write(to: URL(fileURLWithPath: arguments[4]))
        } catch {
            return DeviceCommandResult(status: 1, error: "sips: \(error)")
        }
        lock.lock()
        calls.append("sips -Z \(long)")
        lock.unlock()
        return .text("")
    }

    /// The first bytes of a PNG this size (all `DeviceParsers.pngSize` reads) and its IEND chunk (what
    /// `DeviceParsers.isCompletePNG` looks for at the end).
    static func pngHeader(width: Int, height: Int) -> Data {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52]
        for value in [width, height] {
            bytes += [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
        }
        bytes += [0x08, 0x06, 0x00, 0x00, 0x00]
        bytes += [0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82]
        return Data(bytes)
    }

    /// A hub that runs these programs: adb from an SDK, and xcrun, idb or AXe when given.
    func hub(xcrun: Bool = false, idb: Bool = false, axe: Bool = false, adb: Bool = true, emulator: Bool = false,
             crashReports: URL? = nil) -> DeviceHub {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("vision-device-tests-\(UUID().uuidString)", isDirectory: true)
        lock.lock()
        scratchFolders.append(scratch)
        lock.unlock()
        let toolbox = DeviceToolbox(xcrun: xcrun ? "/usr/bin/xcrun" : nil,
                                    adb: adb ? "/sdk/platform-tools/adb" : nil,
                                    emulator: emulator ? "/sdk/emulator/emulator" : nil,
                                    idb: idb ? "/opt/homebrew/bin/idb" : nil,
                                    axe: axe ? "/opt/homebrew/bin/axe" : nil)
        return DeviceHub(runner: runner, launcher: { _, _, _ in nil }, toolbox: toolbox,
                         crashReports: crashReports ?? scratch.appendingPathComponent("reports", isDirectory: true),
                         scratch: scratch)
    }
}

extension DeviceInfo {
    /// A running Android emulator, as the tests use it.
    static let testEmulator = DeviceInfo(id: "emulator-5554", name: "Pixel 8", platform: .android, kind: .emulator,
                                         state: "device", os: "Android 15", avd: "Pixel_8_API_35", api: 35)
    /// A booted iPhone simulator.
    static let testSimulator = DeviceInfo(id: "AAAA-1111", name: "iPhone 14", platform: .ios, kind: .simulator,
                                          state: "Booted", os: "iOS 18.2")
}
