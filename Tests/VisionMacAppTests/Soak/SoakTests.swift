import XCTest
@testable import VisionMacApp
@testable import VisionHarnessCore

/// Stress / soak test of the Mac app's real session path: `AppTransport` + `SessionVM` + `Engine` on the main
/// actor (as the window drives them, minus the SwiftUI views) against `SoakModelServer`, a real local streaming
/// server on 127.0.0.1.
///
/// Opt-in: skipped unless `VISION_SOAK=1`, so CI never runs it.
///
///     VISION_SOAK=1 VISION_SOAK_MINUTES=12 VISION_SOAK_SESSIONS=20 \
///       swift test --filter SoakTests 2>&1 | tee soak.log
///
/// Knobs (environment): `VISION_SOAK_MINUTES` (default 12), `VISION_SOAK_SESSIONS` (20), `VISION_SOAK_TPS`
/// (tokens/s per stream, 150), `VISION_SOAK_STALL` (seconds a stalled stream hangs, 90), `VISION_SOAK_TURNS`
/// (long-history turns, 300), `VISION_SOAK_OUT` (folder for the CSV of samples; default the temp folder).
/// Every line the test prints starts with `SOAK`, so `grep '^SOAK'` gives the report; `swift test` buffers output
/// until the end, so watch `soak-live.log` in `VISION_SOAK_OUT` instead. `VISION_SOAK_HOLD=<seconds>` keeps the
/// process alive at the end of each test for `heap <pid>` / `vmmap --summary <pid>` / `leaks <pid>`.
///
/// Reading the numbers: the fake server runs in this process (its threads and per-connection buffers count toward
/// memory, threads and fds), and "disk written" is everything the process wrote (chat logs, prompt ledger, the
/// tools' own file writes).
@MainActor
final class SoakTests: XCTestCase {
    private var dir: URL!
    private var defaultsSuite: String!
    private var transport: AppTransport!
    private var server: SoakModelServer!

    private static var env: [String: String] { ProcessInfo.processInfo.environment }
    private static func number(_ key: String, _ fallback: Double) -> Double { env[key].flatMap(Double.init) ?? fallback }

