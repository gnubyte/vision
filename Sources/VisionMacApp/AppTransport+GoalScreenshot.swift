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
    /// from disk off the main thread, and the offer is dropped if the chat has started on something else by then.
    func offerGoalScreenshot(_ vm: SessionVM, goal: String, since start: Date, generation: Int) {
        guard config.offersGoalScreenshots, captureMeans(for: vm).any else { return }
        let base = vm.workspaceURL
        // The files it changed last, each once. (From the newest back, and only as far as the goal goes: a long chat
        // isn't walked whole.)
        var files: [String] = []
        var known: Set<String> = []
        for record in vm.fileEdits.reversed().prefix(while: { $0.at >= start }) {
            if files.count == 300 { break }
            guard record.edit.operation != .deleted, known.insert(record.edit.path).inserted else { continue }
            let path = record.edit.path
            files.append(path.hasPrefix("/") ? path : base?.appendingPathComponent(path).path ?? path)
        }
        let changed = Array(files.reversed())
        let tools = Array(vm.entries.reversed().prefix(while: { $0.at >= start }).compactMap { $0.tool?.name }.reversed())
        Task { [weak self, weak vm] in
            let reason = await Task.detached(priority: .utility) {
                VisualWork.reason(goal: goal, files: changed, tools: tools, contents: AppTransport.startOfFile)
            }.value
            guard let self, let vm, let reason, sessions.contains(where: { $0 === vm }),
                  isCurrentRun(vm, generation) else { return }
            vm.screenshotOffer = .init(goal: goal, reason: reason)
        }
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
            // A page is told from another by its address: the last one the browser was sent to.
            target = vm.entries.last(where: { $0.tool?.name == "browser_navigate" })?.tool?.preview ?? target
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
            // Not over whatever the chat has gone on to since (after a Force Stop this can come much later).
            guard !vm.running, isCurrentRun(vm, run.generation) else { return }
            vm.screenshotOffer = offer
            // (After an error or a Stop the chat already says what happened.)
            if !stopped, vm.entries.last?.message?.role == .assistant {
                recordNote("No picture was taken. **Take Screenshot** tries again.", in: vm)
            }
            return
        }
        let shots = WorkShots(goal: offer.goal, pictures: kept)
        if vm.loaded { vm.appendShots(shots) }
        log.recordItem(vm.id, kind: "shots", text: shots.goal, toolName: nil, argSummary: nil, output: shots.stored, isError: false)
    }
}
