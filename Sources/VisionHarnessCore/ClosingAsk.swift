import Foundation

// MARK: - What a run is asked about before it ends
//
// A run ends with the reply that calls no tools. Sometimes that reply is good and something beside it was left open: the
// plan still shows two steps that were done long ago, or the page was changed and nobody has seen how it looks now. Such
// a run is asked about it once, in one automatic message however many reasons there are, and only when nobody else has
// the next word: not when the reply asks the user something, not while background agents are still at it, not over a
// goal the model calls blocked (`Engine.run`, `closingReasons`).
//
// The answer is about the housekeeping, so it must not take the place of the reply the user is reading, or of a goal's
// verdict (`ending`). There are three ways it can go:
// - It only settles its plan. Its words and calls stay off the screen (the plan shows its own ticks), and the closing
//   reply stays the run's last word.
// - It brings its work up to show it (`showing`). The chat sees what it does, and what it says when that is more than its
//   closing reply once again, which stays the last word here too. Nobody asked for the picture, so this asks the user for
//   nothing, says nothing about the goal, and is given up when it takes too long.
// - It goes back to work. Everything shows as usual, and a new answer counts, but a verdict is never lost to one that has
//   none.
// Two things come from the user meanwhile. What they write is what the run goes on with, and the answer to it is its last
// word. And Stop only stops this: the closing reply was there before (`Engine.run`, `stopped`).

/// A picture or a clip of its work that a run still owes the user. The app decides whether it does (it knows what
/// changed, what was captured since, and what this chat may do without a question); `Engine.run` asks for it.
public struct ShowWork: Equatable, Sendable {
    /// What was changed: "index.html and style.css".
    public var what: String
    /// The ways of capturing it that need no question.
    public var means: GoalScreenshot.Means
    /// It has to be seen moving.
    public var moves: Bool
    /// The keyboard and the mouse may be used without a question.
    public var acts: Bool
    /// The model is given the pictures it takes. One that isn't can still take them for the user, but not judge them.
    /// (`Engine.run` fills it in: it knows what its model takes.)
    public var sees: Bool

    public init(what: String, means: GoalScreenshot.Means, moves: Bool = false, acts: Bool = false, sees: Bool = true) {
        self.what = what
        self.means = means
        self.moves = moves
        self.acts = acts
        self.sees = sees
    }

    /// Asks the app, when a run is about to end, what it still owes; nil for nothing. (A type of its own rather than a
    /// bare closure: `Engine.run` would take the closure written after its call for this one.)
    public struct Check: Sendable {
        let owed: @Sendable () async -> ShowWork?

        public init(_ owed: @escaping @Sendable () async -> ShowWork?) {
            self.owed = owed
        }
    }
}

/// Something a run left open that it is asked about before it ends.
enum ClosingReason: Equatable, Sendable {
    /// How far the settling of a plan may go.
    enum Settling: Equatable, Sendable {
        /// Tick it, or do what is left.
        case doTheRest
        /// The same, if the plan is what this run was about: it was there before, and the user didn't say.
        case ifItIsForThis
        /// Only tick it: the user has said no to part of the work, which must not be tried again now.
        case tickOnly
    }

    /// Its plan has open steps.
    case openPlan([TodoItem], settling: Settling = .doTheRest)
    /// It changed something to look at, and the user hasn't been shown how that looks now.
    case showWork(ShowWork)

    var isShowWork: Bool {
        if case .showWork = self { return true }
        return false
    }

    /// What the model is told, and asked to do about it.
    var request: String {
        switch self {
        case .openPlan(let plan, let settling):
            return Self.settle(plan, settling)
        case .showWork(let work):
            var check = "Look at the capture: if it is blank, still loading or covered, put that right and capture it again. "
                + "One is enough, of the whole window or page."
            var say = "what it shows"
            if !work.sees {
                check = "You aren't given the picture, only the user is. So make sure first, by what you can read, that it is up "
                    + "and has finished loading. Then capture it once, the whole window or page."
                say = "what you captured, not how it looks"
            }
            return """
            You changed \(work.what), and the user hasn't seen how it looks now. Bring it up the way a user would see it, \
            starting what it needs if it isn't running, and capture it:
            \(GoalScreenshot.ways(work.means, moves: work.moves, acts: work.acts, sees: work.sees))
            \(check) Take it yourself, not through a subagent. The user isn't asked for permission now, so anything that \
            needs it is refused: use what doesn't. Leave the work as it is, and stop what you started only for this. Then say \
            in one sentence \(say), or why it can't be shown. If it can't, that is fine: the work is neither unfinished nor \
            blocked because of it.
            """
        }
    }

