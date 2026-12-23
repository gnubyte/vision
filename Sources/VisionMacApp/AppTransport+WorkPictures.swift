import Foundation
import VisionHarnessCore

// MARK: - How the work looks, after each iteration
//
// An iteration is a turn, or one round of a goal or a queue task. When one changed something a person can see, the chat
// shows how that looks now, on a card under the reply. Mostly the agent has looked at its work already: what it captured
// after its last visible change is the picture, and costs nothing. Otherwise the run is asked once, before it ends, to
// bring the work up and capture it (`ShowWork`, asked by `Engine.run` together with whatever else was left open).
//
// Nobody asked for these pictures, so they never raise a question and never lend the agent anything: the run is only told
// of the ways it may use already, and what would need a yes is refused without one. Where that isn't enough, or nothing
// came of it, the offer above the composer takes over (AppTransport+GoalScreenshot).

/// Settings ▸ General ▸ Show the work after each iteration.
public enum WorkPictures: String, CaseIterable, Sendable {
    /// The agent shows it by itself, with what the chat may do already. What needs more is offered.
    case automatic
    /// It is offered, and shown after a click.
    case ask
    case off

    public var label: String {
        switch self {
        case .automatic: "Automatically"
        case .ask: "Ask"
        case .off: "Off"
        }
    }

    public var detail: String {
        switch self {
        case .automatic: "The chat shows a picture of what changed, or a short video when it moves. It uses the chat's model and may add a few steps. If a picture needs your permission, the chat offers it instead."
        case .ask: "The chat offers a picture or a short video above the message box. Taking one uses the chat's model."
        case .off: "No pictures and no offers."
        }
    }
}

/// A run whose captures are kept, to show them in the chat.
@MainActor
class CapturingRun {
    /// The run's own token (`SessionVM.runGeneration`): captures of any other run aren't its.
    let generation: Int
    var captures: [GoalScreenshot.Capture] = []

    init(generation: Int) {
        self.generation = generation
    }
}

/// One iteration: what it was asked for, and what it captured so far.
@MainActor
final class WorkWatch: CapturingRun {
    let request: String
    let start: Date
    /// It was asked to show its work.
    var asked = false
    /// What it had done when that was last judged, by how much there was to go by then.
    var judged: (edits: Int, calls: Int, work: WorkDone?)?

    init(generation: Int, request: String, start: Date = Date()) {
        self.request = request
        self.start = start
        super.init(generation: generation)
    }
}

/// What a stretch of a chat's work is known to have done, for judging off the main thread what it left to look at.
struct WorkTrace: Sendable {
    var request: String
    var start: Date
    /// The files its tools changed last, each once, the oldest change first, and when that was.
    var edited: [String] = []
    var editedAt: [String: Date] = [:]
    /// How many changes there were.
    var edits = 0
    /// The tools it used, and those it used once something had been changed.
    var tools: [String] = []
    var toolsSinceEdit: [String] = []
    /// The picture files it opened.
    var viewed: [String] = []
    var base: URL
    var roots: [String]
    /// Since when the folder is searched for files that no tool names; nil: it isn't.
    var searchingSince: Date?
    /// Files that other chats changed meanwhile, which such a search would find too.
    var others: Set<String> = []
}

/// What an iteration changed that a person can see, and when it changed the last of it.
struct WorkDone: Sendable {
    var change: VisualWork.Change
    var at: Date
}

extension AppTransport {
    // MARK: What the chat may use

    /// The ways of taking a picture this chat has without a question to anybody: a page in the browser, a picture file, a
    /// simulator, and the screen when the user has allowed it (here, and in macOS, which asks by itself otherwise).
    func freeMeans(for vm: SessionVM) -> GoalScreenshot.Means {
        let all = captureMeans(for: vm)
        let mayLook = vm.preset == .fullAccess || grants(for: vm.id).has(.observe)
        return .init(screen: all.screen && mayLook && mayRecordScreen(), browser: all.browser, device: all.device,
                     files: all.files)
    }

    /// Whether this chat's agent may use the keyboard and the mouse without a question.
    func mayAct(_ vm: SessionVM) -> Bool {
        vm.preset == .fullAccess || grants(for: vm.id).has(.control)
    }

    /// The same where nobody asked for it, so that macOS, which has a question of its own the first time, may not ask either.
    func mayActUnasked(_ vm: SessionVM) -> Bool {
        mayAct(vm) && mayPressKeys()
    }

