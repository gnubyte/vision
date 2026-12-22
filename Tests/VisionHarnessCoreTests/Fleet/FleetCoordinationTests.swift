import XCTest
@testable import VisionHarnessCore

/// Which servers take subagents at all, how a server that says "slow down" is eased off and back in, and how the
/// chats share the slots. The clock and the cool-down are the test's own, so nothing here waits for real minutes.
final class FleetCoordinationTests: XCTestCase {
    private let clock = FleetTestClock()
    private let cooldown = RouteCooldown()

    /// A fleet that runs on the test's clock: its timer looks at it every few milliseconds.
    private func makeFleet(_ servers: [FleetServer]) -> AgentFleet {
        let clock = self.clock
        let fleet = AgentFleet(now: { clock.now }, cooldown: cooldown, nap: 0.005)
        fleet.configure(servers)
        return fleet
    }

    private func server(_ id: String, primary: Bool = false, max: Int = 2, isPrivate: Bool = true,
                        interactiveOnly: Bool = false, takes: Bool = true, key: String? = nil) -> FleetServer {
        FleetServer(id: id, label: id, isPrimary: primary, maxParallel: max, isPrivate: isPrivate,
                    interactiveOnly: interactiveOnly, takesSubagents: takes, cooldownKey: key) {
            FleetTarget(client: FleetReportsClient(id), model: "model-" + id, contextWindow: 8_000)
        }
    }

    /// The server behind `key` says to slow down, for `seconds` from now.
    private func rest(_ key: String, _ seconds: TimeInterval) {
        cooldown.hold(key, for: seconds, status: 429, body: "slow down", now: clock.now)
    }

    private func status(_ fleet: AgentFleet, _ id: String, file: StaticString = #filePath, line: UInt = #line) throws -> FleetStatus {
        try XCTUnwrap(fleet.snapshot().first { $0.id == id }, "no server \(id) in the snapshot", file: file, line: line)
    }

    /// Wait until `count` tasks are in line, so a test knows who came first.
    private func inLine(_ fleet: AgentFleet, _ count: Int, file: StaticString = #filePath, line: UInt = #line) async {
        let there = await fleetEventually { fleet.waiting == count }
        XCTAssertTrue(there, "\(fleet.waiting) waiting, expected \(count)", file: file, line: line)
    }

    private func message(_ work: @escaping @Sendable () async throws -> FleetLease) async -> String {
        do {
            let lease = try await FleetPending(work).value()
            lease.release()
            return "ran on \(lease.label)"
        } catch let error as FleetUnavailableError {
            return error.message
        } catch {
            return "\(error)"
        }
    }

    // MARK: Who takes subagents

    func testAServerThatTakesNoSubagentsIsListedButNeverLeased() async throws {
        let fleet = makeFleet([server("primary", primary: true, max: 4, takes: false), server("worker", max: 1)])
        XCTAssertEqual(fleet.servers.map(\.id), ["primary", "worker"])
        XCTAssertEqual(fleet.snapshot().map(\.takesSubagents), [false, true])
        XCTAssertTrue(fleet.takesSubagents)
        XCTAssertEqual(fleet.capacity, 1, "only what may run counts")

        // The primary may take overflow (the default), and is even asked for by name: still not.
        let held = try await fleet.acquire(preferred: "primary")
        XCTAssertEqual(held.label, "worker")
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        XCTAssertFalse(waiting.isDone, "it waits for the worker rather than going to the primary")
        held.release()
        let lease = try await waiting.value()
        XCTAssertEqual(lease.label, "worker")
        lease.release()
    }

