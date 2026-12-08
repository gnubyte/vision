import XCTest
@testable import VisionHarnessCore

/// Crashes found in what the devices leave behind: macOS's .ips reports for simulator apps, and logcat.
final class DeviceCrashTests: XCTestCase {

    static let swiftTrap = #"""
    {"app_name":"MyApp","timestamp":"2026-11-01 10:00:01.00 +0000","app_version":"1.0","bundleID":"com.example.MyApp","bug_type":"309","os_version":"macOS 15.1 (24B83)","name":"MyApp"}
    {
      "uptime" : 1000,
      "captureTime" : "2026-11-01 10:00:01.2345 +0000",
      "pid" : 4321,
      "procName" : "MyApp",
      "procPath" : "/Users/me/Library/Developer/CoreSimulator/Devices/AAAA-1111/data/Containers/Bundle/Application/X/MyApp.app/MyApp",
      "bundleInfo" : {"CFBundleShortVersionString":"1.0","CFBundleVersion":"1","CFBundleIdentifier":"com.example.MyApp"},
      "exception" : {"codes":"0x0000000000000001, 0x0000000000000000","rawCodes":[1,0],"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},
      "termination" : {"flags":0,"code":5,"namespace":"SIGNAL","indicator":"Trace/BPT trap: 5"},
      "asi" : {"libswiftCore.dylib":["MyApp/ContentView.swift:12: Fatal error: Index out of range"]},
      "faultingThread" : 0,
      "threads" : [{"triggered":true,"id":1,"queue":"com.apple.main-thread","frames":[
        {"imageOffset":100,"symbol":"$ss17_assertionFailure","symbolLocation":44,"imageIndex":1},
        {"imageOffset":200,"sourceLine":12,"sourceFile":"ContentView.swift","symbol":"ContentView.body.getter","imageIndex":0}
      ]}],
      "usedImages" : [{"name":"MyApp","base":4294967296},{"name":"libswiftCore.dylib","base":1}]
    }
    """#

    func testASimulatorAppsCrashReport() throws {
        let crash = try XCTUnwrap(DeviceCrashes.ips(Self.swiftTrap, file: "/reports/MyApp.ips", udid: "AAAA-1111"))
        XCTAssertEqual(crash.app, "com.example.MyApp")
        XCTAssertEqual(crash.time, "2026-11-01 10:00:01.2345 +0000")
        XCTAssertEqual(crash.reason, "EXC_BREAKPOINT (SIGTRAP): MyApp/ContentView.swift:12: Fatal error: Index out of range")
        XCTAssertEqual(crash.stack, ["libswiftCore.dylib  $ss17_assertionFailure",
                                     "MyApp  ContentView.body.getter (ContentView.swift:12)"])
        let report = crash.report
        XCTAssertTrue(report.hasPrefix("CRASH: com.example.MyApp at 2026-11-01 10:00:01.2345 +0000 — EXC_BREAKPOINT"), report)
        XCTAssertTrue(report.hasSuffix("(full report: /reports/MyApp.ips)"), report)
    }

    func testAReportFromAnotherSimulatorOrNotACrashIsLeftOut() {
        XCTAssertNil(DeviceCrashes.ips(Self.swiftTrap, udid: "BBBB-2222"))
        XCTAssertNotNil(DeviceCrashes.ips(Self.swiftTrap), "any simulator when none is named")
        let hang = Self.swiftTrap.replacingOccurrences(of: #""bug_type":"309""#, with: #""bug_type":"288""#)
        XCTAssertNil(DeviceCrashes.ips(hang))
        XCTAssertNil(DeviceCrashes.ips("not a report"))
    }

    func testTheSimulatorIsKnownByItsCoalitionInAnyCaseAndAHalfWrittenReportWaits() throws {
        let moved = Self.swiftTrap
            .replacingOccurrences(of: "/Users/me/Library/Developer/CoreSimulator/Devices/AAAA-1111/data", with: "/private/var/x")
            .replacingOccurrences(of: #""pid" : 4321,"#, with: #""pid" : 4321, "coalitionName" : "com.apple.CoreSimulator.SimDevice.AAAA-1111","#)
        XCTAssertNotNil(DeviceCrashes.ips(moved, udid: "aaaa-1111"), "the coalition names the simulator")
        XCTAssertNil(DeviceCrashes.ips(moved, udid: "BBBB-2222"))
        XCTAssertNotNil(DeviceCrashes.ips(Self.swiftTrap, udid: "aaaa-1111"), "its path, in any case")
        let half = String(Self.swiftTrap.dropLast(40))
        XCTAssertNil(DeviceCrashes.ips(half, udid: "AAAA-1111"), "still being written")
    }

    func testAnUncaughtExceptionsBacktraceIsTheStack() throws {
        let text = #"""
        {"app_name":"Other","timestamp":"2026-11-01 11:00:00.00 +0000","bug_type":"309"}
        {
          "captureTime" : "2026-11-01 11:00:00.5000 +0000",
          "procPath" : "/Users/me/Library/Developer/CoreSimulator/Devices/AAAA-1111/data/Other.app/Other",
          "bundleInfo" : {"CFBundleIdentifier":"com.example.Other"},
          "exception" : {"type":"EXC_CRASH","signal":"SIGABRT"},
          "asi" : {"CoreFoundation":["*** Terminating app due to uncaught exception 'NSInvalidArgumentException', reason: 'unrecognized selector'"]},
          "lastExceptionBacktrace" : [{"imageIndex":0,"symbol":"__exceptionPreprocess"},{"imageIndex":1,"symbol":"ViewController.tap(_:)"}],
          "threads" : [{"triggered":true,"frames":[{"imageIndex":0,"symbol":"__pthread_kill"}]}],
          "usedImages" : [{"name":"CoreFoundation"},{"name":"Other"}]
        }
        """#
        let crash = try XCTUnwrap(DeviceCrashes.ips(text, udid: "AAAA-1111"))
        XCTAssertEqual(crash.app, "com.example.Other", "the bundle id from the body when the header has none")
        XCTAssertTrue(crash.reason.hasPrefix("EXC_CRASH (SIGABRT): *** Terminating app"), crash.reason)
        XCTAssertEqual(crash.stack, ["CoreFoundation  __exceptionPreprocess", "Other  ViewController.tap(_:)"])
    }

    // MARK: logcat

    static let crashBuffer = """
    --------- beginning of crash
    11-01 10:00:01.234  4321  4321 E AndroidRuntime: FATAL EXCEPTION: main
    11-01 10:00:01.234  4321  4321 E AndroidRuntime: Process: com.example.app, PID: 4321
    11-01 10:00:01.234  4321  4321 E AndroidRuntime: java.lang.IllegalStateException: boom
    11-01 10:00:01.234  4321  4321 E AndroidRuntime: \tat com.example.app.MainActivity.onCreate(MainActivity.kt:12)
    11-01 10:00:01.234  4321  4321 E AndroidRuntime: \tat android.app.Activity.performCreate(Activity.java:8595)
    11-01 10:00:01.300  4321  4321 I Process : Sending signal. PID: 4321 SIG: 9
    11-01 10:00:05.000  5000  5011 F libc    : Fatal signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0 in tid 5011 (RenderThread), pid 5000 (m.example.myap)
    11-01 10:00:07.000  6000  6000 E AndroidRuntime: FATAL EXCEPTION: SyncThread
    11-01 10:00:07.000  6000  6000 E AndroidRuntime: Process: com.example.app:sync, PID: 6000
    11-01 10:00:07.000  6000  6000 E AndroidRuntime: java.io.IOException: offline
    11-01 10:00:09.000  1000  1100 E ActivityManager: ANR in com.example.app (com.example.app/.MainActivity)
    """

    func testLogcatsCrashesJavaNativeAndANR() {
        let all = DeviceCrashes.logcat(Self.crashBuffer)
        XCTAssertEqual(all.map(\.app), ["com.example.app", "m.example.myap", "com.example.app:sync", "com.example.app"])
        XCTAssertEqual(all[0].reason, "java.lang.IllegalStateException: boom")
        XCTAssertEqual(all[0].time, "11-01 10:00:01.234")
        XCTAssertEqual(all[0].stack, ["at com.example.app.MainActivity.onCreate(MainActivity.kt:12)",
                                      "at android.app.Activity.performCreate(Activity.java:8595)"],
                       "the next tag ends the stack")
        XCTAssertTrue(all[1].reason.hasPrefix("Fatal signal 11 (SIGSEGV)"), all[1].reason)
        XCTAssertEqual(all[3].reason, "the app stopped responding (ANR)")
        XCTAssertTrue(all[0].report.hasPrefix("CRASH: com.example.app at 11-01 10:00:01.234 — java.lang.IllegalStateException: boom\n    at com.example"),
                      all[0].report)
    }

    func testOneAppsCrashesIncludeItsProcessesAndItsShortNativeName() {
        XCTAssertEqual(DeviceCrashes.logcat(Self.crashBuffer, package: "com.example.app").map(\.app),
                       ["com.example.app", "com.example.app:sync", "com.example.app"])
        XCTAssertEqual(DeviceCrashes.logcat(Self.crashBuffer, package: "com.example.myapp").map(\.app), ["m.example.myap"])
        XCTAssertTrue(DeviceCrashes.logcat(Self.crashBuffer, package: "com.other").isEmpty)

        XCTAssertTrue(DeviceCrashes.belongs("com.example.app", to: nil))
        XCTAssertTrue(DeviceCrashes.belongs("com.example.app:remote", to: "com.example.app"))
        XCTAssertFalse(DeviceCrashes.belongs("com.example.application", to: "com.example.app"))
        XCTAssertFalse(DeviceCrashes.belongs("example", to: "com.example.app"), "too short to be a cut name")
    }

    func testALogcatLineSplits() {
        let parts = DeviceCrashes.splitLogcat("11-01 10:00:01.234  4321  4321 E AndroidRuntime: Process: com.example.app, PID: 4321")
        XCTAssertEqual(parts.time, "11-01 10:00:01.234")
        XCTAssertEqual(parts.tag, "AndroidRuntime")
        XCTAssertEqual(parts.message, "Process: com.example.app, PID: 4321")
        XCTAssertEqual(DeviceCrashes.splitLogcat("plain text").message, "plain text")
    }

    // MARK: Levels

    func testLevels() {
        XCTAssertEqual(DeviceCrashes.logcatPriority("error"), "E")
        XCTAssertEqual(DeviceCrashes.logcatPriority("Warn"), "W")
        XCTAssertEqual(DeviceCrashes.logcatPriority("verbose"), "V")
        XCTAssertEqual(DeviceCrashes.logcatPriority(nil), "I")
        XCTAssertEqual(DeviceCrashes.logcatPriority("loud"), "I")
    }

    func testTheSimulatorsLogShowArguments() {
        XCTAssertEqual(DeviceCrashes.iosLogArguments(executable: "MyApp", bundleID: "com.example.MyApp", level: "error", minutes: 5),
                       ["log", "show", "--style", "compact", "--last", "5m", "--predicate",
                        #"(process == "MyApp" OR subsystem == "com.example.MyApp") AND (messageType == error OR messageType == fault)"#])
        XCTAssertEqual(DeviceCrashes.iosLogArguments(executable: nil, bundleID: "com.example.MyApp", level: "debug", minutes: 0),
                       ["log", "show", "--style", "compact", "--last", "1m", "--info", "--debug", "--predicate",
                        #"subsystem == "com.example.MyApp""#])
        XCTAssertEqual(DeviceCrashes.iosLogArguments(executable: nil, bundleID: nil, level: nil, minutes: 10),
                       ["log", "show", "--style", "compact", "--last", "10m"])
        XCTAssertEqual(DeviceCrashes.escapePredicate(#"a"b\c"#), #"a\"b\\c"#)
    }

    func testHowFarBackTheLogIsRead() throws {
        XCTAssertEqual(try DeviceHub.logWindow(nil).get(), .launch)
        XCTAssertEqual(try DeviceHub.logWindow(" Launch ").get(), .launch)
        XCTAssertEqual(try DeviceHub.logWindow("all").get(), .all)
        XCTAssertEqual(try DeviceHub.logWindow("30s").get(), .seconds(30))
        XCTAssertEqual(try DeviceHub.logWindow("5m").get(), .seconds(300))
        XCTAssertEqual(try DeviceHub.logWindow("2h").get(), .seconds(7200))
        XCTAssertEqual(try DeviceHub.logWindow("1d").get(), .seconds(86_400))
        XCTAssertEqual(try DeviceHub.logWindow("90").get(), .seconds(90))
        for bad in ["soon", "-5m", "0s", "5 minutes"] {
            XCTAssertThrowsError(try DeviceHub.logWindow(bad).get(), bad)
        }
        XCTAssertEqual(DeviceHub.tail("1\n2\n3", lines: 2), "2\n3")
        XCTAssertEqual(DeviceHub.tail("only", lines: 5), "only")
    }
}