    private static func settle(_ plan: [TodoItem], _ settling: Settling) -> String {
        let left = WorkPlan.open(plan)
        let numbers = left.map { String($0.number) }.joined(separator: ",")
        let last = left.last?.number ?? 1
        let steps = PlanKeeper.steps(plan)
        let tick = "Tick what is done and checked: {\"done\":[\(numbers)]}. Take out what isn't needed: {\"drop\":[\(last)]}."
        let never = "Never tick a step that isn't done: if one waits for the user, leave it open."
        switch settling {
        case .doTheRest:
            return "Your plan still has open steps: \(steps). Settle them now with todo_write. \(tick) If a step still has to be "
                + "done, do it now, then tick it. \(never)"
        case .ifItIsForThis:
            return "The plan the user sees still has open steps: \(steps). If what you just did was for that plan, settle them now "
                + "with todo_write. \(tick) If a step still has to be done, do it now, then tick it. \(never) If it was something "
                + "else, leave the plan as it is and reply only: OK."
        case .tickOnly:
            return "Your plan still has open steps: \(steps). The user said no to part of this, so do no more of it now, and don't "
                + "try it another way. Only bring the plan up to date with todo_write. \(tick) Leave every other step open."
        }
    }

    /// The tools that see to it. A run that uses no others hasn't gone back to work: its closing reply stands.
    var tools: Set<String> {
        switch self {
        case .openPlan: [TodoWriteTool.name]
        case .showWork: Self.showingTools
        }
    }

    /// Tools that see work running, and get to the right place in it.
    static let lookingTools: Set<String> = {
        var tools: Set<String> = [ScreenshotTool.name, ViewImageTool.name, RecordVideoTool.name, "screen_watch",
                                  "list_windows", "ui_tree", "focus_app", "mouse", "keyboard", "inspect_process"]
        tools.formUnion(BrowserCatalog.names)
        tools.formUnion(DeviceTools.names)
        return tools
    }()
    /// Tools that start what has to be brought up.
    private static let commandTools: Set<String> = [RunShellCommandTool.name, "process_start", "process_write"]
    /// Everything it can take to bring work up and capture it. No tool that changes a file is here.
    private static let showingTools: Set<String> = lookingTools.union(commandTools).union([
        "process_read", "process_stop", "process_list", "read_file", "read_many_files", "list_directory", "glob", "grep",
    ])
}

/// The question a run was asked at its end, and how that is going.
struct ClosingAsk: Sendable {
    /// Tags the automatic message (`LLMMessage.imageSource`), so it is never taken for the user's own words.
    static let source = "closing"
    /// How many replies the settling may take before the run ends anyway.
    static let maxReplies = 3
    /// The same for bringing the work up and capturing it: start the server, open the page, look, once more, stop it.
    static let maxShowingReplies = 12
    /// And how long that may take: a few replies can each wait minutes for something that never comes up.
    static let maxShowingSeconds: TimeInterval = 300
    /// Tools whose calls aren't shown while a run only settles things: what they do shows by itself.
    static let quietTools: Set<String> = [TodoWriteTool.name]

    let reasons: [ClosingReason]
    /// The reply the run was about to end with, as it stands in the transcript.
    let reply: LLMMessage
    let finalText: String
    let lastReplyText: String
    let began: Date

    /// The run goes on where it can be seen: it uses other tools, or it was told something new meanwhile.
    var goesOn = false
    /// It did more than was asked for here, so what it says next may be a new answer.
    var worked = false
    /// Somebody else said something meanwhile, which the run goes on from.
    private(set) var hasNews = false
    /// It was the user.
    private(set) var userWrote = false
    var replies = 0

    private var asksToShow: Bool { reasons.contains { $0.isShowWork } }
    private var asksAboutPlan: Bool { reasons.contains { !$0.isShowWork } }

    /// It is bringing its work up to show it, and has done nothing else.
    var showing: Bool { goesOn && !worked && asksToShow }

    init(reasons: [ClosingReason], reply: LLMMessage, finalText: String, lastReplyText: String, began: Date = .now) {
        self.reasons = reasons
        self.reply = reply
        self.finalText = finalText
        self.lastReplyText = lastReplyText
        self.began = began
    }

    /// Its work won't come up, or only after more than a picture is worth.
    func takesTooLong(now: Date = .now) -> Bool {
        showing && (replies >= Self.maxShowingReplies || now.timeIntervalSince(began) >= Self.maxShowingSeconds)
    }

    /// One message for everything that was left open.
    static func message(for reasons: [ClosingReason]) -> String {
        let requests = reasons.map(\.request)
        let numbered = requests.enumerated().map { "\n\($0 + 1). \($1)" }.joined() + "\n"
        let what = requests.count == 1 ? requests[0] + " " : numbered
        let end = "The user already has your last reply, so don't repeat it. Only if you go on with the work itself, end "
            + "with your whole final answer again, its last line included."
        return "[Automatic message, not from the user: before this ends: \(what)\(end)]"
    }