    func testWithSubagentsOffEverywhereEveryKindOfTaskIsToldSo() async {
        let fleet = makeFleet([server("primary", primary: true, takes: false), server("other", takes: false)])
        XCTAssertFalse(fleet.takesSubagents)
        XCTAssertFalse(fleet.hasWorkers)
        XCTAssertEqual(fleet.capacity, 0)
        let ordinary = await message { try await fleet.acquire() }
        XCTAssertEqual(ordinary, AgentFleet.subagentsOff)
        let sensitive = await message { try await fleet.acquire(sensitive: true) }
        XCTAssertEqual(sensitive, AgentFleet.subagentsOff)
        let unattended = await message { try await fleet.acquire(unattended: true) }
        XCTAssertEqual(unattended, AgentFleet.subagentsOff)
        XCTAssertTrue(AgentFleet.subagentsOff.contains("Allow subagents"), "it names the switch")
    }

    func testSwitchingSubagentsOffEndsTheWaitOfATaskInLine() async throws {
        let fleet = makeFleet([server("only", primary: true, max: 1)])
        let held = try await fleet.acquire()
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        fleet.configure([server("only", primary: true, max: 1, takes: false)])
        do {
            _ = try await waiting.value()
            XCTFail("nothing may take it any more")
        } catch let error as FleetUnavailableError {
            XCTAssertEqual(error.message, AgentFleet.subagentsOff)
        }
        // The one at work carries on and gives its slot back as ever.
        XCTAssertEqual(try status(fleet, "only").inFlight, 1)
        held.release()
        XCTAssertEqual(try status(fleet, "only").inFlight, 0)
    }

    func testAPrimaryWithoutOtherWillingServersTakesThemAll() async throws {
        // "Use the primary too" is about overflow from other servers: with none that may help, it takes everything.
        let fleet = makeFleet([server("primary", primary: true, max: 2), server("other", takes: false)])
        fleet.usePrimaryWhenWorkersBusy = false
        let ordinary = try await fleet.acquire()
        let sensitive = try await fleet.acquire(sensitive: true)
        XCTAssertEqual([ordinary.label, sensitive.label], ["primary", "primary"])
        XCTAssertFalse(fleet.hasWorkers, "a server that takes no subagents is no worker")
        ordinary.release()
        sensitive.release()
    }

    func testSensitiveAndUnattendedWorkKeepOffServersThatTakeNoSubagentsToo() async {
        let noPrivate = makeFleet([server("spark", primary: true, takes: false), server("kimi", isPrivate: false)])
        let sensitive = await message { try await noPrivate.acquire(sensitive: true) }
        XCTAssertEqual(sensitive, AgentFleet.noPrivateServer)
        let interactive = makeFleet([server("spark", primary: true, takes: false), server("qwen", interactiveOnly: true)])
        let unattended = await message { try await interactive.acquire(unattended: true) }
        XCTAssertTrue(unattended.contains("interactive use only"), unattended)
        // The primary may well be free of such terms, and what is left to do is said.
        XCTAssertTrue(unattended.hasPrefix("No model that allows subagents may take unattended work"), unattended)
        XCTAssertTrue(unattended.hasSuffix("Do the work yourself."), unattended)
    }

    func testThePlacesAreThoseTheTasksOfAChatMayGoTo() {
        let fleet = makeFleet([server("spark", primary: true, max: 4), server("qwen", max: 3, interactiveOnly: true),
                               server("spare", max: 8, takes: false)])
        XCTAssertEqual(fleet.places(unattended: false), 7)
        XCTAssertEqual(fleet.places(unattended: true), 4, "the queue and a goal keep off a plan for interactive use only")
        fleet.usePrimaryWhenWorkersBusy = false
        XCTAssertEqual(fleet.places(unattended: false), 3, "the primary is kept free")
        XCTAssertEqual(fleet.places(unattended: true), 4, "but takes them when no other server may")

        // Only such a plan allows subagents: a chat has them, unattended work has none to offer.
        fleet.configure([server("spark", primary: true, max: 4, takes: false), server("qwen", max: 1, interactiveOnly: true)])
        XCTAssertEqual(fleet.places(unattended: false), 1)
        XCTAssertEqual(fleet.places(unattended: true), 0)
        fleet.configure([])
        XCTAssertEqual(fleet.places(unattended: false), 0)
    }

