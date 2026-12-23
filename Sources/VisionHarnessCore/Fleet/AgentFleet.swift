import Foundation

// MARK: - The fleet
//
// With more than one model server (say two DGX Sparks), one is the *primary*: the main agent talks to
// it. The others are *workers*: subagents run on them, so a fan-out of tasks spreads across machines
// instead of queueing on one. The fleet hands out leases on servers — the least loaded worker first, the
// primary only as overflow — and steers away from a server that has just failed. With a single server
// the fleet is just a concurrency limit on it: subagents run on the provider the chat itself uses.
//
// Whether subagents may run on a server at all is the user's choice, per provider ("Allow subagents"). One
// that may not take them stays in the list, so the UI can show it, but is never leased.
//
// It also keeps the subagents from getting in the way of each other and of the chat they work for:
//   - A server that says "slow down" (`RouteCooldown`) gets no new subagent until it has rested. Then it gets
//     half as many as before, and one more again for every task it finishes and every minute it stays quiet.
//   - Tasks that wait for a slot are parked in one line, and a freed slot is handed to one of them: to the chat
//     with the fewest subagents at work on that server, then to the one that came first. A chat that fans out
//     into twenty tasks doesn't keep another chat's single one waiting for all of them.

/// Where one subagent runs: the server's client and model, its context window, and — when they differ
/// from the parent's — the settings of that server's route (nil = inherit the parent's). Resolved when a
/// lease is granted, not when the fleet is configured: a Spark may have swapped models since.
public struct FleetTarget: Sendable {
    public var client: any LLMClient
    public var model: String
    public var contextWindow: Int?
    public var vision: Bool?
    public var temperature: Double?
    public var maxOutputTokens: Int?

    public init(client: any LLMClient, model: String, contextWindow: Int? = nil,
                vision: Bool? = nil, temperature: Double? = nil, maxOutputTokens: Int? = nil) {
        self.client = client
        self.model = model
        self.contextWindow = contextWindow
        self.vision = vision
        self.temperature = temperature
        self.maxOutputTokens = maxOutputTokens
    }
}

/// One model server as the fleet sees it.
public struct FleetServer: Sendable, Identifiable {
    /// Stable identity (the route id).
    public var id: String
    /// What the user calls it ("spark-2"); shown next to a subagent that ran on it.
    public var label: String
    /// The server the main agent talks to.
    public var isPrimary: Bool
    /// How many subagents may work on it at once.
    public var maxParallel: Int
    /// May see sensitive data (your own hardware — see `RoutePrivacy`): only such a server takes a task marked
    /// sensitive.
    public var isPrivate: Bool
    /// The plan behind it allows interactive use only: it takes no unattended work (the queue, `/goal`).
    public var interactiveOnly: Bool
    /// The user allows subagents on it (`ProviderProfile.allowsSubagents`). False: it is listed, never leased.
    public var takesSubagents: Bool
    /// The route's key in `RouteCooldown`: while that rests, the server gets no new subagent. Nil = it has none.
    public var cooldownKey: String?
    /// Probe the server and return its live client and model. Throws if it can't be reached — a server
    /// that answers no model list at all counts as unreachable. Cancelled with the task that is leasing.
    public var resolve: @Sendable () async throws -> FleetTarget

    public init(id: String, label: String, isPrimary: Bool = false, maxParallel: Int = 2, isPrivate: Bool = true,
                interactiveOnly: Bool = false, takesSubagents: Bool = true, cooldownKey: String? = nil,
                resolve: @escaping @Sendable () async throws -> FleetTarget) {
        self.id = id
        self.label = label
        self.isPrimary = isPrimary
        self.maxParallel = maxParallel
        self.isPrivate = isPrivate
        self.interactiveOnly = interactiveOnly
        self.takesSubagents = takesSubagents
        self.cooldownKey = cooldownKey
        self.resolve = resolve
    }
}

