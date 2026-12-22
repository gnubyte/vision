import Foundation

// MARK: - The plan of a long job: the step list `todo_write` keeps
//
// The user follows a long job by its plan, so ticking a step has to be cheap and hard to get wrong. Sending the whole
// list again for every step was neither: models put it off until the end, or sent only the step that had changed and
// wiped the rest. A call may now say just what changed (`done`, `current`, `drop`, by number or by the step's words),
// and a list with only some of the steps updates those. A new list still replaces the old one, and an empty one
// clears it. Everything here is plain values; the run keeps the list and hands it to the tool (`ToolContext.todos`).

public enum WorkPlan {
    // MARK: Reading a list

    /// The steps not done yet, by their number in the list (from 1).
    public static func open(_ items: [TodoItem]) -> [(number: Int, step: TodoItem)] {
        var left: [(number: Int, step: TodoItem)] = []
        for (index, item) in items.enumerated() where item.status != .completed {
            left.append((number: index + 1, step: item))
        }
        return left
    }

    /// The step being worked on (the furthest one, when several are marked), or the next one when none is; nil when
    /// every step is done.
    public static func current(_ items: [TodoItem]) -> (number: Int, step: TodoItem)? {
        let left = open(items)
        return left.last { $0.step.status == .inProgress } ?? left.first
    }

    /// "Step 3 of 6: Wire the flag", for the line above the composer. Nil when every step is done.
    public static func currentLine(_ items: [TodoItem]) -> String? {
        current(items).map { "Step \($0.number) of \(items.count): \($0.step.content)" }
    }

    /// Every step done (and there is one).
    public static func isDone(_ items: [TodoItem]) -> Bool {
        !items.isEmpty && open(items).isEmpty
    }

    /// The list in a few words. `live`: the work it is for is still going on. When it isn't, a list with open steps
    /// says so: nobody ticks them but the agent.
    public static func headline(_ items: [TodoItem], live: Bool) -> String {
        let left = open(items).count, total = items.count
        if left == 0 { return total == 1 ? "The step is done" : "All \(total) steps done" }
        if live { return "\(total - left) of \(total) steps done" }
        // Nothing was begun: a plan the user asked for, say.
        if items.allSatisfy({ $0.status == .pending }) { return "\(counted(total)), none ticked off" }
        return "Ended with \(left) of \(counted(total)) open"
    }

    static func counted(_ steps: Int) -> String { "\(steps) step\(steps == 1 ? "" : "s")" }

    // MARK: Keeping a list