    func testATaskCanOnlyMoveToAServerThatMayTakeIt() {
        let fleet = makeFleet([server("spark", primary: true), server("qwen", isPrivate: false, interactiveOnly: true),
                               server("spare", takes: false)])
        XCTAssertEqual(fleet.choices(sensitive: false, unattended: false), 2)
        XCTAssertEqual(fleet.choices(sensitive: false, unattended: true), 1)
        XCTAssertEqual(fleet.choices(sensitive: true, unattended: false), 1)
    }

    func testAllowingThePrimaryToHelpReachesTheTasksAlreadyWaiting() async throws {
        let fleet = makeFleet([server("primary", primary: true), server("worker", max: 1)])
        fleet.usePrimaryWhenWorkersBusy = false
        let held = try await fleet.acquire()
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        fleet.usePrimaryWhenWorkersBusy = true
        let lease = try await waiting.value()
        XCTAssertEqual(lease.label, "primary")
        lease.release()
        held.release()
    }

    // MARK: Resting

    func testARestingServerGetsNoNewSubagentUntilItsHoldEnds() async throws {
        let fleet = makeFleet([server("a", key: "key-a"), server("b", max: 4, key: "key-b")])
        rest("key-a", 30)
        let resting = try status(fleet, "a")
        XCTAssertEqual(resting.restingUntil, clock.now.addingTimeInterval(30))
        XCTAssertTrue(resting.healthy, "it isn't down")
        XCTAssertNil(try status(fleet, "b").restingUntil)

        // Everything goes to the other one meanwhile, also when the resting one is asked for.
        let first = try await fleet.acquire()
        let second = try await fleet.acquire(preferred: "a")
        XCTAssertEqual([first.label, second.label], ["b", "b"])

        clock.advance(seconds: 30)
        XCTAssertNil(try status(fleet, "a").restingUntil)
        let third = try await fleet.acquire()
        XCTAssertEqual(third.label, "a")
        for lease in [first, second, third] { lease.release() }
    }

    func testThePrimaryStepsInForAWorkerThatRests() async throws {
        // As for one that is down: resting isn't being busy, which is all "keep the primary free" is about.
        let fleet = makeFleet([server("primary", primary: true), server("worker", key: "k")])
        fleet.usePrimaryWhenWorkersBusy = false
        rest("k", 30)
        let lease = try await fleet.acquire()
        XCTAssertEqual(lease.label, "primary")
        lease.release()
    }

    func testWhenEveryWillingServerRestsATaskWaitsAndTheTimerWakesIt() async throws {
        let fleet = makeFleet([server("only", primary: true, max: 4, key: "k"), server("off", takes: false)])
        rest("k", 30)
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        clock.advance(seconds: 29)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(waiting.isDone, "one second to go")
        // Nobody releases anything; the end of the hold alone must bring it on.
        clock.advance(seconds: 1)
        let lease = try await waiting.value()
        XCTAssertEqual(lease.label, "only")
        lease.release()
    }

    func testAHoldThatGetsLongerIsWaitedOutToItsNewEnd() async throws {
        let fleet = makeFleet([server("only", primary: true, key: "k")])
        rest("k", 10)
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        rest("k", 60)
        clock.advance(seconds: 20)
        try await Task.sleep(nanoseconds: 40_000_000)
        XCTAssertFalse(waiting.isDone)
        clock.advance(seconds: 40)
        let lease = try await waiting.value()
        lease.release()
    }

    func testARestingServerIsWaitedForRatherThanTryingOneThatIsDown() async throws {
        let fleet = makeFleet([server("down"), server("resting", key: "k")])
        let failed = try await fleet.acquire(preferred: "down")
        failed.fail(LLMError.connection("refused"))
        failed.release()
        rest("k", 10)
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        clock.advance(seconds: 10)
        let lease = try await waiting.value()
        XCTAssertEqual(lease.label, "resting")
        lease.release()
    }