/// A server's standing, for the UI ("spark-2 — 1/2 busy, 14 done").
public struct FleetStatus: Sendable, Hashable, Identifiable {
    public var id: String
    public var label: String
    public var isPrimary: Bool
    public var inFlight: Int
    public var maxParallel: Int
    public var healthy: Bool
    /// When a server that just failed is trusted again; nil while it is healthy.
    public var unhealthyUntil: Date?
    public var completed: Int
    public var failed: Int
    /// The user allows subagents on it.
    public var takesSubagents: Bool
    /// How many subagents it gets at once right now: `maxParallel`, or fewer for a while after it said to slow down.
    public var currentLimit: Int
    /// Until when it gets no new subagent because it said to slow down; nil while it isn't resting.
    public var restingUntil: Date?

    /// `currentLimit` nil = the full `maxParallel`.
    public init(id: String, label: String, isPrimary: Bool, inFlight: Int, maxParallel: Int,
                healthy: Bool, unhealthyUntil: Date? = nil, completed: Int, failed: Int,
                takesSubagents: Bool = true, currentLimit: Int? = nil, restingUntil: Date? = nil) {
        self.id = id
        self.label = label
        self.isPrimary = isPrimary
        self.inFlight = inFlight
        self.maxParallel = maxParallel
        self.healthy = healthy
        self.unhealthyUntil = unhealthyUntil
        self.completed = completed
        self.failed = failed
        self.takesSubagents = takesSubagents
        self.currentLimit = currentLimit ?? maxParallel
        self.restingUntil = restingUntil
    }
}

/// No configured server can take the task: none answered, or none may.
public struct FleetUnavailableError: Error, LocalizedError, Sendable {
    public let message: String
    /// The last server's own error, when there was one.
    public let underlying: (any Error)?

    public init(_ message: String, underlying: (any Error)? = nil) {
        self.message = message
        self.underlying = underlying
    }

    public var errorDescription: String? { message }
}

/// A slot on one server. Call `release()` when the work is over (`defer` is the usual place) and
/// `fail(_:)` first if the server itself was the problem, so the next task goes elsewhere.
///
/// Swift has no `IDisposable`, so release is explicit and idempotent. It deliberately does not happen in
/// `deinit`: the optimizer may drop a reference right after its last use, and a slot must be held for as
/// long as the caller says, not as long as the compiler happens to keep the object.
public final class FleetLease: @unchecked Sendable {
    public let server: FleetServer
    public let target: FleetTarget
    public var label: String { server.label }

    private let fleet: AgentFleet
    /// Whose subagent it is (see `AgentFleet.acquire`).
    private let owner: String
    private let lock = NSLock()
    private var released = false
    private var failed = false
    private var abandoned = false

    init(fleet: AgentFleet, owner: String, server: FleetServer, target: FleetTarget) {
        self.fleet = fleet
        self.owner = owner
        self.server = server
        self.target = target
    }

    /// The server misbehaved (unreachable, overloaded, erroring): keep new work away from it for a while.
    /// An error that is the request's own (a malformed prompt) is counted but does not blacklist the server.
    /// One that says to slow down also halves how many subagents it gets.
    public func fail(_ error: Error) {
        lock.withLock { failed = true }
        fleet.markFailed(server.id, error)
    }

    /// The work was stopped rather than finished or failed: free the slot without counting a success
    /// (which would also clear a blacklisting the server earned).
    public func abandon() {
        lock.withLock { abandoned = true }
    }

    /// Give the slot back. Only the first call does anything.
    public func release() {
        let outcome: (failed: Bool, counted: Bool)? = lock.withLock {
            guard !released else { return nil }
            released = true
            return (failed, !abandoned)
        }
        guard let outcome else { return }
        fleet.release(server.id, owner: owner, failed: outcome.failed, counted: outcome.counted)
    }
}

/// Thread-safe; one per app, shared by every chat so two chats can't both fill the same Spark.
///
/// How the lock is used: every change to the state, and every look at it, happens under `lock`; what follows from a
/// change — a parked task resumed, `onChange` told — happens after it is dropped (`update`, `raiseChanged`). Functions
/// whose name ends in `Locked` are called with it held. The cool-down's own lock may be taken inside this one, never
/// the other way round: it tells the fleet about a hold after dropping its lock.
public final class AgentFleet: @unchecked Sendable {
    private struct State {
        var inFlight = 0
        var completed = 0
        var failed = 0
        var unhealthyUntil: Date?
        /// How many of `inFlight` belong to each owner, for sharing the slots fairly.
        var owners: [String: Int] = [:]
        /// How many subagents it gets while it is eased back in after "slow down" (before `quietSince`'s minutes are
        /// added, see `limitLocked`); nil = as many as it is set to.
        var reduced: Int?
        /// The quiet minutes that give the limit back are counted from here.
        var quietSince: Date?
        /// Until then, another "slow down" is the same one again, heard by another task, and doesn't halve twice.
        var slowUntil: Date?
    }

