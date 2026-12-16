import Foundation
import AppKit
import MetricKit
import Observation
import VisionHarnessCore

// MARK: - Keeping an eye on the app over a long day
//
// Ten or twenty chats running for hours meet things a short session never does: the lid closing with streams open,
// memory getting tight, the main thread stalling for a moment, a reply that simply stops arriving. This file holds
// the small, cheap pieces that notice them: one progress clock for every "for N s" line, the waits a naming request
// sleeps in until its chat is idle, and `AppHealth`, which watches sleep and wake, memory pressure, the main thread
// and the system's hang reports. None of them runs per chat, and none does anything while nothing is happening.

// MARK: - One clock for every progress line

/// The time the progress lines read: the working row's "model quiet for 40s", Active Agents' elapsed times and "no
/// activity for 2 min". One timer for the whole app, ticking once a second only while something works
/// (`AppTransport.trackAnyWorkRunning` turns it on and off), instead of a timer per chat or per row.
@MainActor
@Observable
final class ProgressClock {
    static let shared = ProgressClock()

    /// The time at the last tick. Views that read it redraw once a second while the clock ticks.
    private(set) var now = Date()
    @ObservationIgnored private var timer: Timer?

    var isTicking: Bool { timer != nil }

    /// Tick while `on`; stop (and show the time once more) when not.
    func setTicking(_ on: Bool) {
        if on {
            guard timer == nil else { return }
            now = Date()
            let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.tick() }
            }
            // Slack for the system to group wake-ups; in the common modes so it keeps ticking while the user scrolls.
            timer.tolerance = 0.25
            RunLoop.main.add(timer, forMode: .common)
            self.timer = timer
        } else if let timer {
            timer.invalidate()
            self.timer = nil
            now = Date()
        }
    }

    func tick(at date: Date = Date()) {
        now = date
    }
}

// MARK: - Waiting for a chat to be idle

/// Naming requests waiting for their chat to stop working, woken by `AppTransport` where a run ends (its `runTasks`
/// entry is cleared) rather than each one looking several times a second. A wait also ends when its task is
/// cancelled, and after its timeout, so a missed wake-up can only delay it.
@MainActor
final class IdleWaiters {
    private struct Waiter {
        let continuation: CheckedContinuation<Void, Never>
        /// Ends the wait after its timeout; cancelled when the wait ends another way, so a chat woken often doesn't
        /// leave a sleeping task behind for every wait.
        var timer: Task<Void, Never>?
    }

    private var waiters: [String: [UUID: Waiter]] = [:]

    var isEmpty: Bool { waiters.isEmpty }
    /// The chats something is waiting on.
    var waitingIDs: [String] { Array(waiters.keys) }
    /// How many waits are open, for tests.
    var count: Int { waiters.values.reduce(0) { $0 + $1.count } }
    /// How many timeout tasks are still alive, for tests.
    private(set) var timers = 0

    /// Wait until `resumeAll(id)`, cancellation, or `timeout` seconds, whichever comes first.
    func wait(for id: String, timeout: TimeInterval) async {
        let token = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard !Task.isCancelled else {
                    continuation.resume()
                    return
                }
                waiters[id, default: [:]][token] = Waiter(continuation: continuation, timer: nil)
                let timer = Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(max(0.01, timeout) * 1_000_000_000))
                    guard let self else { return }
                    self.timers -= 1
                    if !Task.isCancelled { self.resume(id, token) }
                }
                timers += 1
                waiters[id]?[token]?.timer = timer
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.resume(id, token) }
        }
    }

    /// Wake every wait for `id`.
    func resumeAll(_ id: String) {
        guard let list = waiters.removeValue(forKey: id) else { return }
        for waiter in list.values {
            waiter.timer?.cancel()
            waiter.continuation.resume()
        }
    }

    private func resume(_ id: String, _ token: UUID) {
        guard let waiter = waiters[id]?.removeValue(forKey: token) else { return }
        if waiters[id]?.isEmpty == true { waiters[id] = nil }
        waiter.timer?.cancel()
        waiter.continuation.resume()
    }
}

// MARK: - The app as a whole