    func testAServerThatStartsToRestWhileItIsAskedIsWaitedFor() async throws {
        // The only server refuses with "slow down" just as the task is about to start: that is a wait, not a failure.
        let clock = self.clock, cooldown = self.cooldown
        let asked = FleetCounter()
        let fleet = makeFleet([FleetServer(id: "only", label: "only", isPrimary: true, cooldownKey: "k") {
            asked.bump()
            if asked.value == 1 {
                cooldown.hold("k", for: 30, status: 429, body: "slow down", now: clock.now)
                throw LLMError.throttled(status: 429, retryAfter: 30, body: "slow down")
            }
            return FleetTarget(client: FleetReportsClient("x"), model: "m")
        }])
        let waiting = FleetPending { try await fleet.acquire() }
        let refused = await fleetEventually { asked.value == 1 && fleet.waiting == 1 }
        XCTAssertTrue(refused)
        XCTAssertFalse(waiting.isDone)
        clock.advance(seconds: 30)
        let lease = try await waiting.value()
        XCTAssertEqual(asked.value, 2)
        lease.release()
    }

    func testStopEndsAWaitForARestingServer() async throws {
        let fleet = makeFleet([server("only", primary: true, key: "k")])
        rest("k", 600)
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        waiting.cancel()
        do {
            _ = try await waiting.value()
            XCTFail("expected cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError, "\(error)")
        }
        XCTAssertEqual(fleet.waiting, 0)
        XCTAssertEqual(try status(fleet, "only").inFlight, 0)
    }

    func testTheListenerHearsWhenOneOfItsServersStartsToRest() {
        let fleet = makeFleet([server("a", key: "k")])
        let resting = FleetLog<Bool>()
        fleet.onChange = { [unowned fleet] in resting.append(fleet.snapshot()[0].restingUntil != nil) }
        rest("somebody else's", 30)
        XCTAssertEqual(resting.all, [])
        rest("k", 30)
        XCTAssertEqual(resting.all, [true], "told after the hold is in place, and free to look")
    }

    func testTheAppsOwnCooldownIsTheOneItWatches() {
        let key = "fleet-test-\(UUID().uuidString)"
        let fleet = AgentFleet()
        fleet.configure([server("a", max: 4, key: key)])
        RouteCooldown.shared.hold(key, for: 30, status: 429, body: "slow down")
        XCTAssertNotNil(fleet.snapshot()[0].restingUntil)
        XCTAssertEqual(fleet.snapshot()[0].currentLimit, 2)
    }

    // MARK: Fewer at once, and more again

    func testASlowDownHalvesTheLimitOnceAndFinishedTasksGiveItBack() async throws {
        let fleet = makeFleet([server("a", max: 8, key: "k")])
        XCTAssertEqual(try status(fleet, "a").currentLimit, 8)
        var leases: [FleetLease] = []
        for _ in 0..<5 { leases.append(try await fleet.acquire()) }

        rest("k", 20)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4)
        // The other requests in flight hear the same thing a moment later, and make the hold a little longer.
        clock.advance(seconds: 2)
        rest("k", 20)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4, "one slow-down, however many hear it")
        // One that finishes while the server rests was let in before: no reason to send more afterwards.
        leases.removeLast().release()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4)

        clock.advance(seconds: 20)
        XCTAssertEqual(try status(fleet, "a").maxParallel, 8, "what the user set is untouched")
        leases.removeLast().release()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 5)
        leases.removeLast().release()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 6)
        // Stopped or failed work is no sign that the server takes more.
        let stopped = leases.removeLast()
        stopped.abandon()
        stopped.release()
        let failed = leases.removeLast()
        failed.fail(LLMError.http(400, "bad request"))
        failed.release()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 6)

        // It says so again: half of what it had by now.
        rest("k", 5)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 3)
    }

    func testTheHalvedLimitIsKeptToAndNeverGoesBelowOne() async throws {
        let fleet = makeFleet([server("a", max: 3, key: "k")])
        rest("k", 5)
        clock.advance(seconds: 5)
        rest("k", 5)
        clock.advance(seconds: 5)
        rest("k", 5)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 1)
        clock.advance(seconds: 5)
        let first = try await fleet.acquire()
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        XCTAssertFalse(waiting.isDone, "one at a time for now")
        first.release()
        let second = try await waiting.value()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 2)
        second.release()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 3)
    }

    func testQuietMinutesGiveTheLimitBack() throws {
        let fleet = makeFleet([server("a", max: 4, key: "k")])
        rest("k", 10)
        clock.advance(seconds: 10)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 2)
        clock.advance(seconds: 59)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 2, "the minute starts when the rest is over")
        clock.advance(seconds: 1)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 3)
        clock.advance(seconds: 60)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4)
        clock.advance(seconds: 6_000)
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4, "and never more than what is set")
    }

    func testAWaitingTaskGetsTheSlotAQuietMinuteBrings() async throws {
        let fleet = makeFleet([server("a", max: 2, key: "k")])
        rest("k", 10)
        clock.advance(seconds: 10)
        let held = try await fleet.acquire()
        let waiting = FleetPending { try await fleet.acquire() }
        await inLine(fleet, 1)
        XCTAssertFalse(waiting.isDone)
        clock.advance(seconds: 60)   // nothing is released
        let lease = try await waiting.value()
        XCTAssertEqual(try status(fleet, "a").inFlight, 2)
        lease.release()
        held.release()
    }

    func testASubagentThatIsToldToSlowDownEasesTheServerOffToo() async throws {
        // No hold on the route (a provider whose client keeps none): the failed lease says it.
        let fleet = makeFleet([server("a", max: 8)])
        var leases: [FleetLease] = []
        for _ in 0..<4 { leases.append(try await fleet.acquire()) }
        leases[0].fail(LLMError.throttled(status: 429, retryAfter: nil, body: "slow down"))
        leases[1].fail(LLMError.http(429, "slow down"))
        leases[2].fail(LLMError.rejected(status: 429, message: "throttled", body: "", permanent: false))
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4, "one slow-down, heard three times")
        for lease in leases { lease.release() }

        // A server that is down isn't asking for fewer.
        let other = makeFleet([server("b", max: 8)])
        let lease = try await other.acquire()
        lease.fail(LLMError.connection("refused"))
        lease.release()
        XCTAssertEqual(try status(other, "b").currentLimit, 8)
    }

    func testAHoldAndTheLeaseItFailsAreOneSlowDown() async throws {
        let fleet = makeFleet([server("a", max: 8, key: "k")])
        let lease = try await fleet.acquire()
        rest("k", 30)
        lease.fail(LLMError.throttled(status: 429, retryAfter: 30, body: "slow down"))
        lease.release()
        XCTAssertEqual(try status(fleet, "a").currentLimit, 4)
    }

    func testAServerThatRestsAlreadyWhenItIsAddedStartsWithHalf() throws {
        rest("k", 30)
        let fleet = makeFleet([server("a", max: 4, key: "k")])
        XCTAssertEqual(try status(fleet, "a").currentLimit, 2)
        // Settings that change something else keep it that way.
        fleet.configure([server("a", max: 4, key: "k"), server("b")])
        XCTAssertEqual(try status(fleet, "a").currentLimit, 2)
        XCTAssertEqual(try status(fleet, "b").currentLimit, 2)
    }

    // MARK: Sharing between chats

    func testAFreedSlotGoesToTheChatWithTheFewestAtWork() async throws {
        let fleet = makeFleet([server("only", primary: true, max: 2)])
        let order = FleetLog<String>()
        let one = try await fleet.acquire(owner: "A")
        let two = try await fleet.acquire(owner: "A")
        func task(_ name: String, _ owner: String) -> FleetPending<FleetLease> {
            FleetPending {
                let lease = try await fleet.acquire(owner: owner)
                order.append(name)
                return lease
            }
        }
        // Chat A has two more to start; chat B comes last with its only one.
        let a3 = task("a3", "A")
        await inLine(fleet, 1)
        let a4 = task("a4", "A")
        await inLine(fleet, 2)
        let b1 = task("b1", "B")
        await inLine(fleet, 3)

        one.release()
        let b = try await b1.value()
        XCTAssertEqual(order.all, ["b1"], "A has one at work, B none")
        two.release()
        let third = try await a3.value()
        XCTAssertEqual(order.all, ["b1", "a3"], "and within a chat, first come first served")
        third.release()
        let fourth = try await a4.value()
        XCTAssertEqual(order.all, ["b1", "a3", "a4"])
        fourth.release()
        b.release()
    }

    func testChatsWithTheSameNumberAtWorkAreServedInOrder() async throws {
        let fleet = makeFleet([server("only", primary: true, max: 1)])
        let order = FleetLog<String>()
        let held = try await fleet.acquire(owner: "X")
        var tasks: [Task<Void, any Error>] = []
        for (index, name) in ["C", "A", "B"].enumerated() {
            tasks.append(Task {
                let lease = try await fleet.acquire(owner: name)
                order.append(name)
                lease.release()
            })
            await inLine(fleet, index + 1)
        }
        held.release()
        let all = tasks
        try await fleetBounded { for task in all { try await task.value } }
        XCTAssertEqual(order.all, ["C", "A", "B"])
    }

    func testWhatAChatHasAtWorkIsCountedPerServer() async throws {
        // Chat A is at work on b only, chat B on a only. The slot that comes free on a goes to A, though B asked first.
        let fleet = makeFleet([server("a", max: 2), server("b", max: 1)])
        let elsewhere = try await fleet.acquire(preferred: "b", owner: "A")
        let first = try await fleet.acquire(preferred: "a", owner: "B")
        let second = try await fleet.acquire(preferred: "a", owner: "B")
        let forB = FleetPending { try await fleet.acquire(owner: "B") }
        await inLine(fleet, 1)
        let forA = FleetPending { try await fleet.acquire(owner: "A") }
        await inLine(fleet, 2)
        first.release()
        let lease = try await forA.value()
        XCTAssertEqual(lease.label, "a")
        XCTAssertFalse(forB.isDone)
        for one in [elsewhere, second, lease] { one.release() }
        let last = try await forB.value()
        last.release()
    }

    func testManyChatsAndRestsLeaveNobodyBehind() async throws {
        // Real time here: forty tasks of four chats, some stopped, on a server that says "slow down" twice meanwhile.
        // Every one of them ends, the limit holds, and no slot is lost.
        let cooldown = RouteCooldown()
        let fleet = AgentFleet(cooldown: cooldown, nap: 0.01)
        fleet.configure([server("a", max: 3, key: "k"), server("b", max: 1)])
        let served = FleetCounter()
        let busiest = FleetLog<Int>()
        try await fleetBounded {
            var tasks: [Task<Void, Never>] = []
            for index in 0..<40 {
                tasks.append(Task {
                    guard let lease = try? await fleet.acquire(owner: "chat \(index % 4)") else { return }
                    busiest.append(fleet.snapshot()[0].inFlight)
                    try? await Task.sleep(nanoseconds: 3_000_000)
                    served.bump()
                    lease.release()
                })
                if index % 10 == 9 { tasks[index].cancel() }
            }
            for _ in 0..<2 {
                try await Task.sleep(nanoseconds: 15_000_000)
                cooldown.hold("k", for: 0.03, status: 429, body: "slow down")
            }
            for task in tasks { await task.value }
        }
        XCTAssertGreaterThanOrEqual(served.value, 36, "all but the four that were stopped")
        XCTAssertLessThanOrEqual(busiest.all.max() ?? 0, 3)
        XCTAssertEqual(fleet.waiting, 0)
        XCTAssertTrue(fleet.snapshot().allSatisfy { $0.inFlight == 0 }, "\(fleet.snapshot())")
    }
}