    /// The ways the prompt tells the agent to show its work with (`WorkingRules.showing`); nil when it isn't to show it by
    /// itself. (Picture files alone are too little to tell every chat about: the run is asked when it made one.)
    func showingMeans(for vm: SessionVM) -> GoalScreenshot.Means? {
        guard config.workPictures == .automatic, vm.preset != .plan else { return nil }
        let means = freeMeans(for: vm)
        return means.screen || means.browser || means.device ? means : nil
    }

    // MARK: One iteration

    /// A turn or a round begins. Nil when the chat isn't to show its work by itself, or the run is taking a picture anyway.
    /// `since`: when it carries on with work from before that nobody has seen, the time that began.
    func watchWork(_ vm: SessionVM, generation: Int, request: String, since: Date? = nil) -> WorkWatch? {
        watches[vm.id] = nil
        guard config.workPictures == .automatic, vm.preset != .plan, vm.person == nil, isLive(vm),
              shotRuns[vm.id] == nil else { return nil }
        // (What the chat has shown since isn't shown again.)
        let shown = since.flatMap { since in
            vm.entries.reversed().prefix(while: { $0.at >= since }).first { $0.shots != nil }?.at
        }
        let watch = WorkWatch(generation: generation, request: request, start: shown ?? since ?? Date())
        watches[vm.id] = watch
        return watch
    }

    func stopWatching(_ vm: SessionVM, _ watch: WorkWatch?) {
        guard let watch, watches[vm.id] === watch else { return }
        watches[vm.id] = nil
    }

    /// The run is about to end: what it is to show, or nil when there is nothing new to see, when the chat has a picture
    /// of it, or when it has no way to take one that needs no question.
    func workToShow(_ vm: SessionVM, _ watch: WorkWatch) async -> ShowWork? {
        let means = freeMeans(for: vm)
        // (The user may have switched this off since the turn began.)
        guard config.workPictures == .automatic, !watch.asked, means.any, !givesUpOnPictures(vm, means) else { return nil }
        guard let work = await judge(vm, watch), watches[vm.id] === watch, means.canShow(work.change),
              currentCaptures(of: watch, showing: work, in: vm).isEmpty else { return nil }
        watch.asked = true
        return ShowWork(what: work.change.reason.what, means: means, moves: work.change.moves && means.records,
                        acts: mayActUnasked(vm))
    }

    /// The run has ended by itself: put what it captured of the work as it is now on a card.
    func showWork(_ vm: SessionVM, _ watch: WorkWatch) async {
        guard config.workPictures == .automatic, let work = await judge(vm, watch), isLive(vm), !Task.isCancelled else { return }
        let captures = GoalScreenshot.kept(currentCaptures(of: watch, showing: work, in: vm))
        let kept = await references(to: captures, in: vm, asCaptured: false)
        guard watches[vm.id] === watch, isCurrentRun(vm, watch.generation), isLive(vm), !Task.isCancelled else { return }
        guard !kept.isEmpty else {
            if watch.asked {
                let means = freeMeans(for: vm)
                let before = missedPictures[vm.id].map { $0.means == means ? $0.times : 0 } ?? 0
                missedPictures[vm.id] = (means: means, times: before + 1)
            }
            return
        }
        // (An offer from before has passed: this is the picture.)
        vm.screenshotOffer = nil
        addShots(kept, of: captures, goal: watch.request, to: vm)
    }

    /// Put a card in the chat, and in its file.
    func addShots(_ kept: [AttachmentReference], of captures: [GoalScreenshot.Capture], goal: String, to vm: SessionVM) {
        let shots = WorkShots(goal: goal, subject: GoalScreenshot.subject(of: captures), pictures: kept)
        if vm.loaded { vm.appendShots(shots) }
        log.recordItem(vm.id, kind: "shots", text: shots.goal, toolName: nil, argSummary: shots.subject,
                       output: shots.stored, isError: false)
        missedPictures[vm.id] = nil
    }

    /// The agent was asked twice in a row and nothing came of it: it isn't asked again until a picture was taken, or the
    /// chat may use more than it could then.
    private func givesUpOnPictures(_ vm: SessionVM, _ means: GoalScreenshot.Means) -> Bool {
        guard let missed = missedPictures[vm.id] else { return false }
        return missed.times >= 2 && missed.means == means
    }