/// Watches what happens to the app as a whole, and tells `AppTransport` when it matters:
///
/// - **Wake after a long sleep.** A stream open when the lid closed may sit on a socket the server gave up on, which
///   nothing reports for up to ten minutes. After a sleep longer than `longSleep` (measured from the sleep
///   notification, on the wall clock, which keeps counting while asleep), the transport cancels the model requests in
///   flight and each chat retries at once. Network path changes alone are deliberately not a reason: they fire for
///   VPN and peer-to-peer interfaces too, and would cut healthy streams.
/// - **Memory pressure.** macOS's warning lets idle chats' memory go before the system starts swapping.
/// - **A stuck main thread.** A background timer pings the main queue once a second and writes a warning to the log
///   when it hasn't answered for `hangThreshold` seconds, and how long it took once it does: a beachball report can
///   then be matched to a time.
/// - **Hang and crash reports.** MetricKit's diagnostics (hangs, crashes, CPU and disk-write exceptions) are written
///   as JSON to `~/Library/Logs/Vision/`, the newest few kept.
@MainActor
final class AppHealth {
    /// A sleep at least this long, in seconds, cancels the model requests in flight on wake.
    nonisolated static let longSleep: TimeInterval = 60
    /// The main thread not answering for this long, in seconds, is logged.
    nonisolated static let hangThreshold: TimeInterval = 2

    private var onLongWake: ((TimeInterval) -> Void)?
    private var onMemoryPressure: ((Bool) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var sleptAt: Date?
    private var pressure: DispatchSourceMemoryPressure?
    private var watchdog: MainThreadWatchdog?
    private var reports: DiagnosticReportWriter?

    /// Start watching. `onLongWake` gets how long the Mac slept; `onMemoryPressure` whether the pressure is critical.
    func start(onLongWake: @escaping (TimeInterval) -> Void, onMemoryPressure: @escaping (Bool) -> Void) {
        guard observers.isEmpty else { return }
        self.onLongWake = onLongWake
        self.onMemoryPressure = onMemoryPressure

        let center = NSWorkspace.shared.notificationCenter
        observers.append(center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.willSleep() }
        })
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didWake() }
        })

        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated { self?.memoryPressureChanged() }
        }
        source.resume()
        pressure = source

        let watchdog = MainThreadWatchdog(threshold: Self.hangThreshold, onHang: { blocked in
            Log.lifecycle.fault("main-thread-hang: the main thread hasn't answered for \(String(format: "%.1f", blocked), privacy: .public)s (marker only, no stack)")
        }, onRecover: { total in
            Log.lifecycle.error("main-thread-hang ended: the main thread was blocked for about \(String(format: "%.1f", total), privacy: .public)s")
        })
        watchdog.start()
        self.watchdog = watchdog

        let reports = DiagnosticReportWriter(directory: Self.logsDirectory)
        MXMetricManager.shared.add(reports)
        self.reports = reports
        Log.lifecycle.info("health monitoring started")
    }

    /// `~/Library/Logs/Vision/`.
    static var logsDirectory: URL {
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        return library.appendingPathComponent("Logs", isDirectory: true)
            .appendingPathComponent(AppIdentity.name, isDirectory: true)
    }

    /// How long the Mac slept, when it slept long enough to cut the streams open before it; nil otherwise (or when
    /// the sleep wasn't seen starting).
    nonisolated static func longSleepDuration(sleptAt: Date?, wokeAt: Date, threshold: TimeInterval = longSleep) -> TimeInterval? {
        guard let sleptAt else { return nil }
        let slept = wokeAt.timeIntervalSince(sleptAt)
        return slept >= threshold ? slept : nil
    }

    private func willSleep() {
        sleptAt = Date()
        Log.lifecycle.notice("going to sleep")
    }

    private func didWake() {
        let woke = Date()
        defer { sleptAt = nil }
        guard let slept = Self.longSleepDuration(sleptAt: sleptAt, wokeAt: woke) else {
            Log.lifecycle.notice("woke after a short sleep")
            return
        }
        onLongWake?(slept)
    }

    private func memoryPressureChanged() {
        guard let event = pressure?.data else { return }
        guard event.contains(.warning) || event.contains(.critical) else { return }
        onMemoryPressure?(event.contains(.critical))
    }
}

