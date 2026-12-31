import Foundation
import VisionHarnessCore

// MARK: - The offer of a picture
//
// A goal or a turn that leaves something to look at (`VisualWork`), and no picture of it in the chat, leaves an offer
// above the composer: Take Screenshot, or Record Video when it has to be seen moving. (The pictures that need no offer:
// AppTransport+WorkPictures.) Taking it is one more turn in the chat, in which the agent brings the result up and
// captures it (`GoalScreenshot`), because only the agent knows how: start the server, open the page, run the game. What
// it captured is then shown in the chat as one card, kept on disk at full size (`WorkFiles`), and a click enlarges it.
//
// The click is the user's yes to looking at the screen, so that run doesn't ask for it again. The yes is lent: once
// the run ends, the chat asks as it did before. Anything else the run does (a command, the mouse) asks as usual.

/// A run that is taking the picture the user asked for.
@MainActor
final class ShotRun: CapturingRun {
    /// Screen access was lent to the chat for this run.
    let lent: Bool
    let start = Date()

    init(generation: Int, lent: Bool) {
        self.lent = lent
        super.init(generation: generation)
    }
}

/// A goal the model called finished, or a turn that ended, for when what it left to look at comes later.
struct FinishedGoal {
    /// The goal, or the message.
    let goal: String
    let start: Date
    let generation: Int
    var isGoal = true
}

extension AppTransport {
    /// Which ways of taking a picture this chat's agent has.
    func captureMeans(for vm: SessionVM) -> GoalScreenshot.Means {
        // A person's thread, or a model that runs on Guardian's side, has none of this Mac's tools.
        guard vm.person == nil, config.storedRoute(for: vm.id)?.isGuardianChatOnly != true else {
            return .init(screen: false, browser: false, device: false)
        }
        return .init(screen: config.computerToolsEnabled,
                     browser: config.browserToolsEnabled && ludworksBrowser != nil,
                     device: deviceBlock(for: vm) != nil)
    }

    /// A goal finished: offer a picture of the result when there is something to look at. What it changed is read
    /// from disk off the main thread, and the offer is dropped if the user has asked the chat for something else by
    /// then. (The chat carrying on by itself, with what its background agents found, is no reason to drop it.)
    /// `isGoal` false: a turn finished. That happens all the time, so it takes a change that can be seen
    /// (`VisualWork.change`), and nothing it only looked at or talked about.
    func offerGoalScreenshot(_ vm: SessionVM, goal: String, since start: Date, generation: Int, isGoal: Bool = true) {
        let finished = FinishedGoal(goal: goal, start: start, generation: generation, isGoal: isGoal)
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
        let means = captureMeans(for: vm)
        guard config.workPictures != .off, means.any else { return }
        let (goal, generation) = (finished.goal, finished.generation)
        // The chat has shown the work since: only what was changed after that is left to see.
        let shown: Date? = vm.entries.reversed().prefix(while: { $0.at >= finished.start }).first { $0.shots != nil }?.at
        // (A queue task picked back up: its chat, which holds nothing else, knows when it began.)
        let began = finished.start == .distantPast ? vm.startedAt ?? finished.start : finished.start
        var trace = workTrace(of: vm, request: goal, since: shown ?? finished.start)
        if shown == nil { trace.start = began }
        if let date, finished.isGoal || VisualWork.mayLeaveFiles(trace.tools) {
            search(&trace, since: shown.map { max(date, $0) } ?? date, in: vm)
        }
        let work = trace
        let mustHaveChanged = shown != nil || !finished.isGoal
        Task { [weak self, weak vm] in
            let found = await Task.detached(priority: .utility) {
                await AppTransport.offer(of: work, mustHaveChanged: mustHaveChanged)
            }.value
            guard let self, let vm, var offer = found, isLive(vm), isLastAskedRun(vm, generation),
                  plainGoals.removeValue(forKey: vm.id) != nil else { return }
            offer.moves = offer.moves && means.records
            vm.screenshotOffer = offer
        }
    }