    /// What one task asks for. It keeps its ticket, and so its place in line, when a server it was given doesn't
    /// answer and it needs another.
    private struct Request {
        let ticket: UInt64
        let preferred: String?
        let sensitive: Bool
        let unattended: Bool
        let owner: String
        /// The servers that didn't answer when it was about to run there, and the last one's error.
        var tried: Set<String> = []
        var lastError: (any Error)?
    }

    /// A task waiting in `place` for a slot. Whoever takes it out of `parked` (under the lock) resumes it, once.
    private struct Parked {
        let request: Request
        let continuation: CheckedContinuation<FleetServer, any Error>
    }

    /// The end of a wait, to be sent once the lock is dropped.
    private struct Answer {
        let continuation: CheckedContinuation<FleetServer, any Error>
        let result: Result<FleetServer, any Error>

        func send() {
            switch result {
            case .success(let server): continuation.resume(returning: server)
            case .failure(let error): continuation.resume(throwing: error)
            }
        }
    }

    /// The moment a decision is made for, and which servers rest at that moment, and until when.
    private struct Moment {
        let at: Date
        var resting: [String: Date] = [:]
    }

    private let lock = NSLock()
    private let now: @Sendable () -> Date
    private let cooldown: RouteCooldown
    private let nap: TimeInterval
    private var configured: [FleetServer] = []
    private var states: [String: State] = [:]
    private var parked: [Parked] = []
    private var lastTicket: UInt64 = 0
    private var unhealthyForSeconds: TimeInterval = 60
    private var primaryTakesOverflow = true
    private var changeHandler: (@Sendable () -> Void)?
    /// Looks at the line again when a server's time-out is over, with nothing else to say so; one for all that wait.
    private var timer: Task<Void, Never>?
    private var timerDue: Date?
    /// The fleet's ticket with the cool-down (`RouteCooldown.observe`).
    private var observation: UInt64?

    /// A quiet stretch this long gives a server that said to slow down one more subagent back.
    static let quietStretch: TimeInterval = 60

    /// `now` is injectable so a test can move past a blacklisting without waiting a minute, and `cooldown` so it has
    /// one to itself. The timer re-reads the clock at least every `nap` seconds, which is also what notices, soon after
    /// the Mac wakes, that a wait ended while it slept (a sleeping task's own timer stands still meanwhile).
    public init(now: @escaping @Sendable () -> Date = { Date() }, cooldown: RouteCooldown = .shared,
                nap: TimeInterval = 10) {
        self.now = now
        self.cooldown = cooldown
        self.nap = nap
        observation = cooldown.observe { [weak self] key in self?.routeRests(key) }
    }

    deinit {
        timer?.cancel()
        if let observation { cooldown.stopObserving(observation) }
    }

    /// A server that just failed is left alone this long (unless every server is down).
    public var unhealthyFor: TimeInterval {
        get { lock.withLock { unhealthyForSeconds } }
        set { lock.withLock { unhealthyForSeconds = newValue } }
    }

    /// When every worker is busy, let subagents run on the primary too (a vLLM server batches requests,
    /// so this is usually a gain). False keeps the primary free for the main agent.
    public var usePrimaryWhenWorkersBusy: Bool {
        get { lock.withLock { primaryTakesOverflow } }
        set { update { primaryTakesOverflow = newValue } }
    }

    /// Called (on any thread, never with the fleet's lock held — a handler may call `snapshot()`) when a
    /// lease is granted or released, a server fails or says to slow down, or the set changes.
    public var onChange: (@Sendable () -> Void)? {
        get { lock.withLock { changeHandler } }
        set { lock.withLock { changeHandler = newValue } }
    }

    /// Every configured server, also the ones that take no subagents.
    public var servers: [FleetServer] { lock.withLock { configured } }

    /// Whether another server than the primary takes subagents.
    public var hasWorkers: Bool { lock.withLock { hasWorkersLocked } }