    /// The list as it is kept on disk.
    public static func stored(_ items: [TodoItem]) -> String? {
        let rows = items.map { Stored(content: $0.content, status: $0.status.rawValue) }
        return (try? JSONEncoder().encode(rows)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Read back; nil when there is no list in `text` (older rows kept none).
    public static func read(_ text: String?) -> [TodoItem]? {
        guard let text, let rows = try? JSONDecoder().decode([Stored].self, from: Data(text.utf8)) else { return nil }
        return numbered(rows.map { ($0.content, TodoItem.Status(rawValue: $0.status) ?? .pending) })
    }

    private struct Stored: Codable {
        var content: String
        var status: String
    }

    private static func numbered(_ steps: [(content: String, status: TodoItem.Status)]) -> [TodoItem] {
        steps.enumerated().map { TodoItem(id: "\($0 + 1)", content: $1.content, status: $1.status) }
    }

    // MARK: A `todo_write` call

    /// What a call made of the list, and what the model is told. `items` is nil when nothing changed.
    struct Outcome {
        var items: [TodoItem]?
        var output: String
    }

    /// One step as a call sends it. Without words, `number` says which one it is; without a status, it keeps its own.
    private struct Sent {
        var content: String?
        var number: Int?
        var mark: Mark?
        /// The words are only that number ("3", "Step 3"): they name the plan's step, when it has one.
        var isNumber = false
    }

    /// What a status word means. (A step called off is taken out of the list.)
    enum Mark: Equatable {
        case pending, inProgress, completed, dropped

        var status: TodoItem.Status {
            switch self {
            case .pending, .dropped: .pending
            case .inProgress: .inProgress
            case .completed: .completed
            }
        }
    }

    /// Carry out a call on `plan`. Small models leave things out and use other words, so it takes the common ones.
    /// `isOurs`: the run works on that plan, rather than finding one from some earlier request; `isAGuess`: that is only
    /// likely (see `PlanKeeper`).
    static func apply(_ args: [String: Any], to plan: [TodoItem], isOurs: Bool = true, isAGuess: Bool = false) -> Outcome {
        var list = sent(value(args, ["todos", "items", "tasks", "steps", "plan", "list"]))
        let done = references(value(args, ["done", "completed", "complete", "finished"]))
        let current = references(value(args, ["current", "in_progress", "start", "started", "active", "doing"]))
        let drop = references(value(args, ["drop", "dropped", "remove", "removed", "cancelled", "canceled", "skip"]))
        // Some models fill in every field: an empty list beside a tick is no wish to clear the plan.
        let marks = !done.isEmpty || !current.isEmpty || !drop.isEmpty
        if marks, list?.isEmpty == true { list = nil }

        guard list != nil || marks else {
            return Outcome(output: "Error: say what changed: {\"done\":[1],\"current\":2}, or send the plan: "
                + "{\"todos\":[{\"content\":\"…\",\"status\":\"pending\"}]}.")
        }
        if list == nil, plan.isEmpty {
            return Outcome(output: "Error: there is no plan yet. Write it first: "
                + "{\"todos\":[{\"content\":\"…\",\"status\":\"in_progress\"},{\"content\":\"…\",\"status\":\"pending\"}]}.")
        }

        var steps = plan
        var kept: [String] = []
        if let list {
            (steps, kept) = merged(list, into: plan, isOurs: isOurs, isAGuess: isAGuess)
        }
        // Every number in the call is one of the list as it was then, so a step goes last.
        var unknown: [String] = []
        let ticked = places(done, in: steps, unknown: &unknown)
        let begun = places(current, in: steps, unknown: &unknown)
        let gone = Set(places(drop, in: steps, unknown: &unknown))
        if list == nil, ticked.isEmpty, begun.isEmpty, gone.isEmpty {
            return Outcome(output: "Error: the plan has no step \(unknown.joined(separator: ", ")). It is:\n" + shown(plan))
        }
        for place in begun { steps[place].status = .inProgress }
        for place in ticked { steps[place].status = .completed }
        steps = steps.enumerated().filter { !gone.contains($0.offset) }.map { $0.element }
        steps = numbered(steps.map { ($0.content, $0.status) })

        guard !steps.isEmpty else { return Outcome(items: [], output: "Task list cleared.") }
        var lines = ["Task list updated: \(steps.count - open(steps).count) of \(steps.count) done.", shown(steps), next(steps)]
        // (By its words: the call may have moved it, or ticked it as well.)
        let left = open(steps).filter { kept.contains($0.step.content) }.map { String($0.number) }
        if !left.isEmpty {
            lines.append("(Not in the list you sent, so still open: \(left.joined(separator: ", ")). "
                + "If they aren't needed: {\"drop\":[\(left.joined(separator: ","))]}.)")
        }
        // Going on to the next step without a word on the last one is how ticks get lost.
        let started = open(steps).filter { $0.step.status == .inProgress }.map { String($0.number) }
        if let last = started.dropLast().last {
            lines.append("(Step \(last) is still marked as started. If it is done: {\"done\":[\(last)]}.)")
        }
        if !unknown.isEmpty { lines.append("(No step \(unknown.joined(separator: ", ")) in the plan.)") }
        return Outcome(items: steps, output: lines.joined(separator: "\n"))
    }

    /// The list as the model gets it back: "1. ✓ Read the report".
    public static func shown(_ items: [TodoItem]) -> String {
        items.enumerated().map { index, item in
            let mark: String
            switch item.status {
            case .pending: mark = "☐"
            case .inProgress: mark = "◐"
            case .completed: mark = "✓"
            }
            return "\(index + 1). \(mark) \(item.content)"
        }.joined(separator: "\n")
    }

    /// What comes next, and the call that says so: a model that forgets the short form has it in front of it.
    static func next(_ items: [TodoItem]) -> String {
        guard let (number, step) = current(items) else { return "Every step is done." }
        let place = "step \(number) of \(items.count): \(step.content)"
        guard step.status == .inProgress else { return "Next is \(place). When you start it: {\"current\":\(number)}." }
        return "Now \(place). As soon as it is done and checked: \(tick(number, in: items))."
    }

    /// The call that ticks step `number` and starts the one after it.
    static func tick(_ number: Int, in items: [TodoItem]) -> String {
        guard let after = open(items).first(where: { $0.number != number && $0.step.status == .pending }) else {
            return "{\"done\":[\(number)]}"
        }
        return "{\"done\":[\(number)],\"current\":\(after.number)}"
    }

    // MARK: Putting a sent list and the one there together

    /// The list a call leaves behind. A list with every step of the plan in it, or with mostly new ones, is the plan
    /// from now on. One with only some of the steps updates those: the others stay (`kept` are the open ones), so a
    /// model that sends just the step it finished doesn't wipe the rest. Nor does one that sends just the step it found.
    private static func merged(_ sent: [Sent], into plan: [TodoItem],
                               isOurs: Bool, isAGuess: Bool) -> (steps: [TodoItem], kept: [String]) {
        if sent.isEmpty { return ([], []) }
        func filled(_ step: Sent, _ spot: Int?) -> TodoItem? {
            var words = step.content
            var status = step.mark?.status
            if let spot {
                let there = plan[spot]
                // (A step that was only said with fewer words keeps the ones the user has been reading.)
                if step.isNumber || gist(step.content ?? "").isSubset(of: gist(there.content)) { words = there.content }
                status = status ?? there.status
            }
            guard step.mark != .dropped, let content = words else { return nil }
            return TodoItem(id: "", content: content, status: status ?? .pending)
        }
        let spots = places(of: sent, in: plan)
        // Over a list from some earlier request, a list of steps is a new plan, also where both have a step called
        // "Test it". (One step by itself may still be a tick on the old one.) Where nobody has said whose the plan is, a
        // list with nothing but steps of it does.
        let worded = sent.filter { $0.content != nil && !$0.isNumber }.count
        let isForeign = !isOurs || (isAGuess && spots.contains { $0 == nil })
        if isForeign, worded > 1 { return (sent.compactMap { filled($0, nil) }, []) }

        let used = Set(spots.compactMap { $0 })
        let known = used.count
        let settled = open(plan).isEmpty
        let addsOne = isOurs && !settled && plan.count > 1 && sent.count == 1 && known == 0
        let mostlyNew = known * 2 < sent.count || (settled && known < sent.count)
        let replaces = known == plan.count || (mostlyNew && !addsOne)
        if replaces {
            return (zip(sent, spots).compactMap { filled($0, $1) }, [])
        }

        // New steps go in behind the known one they were sent after.
        var updated = plan
        var gone: Set<Int> = []
        var added: [Int: [TodoItem]] = [:]
        var last = plan.count - 1
        for (step, spot) in zip(sent, spots) {
            if let spot {
                if let mark = step.mark { updated[spot].status = mark.status }
                if step.mark == .dropped { gone.insert(spot) }
                last = spot
            } else if let item = filled(step, nil) {
                added[last, default: []].append(item)
            }
        }
        var steps: [TodoItem] = []
        for index in plan.indices {
            if !gone.contains(index) { steps.append(updated[index]) }
            steps += added[index] ?? []
        }
        let left = plan.indices.filter { !used.contains($0) && plan[$0].status != .completed }
        return (steps, left.map { plan[$0].content })
    }

    /// Which steps of the plan the sent ones are, nil for a new one. The ones with a step's very words come first. Any
    /// other may be a step said in other words: with fewer of them, or with most of them and the step's number. (The
    /// number alone says nothing: a new list counts from 1 as well.)
    private static func places(of sent: [Sent], in plan: [TodoItem]) -> [Int?] {
        let keys = plan.map { key($0.content) }
        let gists = plan.map { gist($0.content) }
        var spots = [Int?](repeating: nil, count: sent.count)
        var used: Set<Int> = []
        for (index, step) in sent.enumerated() {
            guard let content = step.content else { continue }
            let wanted = key(content)
            guard let spot = keys.indices.first(where: { !used.contains($0) && keys[$0] == wanted }) else { continue }
            spots[index] = spot
            used.insert(spot)
        }
        for (index, step) in sent.enumerated() where spots[index] == nil {
            var numbered: Int?
            if let number = step.number, plan.indices.contains(number - 1), !used.contains(number - 1) { numbered = number - 1 }
            var found = numbered
            if let content = step.content, !step.isNumber {
                found = place(like: gist(content), among: gists, besides: used, numbered: numbered)
            }
            guard let spot = found else { continue }
            spots[index] = spot
            used.insert(spot)
        }
        return spots
    }

    /// The step a sent one means when it doesn't have its words: the one with its number, if they share most of their
    /// words, or the only one that has all of its words and more.
    private static func place(like words: Set<String>, among gists: [Set<String>], besides used: Set<Int>, numbered: Int?) -> Int? {
        guard !words.isEmpty else { return nil }
        if let numbered {
            let shared = words.intersection(gists[numbered]).count
            if shared * 4 > words.count + gists[numbered].count { return numbered }
        }
        let fuller = gists.indices.filter { !used.contains($0) && words.isSubset(of: gists[$0]) }
        return fuller.count == 1 ? fuller[0] : nil
    }

    // MARK: Reading what a call says

    /// The first of `names` the call has something under.
    private static func value(_ args: [String: Any], _ names: [String]) -> Any? {
        for name in names {
            if let value = args[name], !(value is NSNull) { return value }
        }
        return nil
    }

    /// The steps of a sent list; nil when the call has none that can be read. (Only a list that really is empty clears
    /// the plan.) It may be an array of objects or of plain strings, or one string with a step on each line.
    private static func sent(_ value: Any?) -> [Sent]? {
        guard let value else { return nil }
        if let text = value as? String {
            if let data = text.data(using: .utf8), let inner = try? JSONSerialization.jsonObject(with: data), inner is [Any] {
                return sent(inner)
            }
            let lines = text.split(whereSeparator: \.isNewline).compactMap { sentStep(String($0)) }
            return lines.isEmpty ? nil : lines
        }
        if let one = value as? [String: Any] { return sentStep(one).map { [$0] } }
        guard let array = value as? [Any] else { return nil }
        let steps = array.compactMap { sentStep($0) }
        return steps.isEmpty && !array.isEmpty ? nil : steps
    }

    private static func sentStep(_ value: Any) -> Sent? {
        if let text = value as? String {
            let (words, mark, listed) = unmarked(text)
            let only = Self.number(words)
            return words.isEmpty ? nil : Sent(content: words, number: only ?? listed, mark: mark, isNumber: only != nil)
        }
        guard let fields = value as? [String: Any] else { return nil }
        let words = ["content", "title", "text", "task", "step", "description", "name", "todo", "item"]
            .lazy.compactMap { fields[$0] as? String }
            .first { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let number = ["step", "number", "id", "index"].lazy.compactMap { fields[$0].flatMap(Self.number) }.first
        var said = ["status", "state", "progress"].lazy.compactMap { fields[$0].flatMap(Self.mark) }.first
        if said == nil {
            said = ["done", "completed", "complete", "finished"].lazy.compactMap { fields[$0].flatMap(Self.mark) }.first
        }
        guard let words else {
            guard let number else { return nil }
            return Sent(content: nil, number: number, mark: said)
        }
        let (content, mark, listed) = unmarked(words)
        guard !content.isEmpty else { return nil }
        if let only = Self.number(content) {
            return Sent(content: content, number: only, mark: said ?? mark, isNumber: true)
        }
        return Sent(content: content, number: number ?? listed, mark: said ?? mark)
    }

    /// What a status word (or a plain yes or no) means; nil when there is none.
    static func mark(_ value: Any) -> Mark? {
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? .completed : .pending
        }
        guard let text = value as? String else { return nil }
        let word = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        if word.isEmpty { return nil }
        if completedWords.contains(word) { return .completed }
        if startedWords.contains(word) { return .inProgress }
        if droppedWords.contains(word) { return .dropped }
        return .pending
    }

    private static let completedWords: Set<String> = [
        "completed", "complete", "done", "finished", "finish", "closed", "checked", "ticked", "passed", "resolved",
        "ok", "yes", "true", "x", "[x]", "✓", "✔", "✅", "☑",
    ]
    private static let startedWords: Set<String> = [
        "in_progress", "inprogress", "progress", "doing", "current", "active", "started", "working", "working_on_it",
        "ongoing", "running", "wip", "now", "[~]", "~", "◐",
    ]
    private static let droppedWords: Set<String> = [
        "cancelled", "canceled", "dropped", "skipped", "removed", "deleted", "not_needed", "obsolete", "n/a",
    ]

    /// Which steps `done`, `current` or `drop` name: numbers or words, one or several, in an array or not.
    private static func references(_ value: Any?) -> [Reference] {
        guard let value else { return [] }
        if let array = value as? [Any] {
            var all: [Reference] = []
            for one in array { all += references(one) }
            return all
        }
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
            return number.boolValue ? [.current] : []
        }
        // (Zero is a field filled in for form's sake: the steps count from one.)
        if !(value is String), let given = Self.number(value) { return given == 0 ? [] : [.number(given)] }
        if let fields = value as? [String: Any] {
            guard let step = sentStep(fields) else { return [] }
            if let content = step.content, !step.isNumber { return [.words(content)] }
            if let place = step.number { return [.number(place)] }
            return []
        }
        guard let text = value as? String else { return [] }
        let said = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if said.isEmpty || said == "0" || ["none", "null", "false"].contains(said.lowercased()) { return [] }
        if ["all", "everything"].contains(said.lowercased()) { return [.all] }
        if let several = Self.numbers(said) { return several.map { Reference.number($0) } }
        return [.words(said)]
    }

    private enum Reference {
        case number(Int), words(String)
        /// The step marked as being worked on ("done": true).
        case current
        case all
    }

    private static func number(_ value: Any) -> Int? {
        if let text = value as? String {
            let digits = text.lowercased().replacingOccurrences(of: "step", with: "")
                .trimmingCharacters(in: CharacterSet(charactersIn: " #.:)("))
            return Int(digits)
        }
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let double = number.doubleValue
        return double.isFinite && abs(double) < 10_000 ? Int(double) : nil
    }

    /// "2, 3", "1 and 2", "2-4", "[1,2]": the numbers in a text that is nothing but numbers.
    private static func numbers(_ text: String) -> [Int]? {
        let plain = text.lowercased().replacingOccurrences(of: "steps", with: " ").replacingOccurrences(of: "step", with: " ")
            .replacingOccurrences(of: "and", with: " ").replacingOccurrences(of: "–", with: "-")
        var found: [Int] = []
        for part in plain.split(whereSeparator: { ",;&#[]() ".contains($0) }) {
            let ends = part.split(separator: "-")
            if let only = Int(part) {
                found.append(only)
            } else if ends.count == 2, let first = Int(ends[0]), let last = Int(ends[1]), first <= last, last - first < 100 {
                found += Array(first...last)
            } else {
                return nil
            }
        }
        return found.isEmpty ? nil : found
    }

    /// The places in the list of what a call names; what it doesn't have goes in `unknown`.
    private static func places(_ references: [Reference], in items: [TodoItem], unknown: inout [String]) -> [Int] {
        var found: [Int] = []
        for reference in references {
            switch reference {
            case .number(let number):
                if items.indices.contains(number - 1) { found.append(number - 1) } else { unknown.append("\(number)") }
            case .words(let words):
                if let spot = Self.place(named: words, in: items) { found.append(spot) } else { unknown.append("“\(words)”") }
            case .current:
                found += items.indices.filter { items[$0].status == .inProgress }
            case .all:
                found += Array(items.indices)
            }
        }
        return found
    }

    /// The step with these words, or the only one that has them in it (a model shortens a step's text), or the one
    /// whose number they start with.
    private static func place(named words: String, in items: [TodoItem]) -> Int? {
        let wanted = key(words)
        guard !wanted.isEmpty else { return nil }
        let keys = items.map { key($0.content) }
        if let exact = keys.firstIndex(of: wanted) { return exact }
        if wanted.count >= 4 {
            let near = keys.indices.filter { keys[$0].contains(wanted) || (keys[$0].count >= 4 && wanted.contains(keys[$0])) }
            if near.count == 1 { return near[0] }
        }
        // "Added the option" for "Add the option".
        let said = gist(words)
        let alike = items.indices.filter { index in
            let step = gist(items[index].content)
            return !said.isEmpty && !step.isEmpty && (said.isSubset(of: step) || step.isSubset(of: said))
        }
        if alike.count == 1 { return alike[0] }
        let digits = words.lowercased().replacingOccurrences(of: "step", with: "").drop { " #".contains($0) }
            .prefix { $0.isASCII && $0.isNumber }
        guard let number = Int(digits), items.indices.contains(number - 1) else { return nil }
        return number - 1
    }

    /// A step's text without the number and the mark models copy from the list they were shown ("2. ✓ Add tests",
    /// "- [x] Add tests") or put there themselves ("Step 2: Add tests"), and what those said.
    static func unmarked(_ text: String) -> (words: String, mark: Mark?, number: Int?) {
        var rest = Substring(text.trimmingCharacters(in: .whitespacesAndNewlines))
        var mark: Mark?
        var number: Int?
        let marks: [(String, Mark?)] = [
            ("[x]", .completed), ("[X]", .completed), ("[~]", .inProgress), ("[ ]", .pending), ("[]", .pending),
            ("✓", .completed), ("✔", .completed), ("✅", .completed), ("☑", .completed), ("◐", .inProgress),
            ("☐", .pending), ("- ", nil), ("* ", nil), ("• ", nil),
        ]
        trimming: for _ in 0..<4 {
            rest = rest.drop { $0.isWhitespace }
            for (sign, meaning) in marks where rest.hasPrefix(sign) {
                rest = rest.dropFirst(sign.count)
                mark = meaning ?? mark
                continue trimming
            }
            if let named = afterStepNumber(rest) {
                number = number ?? named.number
                rest = named.words
                continue
            }
            // "2. " or "2) ", and not "2.5 mm holes".
            let digits = rest.prefix { $0.isASCII && $0.isNumber }
            let after = rest.dropFirst(digits.count)
            guard !digits.isEmpty, digits.count < 4, let dot = after.first, ".)".contains(dot),
                  after.dropFirst().first?.isWhitespace == true else { break }
            number = number ?? Int(digits)
            rest = after.dropFirst()
        }
        return (rest.trimmingCharacters(in: .whitespacesAndNewlines), mark, number)
    }

    /// "Step 2: Add tests", "step 2 of 5 - Add tests": the number and the words behind it. Nil when it starts otherwise
    /// ("Step 2 motor", "Stepper"), and when there are no other words.
    private static func afterStepNumber(_ text: Substring) -> (number: Int, words: Substring)? {
        guard text.prefix(4).lowercased() == "step" else { return nil }
        let start = text.dropFirst(4).drop { $0.isWhitespace || $0 == "#" }
        let digits = start.prefix { $0.isASCII && $0.isNumber }
        guard digits.count < 4, let number = Int(digits) else { return nil }
        var rest = start.dropFirst(digits.count).drop { $0.isWhitespace }
        if rest.prefix(3).lowercased() == "of " {
            rest = rest.dropFirst(3).drop { $0.isWhitespace || $0.isNumber }
        }
        guard let sign = rest.first, ":.)-–—".contains(sign) else { return nil }
        let after = rest.dropFirst()
        guard sign == ":" || after.first?.isWhitespace == true else { return nil }
        let words = after.drop { $0.isWhitespace }
        return words.isEmpty ? nil : (number: number, words: words)
    }

    /// What two texts of the same step have in common.
    static func key(_ text: String) -> String {
        unmarked(text).words.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!*`\"'"))
    }

    /// What a step's text comes down to: its words without the small ones and without their endings, so that "Added the
    /// options" is the same as "Add option".
    private static func gist(_ text: String) -> Set<String> {
        let words = key(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let telling = words.filter { !smallWords.contains($0) }
        return Set((telling.isEmpty ? words : telling).map { stem($0) })
    }

    private static let smallWords: Set<String> = [
        "a", "an", "the", "it", "its", "to", "of", "and", "in", "on", "for", "with", "is", "be",
    ]

    private static func stem(_ word: String) -> String {
        for ending in ["ing", "ed", "es", "s", "e"] where word.hasSuffix(ending) && word.count >= ending.count + 3 {
            return String(word.dropLast(ending.count))
        }
        return word
    }
}

/// Steps ticked off together, as the small line in the transcript shows them.
public struct PlanTicks: Codable, Hashable, Sendable {
    public struct Step: Codable, Hashable, Sendable {
        /// Its place in the list, from 1.
        public var number: Int
        public var content: String

        public init(number: Int, content: String) {
            self.number = number
            self.content = content
        }
    }

    public var steps: [Step]
    /// How many steps the list has.
    public var total: Int

    public init(steps: [Step], total: Int) {
        self.steps = steps
        self.total = total
    }

    /// What was ticked off between two states of a list; nil when nothing was. A new list that comes with steps done
    /// ticks nothing: they were done before there was a plan.
    public init?(from before: [TodoItem], to after: [TodoItem]) {
        let old: [String] = before.map { WorkPlan.key($0.content) }
        let new: [String] = after.map { WorkPlan.key($0.content) }
        let known = Set(old)
        guard new.contains(where: { known.contains($0) }) else { return nil }
        let done = Set(before.indices.filter { before[$0].status == .completed }.map { old[$0] })
        let there = Set(new)
        var ticked: [Step] = []
        for index in after.indices where after[index].status == .completed && !done.contains(new[index]) {
            // A done step whose words were changed is no new tick.
            if !known.contains(new[index]), before.indices.contains(index), before[index].status == .completed,
               !there.contains(old[index]) { continue }
            ticked.append(Step(number: index + 1, content: after[index].content))
        }
        guard !ticked.isEmpty else { return nil }
        self.init(steps: ticked, total: after.count)
    }

    /// "Step 2 of 5: Add the option", "Steps 2–4 of 5: Add the option · Wire it · Test it".
    public var line: String {
        let numbers = steps.map(\.number)
        guard let first = numbers.first, let last = numbers.last else { return "" }
        let place: String
        if numbers.count == 1 {
            place = "Step \(first)"
        } else if last - first == numbers.count - 1, numbers.count > 2 {
            place = "Steps \(first)–\(last)"
        } else {
            place = "Steps " + numbers.dropLast().map(String.init).joined(separator: ", ") + " and \(last)"
        }
        return "\(place) of \(total): " + steps.map(\.content).joined(separator: " · ")
    }

    /// As kept on disk.
    public var stored: String? {
        (try? JSONEncoder().encode(self)).map { String(decoding: $0, as: UTF8.self) }
    }

    /// Read back from the disk; nil when `text` holds none.
    public init?(stored text: String?) {
        guard let text, let read = try? JSONDecoder().decode(PlanTicks.self, from: Data(text.utf8)),
              !read.steps.isEmpty else { return nil }
        self = read
    }
}