    /// The captures that show the work as it is now: taken after its last visible change, and of the work rather than of
    /// something else the agent looked at (`GoalScreenshot.shows`). A picture file counts when it was made in this iteration,
    /// and not when it is a mock-up the agent was given.
    private func currentCaptures(of watch: WorkWatch, showing work: WorkDone, in vm: SessionVM) -> [GoalScreenshot.Capture] {
        let base = workingFolder(of: vm).path
        return watch.captures.filter { capture in
            guard capture.at >= work.at, GoalScreenshot.shows(work.change, in: capture) else { return false }
            guard capture.isFile else { return true }
            guard let written = Self.modified(FileEdits.resolve(capture.target, base: base)) else { return false }
            return written >= watch.start
        }
    }

    // MARK: What was done

    private func judge(_ vm: SessionVM, _ watch: WorkWatch) async -> WorkDone? {
        var trace = workTrace(of: vm, request: watch.request, since: watch.start)
        // Nothing has happened since. (Once it was asked to show its work, what it runs is for that.)
        if let judged = watch.judged, judged.edits == trace.edits, watch.asked || judged.calls == trace.tools.count {
            return judged.work
        }
        guard trace.edits > 0 || !trace.tools.isEmpty else { return nil }
        if VisualWork.mayLeaveFiles(trace.tools) { search(&trace, since: watch.start, in: vm) }
        let known = trace
        let work = await Task.detached(priority: .userInitiated) { await AppTransport.workDone(known) }.value
        watch.judged = (edits: trace.edits, calls: trace.tools.count, work: work)
        return work
    }

    /// What the chat's own records say was done in it since `start`. (From the newest back, and only as far as that: a
    /// long chat isn't walked whole.)
    func workTrace(of vm: SessionVM, request: String, since start: Date) -> WorkTrace {
        let base = workingFolder(of: vm)
        var trace = WorkTrace(request: request, start: start, base: base, roots: [base.path] + vm.additionalFolders)
        // What was done to a file last is what counts: one it made and then deleted is nothing to look at.
        var known: Set<String> = []
        var firstEdit: Date?
        for record in vm.fileEdits.reversed().prefix(while: { $0.at >= start }) {
            if trace.edited.count == 300 { break }
            trace.edits += 1
            firstEdit = record.at
            let path = FileEdits.resolve(record.edit.path, base: base.path)
            guard known.insert(path).inserted, record.edit.operation != .deleted else { continue }
            trace.edited.append(path)
            trace.editedAt[path] = record.at
        }
        trace.edited.reverse()
        for entry in vm.entries.reversed().prefix(while: { $0.at >= start }) {
            guard let tool = entry.tool else { continue }
            trace.tools.append(tool.name)
            if firstEdit.map({ entry.at >= $0 }) ?? true { trace.toolsSinceEdit.append(tool.name) }
            if tool.name == ViewImageTool.name, tool.isOk == true {
                trace.viewed.append(FileEdits.resolve(tool.preview, base: base.path))
            }
        }
        trace.tools.reverse()
        trace.toolsSinceEdit.reverse()
        trace.viewed.reverse()
        return trace
    }

    /// Have the chat's folder searched too, for what was written there since `date`.
    func search(_ trace: inout WorkTrace, since date: Date, in vm: SessionVM) {
        trace.searchingSince = date
        for other in sessions where other !== vm {
            let base = other.workspaceURL?.path
            for record in other.fileEdits.reversed().prefix(while: { $0.at >= date }) {
                trace.others.insert(FileEdits.resolve(record.edit.path, base: base))
            }
        }
    }

    /// The files a stretch of work left (see `goalResults`). Reads the disk.
    nonisolated static func results(of trace: WorkTrace) async -> [String] {
        var made: [String] = []
        if let date = trace.searchingSince {
            // (More than are needed: a `git pull` can bring in hundreds, which would crowd out the one the agent drew.)
            let found = VisualWork.made(since: date, in: trace.base, limit: 500).filter { !trace.others.contains($0) }
            let own = await GitWritten.strip(found, in: trace.base, since: date)
            made = Array(own.suffix(50))
        }
        return goalResults(edited: trace.edited, viewed: trace.viewed, made: made, since: trace.start)
    }

    /// What a stretch of work changed that a person can see. Reads the disk.
    nonisolated static func workDone(_ trace: WorkTrace) async -> WorkDone? {
        let files = await results(of: trace)
        guard let change = VisualWork.change(request: trace.request, files: files, tools: trace.toolsSinceEdit,
                                             roots: trace.roots, contents: startOfFile) else { return nil }
        var last = trace.start
        for path in change.sources {
            last = max(last, trace.editedAt[path] ?? last, modified(path) ?? last)
        }
        return WorkDone(change: change, at: last)
    }

    nonisolated static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }
}
