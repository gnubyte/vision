import Foundation

// MARK: - Files git wrote
//
// What a command made is found by looking for new files (`VisualWork.made`). To that look, everything a `git pull`, a
// checkout or a stash writes is new as well, and an agent that was only asked to bring the project up to date would be
// asked to show a page it never touched. Git knows better: a file it keeps, just as the last commit has it, came from
// there, unless that commit was made meanwhile.

public enum GitWritten {
    /// The most repositories one look asks (a project can hold others), and how long each question may take.
    private static let repositories = 4
    private static let timeout: TimeInterval = 5

    /// `paths` (all in `root`) without those that git itself put there since `start`. When git can't say, they stay.
    public static func strip(_ paths: [String], in root: URL, since start: Date,
                             run: @escaping GitSync.Runner = GitSync.processRunner()) async -> [String] {
        // A repository is looked for from the folder itself, not from a link to it.
        let base = root.standardizedFileURL.path
        let folder = root.resolvingSymlinksInPath().path
        var found: [String: String] = [:]
        var inside: [String: [(path: String, name: String)]] = [:]
        for path in paths {
            let real = path.hasPrefix(base + "/") ? folder + String(path.dropFirst(base.count)) : path
            guard let repository = Self.repository(of: real, known: &found) else { continue }
            let name = String(real.dropFirst(repository.count + 1))
            inside[repository, default: []].append((path: path, name: name))
        }
        var written: Set<String> = []
        for (repository, files) in inside.sorted(by: { $0.key < $1.key }).prefix(repositories) {
            let names = await untouched(files.map { $0.name }, in: repository, since: start, run: run)
            for file in files where names.contains(file.name) { written.insert(file.path) }
        }
        return paths.filter { !written.contains($0) }
    }

    /// The folder of the repository a file is in: the nearest one up the tree. `known` remembers it by folder ("" for none).
    private static func repository(of path: String, known: inout [String: String]) -> String? {
        var passed: [String] = []
        var folder = (path as NSString).deletingLastPathComponent
        var answer = ""
        while folder.count > 1 {
            if let earlier = known[folder] {
                answer = earlier
                break
            }
            passed.append(folder)
            // (A worktree and a submodule have a file of that name.)
            if FileManager.default.fileExists(atPath: folder + "/.git") {
                answer = folder
                break
            }
            folder = (folder as NSString).deletingLastPathComponent
        }
        for folder in passed { known[folder] = answer }
        return answer.isEmpty ? nil : answer
    }

    /// Those of `names` that git keeps, that are as the last commit has them, and that no commit since `start` touched.
    private static func untouched(_ names: [String], in repository: String, since start: Date,
                                  run: @escaping GitSync.Runner) async -> Set<String> {
        // (File names as they are, never as patterns; and nothing is written to the repository, not even its index.)
        let options = ["--no-optional-locks", "--literal-pathspecs"]
        func ask(_ question: [String]) async -> Set<String>? {
            let answer = await run(repository, options + question + ["-z", "--"] + names, timeout)
            guard answer.code == 0 else { return nil }
            // (A warning, or the empty line where a commit's name would be, can stand in front of a name.)
            let lines = answer.output.split(separator: "\0").compactMap { $0.split(separator: "\n").last }
            return Set(lines.map(String.init))
        }
        let since = ISO8601DateFormatter().string(from: start.addingTimeInterval(-1))
        guard let kept = await ask(["ls-files"]), !kept.isEmpty,
              let changed = await ask(["diff", "--name-only", "HEAD"]),
              let committed = await ask(["log", "--since=" + since, "--name-only", "--pretty=format:"]) else { return [] }
        return kept.subtracting(changed).subtracting(committed)
    }
}
