import Foundation
import VisionHarnessCore

// MARK: - A picture of a finished goal
//
// A goal that finishes with something to look at (`VisualWork`) leaves an offer above the composer: Take Screenshot.
// Taking it is one more turn in the chat, in which the agent brings the result up and captures it (`GoalScreenshot`),
// because only the agent knows how: start the server, open the page, run the game. What it captured is then shown in
// the chat as one card, kept on disk at full size, and a click enlarges it.
//
// The click is the user's yes to looking at the screen, so that run doesn't ask for it again. The yes is lent: once
// the run ends, the chat asks as it did before. Anything else the run does (a command, the mouse) asks as usual.

/// A run that is taking a picture of a finished goal: what it has captured so far.
@MainActor
final class ShotRun {
    /// The run's own token (`SessionVM.runGeneration`): captures of any other run aren't its.
    let generation: Int
    /// Screen access was lent to the chat for this run.
    let lent: Bool
    var captures: [GoalScreenshot.Capture] = []

    init(generation: Int, lent: Bool) {
        self.generation = generation
        self.lent = lent
    }
}

/// A goal the model called finished, for when what it left to look at comes later.
struct FinishedGoal {
    let goal: String
    let start: Date
    let generation: Int
}

extension AppTransport {
    /// Which ways of taking a picture this chat's agent has.
    func captureMeans(for vm: SessionVM) -> GoalScreenshot.Means {
        // A person's thread, or a model that runs on Guardian's side, has none of this Mac's tools.
        guard vm.person == nil, config.activeProvider?.isGuardianChatOnly != true else {
            return .init(screen: false, browser: false, device: false)
        }
        return .init(screen: config.computerToolsEnabled,
                     browser: config.browserToolsEnabled && ludworksBrowser != nil,
                     device: deviceBlock(for: vm) != nil)
    }

    /// A goal finished: offer a picture of the result when there is something to look at. What it changed is read
    /// from disk off the main thread, and the offer is dropped if the user has asked the chat for something else by
    /// then. (The chat carrying on by itself, with what its background agents found, is no reason to drop it.)
    func offerGoalScreenshot(_ vm: SessionVM, goal: String, since start: Date, generation: Int) {
        let finished = FinishedGoal(goal: goal, start: start, generation: generation)
        plainGoals[vm.id] = finished
        // A queue task picked back up doesn't know when it first began (`start` is the distant past). Its folder isn't
        // searched then: everything in there would count.
        offerPicture(of: finished, in: vm, searchingSince: start == .distantPast ? nil : start)
    }

    /// Something was added to a goal's work after the model had called it finished, by one of its background agents or
    /// by the chat carrying on with what they found: there may be something to look at now. (Once an offer has been
    /// made, that was it: Not Now stays an answer.) The project folder is only searched for what was made since `date`:
    /// other chats may have been working in it meanwhile.
    func reconsiderGoalScreenshot(_ vm: SessionVM, searchingSince date: Date?) {
        guard let last = plainGoals[vm.id] else { return }
        guard isLastAskedRun(vm, last.generation) else {
            plainGoals[vm.id] = nil
            return
        }
        offerPicture(of: last, in: vm, searchingSince: date)
    }

    private func offerPicture(of finished: FinishedGoal, in vm: SessionVM, searchingSince date: Date?) {
        guard config.offersGoalScreenshots, captureMeans(for: vm).any else { return }
        let (goal, start, generation) = (finished.goal, finished.start, finished.generation)
        let base = workingFolder(of: vm)
        // The files it changed last, each once. (From the newest back, and only as far as the goal goes: a long chat
        // isn't walked whole.) What was done to a file last is what counts: one it made and then deleted is nothing
        // to look at.
        var changed: [String] = []
        var known: Set<String> = []
        for record in vm.fileEdits.reversed().prefix(while: { $0.at >= start }) {
            if changed.count == 300 { break }
            let path = FileEdits.resolve(record.edit.path, base: base.path)
            guard known.insert(path).inserted, record.edit.operation != .deleted else { continue }
            changed.append(path)
        }
        let edited = Array(changed.reversed())
        let calls = Array(vm.entries.reversed().prefix(while: { $0.at >= start }).compactMap { $0.tool }.reversed())
        let tools = calls.map { $0.name }
        let viewed = calls.filter { $0.name == "view_image" && $0.isOk == true }
            .map { FileEdits.resolve($0.preview, base: base.path) }
        let roots = [base.path] + vm.additionalFolders
        // (A queue task picked back up: its chat, which holds nothing else, knows when it began.)
        let began = start == .distantPast ? vm.startedAt ?? start : start
        Task { [weak self, weak vm] in
            let reason = await Task.detached(priority: .utility) {
                let made = date.map { VisualWork.made(since: $0, in: base) } ?? []
                let files = AppTransport.goalResults(edited: edited, viewed: viewed, made: made, since: began)
                return VisualWork.reason(goal: goal, files: files, tools: tools, roots: roots,
                                         contents: AppTransport.startOfFile)
            }.value
            guard let self, let vm, let reason, sessions.contains(where: { $0 === vm }),
                  isLastAskedRun(vm, generation), plainGoals.removeValue(forKey: vm.id) != nil else { return }
            vm.screenshotOffer = .init(goal: goal, reason: reason)
        }
    }

