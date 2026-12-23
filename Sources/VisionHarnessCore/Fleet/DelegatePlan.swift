import Foundation

/// The order in which a fan-out's tasks may run. A task that needs others' results (`after`) starts when those are
/// done; two that change the same files run one after the other. Everything else runs side by side. Tasks are known
/// by their place in the list, from 0; people and models see them from 1.
struct DelegatePlan: Equatable, Sendable {
    /// For each task, the ones whose reports it needs.
    let after: [[Int]]
    /// For each task, the ones it only waits for because they change the same files.
    let behind: [[Int]]

    enum Turn: Equatable {
        case wait, start
        /// Nothing it needs came of any of the tasks it waited for.
        case skip
    }

    /// `after` as given, `files` for each task. Fails, saying why, when tasks wait for each other in a circle.
    static func make(after: [[Int]], files: [[ClaimPath]]) -> Result<DelegatePlan, DelegatePlanProblem> {
        if let circle = findCircle(in: after) {
            let path = circle.map { String($0 + 1) }.joined(separator: " → ")
            return .failure(DelegatePlanProblem(message: "tasks wait for each other in a circle (\(path), where each waits for the next), so none of them could start. Fix `after`."))
        }
        var behind = [[Int]](repeating: [], count: after.count)
        // Whether `task` already comes after `other`, one way or another.
        func comes(_ task: Int, after other: Int) -> Bool {
            var seen: Set<Int> = [task]
            var queue = [task]
            while let next = queue.popLast() {
                for one in after[next] + behind[next] where seen.insert(one).inserted {
                    if one == other { return true }
                    queue.append(one)
                }
            }
            return false
        }
        for second in after.indices {
            for first in 0..<second where files[first].contains(where: { file in files[second].contains { $0.overlaps(file) } }) {
                // In the order they were given, unless `after` says otherwise.
                if !comes(second, after: first), !comes(first, after: second) { behind[second].append(first) }
            }
        }
        return .success(DelegatePlan(after: after, behind: behind))
    }

    /// What `task` does now. `ended` says for each task how it ended: true finished, false failed or skipped, nil not yet.
    func turn(of task: Int, ended: [Bool?]) -> Turn {
        guard (after[task] + behind[task]).allSatisfy({ ended[$0] != nil }) else { return .wait }
        if !after[task].isEmpty, after[task].allSatisfy({ ended[$0] == .some(false) }) { return .skip }
        return .start
    }

    /// Tasks that wait for each other, from one round to itself; nil when there are none.
    private static func findCircle(in after: [[Int]]) -> [Int]? {
        var done: Set<Int> = []
        var path: [Int] = []
        func visit(_ task: Int) -> [Int]? {
            if let start = path.firstIndex(of: task) { return Array(path[start...]) + [task] }
            guard !done.contains(task) else { return nil }
            path.append(task)
            for next in after[task] {
                if let circle = visit(next) { return circle }
            }
            path.removeLast()
            done.insert(task)
            return nil
        }
        for task in after.indices {
            if let circle = visit(task) { return circle }
        }
        return nil
    }

    // MARK: What the model sent

    /// The tasks one waits for, as places in the list, in whatever shape they came: a list, one number, "1, 2", or a
    /// task's description. `task` is the asking task's own place, `names` what the tasks are called.
    static func after(from value: Any?, task: Int, names: [String]) -> Result<[Int], DelegatePlanProblem> {
        var given: [Any] = []
        switch value {
        case nil, is NSNull: break
        case let list as [Any]: given = list
        case let text as String:
            if let data = text.data(using: .utf8), let list = (try? JSONSerialization.jsonObject(with: data)) as? [Any] {
                given = list
            } else if let place = position(of: text, in: names) {
                given = [place + 1]
            } else {
                let words = text.split(whereSeparator: { $0 == "," || $0 == ";" || $0.isWhitespace }).map { String($0) }
                given = words.filter { !["task", "tasks", "and"].contains($0.lowercased()) }
            }
        case let other?: given = [other]
        }
        var out: [Int] = []
        for item in given {
            let number: Int
            if let text = item as? String {
                var trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.isEmpty { continue }
                // "#2", "task 2"
                for lead in ["task", "#"] where trimmed.lowercased().hasPrefix(lead) && Int(trimmed) == nil {
                    let rest = trimmed.dropFirst(lead.count).trimmingCharacters(in: .whitespaces)
                    if Int(rest) != nil { trimmed = rest }
                }
                if let value = Int(trimmed) ?? whole(Double(trimmed)) {
                    number = value
                } else if let place = position(of: trimmed, in: names) {
                    number = place + 1
                } else {
                    return .failure(DelegatePlanProblem(message: "task \(task + 1): `after` takes the numbers of other tasks in this list (1 to \(names.count)), not “\(AgentTool.clipped(text, 60))”."))
                }
            } else if let value = item as? Int ?? whole(item as? Double) {
                number = value
            } else {
                return .failure(DelegatePlanProblem(message: "task \(task + 1): `after` takes the numbers of other tasks in this list (1 to \(names.count))."))
            }
            guard number >= 1, number <= names.count else {
                return .failure(DelegatePlanProblem(message: "task \(task + 1) comes after task \(number), but there is no task \(number): they are numbered 1 to \(names.count), in the order of the list."))
            }
            guard number - 1 != task else {
                return .failure(DelegatePlanProblem(message: "task \(task + 1) comes after itself."))
            }
            if !out.contains(number - 1) { out.append(number - 1) }
        }
        return .success(out)
    }

    private static func position(of name: String, in names: [String]) -> Int? {
        let wanted = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty, Int(wanted) == nil else { return nil }
        return names.firstIndex { $0.caseInsensitiveCompare(wanted) == .orderedSame }
    }

    private static func whole(_ value: Double?) -> Int? {
        guard let value, value.rounded() == value, abs(value) < 1e6 else { return nil }
        return Int(value)
    }
}

/// Why a fan-out can't be run as it was asked for.
struct DelegatePlanProblem: Error, Equatable {
    let message: String
}
