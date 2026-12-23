import XCTest
@testable import VisionHarnessCore

/// Reading from a command's text whether git would change the whole folder, and what that could throw away.
final class TreeCommandTests: XCTestCase {
    private var root: FleetTestDirectory!

    override func setUp() {
        super.setUp()
        root = FleetTestDirectory("vision-tree")
        _ = root.folder(".git")
        _ = root.folder("Sources")
        _ = try? root.write("Sources/A.swift", "a")
        _ = try? root.write("README.md", "a")
    }

    override func tearDown() {
        root.remove()
        super.tearDown()
    }

    private func read(_ command: String) -> [TreeCommand] { TreeCommand.read(command, in: root.url.path) }

    /// "git stash!" for one that can throw work away.
    private func names(_ command: String) -> [String] {
        read(command).filter(\.paths.isEmpty).map { $0.name + ($0.isDestructive ? "!" : "") }
    }

    func testCommandsThatChangeTheWholeFolder() {
        let cases: [(String, String)] = [
            ("git checkout main", "git checkout main"),
            ("git checkout -b feature", "git checkout"),
            ("git checkout -", "git checkout -"),
            ("git switch main", "git switch"),
            ("git switch -c feature", "git switch"),
            ("git reset", "git reset"),
            ("git reset --soft HEAD~1", "git reset"),
            ("git stash pop", "git stash pop"),
            ("git rebase main", "git rebase"),
            ("git merge feature", "git merge"),
            ("git pull --rebase origin main", "git pull"),
            ("git cherry-pick abc123", "git cherry-pick"),
            ("git revert HEAD", "git revert"),
            ("git am fix.patch", "git am"),
            ("git commit -a -m 'all of it'", "git commit -a"),
            ("git commit -am wip", "git commit -a"),
            ("git commit --all --message wip", "git commit -a"),
            ("git add -A", "git add -A"),
            ("git add --all", "git add -A"),
            ("git add .", "git add ."),
            ("git add -u", "git add -u"),
            ("gh pr checkout 12", "gh pr checkout"),
            // These can throw away what isn't committed.
            ("git reset --hard", "git reset --hard!"),
            ("git reset --hard origin/main", "git reset --hard!"),
            ("git stash", "git stash!"),
            ("git stash -u", "git stash!"),
            ("git stash push -m 'before the change'", "git stash!"),
            ("git clean -fdx", "git clean!"),
            ("git checkout -f main", "git checkout --force!"),
            ("git checkout .", "git checkout .!"),
            ("git checkout -- .", "git checkout .!"),
            ("git checkout HEAD -- .", "git checkout .!"),
            ("git restore .", "git restore .!"),
            ("git restore --source HEAD~1 .", "git restore .!"),
            ("git switch --discard-changes main", "git switch!"),
        ]
        for (command, name) in cases {
            XCTAssertEqual(names(command), [name], command)
        }
    }

    func testTheWaysACommandIsWritten() {
        let folder = root.url.standardizedFileURL.path
        XCTAssertEqual(names("cd Sources && git stash && npm test"), ["git stash!"])
        XCTAssertEqual(names("GIT_EDITOR=true git rebase main"), ["git rebase"])
        XCTAssertEqual(names("sudo env A=1 git pull"), ["git pull"])
        XCTAssertEqual(names("/usr/bin/git pull"), ["git pull"])
        XCTAssertEqual(names("git -c user.name=x --no-pager merge a"), ["git merge"])
        XCTAssertEqual(names("git add -A; git commit -m 'a && b' | cat; git push"), ["git add -A"])
        XCTAssertEqual(names("(cd Sources && git stash) && git status"), ["git stash!"])
        XCTAssertEqual(names("bash -lc 'git reset --hard'"), ["git reset --hard!"])
        XCTAssertEqual(names("if true; then git pull; fi"), ["git pull"])
        XCTAssertEqual(names("git stash > /dev/null 2>&1"), ["git stash!"])
        XCTAssertEqual(read("git stash").map(\.folder), [folder])
        XCTAssertEqual(read("git -C ../other pull").map(\.folder), [root.url.deletingLastPathComponent().appendingPathComponent("other").standardizedFileURL.path])
        XCTAssertEqual(read("cd /tmp/elsewhere && git pull").map(\.folder), [URL(fileURLWithPath: "/tmp/elsewhere").standardizedFileURL.path])
    }

    func testWhatOnlyReadsOrNamesFilesIsLetThrough() {
        for command in ["git status", "git log -5", "git diff HEAD", "git show HEAD", "git branch", "git branch -D old", "git fetch",
                        "git push origin main", "git stash list", "git stash show -p", "git clean -n", "git commit -m 'git add -A'",
                        "git commit -m x README.md", "git add README.md", "git add Sources", "git reset README.md",
                        "git reset -- README.md", "git reset HEAD README.md", "git restore --staged README.md", "git add -n .",
                        "echo git stash", "grep -r 'git reset --hard' .", "git checkout --help", "ls && pwd", "",
                        // It can't be told where these run.
                        "cd $PROJECT && git stash", "git -C \"$DIR\" stash", "git --git-dir=/x/.git stash"] {
            XCTAssertEqual(read(command), [], command)
        }
    }

    /// `git checkout -- file` throws away one file's changes: that is that file's business, not the folder's.
    func testGoingBackOnNamedFilesNamesThem() {
        let file = root.url.appendingPathComponent("Sources/A.swift").standardizedFileURL.path
        for command in ["git checkout -- Sources/A.swift", "git checkout Sources/A.swift", "git checkout HEAD~1 -- Sources/A.swift",
                        "git restore Sources/A.swift", "cd Sources && git restore A.swift", "git stash push -- Sources/A.swift"] {
            let found = read(command)
            XCTAssertEqual(found.map(\.paths), [[file]], command)
            XCTAssertEqual(found.first?.isDestructive, true, command)
        }
        XCTAssertEqual(read("git checkout -- '*.swift'"), [], "what a glob names isn't known here")
    }
}