    /// What a goal left on disk to look at: the files its tools edited, then the pictures it opened that are its own
    /// work (written since `start`, not a mock-up it was given), then the files its commands made. Each once, and only
    /// what still exists. The offer names the first one, so what the agent wrote itself comes before what a script
    /// put out.
    nonisolated static func goalResults(edited: [String], viewed: [String], made: [String], since start: Date) -> [String] {
        let files = FileManager.default
        let drawn = viewed.filter { path in
            guard let at = (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return false }
            return at >= start
        }
        var known: Set<String> = []
        return (edited + drawn + made).filter { known.insert($0).inserted && files.fileExists(atPath: $0) }
    }

    /// The first 64 KB of a file as text: enough for its imports.
    nonisolated static func startOfFile(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 65_536) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Not Now.
    public func dismissScreenshotOffer(_ vm: SessionVM) {
        vm.screenshotOffer = nil
    }

    /// Take Screenshot: a turn in which the agent shows and captures the finished work, then the pictures in the chat.
    /// Returns whether it started.
    @discardableResult
    public func takeGoalScreenshot(_ vm: SessionVM) -> Bool {
        guard let offer = vm.screenshotOffer, !vm.running, runTasks[vm.id] == nil else { return false }
        if isServerSwitching?() == true {
            vm.note("The main model's server is switching models right now. Take the screenshot once the chat says the model is ready.")
            return false
        }
        let means = captureMeans(for: vm)
        guard means.any else {
            vm.screenshotOffer = nil
            vm.note("The agent has no way to take a picture in this chat any more.")
            return false
        }
        let screenAccess = grants(for: vm.id)
        let lent = !screenAccess.has(.observe)
        if lent { screenAccess.grant(.observe) }
        let run = ShotRun(generation: vm.runGeneration &+ 1, lent: lent)
        shotRuns[vm.id] = run
        let request = GoalScreenshot.request(goal: offer.goal, means: means)
        vm.screenshotOffer = nil   // taken up (it comes back if nothing is captured)
        runTasks[vm.id] = Task {
            await runTurn(vm, text: GoalScreenshot.prompt, modelText: request)
            await finishShotRun(run, offer: offer, in: vm)
        }
        return true
    }

    /// Keep what the capturing run's tools captured, at full size (`apply` hands every tool's pictures here).
    func collectShots(_ vm: SessionVM, toolID: String, images: [MessageAttachment]) {
        guard let run = shotRuns[vm.id], run.generation == vm.runGeneration,
              let tool = vm.entries.last(where: { $0.id == toolID })?.tool else { return }
        let pictures = images.filter { $0.kind == .image }
        var target = tool.preview
        if tool.name.hasPrefix("browser_") {
            // A page is told from another by its address: the last one the browser was sent to. (Loading a page again
            // stays on it.)
            // Which page going back or forward leads to isn't known here: each time counts as another one.
            if let opened = vm.entries.last(where: { $0.tool?.name == "browser_navigate" && $0.tool?.preview != "reload" }),
               let address = opened.tool?.preview {
                target = ["back", "forward"].contains(address) ? "\(address)#\(opened.id)" : address
            }
        }
        if tool.name == "browser_batch" {
            // Several steps in one call: each picture is a view of its own.
            for (index, picture) in pictures.enumerated() {
                run.captures.append(.init(tool: tool.name, target: "\(target)#\(index)", picture: picture))
            }
        } else if let picture = pictures.last {
            // (Watching the screen gives several frames: the last is how it ended up.)
            run.captures.append(.init(tool: tool.name, target: target, picture: picture))
        }
        // Full-size pictures: what an earlier try showed isn't held on to.
        run.captures = GoalScreenshot.newest(run.captures, limit: 3 * GoalScreenshot.limit)
    }

    /// The chat has begun another run while a capturing one was still on its books (Force Stop let it go): take back
    /// what was lent for it.
    func dropStaleShotRun(_ vm: SessionVM) {
        guard let run = shotRuns[vm.id], run.generation != vm.runGeneration else { return }
        endShotRun(run, chat: vm.id)
    }

    private func endShotRun(_ run: ShotRun, chat id: String) {
        guard shotRuns[id] === run else { return }
        shotRuns[id] = nil
        if run.lent { grants(for: id).revoke(.observe) }
    }

    /// The capturing run ended: show what it captured, or offer again when it captured nothing.
    private func finishShotRun(_ run: ShotRun, offer: SessionVM.ScreenshotOffer, in vm: SessionVM) async {
        endShotRun(run, chat: vm.id)
        let stopped = Task.isCancelled
        guard sessions.contains(where: { $0 === vm }) else { return }
        // Stopped by the user: what it had so far may be a blank window, and they didn't want to wait for the rest.
        let pictures = stopped ? [] : GoalScreenshot.keep(run.captures)
        let kept = (await keepOffMain(pictures) ?? []).filter { $0.path != nil }
        guard sessions.contains(where: { $0 === vm }) else { return }
        guard !kept.isEmpty else {
            // Not over whatever the user has asked for since (after a Force Stop this can come much later). The chat may
            // be carrying on by itself: the offer shows once it is done.
            guard isLastAskedRun(vm, run.generation) else { return }
            vm.screenshotOffer = offer
            // (After an error or a Stop the chat already says what happened.)
            if !stopped, !vm.running, vm.entries.last?.message?.role == .assistant {
                recordNote("No picture was taken. **Take Screenshot** tries again.", in: vm)
            }
            return
        }
        let shots = WorkShots(goal: offer.goal, pictures: kept)
        if vm.loaded { vm.appendShots(shots) }
        log.recordItem(vm.id, kind: "shots", text: shots.goal, toolName: nil, argSummary: nil, output: shots.stored, isError: false)
    }
}