    /// Whether any server takes subagents. False: there is nothing to offer the agent tools for.
    public var takesSubagents: Bool { lock.withLock { configured.contains { $0.takesSubagents } } }

    /// How many subagents can be at work at once, over all the servers that take them (when none is resting).
    public var capacity: Int {
        lock.withLock {
            configured.reduce(0) { $0 + ($1.takesSubagents ? max(1, $1.maxParallel) : 0) }
        }
    }

    /// How many subagents of a chat can be at work at once: over the servers its tasks may go to, so without the ones
    /// for interactive use only when its work is unattended, and without the primary while that is kept free for the
    /// main agent. 0: there is nothing to offer it the agent tools for. 1: they work one after the other.
    public func places(unattended: Bool) -> Int {
        lock.withLock {
            let allowed = allowedLocked(unattended: unattended)
            let workers = allowed.filter { !$0.isPrimary }
            let used = primaryTakesOverflow || workers.isEmpty ? allowed : workers
            return used.reduce(0) { $0 + max(1, $1.maxParallel) }
        }
    }

    /// How many servers may take such a task. With one there is nowhere to move it to when that fails.
    func choices(sensitive: Bool, unattended: Bool) -> Int {
        lock.withLock { eligibleLocked(sensitive: sensitive, unattended: unattended).count }
    }

    /// How many tasks wait for a slot, for tests and diagnostics.
    var waiting: Int { lock.withLock { parked.count } }

    /// Replace the set of servers (Settings changed, the route was switched). Work already leased carries
    /// on; counters of servers that stay are kept.
    public func configure(_ servers: [FleetServer]) {
        update {
            configured = servers
            for server in servers where states[server.id] == nil { states[server.id] = State() }
            for gone in Array(states.keys) where !servers.contains(where: { $0.id == gone }) {
                if states[gone]?.inFlight == 0 { states[gone] = nil }
            }
            // One may have been resting before it was added here.
            let at = now()
            for server in servers { noteHoldLocked(server, at) }
        }
        raiseChanged()
    }

    public func snapshot() -> [FleetStatus] {
        lock.withLock {
            let at = now()
            return configured.map { server in
                let state = states[server.id] ?? State()
                let pending = state.unhealthyUntil.flatMap { $0 > at ? $0 : nil }
                return FleetStatus(id: server.id, label: server.label, isPrimary: server.isPrimary,
                                   inFlight: state.inFlight, maxParallel: server.maxParallel,
                                   healthy: isHealthyLocked(state, at), unhealthyUntil: pending,
                                   completed: state.completed, failed: state.failed,
                                   takesSubagents: server.takesSubagents, currentLimit: limitLocked(server, at),
                                   restingUntil: restingUntilLocked(server, at))
            }
        }
    }

    // MARK: Leasing

    /// What a task marked sensitive is told when nothing private can take it.
    public static let noPrivateServer =
        "No private server is free for a sensitive task. Do it yourself, or rewrite it without the sensitive details and try again."

    /// What a task is told when the user allows subagents on no provider.
    public static let subagentsOff =
        "Subagents are off: no model provider here allows them. Do the work yourself. The user can switch them on with \u{201C}Allow subagents\u{201D} on a provider in Settings ▸ AI Models."