// MARK: - The main-thread watchdog

/// Pings the main queue from a background timer and reports when it stops answering. Each tick either sends a ping
/// (none outstanding) or, when the last one hasn't come back for `threshold` seconds, reports the hang once; the
/// main queue answering reports how long it lasted. Time is the system's uptime, which stops while the Mac sleeps,
/// so a sleep is never mistaken for a hang. Costs one tiny block on the main queue a second.
final class MainThreadWatchdog: @unchecked Sendable {
    private let threshold: TimeInterval
    private let interval: TimeInterval
    private let onHang: @Sendable (TimeInterval) -> Void
    private let onRecover: @Sendable (TimeInterval) -> Void
    private let queue = DispatchQueue(label: "vision.main-thread-watchdog", qos: .utility)
    private let target: DispatchQueue
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    /// When the ping still waiting for an answer was sent (uptime, nanoseconds).
    private var pingSentAt: UInt64?
    private var reported = false

    /// `target` is the queue watched (the main queue; tests may watch another).
    init(threshold: TimeInterval, interval: TimeInterval = 1, target: DispatchQueue = .main,
         onHang: @escaping @Sendable (TimeInterval) -> Void, onRecover: @escaping @Sendable (TimeInterval) -> Void) {
        self.threshold = threshold
        self.interval = interval
        self.target = target
        self.onHang = onHang
        self.onRecover = onRecover
    }

    func start() {
        lock.withLock {
            guard timer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: queue)
            let nanos = Int(interval * 1_000_000_000)
            timer.schedule(deadline: .now() + .nanoseconds(nanos), repeating: .nanoseconds(nanos),
                           leeway: .nanoseconds(nanos / 4))
            timer.setEventHandler { [weak self] in self?.tick() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        lock.withLock {
            timer?.cancel()
            timer = nil
        }
    }

    private func tick() {
        let now = DispatchTime.now().uptimeNanoseconds
        var hang: TimeInterval?
        let send: Bool = lock.withLock {
            if let sent = pingSentAt {
                let blocked = Double(now &- sent) / 1_000_000_000
                if blocked >= threshold, !reported {
                    reported = true
                    hang = blocked
                }
                return false
            }
            pingSentAt = now
            return true
        }
        if let hang { onHang(hang) }
        if send {
            target.async { [weak self] in self?.answered() }
        }
    }

    private func answered() {
        let now = DispatchTime.now().uptimeNanoseconds
        let recovered: TimeInterval? = lock.withLock {
            defer {
                pingSentAt = nil
                reported = false
            }
            guard reported, let sent = pingSentAt else { return nil }
            return Double(now &- sent) / 1_000_000_000
        }
        if let recovered { onRecover(recovered) }
    }
}

// MARK: - MetricKit's diagnostics

/// Writes the diagnostics macOS delivers (hangs, crashes, CPU and disk-write exceptions, with their call stacks) as
/// JSON files in `directory`, keeping the newest `kept`. They arrive at most once a day, on the next launch or so.
final class DiagnosticReportWriter: NSObject, MXMetricManagerSubscriber, @unchecked Sendable {
    let directory: URL
    let kept: Int

    init(directory: URL, kept: Int = 30) {
        self.directory = directory
        self.kept = kept
    }

    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads { write(payload.jsonRepresentation()) }
    }

    /// Write one payload's JSON, then trim the folder to the newest `kept`. Returns the file written.
    @discardableResult
    func write(_ json: Data, at date: Date = Date()) -> URL? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = "diagnostics-\(formatter.string(from: date))-\(UUID().uuidString.prefix(8)).json"
        let url = directory.appendingPathComponent(name)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try json.write(to: url, options: .atomic)
            Log.lifecycle.notice("diagnostic report saved: \(url.lastPathComponent, privacy: .public)")
        } catch {
            Log.persistence.error("diagnostic report not saved: \(error.localizedDescription, privacy: .private)")
            return nil
        }
        trim()
        return url
    }

    private func trim() {
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("diagnostics-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
        for file in files.dropFirst(kept) { try? FileManager.default.removeItem(at: file) }
    }
}