    override func setUp() async throws {
        try XCTSkipUnless(Self.env["VISION_SOAK"] == "1", "soak test: set VISION_SOAK=1 to run it")
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("vision-soak-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        OpenAIClient.protocolClassesForTesting = nil   // a real socket, not a stub
    }

    override func tearDown() async throws {
        transport?.stopAll()
        try? await Task.sleep(nanoseconds: 500_000_000)
        server?.stop()
        if let defaultsSuite { ThrowawayDefaults.remove(defaultsSuite) }
        PromptHistoryStore.waitForWrites()
        AppTransport.waitForDraftWrites()
        if let dir { try? FileManager.default.removeItem(at: dir) }
        transport = nil
        server = nil
    }

    private var logDir: URL { dir.appendingPathComponent("log", isDirectory: true) }

    private func makeTransport(contextWindow: Int) -> AppTransport {
        if defaultsSuite == nil { defaultsSuite = ThrowawayDefaults.suiteName("vision-soak") }
        let config = AppConfig(defaults: UserDefaults(suiteName: defaultsSuite)!, secrets: MemorySecretStore())
        var profile = ProviderProfile(kind: .openAICompat, name: "soak", baseURL: server.baseURL, model: "soak-model")
        profile.contextWindow = contextWindow
        config.activate(profile)
        config.preset = PermissionPreset.workspaceWrite.rawValue
        config.computerToolsEnabled = false
        return AppTransport(config: config, log: ConversationLog(dir: logDir),
                            queueFile: dir.appendingPathComponent("task-queue.json"),
                            skillLocations: SkillLocations(home: dir, appSupport: dir.appendingPathComponent("support")),
                            vault: CredentialVault(directory: dir.appendingPathComponent("vault"), store: MemoryBlobStore()))
    }

    private func workspace(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent("ws/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("soak"), withIntermediateDirectories: true)
        let notes = (1...400).map { "note line \($0): the quick brown fox jumps over the lazy dog" }.joined(separator: "\n")
        try notes.write(to: url.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        return url
    }

    /// `swift test` holds the test's output until the run ends; every line also goes to `soak-live.log` in
    /// `VISION_SOAK_OUT` (or the temp folder) so a run can be watched with `tail -f`.
    private static let liveLog: FileHandle? = {
        let folder = env["VISION_SOAK_OUT"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let url = folder.appendingPathComponent("soak-live.log")
        FileManager.default.createFile(atPath: url.path, contents: nil)
        return try? FileHandle(forWritingTo: url)
    }()

    private func say(_ line: String) {
        print("SOAK " + line)
        fflush(stdout)
        if let handle = Self.liveLog {
            handle.seekToEndOfFile()
            handle.write(Data(("SOAK " + line + "\n").utf8))
        }
    }

    /// Answers every permission question "allow", as a user clicking through would.
    private func startGateAnswerer(_ answered: @escaping @MainActor () -> Void) -> Task<Void, Never> {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                if let transport = self?.transport {
                    for vm in transport.sessions {
                        for gate in vm.pendingGates {
                            transport.answerGate(sessionID: vm.id, gateID: gate.id, allow: true)
                            answered()
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 50_000_000)
            }
        }
    }

    // MARK: - 20 chats at once

    private final class SessionTrack {
        let index: Int
        let vm: SessionVM
        var turnsStarted = 0
        var turnsDone = 0
        var turnsStopped = 0
        var refusedSends = 0
        var turnSeconds: [Double] = []
        var errorsScanned = 0
        var lastSignature = ""
        var lastProgress = Date()
        var stuckReported = false
        var longestNoProgress: Double = 0
        /// Longest stretch without a change in which nothing on screen said why either: no "model quiet" note, no
        /// retry countdown, no tool running, no slot wait, no question for the user.
        var longestInvisible: Double = 0
        init(index: Int, vm: SessionVM) { self.index = index; self.vm = vm }
    }

    /// What changes while a chat makes progress: its timeline, the streaming text, a retry countdown, a tool.
    private func signature(_ vm: SessionVM) -> String {
        let last = vm.entries.last
        let textCount = last?.message?.text.utf8.count ?? 0
        return "\(vm.entries.count)|\(textCount)|\(vm.retry?.attempt ?? -1)|\(vm.activity ?? "")|\(vm.pendingGates.count)"
    }

    /// Whether a chat that shows no change says why (what the person looking at it sees).
    private func explainsSilence(_ vm: SessionVM, now: Date) -> Bool {
        vm.quietFor(now: now) != nil || vm.retry != nil || vm.runningToolName != nil || vm.stopping
            || !vm.pendingGates.isEmpty || (vm.activity?.hasPrefix(SessionVM.modelSlotActivityPrefix) ?? false)
    }

    func testSoakConcurrentSessions() async throws {
        try await runConcurrentSoak(script: .mixed)
    }

    /// The same 20 chats, driving process_start / process_read / process_stop instead: programs that exit on their own,
    /// a build-like loop, servers that are stopped (one ignores TERM), and a few left running. Watches the test
    /// process's CPU, its pty descriptors and its children; after the chats go quiet, a process whose program exited
    /// must hold no pty and cost no CPU.
    func testSoakPTYSessions() async throws {
        try await runConcurrentSoak(script: .pty)
    }

    private func runConcurrentSoak(script: SoakModelServer.Script) async throws {
        let pty = script == .pty
        let tag = pty ? "pty " : ""
        let minutes = Self.number("VISION_SOAK_MINUTES", 12)
        let sessionCount = Int(Self.number("VISION_SOAK_SESSIONS", 20))
        var faults = SoakModelServer.Faults()
        faults.stallSeconds = Self.number("VISION_SOAK_STALL", 90)
        server = SoakModelServer(faults: faults, script: script, tokensPerSecond: Self.number("VISION_SOAK_TPS", 150),
                                 contextWindow: 64_000)
        try server.start()
        transport = makeTransport(contextWindow: 64_000)
        let lag = MainLagMonitor()
        lag.start()
        defer { lag.stop() }

        var gatesAnswered = 0
        let gateTask = startGateAnswerer { gatesAnswered += 1 }
        defer { gateTask.cancel() }

        var tracks: [SessionTrack] = []
        for i in 0..<sessionCount {
            let ws = try workspace("s\(i)")
            let vm = transport.newSession(cwd: ws.path, select: i == 0)
            tracks.append(SessionTrack(index: i, vm: vm))
        }
        var errorCounts: [String: Int] = [:]
        func scanErrors(_ t: SessionTrack) {
            let entries = t.vm.entries
            if t.errorsScanned > entries.count { t.errorsScanned = 0 }
            for entry in entries[t.errorsScanned...] {
                if let m = entry.message, m.role == .error {
                    let key = String(m.text.prefix(110)).replacingOccurrences(of: "\n", with: " ")
                    errorCounts[key, default: 0] += 1
                }
            }
            t.errorsScanned = entries.count
        }

        let started = Date()
        let end = started.addingTimeInterval(minutes * 60)
        let ptys0 = ProcessProbe.ptyFDs()
        say("\(tag)start script=\(script) sessions=\(sessionCount) minutes=\(minutes) tps=\(server.tokensPerSecond) port=\(server.port) "
            + "cpus=\(ProcessInfo.processInfo.activeProcessorCount) ramGB=\(ProcessInfo.processInfo.physicalMemory >> 30)")

        // One driver per chat: send a prompt, wait for the turn to end, send the next. Now and then the user
        // presses Stop part-way through.
        var drivers: [Task<Void, Never>] = []
        for t in tracks {
            drivers.append(Task { @MainActor [weak self] in
                // Stagger the starts a little, like a person opening chats.
                try? await Task.sleep(nanoseconds: UInt64(t.index) * 150_000_000)
                while Date() < end, !Task.isCancelled, let self, let transport = self.transport {
                    if t.vm.running { try? await Task.sleep(nanoseconds: 200_000_000); continue }
                    let prompt = "Turn \(t.turnsStarted) of chat \(t.index): check the workspace, run what is needed, and report."
                    guard transport.send(prompt, sessionID: t.vm.id) else {
                        t.refusedSends += 1
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        continue
                    }
                    t.turnsStarted += 1
                    let turnStart = Date()
                    let stopAfter: Double? = Double.random(in: 0..<1) < 0.03 ? Double.random(in: 0.5...4) : nil
                    var stopped = false
                    var retryReasons: Set<String> = []
                    let entriesBefore = t.vm.entries.count
                    // The gaps in the turn with no visible change over 20 s: a stall, a slow tool, a wait.
                    var gaps: [Int] = []
                    var lastSeen = self.signature(t.vm)
                    var lastChange = Date()
                    try? await Task.sleep(nanoseconds: 50_000_000)
                    while t.vm.running, !Task.isCancelled {
                        let sig = self.signature(t.vm)
                        if sig != lastSeen {
                            let gap = Date().timeIntervalSince(lastChange)
                            if gap > 20 { gaps.append(Int(gap)) }
                            lastSeen = sig
                            lastChange = Date()
                        }
                        if let r = t.vm.retry { retryReasons.insert(String(r.reason.prefix(80))) }
                        if let stopAfter, !stopped, Date().timeIntervalSince(turnStart) > stopAfter {
                            transport.stopSession(t.vm.id)
                            stopped = true
                        }
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    if stopped { t.turnsStopped += 1 }
                    t.turnsDone += 1
                    let took = Date().timeIntervalSince(turnStart)
                    t.turnSeconds.append(took)
                    if took > 30 {
                        let turnEntries = t.vm.entries.suffix(max(0, t.vm.entries.count - entriesBefore))
                        let notes = turnEntries
                            .compactMap { $0.message }.filter { $0.role == .notice || $0.role == .error }
                            .map { String($0.text.prefix(90)) }
                        let tools = turnEntries.compactMap { entry -> String? in
                            guard case .tool(let activity) = entry.kind else { return nil }
                            return "\(activity.name)(\(activity.preview.prefix(40)))"
                        }
                        self.say(String(format: "slowTurn chat=%d took=%.0fs stopped=%@ retries=%@ gaps=%@ tools=%@ notes=%@",
                                        t.index, took, stopped ? "yes" : "no", retryReasons.sorted().description,
                                        gaps.description, tools.description, notes.description))
                    }
                    scanErrors(t)
                }
            })
        }

        // Sampling.
        struct Sample { var t: Double; var mb: Double; var fds: Int; var threads: Int; var kids: Int; var zombies: Int
                                var lagMax: Double; var turns: Int; var running: Int; var entries: Int; var diskMB: Double
                        var logMB: Double; var cpu: Double; var cpuPct: Double; var ptys: Int; var liveProcs: Int
                        var procs: Int; var logWrittenMB: Double }
        var samples: [Sample] = []
        var stuckEvents: [String] = []
        let disk0 = ProcessProbe.diskBytesWritten()
        let logWritten0 = transport.log.bytesWritten
        let cpu0 = ProcessProbe.cpuSeconds()
        let interval = 5.0
        var nextSample = started
        var lastCPU = (t: 0.0, s: 0.0)
        while Date() < end.addingTimeInterval(1) {
            nextSample = nextSample.addingTimeInterval(interval)
            let wait = nextSample.timeIntervalSinceNow
            if wait > 0 { try? await Task.sleep(nanoseconds: UInt64(wait * 1e9)) }
            let now = Date()
            for t in tracks {
                let sig = signature(t.vm)
                if sig != t.lastSignature || !t.vm.running {
                    t.lastSignature = sig
                    t.lastProgress = now
                    t.stuckReported = false
                } else {
                    let idle = now.timeIntervalSince(t.lastProgress)
                    t.longestNoProgress = max(t.longestNoProgress, idle)
                    if !explainsSilence(t.vm, now: now) { t.longestInvisible = max(t.longestInvisible, idle) }
                    if idle > 120, !t.stuckReported {
                        t.stuckReported = true
                        let event = "stuck chat=\(t.index) idle=\(Int(idle))s activity=\(t.vm.activity ?? "-") "
                            + "retry=\(t.vm.retry.map { "\($0.attempt) \($0.reason)" } ?? "-") gates=\(t.vm.pendingGates.count) "
                            + "tool=\(t.vm.runningToolName ?? "-") entries=\(t.vm.entries.count) at=\(Int(now.timeIntervalSince(started)))s"
                        stuckEvents.append(event)
                        say(event)
                    }
                }
            }
            let kids = ProcessProbe.children()
            let elapsed = now.timeIntervalSince(started)
            let cpuNow = ProcessProbe.cpuSeconds() - cpu0
            let cpuPct = 100 * (cpuNow - lastCPU.s) / max(0.001, elapsed - lastCPU.t)
            lastCPU = (elapsed, cpuNow)
            let processes = ProcessManager.shared.all()
            let s = Sample(t: now.timeIntervalSince(started), mb: ProcessProbe.footprintMB(), fds: ProcessProbe.openFDs(),
                           threads: ProcessProbe.threads(), kids: kids.total, zombies: kids.zombies,
                           lagMax: lag.takeWindowMax(), turns: tracks.map(\.turnsDone).reduce(0, +),
                           running: tracks.filter { $0.vm.running }.count,
                           entries: tracks.map { $0.vm.entries.count }.reduce(0, +),
                           diskMB: Double(ProcessProbe.diskBytesWritten() - disk0) / 1_048_576,
                           logMB: Double(ProcessProbe.folderBytes(logDir)) / 1_048_576,
                           cpu: cpuNow, cpuPct: cpuPct, ptys: ProcessProbe.ptyFDs(),
                           liveProcs: processes.filter(\.isRunning).count, procs: processes.count,
                           logWrittenMB: Double(transport.log.bytesWritten - logWritten0) / 1_048_576)
            samples.append(s)
            let st = server.stats
            say(String(format: "%@sample t=%.0fs mem=%.1fMB fds=%d threads=%d children=%d zombies=%d mainLagMax=%.0fms turns=%d running=%d entries=%d diskWrittenMB=%.0f logWrittenMB=%.0f logMB=%.1f cpuS=%.0f cpu=%.0f%% ptys=%d procs=%d/%d streams=%d conns=%d reqKB=%d",
                       tag, s.t, s.mb, s.fds, s.threads, s.kids, s.zombies, s.lagMax, s.turns, s.running, s.entries,
                       s.diskMB, s.logWrittenMB, s.logMB, s.cpu, s.cpuPct, s.ptys, s.liveProcs, s.procs, st.activeStreams,
                       st.activeConnections, st.lastRequestBytes / 1024))
        }
        for d in drivers { d.cancel() }

        // PTY script: let every chat finish (Stop in a chat leaves its background processes alone, as it does for
        // the person), then measure a quiet spell. What is left is the programs left running on purpose and the
        // exited ones still listed for reading; neither may spin a core, and only the live ones may hold a pty.
        var quiet: (cpuPct: Double, ptys: Int, live: Int, exited: Int, kids: Int)?
        if pty {
            for t in tracks where t.vm.running { transport.stopSession(t.vm.id) }
            let settleStart = Date()
            while tracks.contains(where: { $0.vm.running }), Date().timeIntervalSince(settleStart) < 60 {
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            let cpuA = ProcessProbe.cpuSeconds()
            let quietStart = Date()
            try? await Task.sleep(nanoseconds: 10_000_000_000)
            let pct = 100 * (ProcessProbe.cpuSeconds() - cpuA) / Date().timeIntervalSince(quietStart)
            let processes = ProcessManager.shared.all()
            let live = processes.filter(\.isRunning).count
            quiet = (pct, ProcessProbe.ptyFDs() - ptys0, live, processes.count - live, ProcessProbe.children().total)
        }

        // Wind down: Stop everything, as quitting would, and see that it all lets go.
        let windStart = Date()
        transport.stopAll()
        while tracks.contains(where: { $0.vm.running }), Date().timeIntervalSince(windStart) < 60 {
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        let windDown = Date().timeIntervalSince(windStart)
        for t in tracks { scanErrors(t) }
        let flushStart = Date()
        transport.log.flush(wait: true)
        let flushSeconds = Date().timeIntervalSince(flushStart)
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        let kidsAfter = ProcessProbe.children()
        let fdsAfter = ProcessProbe.openFDs()
        let ptysAfter = ProcessProbe.ptyFDs() - ptys0
        let memAfter = ProcessProbe.footprintMB()

        // Relaunch cost: what reading every chat's file back takes (ConversationLog.init runs at launch).
        let reopenStart = Date()
        let reopened = ConversationLog(dir: logDir)
        let reopenSeconds = Date().timeIntervalSince(reopenStart)
        let longest = tracks.max { $0.vm.entries.count < $1.vm.entries.count }!
        let loadStart = Date()
        let rows = reopened.loadItems(longest.vm.id)
        let replayed = AppTransport.replayEntries(rows)
        let loadSeconds = Date().timeIntervalSince(loadStart)

        // Report.
        let lagSummary = lag.summary()
        let st = server.stats
        let warm = samples.filter { $0.t >= 120 }
        let memSlope = slope(warm.map { ($0.t / 3600, $0.mb) })
        let memSlopeAll = slope(samples.map { ($0.t / 3600, $0.mb) })
        let fdSlope = slope(warm.map { ($0.t / 3600, Double($0.fds)) })
        let threadSlope = slope(warm.map { ($0.t / 3600, Double($0.threads)) })
        let allTurnSeconds = tracks.flatMap(\.turnSeconds).sorted()
        func pct(_ p: Double) -> Double { allTurnSeconds.isEmpty ? 0 : allTurnSeconds[min(allTurnSeconds.count - 1, Int(Double(allTurnSeconds.count) * p))] }
        say("---- \(tag)summary ----")
        say(String(format: "memory start=%.1fMB end=%.1fMB peak=%.1fMB afterStop=%.1fMB slope(after 2min)=%.1fMB/h slope(all)=%.1fMB/h",
                   samples.first?.mb ?? 0, samples.last?.mb ?? 0, samples.map(\.mb).max() ?? 0, memAfter, memSlope, memSlopeAll))
        say(String(format: "fds start=%d end=%d peak=%d afterStop=%d slope=%.1f/h  threads start=%d end=%d peak=%d slope=%.1f/h",
                   samples.first?.fds ?? 0, samples.last?.fds ?? 0, samples.map(\.fds).max() ?? 0, fdsAfter, fdSlope,
                   samples.first?.threads ?? 0, samples.last?.threads ?? 0, samples.map(\.threads).max() ?? 0, threadSlope))
        say("children peak=\(samples.map(\.kids).max() ?? 0) zombiesPeak=\(samples.map(\.zombies).max() ?? 0) "
            + "afterStop=\(kidsAfter.total) zombiesAfterStop=\(kidsAfter.zombies)")
        say(String(format: "mainLag pings=%d p50=%.1fms p99=%.1fms p99.9=%.1fms max=%.0fms >100ms=%d >250ms=%d >1s=%d >2s=%d",
                   lagSummary.count, lagSummary.p50, lagSummary.p99, lagSummary.p999, lagSummary.max,
                   lagSummary.over100, lagSummary.over250, lagSummary.over1000, lagSummary.over2000))
        say(String(format: "turns total=%d perSession=[%@] stopped=%d refusedSends=%d turnSeconds p50=%.1f p95=%.1f max=%.1f",
                   allTurnSeconds.count, tracks.map { "\($0.turnsDone)" }.joined(separator: ","),
                   tracks.map(\.turnsStopped).reduce(0, +), tracks.map(\.refusedSends).reduce(0, +), pct(0.5), pct(0.95),
                   allTurnSeconds.last ?? 0))
        say(String(format: "longestNoProgress=%.0fs longestUnexplained=%.0fs stuckEvents=%d windDown=%.1fs logFlush=%.2fs gatesAnswered=%d",
                   tracks.map(\.longestNoProgress).max() ?? 0, tracks.map(\.longestInvisible).max() ?? 0,
                   stuckEvents.count, windDown, flushSeconds, gatesAnswered))
        let cpuWarm = warm.map(\.cpuPct)
        say(String(format: "cpu%% p50=%.0f max=%.0f (samples after 2 min)  ptys peak=%d end=%d afterStop=%d (above start)  processes live peak=%d listed peak=%d",
                   cpuWarm.sorted().dropFirst(cpuWarm.count / 2).first ?? 0, cpuWarm.max() ?? 0,
                   (samples.map(\.ptys).max() ?? 0) - ptys0, (samples.last?.ptys ?? 0) - ptys0, ptysAfter,
                   samples.map(\.liveProcs).max() ?? 0, samples.map(\.procs).max() ?? 0))
        if let quiet {
            say(String(format: "pty quiet spell (chats idle, 10 s): cpu=%.1f%% ptysHeld=%d liveProcesses=%d exitedListed=%d children=%d",
                       quiet.cpuPct, quiet.ptys, quiet.live, quiet.exited, quiet.kids))
        }
        say(String(format: "disk written=%.0fMB (%.1f MB/min) of which chat logs wrote=%.0fMB logFolder=%.1fMB cpu=%.0fs (%.0f%% of one core avg)",
                   samples.last?.diskMB ?? 0, (samples.last?.diskMB ?? 0) / max(1, minutes), samples.last?.logWrittenMB ?? 0,
                   samples.last?.logMB ?? 0,
                   samples.last?.cpu ?? 0, 100 * (samples.last?.cpu ?? 0) / max(1, samples.last?.t ?? 1)))
        say(String(format: "reopen ConversationLog(all chats)=%.2fs longestChat entries=%d rows=%d load+replay=%.3fs replayed=%d",
                   reopenSeconds, longest.vm.entries.count, rows.count, loadSeconds, replayed.count))
        say("server chatRequests=\(st.chatRequests) toolCalls=\(st.toolCallsSent) answers=\(st.answersSent) side=\(st.sideRequests) "
            + "429=\(st.injected429) 500=\(st.injected500) drops=\(st.injectedDrops) stalls=\(st.injectedStalls) "
            + "bigText=\(st.bigTexts) bigTool=\(st.bigToolOutputs) maxConcurrentStreams=\(st.maxActiveStreams) "
            + "maxConns=\(st.maxActiveConnections) connsAccepted=\(st.connectionsAccepted) "
            + "largestRequestKB=\(st.largestRequestBytes / 1024) outMB=\(st.bytesOut >> 20) clientGone=\(st.clientGoneMidStream) clientGoneSide=\(st.clientGoneSide) "
            + "processStarts=\(st.processStarts) leftRunning=\(st.processLeftRunning) processReads=\(st.processReads) processStops=\(st.processStops)")
        for (message, count) in errorCounts.sorted(by: { $0.value > $1.value }) {
            say("error x\(count): \(message)")
        }
        for e in stuckEvents { say(e) }

        // CSV of every sample for plotting.
        let outDir = Self.env["VISION_SOAK_OUT"].map { URL(fileURLWithPath: $0) } ?? FileManager.default.temporaryDirectory
        let csv = "t,mb,fds,threads,children,zombies,lagMaxMs,turns,running,entries,diskMB,logMB,cpuS,cpuPct,ptys,liveProcs,procs,logWrittenMB\n"
            + samples.map { "\($0.t),\($0.mb),\($0.fds),\($0.threads),\($0.kids),\($0.zombies),\($0.lagMax),\($0.turns),\($0.running),\($0.entries),\($0.diskMB),\($0.logMB),\($0.cpu),\($0.cpuPct),\($0.ptys),\($0.liveProcs),\($0.procs),\($0.logWrittenMB)" }
                .joined(separator: "\n")
        let csvURL = outDir.appendingPathComponent(pty ? "vision-soak-pty-samples.csv" : "vision-soak-samples.csv")
        try? csv.write(to: csvURL, atomically: true, encoding: .utf8)
        say("csv \(csvURL.path)")

        let hold = Self.number("VISION_SOAK_HOLD", 0)
        if hold > 0 {
            say("holding \(Int(hold))s for inspection (heap/vmmap/leaks), pid=\(getpid())")
            try? await Task.sleep(nanoseconds: UInt64(hold * 1e9))
        }

        // Hard failures only for what must never happen; everything else is a number to read.
        XCTAssertTrue(stuckEvents.isEmpty, "chats stopped making progress: \(stuckEvents)")
        XCTAssertEqual(kidsAfter.total - kidsAfter.zombies, 0, "child processes outlived Stop")
        XCTAssertLessThan(lagSummary.max, 2000, "the main thread froze for 2 s or more")
        if let quiet {
            XCTAssertGreaterThan(server.stats.processStarts, 0, "the PTY script never started a process")
            // Each live program holds its pty master; an exited one holds nothing. Slack of 2 for a program caught
            // between exiting and its pty closing.
            XCTAssertLessThanOrEqual(quiet.ptys, quiet.live + 2, "exited background processes kept their pty")
            // Idle: a few watchers printing every 5 s. One spinning read source alone is ~100%.
            XCTAssertLessThan(quiet.cpuPct, 50, "a quiet app with exited background processes is using CPU")
            XCTAssertLessThanOrEqual(ptysAfter, 0, "ptys outlived Stop All")
        }
    }

    // MARK: - One very long chat

    func testSoakLongHistory() async throws {
        let turns = Int(Self.number("VISION_SOAK_TURNS", 300))
        // No faults, no pacing: how the cost of a turn grows with the chat's length, nothing else. A window big
        // enough that nothing is compacted away (the worst case: the whole history goes with every request).
        server = SoakModelServer(faults: .none, tokensPerSecond: 0, contextWindow: 2_000_000)
        try server.start()
        transport = makeTransport(contextWindow: 2_000_000)
        let lag = MainLagMonitor()
        lag.start()
        defer { lag.stop() }
        let gateTask = startGateAnswerer {}
        defer { gateTask.cancel() }
        let ws = try workspace("long")
        let vm = transport.newSession(cwd: ws.path)
        say("long start turns=\(turns)")
        var perTurn: [Double] = []
        var bucketLag: [Double] = []
        let mem0 = ProcessProbe.footprintMB()
        for i in 0..<turns {
            let start = Date()
            XCTAssertTrue(transport.send("Long chat turn \(i): look around and report.", sessionID: vm.id))
            try? await Task.sleep(nanoseconds: 5_000_000)
            while vm.running { try? await Task.sleep(nanoseconds: 5_000_000) }
            perTurn.append(Date().timeIntervalSince(start))
            if (i + 1) % 25 == 0 {
                let slice = perTurn.suffix(25)
                bucketLag.append(lag.takeWindowMax())
                say(String(format: "long turns=%d entries=%d avgTurn=%.3fs maxTurn=%.3fs mainLagMax=%.0fms mem=%.1fMB reqKB=%d logMB=%.1f",
                           i + 1, vm.entries.count, slice.reduce(0, +) / Double(slice.count), slice.max() ?? 0,
                           bucketLag.last ?? 0, ProcessProbe.footprintMB(), server.stats.lastRequestBytes / 1024,
                           Double(ProcessProbe.folderBytes(logDir)) / 1_048_576))
            }
        }
        let entries = vm.entries.count
        let flushStart = Date()
        transport.log.flush(wait: true)
        let flush = Date().timeIntervalSince(flushStart)
        let fileBytes = transport.log.storedFile(vm.id).size

        // Reopen: what launching the app again and clicking the chat costs.
        let t0 = Date()
        let reopenedLog = ConversationLog(dir: logDir)
        let logInit = Date().timeIntervalSince(t0)
        let t1 = Date()
        let rows = reopenedLog.loadItems(vm.id)
        let read = Date().timeIntervalSince(t1)
        let t2 = Date()
        let replayed = AppTransport.replayEntries(rows)
        let replay = Date().timeIntervalSince(t2)
        let t3 = Date()
        let messages = AppTransport.replayMessages(replayed)
        let rebuild = Date().timeIntervalSince(t3)
        // The whole host path: a second transport over the same folder, hydrating the chat synchronously
        // (what sending into a not-yet-loaded chat does on the main thread).
        transport.stopAll()
        let second = makeTransport(contextWindow: 2_000_000)
        let again = second.sessions.first { $0.id == vm.id }
        let t4 = Date()
        if let again { second.hydrate(again) }
        let hydrate = Date().timeIntervalSince(t4)
        let lagSummary = lag.summary()
        let firstTen = perTurn.prefix(10).reduce(0, +) / Double(min(10, perTurn.count))
        let lastTen = perTurn.suffix(10).reduce(0, +) / Double(min(10, perTurn.count))
        say("---- long summary ----")
        say(String(format: "long turns=%d entries=%d firstTenAvg=%.3fs lastTenAvg=%.3fs growth=%.1fx mem %.1f→%.1fMB",
                   turns, entries, firstTen, lastTen, lastTen / max(0.0001, firstTen), mem0, ProcessProbe.footprintMB()))
        say(String(format: "long lastRequestKB=%d largestRequestKB=%d chatFileKB=%d flush=%.3fs",
                   server.stats.lastRequestBytes / 1024, server.stats.largestRequestBytes / 1024, fileBytes / 1024, flush))
        say(String(format: "long reopen logInit=%.3fs loadItems=%.3fs replayEntries=%.3fs replayMessages=%.3fs (messages=%d) hydrate(main)=%.3fs hydratedEntries=%d",
                   logInit, read, replay, rebuild, messages.count, hydrate, again?.entries.count ?? -1))
        say(String(format: "long mainLag p99=%.1fms max=%.0fms >250ms=%d >1s=%d",
                   lagSummary.p99, lagSummary.max, lagSummary.over250, lagSummary.over1000))
        second.stopAll()
        // VISION_SOAK_HOLD=<seconds>: keep everything alive so `heap <pid>` / `leaks <pid>` / `vmmap` can look.
        let hold = Self.number("VISION_SOAK_HOLD", 0)
        if hold > 0 {
            say("long holding \(Int(hold))s for inspection, pid=\(getpid())")
            try? await Task.sleep(nanoseconds: UInt64(hold * 1e9))
        }
        withExtendedLifetime(second) {}
    }
}