    /// Wait for a free slot on a suitable server and lease it. Only servers the user allows subagents on are
    /// considered, whatever the task. `preferred` names a server the caller would like (matched against the label and
    /// id); it is a preference, not a demand. A `sensitive` task runs only on a private server: a private worker, else
    /// the primary when it is private and may take subagents. An `unattended` one (for the queue or `/goal`) never runs
    /// on a server whose plan allows interactive use only. `owner` is the chat the task is for: a freed slot goes to the
    /// waiting chat with the fewest subagents at work on that server, then to the task that has waited longest (tasks
    /// without an owner count as one chat's).
    ///
    /// A server that said to slow down gets no task until it has rested; when every one that could take it rests, this
    /// waits. Throws `FleetUnavailableError` when no server can be reached (or none takes subagents, or for a sensitive
    /// task none is private), and `CancellationError` when the task is cancelled while it waits (a lease already being
    /// resolved is given back).
    public func acquire(preferred: String? = nil, sensitive: Bool = false, unattended: Bool = false,
                        owner: String? = nil) async throws -> FleetLease {
        let ticket: UInt64 = lock.withLock {
            lastTicket &+= 1
            return lastTicket
        }
        var request = Request(ticket: ticket, preferred: preferred, sensitive: sensitive, unattended: unattended,
                              owner: owner ?? "")
        while true {
            try Task.checkCancellation()
            let server = try await place(request)
            raiseChanged()
            do {
                // Stopped just as it was given the slot: no need to ask the server anything.
                try Task.checkCancellation()
                let target = try await server.resolve()
                return FleetLease(fleet: self, owner: request.owner, server: server, target: target)
            } catch {
                if Task.isCancelled {
                    release(server.id, owner: request.owner, failed: false, counted: false)
                    throw CancellationError()
                }
                // Couldn't reach it: note that, free the slot, and try the next server. One that rests since isn't
                // crossed off: it is waited for like any other that rests.
                request.lastError = error
                if !isResting(server) { request.tried.insert(server.id) }
                markFailed(server.id, error)
                release(server.id, owner: request.owner, failed: true, counted: true)
            }
        }
    }