    /// Something new came in (the user wrote, a background agent reported): the run goes on from that.
    mutating func interrupted(byUser: Bool) {
        goesOn = true
        worked = true
        hasNews = true
        if byUser { userWrote = true }
    }

    /// The model called these tools. (A command while there is a picture to take is for bringing the work up, or for a step
    /// of the plan that takes no more than that. It doesn't lift what holds for a picture: only a tool that isn't needed for
    /// one does, such as `edit`.)
    mutating func called(_ tools: [String]) {
        if !tools.allSatisfy({ Self.quietTools.contains($0) }) { goesOn = true }
        // (Keeping its plan up to date is never more than was asked for.)
        let asked = reasons.reduce(into: Self.quietTools) { $0.formUnion($1.tools) }
        if !tools.allSatisfy({ asked.contains($0) }) { worked = true }
    }

    /// Whether the user may be asked for what this tool needs. Not for a picture nobody asked for: what would need a yes
    /// is refused then, and the app offers the picture instead. Work the run has gone back to may ask as ever.
    func mayAsk(for tool: String) -> Bool {
        guard !hasNews, asksToShow else { return true }
        return worked && !ClosingReason.lookingTools.contains(tool)
    }

    /// What the model is told when it needed a yes that nobody is asked for. `saidNo`: the user has already turned down
    /// part of this work.
    func notAsked(saidNo: Bool) -> String {
        let needs = "Not done: this needs the user's permission, and "
        if saidNo { return needs + "they have already said no to part of this work. Leave it, and leave its step open." }
        let show = needs + "they aren't asked while you only show your work. Show it in a way that needs none, or say in one "
            + "sentence why you can't."
        return asksAboutPlan ? show + " If it is for a step of your plan, leave that step open and say so." : show
    }

    /// What the run ends with: the reply from before the question, unless it has a new one that counts for more. A verdict
    /// on a goal only gives way to another verdict, or to the answer to something the user wrote since. `stepsOpen`: its
    /// plan still has steps to do.
    func ending(finalText: String, lastReplyText: String,
                stepsOpen: Bool = false) -> (finalText: String, lastReplyText: String) {
        let stays = (finalText: self.finalText, lastReplyText: self.lastReplyText)
        let new = (finalText: finalText, lastReplyText: lastReplyText)
        guard lastReplyText != self.lastReplyText else { return stays }
        if userWrote { return new }
        let before = GoalProtocol.status(of: self.lastReplyText)
        let after = GoalProtocol.status(of: lastReplyText)
        if worked { return before == .working || after != .working ? new : stays }
        // It only saw to what it was asked about. How a picture went is no verdict on the goal ("GOAL_BLOCKED: I can't open
        // a browser"), but a step of the plan that turns out not to be possible is.
        guard asksAboutPlan, after != before else { return stays }
        switch after {
        case .working: return stays
        case .complete: return new
        case .blocked: return stepsOpen || !asksToShow ? new : stays
        }
    }

    /// Whether what the model wrote instead of settling is worth showing. Mostly it says its closing reply once more, or
    /// "Done." about its plan, which shows that itself.
    func isNews(_ answer: String) -> Bool {
        let said = Self.words(answer)
        guard !said.isEmpty else { return false }
        let verdict = GoalProtocol.status(of: answer)
        if verdict != .working, verdict != GoalProtocol.status(of: lastReplyText) { return true }
        if !asksToShow, said.count < 4 { return false }
        let known = Set(Self.words(lastReplyText))
        let old = said.filter { known.contains($0) }.count
        return Double(old) < 0.8 * Double(said.count)
    }

    private static func words(_ text: String) -> [String] {
        FollowThrough.withoutThinking(text).lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    /// The transcript once it is settled: without the question, and with the closing reply last again, where the next
    /// turn looks for it. (A compaction in between may have folded both away.)
    func settled(_ messages: [LLMMessage]) -> [LLMMessage] {
        var out = messages
        if let asked = out.lastIndex(where: { $0.imageSource == Self.source }) {
            out.remove(at: asked)
            if asked > 0, out[asked - 1] == reply { out.remove(at: asked - 1) }
        }
        if out.last != reply { out.append(reply) }
        return out
    }
}

/// Whether the user has said no to something in this run since they last wrote. What a run left open at its end isn't
/// tried again over their no. (Behind a lock: tools and subagents that run side by side ask too.)
final class Refusals: @unchecked Sendable {
    private let lock = NSLock()
    private var saidNo = false

    var any: Bool { lock.withLock { saidNo } }

    func forget() { lock.withLock { saidNo = false } }

    /// `gate`, with every no noted.
    func noting(_ gate: @escaping Engine.PermissionGate) -> Engine.PermissionGate {
        { id, name, detail in
            let yes = await gate(id, name, detail)
            if !yes { self.note() }
            return yes
        }
    }

    private func note() { lock.withLock { saidNo = true } }
}