    /// The offer for a stretch of work, or nil when it left nothing to look at. A goal is finished work, and is offered
    /// too when it only looked at something or was about something visible; anything else must have changed it. Reads the
    /// disk.
    nonisolated static func offer(of work: WorkTrace, mustHaveChanged: Bool) async -> SessionVM.ScreenshotOffer? {
        if mustHaveChanged {
            guard let change = await workDone(work)?.change else { return nil }
            return .init(goal: work.request, reason: change.reason, moves: change.moves)
        }
        let files = await results(of: work)
        guard let reason = VisualWork.reason(goal: work.request, files: files, tools: work.tools, roots: work.roots,
                                             contents: startOfFile) else { return nil }
        let moves = VisualWork.movementMatters(goal: work.request, files: files, roots: work.roots, contents: startOfFile)
        return .init(goal: work.request, reason: reason, moves: moves)
    }

    /// What a goal left on disk to look at: the files its tools edited, then the pictures it opened that are its own
    /// work (written since `start`, not a mock-up it was given), then the files its commands made. Each once, and only
    /// what still exists. The offer names the first one, so what the agent wrote itself comes before what a script
    /// put out.
    nonisolated static func goalResults(edited: [String], viewed: [String], made: [String], since start: Date) -> [String] {
        let drawn = viewed.filter { path in modified(path).map { $0 >= start } ?? false }
        var known: Set<String> = []
        return (edited + drawn + made).filter { known.insert($0).inserted && FileManager.default.fileExists(atPath: $0) }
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

    /// Take Screenshot (or Record Video): a turn in which the agent shows and captures the work, then the card in the chat.
    /// Returns whether it started.
    @discardableResult
    public func takeGoalScreenshot(_ vm: SessionVM) -> Bool {
        guard let offer = vm.screenshotOffer, !vm.running, runTasks[vm.id] == nil else { return false }
        // (What the chat's background agents report goes to the run at work. This one is to change nothing, so the chat
        // would never go on with it.)
        guard vm.runningBackgroundJobs.isEmpty else {
            vm.note("Background agents are still working in this chat. **\(offer.button)** is there again once they are done.")
            return false
        }
        if isServerSwitching?() == true {
            vm.note("The main model's server is switching models right now. Click **\(offer.button)** once the chat says the model is ready.")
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
        let request = GoalScreenshot.request(goal: offer.goal, means: means, moves: offer.moves, acts: mayAct(vm),
                                             sees: visionOn(for: config.storedRoute(for: vm.id)))
        vm.screenshotOffer = nil   // taken up (it comes back if nothing is captured)
        runTasks[vm.id] = Task {
            await runTurn(vm, text: GoalScreenshot.bubble(moves: offer.moves), modelText: request)
            await finishShotRun(run, offer: offer, in: vm)
        }
        return true
    }

    /// The run going on in the chat, when what it captures is to be shown: it was asked for a picture, or the chat shows
    /// its work by itself.
    private func capturing(_ vm: SessionVM) -> CapturingRun? {
        if let run = shotRuns[vm.id], run.generation == vm.runGeneration { return run }
        if let watch = watches[vm.id], watch.generation == vm.runGeneration { return watch }
        return nil
    }

    /// Keep what the capturing run recorded (`apply` hands every tool's clips here). They are on disk already.
    func collectClips(_ vm: SessionVM, toolID: String, clips: [RecordedClip]) {
        guard let run = capturing(vm),
              let tool = vm.entries.last(where: { $0.id == toolID })?.tool, let clip = clips.last else { return }
        run.captures.append(.init(tool: tool.name, target: tool.preview, clip: clip))
        run.captures = GoalScreenshot.newest(run.captures, limit: 3 * GoalScreenshot.limit)
    }

    /// The captures as a card of the chat keeps them, in order: a picture is written to disk now, a clip is there already.
    /// What couldn't be written is left out. `asCaptured`: at full size; otherwise a large picture is kept no larger than
    /// the popup needs it (`ImageThumbnails.forCard`).
    func references(to captures: [GoalScreenshot.Capture], in vm: SessionVM, asCaptured: Bool) async -> [AttachmentReference] {
        guard !captures.isEmpty else { return [] }
        let files = workFiles
        let chat = vm.id
        return await Task.detached(priority: .userInitiated) { () -> [AttachmentReference] in
            let store = files.cards(of: chat)
            var kept: [AttachmentReference] = []
            for capture in captures {
                if let clip = capture.clip {
                    kept.append(files.putOnCard(clip, of: chat))
                } else {
                    kept.append(store.reference(asCaptured ? capture.picture : ImageThumbnails.forCard(capture.picture)))
                }
            }
            return kept.filter { $0.path != nil }
        }.value
    }

    /// Keep what the capturing run's tools captured, as it is (`apply` hands every tool's pictures here).
    func collectShots(_ vm: SessionVM, toolID: String, images: [MessageAttachment]) {
        guard let run = capturing(vm),
              let tool = vm.entries.last(where: { $0.id == toolID })?.tool else { return }
        let pictures = images.filter { $0.kind == .image }
        // A page is told from another by its address: the one the browser gave with the picture, else the one it was last
        // sent to.
        let target = (tool.name.hasPrefix("browser_") ? pageOpened(in: vm) : nil) ?? tool.preview
        if tool.name == "browser_batch" {
            // Several steps in one call: each picture is a view of its own.
            for (index, picture) in pictures.enumerated() {
                run.captures.append(.init(tool: tool.name, target: "\(picture.page ?? target)#\(index)", picture: picture))
            }
        } else if let picture = pictures.last {
            // (Watching the screen gives several frames: the last is how it ended up.)
            run.captures.append(.init(tool: tool.name, target: picture.page ?? target, picture: picture))
        }
        // Full-size pictures: what an earlier try showed isn't held on to.
        run.captures = GoalScreenshot.newest(run.captures, limit: 3 * GoalScreenshot.limit)
    }

    /// The page the browser was last sent to in this chat: its address. Which page going back or forward leads to, or another
    /// tab, isn't known here: each time counts as another one. (Loading a page again stays on it.) Nil: it was sent nowhere.
    private func pageOpened(in vm: SessionVM) -> String? {
        for entry in vm.entries.reversed() {
            guard let tool = entry.tool else { continue }
            let place = tool.preview
            switch tool.name {
            case "browser_navigate", "browser_batch":
                if ["back", "forward"].contains(place) { return "\(place)#\(entry.id)" }
                if place != "reload", tool.name == "browser_navigate" || Self.isAddress(place) { return place }
            case "browser_tabs":
                if place != "list" { return Self.isAddress(place) ? place : "tab#\(entry.id)" }
            default:
                continue
            }
        }
        return nil
    }

    private static func isAddress(_ text: String) -> Bool {
        text.hasPrefix("localhost") || text.contains { ":./".contains($0) }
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
        var taken = stopped ? [] : run.captures
        // What the user wrote meanwhile may have changed the work: a picture from before that doesn't show it any more.
        let since = vm.entries.reversed().prefix(while: { $0.at >= run.start })
        if let wrote = since.first(where: { $0.message?.steer == .read })?.at,
           let changed = await Self.workDone(workTrace(of: vm, request: offer.goal, since: wrote))?.at {
            taken.removeAll { $0.at < changed }
        }
        let captures = GoalScreenshot.kept(taken)
        let kept = await references(to: captures, in: vm, asCaptured: true)
        guard sessions.contains(where: { $0 === vm }) else { return }
        guard !kept.isEmpty else {
            // Not over whatever the user has asked for since (after a Force Stop this can come much later). The chat may
            // be carrying on by itself: the offer shows once it is done.
            guard isLastAskedRun(vm, run.generation) else { return }
            vm.screenshotOffer = offer
            // (After an error or a Stop the chat already says what happened.)
            if !stopped, !vm.running, vm.entries.last?.message?.role == .assistant {
                recordNote("No \(offer.moves ? "video" : "picture") was taken. **\(offer.button)** tries again.", in: vm)
            }
            return
        }
        addShots(kept, of: captures, goal: offer.goal, to: vm)
    }
}