    /// Wait in line for a server with a slot for this task. The slot is already counted as taken when this returns.
    private func place(_ request: Request) async throws -> FleetServer {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<FleetServer, any Error>) in
                // Cancellation is checked under the lock: a cancel that lands before the task is in line is seen here,
                // and one that lands after finds it there (`onCancel` below takes the same lock).
                let answers: [Answer] = lock.withLock {
                    if Task.isCancelled {
                        return [Answer(continuation: continuation, result: .failure(CancellationError()))]
                    }
                    parked.append(Parked(request: request, continuation: continuation))
                    return settleLocked()
                }
                answers.forEach { $0.send() }
            }
        } onCancel: {
            var stopped: Parked?
            update {
                if let index = parked.firstIndex(where: { $0.request.ticket == request.ticket }) {
                    stopped = parked.remove(at: index)
                }
            }
            // Not in line any more: it was given a slot already, which `acquire` gives back.
            stopped?.continuation.resume(throwing: CancellationError())
        }
    }

    /// Make a change to the state, hand out the slots it freed, and resume the tasks that got one (or that can't get
    /// one any more) once the lock is dropped.
    private func update(_ change: () -> Void) {
        let answers: [Answer] = lock.withLock {
            change()
            return settleLocked()
        }
        answers.forEach { $0.send() }
    }

    /// Hand every slot that is free to a waiting task that may use it, and have the timer look again when the next
    /// server's time-out ends. Called after every change, so nobody has to be woken to find out whether there is
    /// something for them.
    private func settleLocked() -> [Answer] {
        guard !parked.isEmpty else {
            setTimerLocked(nil)
            return []
        }
        var answers: [Answer] = []
        // Those that wait for something that can't come any more (the last server went, or subagents were switched off).
        var waiting: [Parked] = []
        for one in parked {
            if let problem = problemLocked(one.request) {
                answers.append(Answer(continuation: one.continuation, result: .failure(problem)))
            } else {
                waiting.append(one)
            }
        }
        parked = waiting

        var moment = Moment(at: now())
        for server in configured {
            if let until = restingUntilLocked(server, moment.at) { moment.resting[server.id] = until }
        }
        while let next = nextLocked(moment) {
            let one = parked.remove(at: next.index)
            states[next.server.id, default: State()].inFlight += 1
            states[next.server.id]?.owners[one.request.owner, default: 0] += 1
            answers.append(Answer(continuation: one.continuation, result: .success(next.server)))
        }
        setTimerLocked(nextLookLocked(moment))
        return answers
    }

    /// The next waiting task to be given a slot, and where: of all that could start now, the one whose chat has the
    /// fewest subagents at work on that server, then the one that has waited longest.
    private func nextLocked(_ moment: Moment) -> (index: Int, server: FleetServer)? {
        var best: (index: Int, server: FleetServer, working: Int, ticket: UInt64)?
        for (index, one) in parked.enumerated() {
            guard let server = chooseLocked(one.request, moment) else { continue }
            let working = states[server.id]?.owners[one.request.owner] ?? 0
            let ticket = one.request.ticket
            if let current = best, (current.working, current.ticket) < (working, ticket) { continue }
            best = (index, server, working, ticket)
        }
        guard let found = best else { return nil }
        return (index: found.index, server: found.server)
    }

    /// Why no server will ever take this task as things stand; nil while there is something to wait for.
    private func problemLocked(_ request: Request) -> FleetUnavailableError? {
        if configured.isEmpty { return FleetUnavailableError("No model server is configured.") }
        if !configured.contains(where: { $0.takesSubagents }) { return FleetUnavailableError(Self.subagentsOff) }
        let eligible = eligibleLocked(request)
        if eligible.isEmpty, !request.sensitive {
            return FleetUnavailableError("No model that allows subagents may take unattended work: each one is for interactive use only under its plan's terms. Do the work yourself.")
        }
        // Every server that may take it was tried and failed (or, for a sensitive task, there is none):
        // say so rather than wait for something that can't come.
        guard eligible.allSatisfy({ request.tried.contains($0.id) }) else { return nil }
        if request.sensitive { return FleetUnavailableError(Self.noPrivateServer, underlying: request.lastError) }
        return FleetUnavailableError("No model server answered"
                                     + (request.lastError.map { ": \($0.localizedDescription)" } ?? "."),
                                     underlying: request.lastError)
    }

    // MARK: Looking again

    /// When something changes for a waiting task with nothing else to say so: a server it could use has rested, is
    /// trusted again after a failure, or gets one more subagent after a quiet minute. Nil when only a release helps.
    private func nextLookLocked(_ moment: Moment) -> Date? {
        var soonest: Date?
        func consider(_ date: Date?) {
            guard let date, date > moment.at else { return }
            if let known = soonest, known <= date { return }
            soonest = date
        }
        var seen = Set<String>()
        for one in parked {
            for server in eligibleLocked(one.request) where !one.request.tried.contains(server.id) {
                guard seen.insert(server.id).inserted else { continue }
                consider(moment.resting[server.id])
                consider(states[server.id]?.unhealthyUntil)
                consider(nextRaiseLocked(server, moment.at))
            }
        }
        return soonest
    }

    /// Have the line looked at again at `due` (nil = no need).
    private func setTimerLocked(_ due: Date?) {
        guard due != timerDue else { return }
        timer?.cancel()
        timer = nil
        timerDue = due
        guard let due else { return }
        let now = self.now, nap = self.nap
        timer = Task { [weak self] in
            while true {
                let left = due.timeIntervalSince(now())
                if left <= 0 { break }
                let rest = max(0.001, min(left, nap))
                do { try await Task.sleep(nanoseconds: UInt64(rest * 1_000_000_000)) } catch { return }
            }
            self?.lookAgain(due)
        }
    }

    private func lookAgain(_ due: Date) {
        update {
            // This one has gone off; if there is more to wait for, the look sets the next.
            if timerDue == due {
                timer = nil
                timerDue = nil
            }
        }
    }

    /// Whether `error` is the server's fault rather than the request's — the kind of failure another
    /// server might not have.
    public static func isServerFault(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        // Credentials that one server rejects may be fine on another (a worker with a stale key, a
        // Bedrock sign-in that expired), and so may a certificate this Mac doesn't trust.
        if let llm = error as? LLMError {
            switch llm {
            case .http(let status, _), .rejected(let status, _, _, _), .throttled(let status, _, _):
                if status == 401 || status == 403 || status == OpenAIClient.untrustedCertificateStatus { return true }
            default:
                break
            }
        }
        // Whatever the retry policy would wait out — unreachable, overloaded, restarting, swapping models,
        // "still loading" — is that server's problem, and another server may not have it. What it would give
        // up on at once is the request's.
        return RequestRetry.disposition(for: error) != .fail
    }

    /// Whether `error` is a server saying it gets too many requests (as opposed to being down).
    static func saysSlowDown(_ error: Error) -> Bool {
        switch error as? LLMError {
        case .throttled(_, _, _)?, .http(429, _)?, .rejected(429, _, _, _)?: true
        default: false
        }
    }

    func markFailed(_ id: String, _ error: Error) {
        guard Self.isServerFault(error) || error is FleetUnavailableError else { return }
        update {
            guard states[id] != nil else { return }
            let at = now()
            states[id]?.unhealthyUntil = at.addingTimeInterval(unhealthyForSeconds)
            if Self.saysSlowDown(error), let server = configured.first(where: { $0.id == id }) {
                // Its route is usually resting already, which says it better: until when, and that it is the same one.
                if restingUntilLocked(server, at) != nil {
                    noteHoldLocked(server, at)
                } else {
                    easeOffLocked(server, quietSince: at, slowUntil: at.addingTimeInterval(unhealthyForSeconds), at)
                }
            }
        }
        raiseChanged()
    }

    func release(_ id: String, owner: String, failed: Bool, counted: Bool) {
        update {
            guard var state = states[id] else { return }
            state.inFlight = max(0, state.inFlight - 1)
            let working = (state.owners[owner] ?? 0) - 1
            state.owners[owner] = working > 0 ? working : nil
            if failed {
                state.failed += 1
            } else if counted {
                state.completed += 1
                state.unhealthyUntil = nil   // it just did real work
            }
            let server = configured.first { $0.id == id }
            if state.inFlight == 0, server == nil {
                states[id] = nil
            } else {
                states[id] = state
                if !failed, counted, let server { finishedOneLocked(server, now()) }
            }
        }
        raiseChanged()
    }

    // MARK: Slowing down

    /// A route starts to rest (`RouteCooldown`): a subagent's request was told to slow down, or the chat's own.
    private func routeRests(_ key: String) {
        var concerned = false
        update {
            let at = now()
            for server in configured where server.cooldownKey == key {
                noteHoldLocked(server, at)
                concerned = true
            }
        }
        if concerned { raiseChanged() }
    }

    private func isResting(_ server: FleetServer) -> Bool {
        lock.withLock { restingUntilLocked(server, now()) != nil }
    }

    private func restingUntilLocked(_ server: FleetServer, _ at: Date) -> Date? {
        guard let key = server.cooldownKey else { return nil }
        return cooldown.active(key, now: at)?.until
    }

    /// Ease off a server whose route rests; nothing to do when it doesn't, or when this hold is known.
    private func noteHoldLocked(_ server: FleetServer, _ at: Date) {
        guard let until = restingUntilLocked(server, at) else { return }
        easeOffLocked(server, quietSince: until, slowUntil: until, at)
    }

    /// The server said to slow down: halve how many subagents it gets, never below one — once, however many tasks hear
    /// it, and again when it still says so after the last time was over (`slowUntil`).
    private func easeOffLocked(_ server: FleetServer, quietSince: Date, slowUntil: Date, _ at: Date) {
        guard var state = states[server.id] else { return }
        let knownAlready = state.slowUntil.map { $0 > at } ?? false
        if !knownAlready {
            let half = max(1, limitLocked(server, at) / 2)
            state.reduced = half < max(1, server.maxParallel) ? half : nil
            state.quietSince = quietSince
        } else {
            state.quietSince = max(state.quietSince ?? quietSince, quietSince)
        }
        state.slowUntil = max(state.slowUntil ?? slowUntil, slowUntil)
        states[server.id] = state
    }

    /// How many subagents the server gets at once now: what it is set to, or fewer while it is eased back in.
    private func limitLocked(_ server: FleetServer, _ at: Date) -> Int {
        let full = max(1, server.maxParallel)
        guard let state = states[server.id], let reduced = state.reduced else { return full }
        return min(full, reduced + Self.quietStretches(since: state.quietSince, at))
    }

    /// The server finished a task: one more at a time from now on, if it was eased off. A task that finishes while the
    /// server still rests was let in before, and says nothing about what it takes afterwards.
    private func finishedOneLocked(_ server: FleetServer, _ at: Date) {
        guard var state = states[server.id], let reduced = state.reduced, let since = state.quietSince, at >= since else { return }
        let stretches = Self.quietStretches(since: since, at)
        let raised = reduced + stretches + 1
        state.reduced = raised < max(1, server.maxParallel) ? raised : nil
        state.quietSince = since.addingTimeInterval(Double(stretches) * Self.quietStretch)
        states[server.id] = state
    }

    /// When a server that is eased back in gets its next subagent for having been quiet; nil when it has all it is set to.
    private func nextRaiseLocked(_ server: FleetServer, _ at: Date) -> Date? {
        guard limitLocked(server, at) < max(1, server.maxParallel), let since = states[server.id]?.quietSince else { return nil }
        return since.addingTimeInterval(Double(Self.quietStretches(since: since, at) + 1) * Self.quietStretch)
    }

    private static func quietStretches(since: Date?, _ at: Date) -> Int {
        guard let since, at > since else { return 0 }
        // A hair of slack: dates are floating point, and the timer set for the end of a stretch must find it over.
        return Int(min((at.timeIntervalSince(since) + 0.001) / quietStretch, 1_000))
    }

    // MARK: Choosing

    /// The servers a task may run on: any that takes subagents, or for a sensitive task the private workers — and the
    /// primary when it is private and may take them (it always may when no other server does). Unattended work leaves
    /// out the servers that are for interactive use only.
    private func eligibleLocked(_ request: Request) -> [FleetServer] {
        eligibleLocked(sensitive: request.sensitive, unattended: request.unattended)
    }

    private func eligibleLocked(sensitive: Bool, unattended: Bool) -> [FleetServer] {
        let allowed = allowedLocked(unattended: unattended)
        guard sensitive else { return allowed }
        let primaryMay = primaryTakesOverflow || !hasWorkersLocked
        return allowed.filter { $0.isPrivate && (!$0.isPrimary || primaryMay) }
    }

    /// The servers that take subagents; for unattended work without those for interactive use only.
    private func allowedLocked(unattended: Bool) -> [FleetServer] {
        configured.filter { $0.takesSubagents && !(unattended && $0.interactiveOnly) }
    }

    private var hasWorkersLocked: Bool { configured.contains { !$0.isPrimary && $0.takesSubagents } }

    private func chooseLocked(_ request: Request, _ moment: Moment) -> FleetServer? {
        let candidates = eligibleLocked(request).filter { !request.tried.contains($0.id) }
        // One that rests is not used at all, not even when it is the only one: it asked for that.
        let awake = candidates.filter { moment.resting[$0.id] == nil }
        if awake.isEmpty { return nil }
        // Skip servers that just failed — unless that would leave none. (One that only rests is not down: it is worth
        // waiting for, and by then the ones that failed may be trusted again.)
        var healthy = awake.filter { isHealthyLocked(states[$0.id], moment.at) }
        if healthy.isEmpty {
            if candidates.contains(where: { moment.resting[$0.id] != nil && isHealthyLocked(states[$0.id], moment.at) }) {
                return nil
            }
            healthy = awake
        }

        func pick(from pool: [FleetServer]) -> FleetServer? {
            var best: (server: FleetServer, load: Double, index: Int)?
            for server in pool {
                let working = states[server.id]?.inFlight ?? 0
                let limit = limitLocked(server, moment.at)
                guard working < limit else { continue }
                let load = Double(working) / Double(limit)
                let index = configured.firstIndex { $0.id == server.id } ?? Int.max
                if let current = best, (current.load, current.index) <= (load, index) { continue }
                best = (server, load, index)
            }
            return best?.server
        }

        if let wanted = request.preferred?.trimmingCharacters(in: .whitespacesAndNewlines), !wanted.isEmpty {
            let matches = healthy.filter {
                $0.label.range(of: wanted, options: .caseInsensitive) != nil
                    || $0.id.range(of: wanted, options: .caseInsensitive) != nil
            }
            if let favourite = pick(from: matches) { return favourite }
        }
        let workers = healthy.filter { !$0.isPrimary }
        if let worker = pick(from: workers) { return worker }
        let primaries = healthy.filter(\.isPrimary)
        // For a sensitive task the primary is eligible only when it is private and may take subagents.
        if request.sensitive { return pick(from: primaries) }
        // No workers to be had (none at all, or each one down or resting), or the primary may take overflow: use it.
        // Otherwise wait for a worker.
        if workers.isEmpty || primaryTakesOverflow { return pick(from: primaries) }
        return nil
    }

    private func isHealthyLocked(_ state: State?, _ at: Date) -> Bool {
        guard let until = state?.unhealthyUntil else { return true }
        return until <= at
    }

    /// Outside the lock, always: the state is settled before anyone is told, so a listener can look at the
    /// fleet (or even lease from it) without deadlocking or losing a slot.
    private func raiseChanged() {
        onChange?()
    }
}
