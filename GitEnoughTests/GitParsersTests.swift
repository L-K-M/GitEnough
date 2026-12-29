import XCTest
@testable import GitEnough

/// Tests for the git-output parsers: porcelain v2 status, log records, refs,
/// remotes, stash, name-status, and quoted paths.
final class GitParsersTests: XCTestCase {

    private let f = GitParsers.fieldSep
    private let r = GitParsers.recordSep

    // MARK: - Log

    func testParseLog() {
        let output = [
            ["abc123", "def456", "Lukas Mathis", "l@example.com",
             "2026-08-17T19:00:00+02:00", "HEAD -> refs/heads/main, refs/remotes/origin/main, tag: refs/tags/v1.0", "Ship it"].joined(separator: f),
            ["def456", "", "Claude", "c@example.com",
             "2026-08-17T18:00:00+02:00", "", "Initial commit"].joined(separator: f),
        ].joined(separator: r) + r + "\n"

        let commits = GitParsers.parseLog(output)
        XCTAssertEqual(commits.count, 2)

        XCTAssertEqual(commits[0].hash, "abc123")
        XCTAssertEqual(commits[0].parents, ["def456"])
        XCTAssertEqual(commits[0].author, "Lukas Mathis")
        XCTAssertEqual(commits[0].subject, "Ship it")
        XCTAssertNotNil(commits[0].date)
        // "HEAD -> main" expands to two chips (HEAD marker + branch), plus
        // origin/main and the tag.
        XCTAssertEqual(commits[0].decorations.count, 4)
        XCTAssertEqual(commits[0].decorations[0].kind, .head)
        XCTAssertEqual(commits[0].decorations[1],
                       RefDecoration(kind: .localBranch, name: "main"))
        XCTAssertEqual(commits[0].decorations[2],
                       RefDecoration(kind: .remoteBranch, name: "origin/main"))
        XCTAssertEqual(commits[0].decorations[3],
                       RefDecoration(kind: .tag, name: "v1.0"))
        XCTAssertTrue(commits[0].isHead)
        XCTAssertFalse(commits[0].isMerge)

        XCTAssertEqual(commits[1].parents, [])
        XCTAssertTrue(commits[1].decorations.isEmpty)
    }

    func testParseLogDecorationsClassifyRemoteBranches() {
        let decorations = GitParsers.parseDecorations("refs/remotes/origin/feature, HEAD")
        XCTAssertEqual(decorations[0], RefDecoration(kind: .remoteBranch, name: "origin/feature"))
        XCTAssertEqual(decorations[1], RefDecoration(kind: .head, name: "HEAD"))
    }

    func testParseLogDecorationsClassifySlashedLocalBranchAsLocal() {
        // The short-form contains-"/" heuristic used to mischip the most common
        // branch naming convention as a remote branch; --decorate=full output
        // makes the classification exact.
        let decorations = GitParsers.parseDecorations(
            "HEAD -> refs/heads/feature/foo, refs/remotes/origin/feature/foo")
        XCTAssertEqual(decorations[0], RefDecoration(kind: .head, name: "HEAD"))
        XCTAssertEqual(decorations[1], RefDecoration(kind: .localBranch, name: "feature/foo"))
        XCTAssertEqual(decorations[2], RefDecoration(kind: .remoteBranch, name: "origin/feature/foo"))
    }

    func testParseLogDecorationsDropRemoteHeadSymref() {
        // refs/remotes/<remote>/HEAD decorates the default branch's tip in every
        // repo with a remote; it is a symref, not a branch, and names nothing
        // the user can act on — branches() filters it too.
        let decorations = GitParsers.parseDecorations(
            "refs/remotes/origin/HEAD, refs/remotes/origin/main")
        XCTAssertEqual(decorations, [RefDecoration(kind: .remoteBranch, name: "origin/main")])
    }

    func testParseLogDecorationsShortFormFallback() {
        // Hand-written or pre---decorate=full output (no refs/ prefix) keeps the
        // old heuristic: "/" guesses remote, bare names are local.
        let decorations = GitParsers.parseDecorations("origin/feature, HEAD, stable")
        XCTAssertEqual(decorations[0], RefDecoration(kind: .remoteBranch, name: "origin/feature"))
        XCTAssertEqual(decorations[1], RefDecoration(kind: .head, name: "HEAD"))
        XCTAssertEqual(decorations[2], RefDecoration(kind: .localBranch, name: "stable"))
    }

    func testParseLogDecorationsShortFormHeadTargetStaysLocal() {
        // HEAD only ever points at a local branch — even a slashed one, which
        // the fallback's "/"-guesses-remote heuristic would otherwise mischip.
        let decorations = GitParsers.parseDecorations("HEAD -> feature/foo, stable")
        XCTAssertEqual(decorations, [RefDecoration(kind: .head, name: "HEAD"),
                                     RefDecoration(kind: .localBranch, name: "feature/foo"),
                                     RefDecoration(kind: .localBranch, name: "stable")])
    }

    func testParseLogDecorationsTolerateEmptyParts() {
        // A trailing ", " (comma clings to the last name after the
        // whitespace trim) and ", ," must not produce tainted or
        // empty-name chips.
        XCTAssertEqual(GitParsers.parseDecorations("HEAD -> main, "),
                       [RefDecoration(kind: .head, name: "HEAD"),
                        RefDecoration(kind: .localBranch, name: "main")])
        XCTAssertEqual(GitParsers.parseDecorations("HEAD -> main, , stable"),
                       [RefDecoration(kind: .head, name: "HEAD"),
                        RefDecoration(kind: .localBranch, name: "main"),
                        RefDecoration(kind: .localBranch, name: "stable")])
    }

    func testParseLogDecorationsTagHeadTargetClassifiesExactly() {
        // A tag target must not leak "refs/tags/…" into the chip name.
        let decorations = GitParsers.parseDecorations("HEAD -> tag: refs/tags/v1.0")
        XCTAssertEqual(decorations, [RefDecoration(kind: .head, name: "HEAD"),
                                     RefDecoration(kind: .tag, name: "v1.0")])
    }

    func testParseLogDecorationsDropUnknownRefNamespaces() {
        // refs/ namespaces that are neither branches nor tags (forge-specific
        // refs survive the hiddenRefs exclusion) must not become bogus
        // remote-branch chips bearing the full refname.
        XCTAssertTrue(GitParsers.parseDecorations("refs/stash").isEmpty)
        let decorations = GitParsers.parseDecorations(
            "refs/remotes/origin/main, refs/changes/12/345/1, refs/merge-requests/7/head")
        XCTAssertEqual(decorations, [RefDecoration(kind: .remoteBranch, name: "origin/main")])
    }

    func testParseLogToleratesBlankRecords() {
        XCTAssertEqual(GitParsers.parseLog("").count, 0)
        XCTAssertEqual(GitParsers.parseLog("\n\(r)\n").count, 0)
    }

    // MARK: - Status (porcelain v2)

    func testParseStatusWithBranchHeadersAndChanges() {
        let output = """
        # branch.oid 1234567890abcdef
        # branch.head main
        # branch.upstream origin/main
        # branch.ab +2 -1
        1 M. N... 100644 100644 100644 abc def staged.txt
        1 .M N... 100644 100644 100644 abc def unstaged.txt
        1 AM N... 100644 100644 100644 abc def both.txt
        2 R. N... 100644 100644 100644 abc def R100 new name.txt\told name.txt
        ? untracked file.txt

        """
        let status = GitParsers.parseStatus(output)
        XCTAssertEqual(status.head, "main")
        XCTAssertEqual(status.upstream, "origin/main")
        XCTAssertEqual(status.ahead, 2)
        XCTAssertEqual(status.behind, 1)
        XCTAssertFalse(status.isDetached)

        // staged.txt: staged only; both.txt: staged; new name.txt: staged rename.
        XCTAssertEqual(status.staged.map(\.path), ["staged.txt", "both.txt", "new name.txt"])
        // unstaged.txt + both.txt modified in worktree; untracked file.txt.
        XCTAssertEqual(status.unstaged.map(\.path), ["unstaged.txt", "both.txt", "untracked file.txt"])

        let rename = status.staged.first { $0.path == "new name.txt" }
        XCTAssertEqual(rename?.stagedStatus, .renamed)
        XCTAssertEqual(rename?.originalPath, "old name.txt")

        XCTAssertTrue(status.isDirty)
        // `both.txt` is partially staged and appears in both arrays, but it is
        // one changed path in the user-facing count.
        XCTAssertEqual(status.changeCount, 5)
    }

    /// Porcelain v2 reports the index and the worktree as two separate columns,
    /// and every partially staged shape puts one path in both lists with a
    /// *different* letter on each side. End-to-end from git's own output,
    /// because the bug this pins was a display rule reading the wrong column
    /// rather than a parse error.
    func testPartiallyStagedShapesCarryBothColumns() {
        let output = """
        # branch.oid 1234567890abcdef
        # branch.head main
        1 AM N... 100644 100644 100644 abc def added-then-modified.txt
        1 MD N... 100644 100644 000000 abc def modified-then-deleted.txt
        1 AD N... 100644 100644 000000 abc def added-then-deleted.txt

        """
        let status = GitParsers.parseStatus(output)

        func sides(_ path: String) -> (FileChange.Status?, FileChange.Status?) {
            (status.staged.first { $0.path == path }?.displayStatus(staged: true),
             status.unstaged.first { $0.path == path }?.displayStatus(staged: false))
        }

        XCTAssertEqual(sides("added-then-modified.txt").0, .added)
        XCTAssertEqual(sides("added-then-modified.txt").1, .modified)
        XCTAssertEqual(sides("modified-then-deleted.txt").0, .modified)
        XCTAssertEqual(sides("modified-then-deleted.txt").1, .deleted)
        XCTAssertEqual(sides("added-then-deleted.txt").0, .added)
        // The one that used to render a green "A" over a file that is gone.
        XCTAssertEqual(sides("added-then-deleted.txt").1, .deleted)
    }

    /// The `staged`/`unstaged` assertions here are **load-bearing, not
    /// incidental**. `GitClient.stage(paths:)` is deliberately unguarded against
    /// conflicts — naming a path is the user resolving it, which is what
    /// `git add` means mid-merge — and what keeps the UI's row-level Stage
    /// action from reaching an unmerged path is precisely that unmerged entries
    /// never appear in the two lists those actions iterate. Weaken this and
    /// `stage(paths:)` silently becomes a way to commit conflict markers.
    /// See `GitClient.stageAll`, which carries the guard for the bulk case.
    func testParseStatusDetachedAndConflicted() {
        let output = """
        # branch.oid 1234567890abcdef
        # branch.head (detached)
        u UU N... 100644 100644 100644 100644 aaa bbb ccc conflict.txt

        """
        let status = GitParsers.parseStatus(output)
        XCTAssertTrue(status.isDetached)
        XCTAssertNil(status.head)
        XCTAssertEqual(status.conflicted.map(\.path), ["conflict.txt"])
        // Conflicted files are surfaced separately, not as ordinary staged changes.
        XCTAssertTrue(status.staged.isEmpty)
        XCTAssertTrue(status.unstaged.isEmpty)
        XCTAssertTrue(status.isDirty)
        XCTAssertEqual(status.changeCount, 1)
    }

    /// The same invariant for every other unmerged shape, not just `UU`. A
    /// modify/delete (`UD`/`DU`) has no conflict markers anywhere, so if one of
    /// these leaked into `unstaged` the row-level Stage action would silently
    /// pick a winner with nothing on screen looking wrong.
    func testEveryUnmergedShapeStaysOutOfTheStagedAndUnstagedLists() {
        for code in ["UU", "AA", "UD", "DU", "AU", "UA", "DD"] {
            let output = """
            # branch.oid 1234567890abcdef
            # branch.head main
            u \(code) N... 100644 100644 100644 100644 aaa bbb ccc f.txt

            """
            let status = GitParsers.parseStatus(output)
            XCTAssertEqual(status.conflicted.map(\.path), ["f.txt"], "for u \(code)")
            XCTAssertTrue(status.staged.isEmpty, "u \(code) must not reach the staged list")
            XCTAssertTrue(status.unstaged.isEmpty, "u \(code) must not reach the unstaged list")
        }
    }

    func testStatusCombiningMarksDoNotHideBranchOrConflict() {
        let status = GitParsers.parseStatus("""
        # branch.head \u{0301}feature
        # branch.upstream \u{0301}remote/main
        u UU N... 100644 100644 100644 100644 aaa bbb ccc \u{0301}both changed.txt
        """)
        XCTAssertEqual(status.head, "\u{0301}feature")
        XCTAssertEqual(status.upstream, "\u{0301}remote/main")
        XCTAssertEqual(status.conflicted.map(\.path), ["\u{0301}both changed.txt"])
    }

    func testParseStatusUnbornBranch() {
        let output = """
        # branch.oid (initial)
        # branch.head main
        ? README.md

        """
        let status = GitParsers.parseStatus(output)
        XCTAssertTrue(status.isUnborn)
        XCTAssertFalse(status.isDetached)
        XCTAssertEqual(status.unstaged.map(\.path), ["README.md"])
    }

    // MARK: - Branches

    func testParseBranches() {
        let line1 = ["refs/heads/main", "main", "refs/remotes/origin/main", "[ahead 1, behind 2]", "*"]
            .joined(separator: f)
        let line2 = ["refs/heads/feature", "feature", "", "", ""]
            .joined(separator: f)
        let line3 = ["refs/remotes/origin/main", "origin/main", "", "", ""]
            .joined(separator: f)
        let line4 = ["refs/remotes/origin/HEAD", "origin/HEAD", "", "", ""]
            .joined(separator: f)
        let branches = GitParsers.parseBranches([line1, line2, line3, line4].joined(separator: "\n"))

        XCTAssertEqual(branches.count, 3) // origin/HEAD symref is skipped
        let main = branches[0]
        XCTAssertEqual(main.name, "main")
        XCTAssertEqual(main.refName, "refs/heads/main")
        XCTAssertFalse(main.isRemote)
        XCTAssertTrue(main.isHead)
        XCTAssertEqual(main.upstream, "origin/main")
        XCTAssertEqual(main.ahead, 1)
        XCTAssertEqual(main.behind, 2)

        XCTAssertTrue(branches[1].upstream == nil)
        XCTAssertTrue(branches[2].isRemote)
        XCTAssertEqual(branches[2].refName, "refs/remotes/origin/main")
        XCTAssertEqual(branches[2].localNameForRemote, "main")
        XCTAssertTrue(branches.allSatisfy { !$0.upstreamGone })
    }

    func testParseBranchesGoneUpstream() {
        // %(upstream:track) prints "[gone]" when the upstream is configured
        // but its ref no longer exists (deleted on the remote, then pruned).
        let gone = ["refs/heads/old-feature", "old-feature", "origin/old-feature", "[gone]", ""]
            .joined(separator: f)
        let tracking = ["refs/heads/main", "main", "origin/main", "[ahead 1]", "*"]
            .joined(separator: f)
        let branches = GitParsers.parseBranches([gone, tracking].joined(separator: "\n"))
        XCTAssertEqual(branches.count, 2)
        XCTAssertTrue(branches[0].upstreamGone)
        XCTAssertEqual(branches[0].upstream, "origin/old-feature")
        XCTAssertEqual(branches[0].ahead, 0)
        XCTAssertEqual(branches[0].behind, 0)
        XCTAssertFalse(branches[1].upstreamGone)
        XCTAssertEqual(branches[1].ahead, 1)
    }

    func testParseBranchesIgnoresAmbiguousShortName() {
        let local = ["refs/heads/same", "heads/same", "", "", ""]
            .joined(separator: f)
        let remote = ["refs/remotes/origin/same", "remotes/origin/same", "", "", ""]
            .joined(separator: f)

        let branches = GitParsers.parseBranches(local + "\n" + remote)

        XCTAssertEqual(branches.map(\.name), ["same", "origin/same"])
        XCTAssertEqual(branches.map(\.refName),
                       ["refs/heads/same", "refs/remotes/origin/same"])
    }

    func testParseBranchesWithLastCommitDate() {
        // The branches() format's optional trailing field: strict ISO 8601,
        // parseable by the same formatter the log format uses.
        let line1 = ["refs/heads/main", "main", "", "", "", "2026-08-17T19:00:00+02:00"]
            .joined(separator: f)
        // Legacy five-field lines (tests, older callers) parse unchanged.
        let line2 = ["refs/heads/feature", "feature", "", "", ""]
            .joined(separator: f)
        // An unparseable date degrades to nil rather than dropping the branch.
        let line3 = ["refs/heads/broken", "broken", "", "", "", "not-a-date"]
            .joined(separator: f)
        let branches = GitParsers.parseBranches([line1, line2, line3].joined(separator: "\n"))

        XCTAssertEqual(branches.count, 3)
        // Fail loudly when the fixture's date doesn't parse — comparing an
        // optional against nil would pass vacuously otherwise.
        guard let expected = GitParsers.parseDate("2026-08-17T19:00:00+02:00") else {
            XCTFail("strict ISO 8601 with a numeric offset (+02:00) must parse")
            return
        }
        XCTAssertEqual(branches[0].lastCommitDate, expected)
        XCTAssertNil(branches[1].lastCommitDate)
        XCTAssertNil(branches[2].lastCommitDate)
    }

    // MARK: - Remotes

    func testParseRemotesCollapsesFetchAndPush() {
        let output = "origin\thttps://github.com/L-K-M/GitEnough.git (fetch)\n" +
                     "origin\thttps://github.com/L-K-M/GitEnough.git (push)\n" +
                     "upstream\tgit@github.com:apple/swift.git (fetch)\n"
        let remotes = GitParsers.parseRemotes(output)
        XCTAssertEqual(remotes.count, 2)
        XCTAssertEqual(remotes[0].name, "origin")
        XCTAssertEqual(remotes[0].url, "https://github.com/L-K-M/GitEnough.git")
        XCTAssertEqual(remotes[0].displayHost, "github.com/L-K-M/GitEnough")
        XCTAssertEqual(remotes[1].displayHost, "github.com/apple/swift")
    }

    func testDisplayHostStripsOnlyTrailingGitSuffix() {
        // ".git" occurring inside the name must survive — only a suffix goes.
        XCTAssertEqual(Remote(name: "o", url: "https://github.com/u/u.github.io.git").displayHost,
                       "github.com/u/u.github.io")
        XCTAssertEqual(Remote(name: "o", url: "https://github.com/u/u.github.io").displayHost,
                       "github.com/u/u.github.io")
        XCTAssertEqual(Remote(name: "o", url: "git@github.com:u/my.gitops.git").displayHost,
                       "github.com/u/my.gitops")
        XCTAssertEqual(Remote(name: "o", url: "git@github.com:u/plain.git").displayHost,
                       "github.com/u/plain")
        // ".git" inside the HOST must survive too (the old replace-all
        // mangled hostnames like my.gitlab.dev).
        XCTAssertEqual(Remote(name: "o", url: "git@my.gitlab.dev:u/repo.git").displayHost,
                       "my.gitlab.dev/u/repo")
        XCTAssertEqual(Remote(name: "o", url: "https://example.com/team/repo").displayHost,
                       "example.com/team/repo")
    }

    func testPreferredRemoteMatchesLongestConfiguredUpstreamPrefix() {
        let remotes = [
            Remote(name: "origin", url: "https://example.com/acme/app.git"),
            Remote(name: "team", url: "https://example.com/team/app.git"),
            Remote(name: "team/fork", url: "https://example.com/fork/app.git"),
        ]

        XCTAssertEqual(
            Remote.preferred(for: "team/fork/feature/topic", among: remotes)?.name,
            "team/fork")
        XCTAssertEqual(Remote.preferred(for: "team/main", among: remotes)?.name,
                       "team")
    }

    func testPreferredRemoteFallsBackToOriginThenFirst() {
        let origin = Remote(name: "origin", url: "https://example.com/acme/app.git")
        let backup = Remote(name: "backup", url: "https://example.com/backup/app.git")

        XCTAssertEqual(Remote.preferred(for: "missing/main", among: [backup, origin]),
                       origin)
        XCTAssertEqual(Remote.preferred(for: nil, among: [backup]), backup)
        XCTAssertNil(Remote.preferred(for: nil, among: []))
    }

    // MARK: - Stash

    func testParseStash() {
        let output = "stash@{0}\(f)WIP on main: abc1234 Fix the thing\n" +
                     "stash@{1}\(f)On feature: experiments\n"
        let entries = GitParsers.parseStash(output)
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].index, 0)
        XCTAssertEqual(entries[0].branch, "main")
        XCTAssertEqual(entries[0].message, "Fix the thing")
        XCTAssertEqual(entries[1].index, 1)
        XCTAssertEqual(entries[1].branch, "feature")
        XCTAssertEqual(entries[1].message, "experiments")
        XCTAssertEqual(entries[0].ref, "stash@{0}")
        XCTAssertNil(entries[0].objectID)
    }

    func testParseStashPreservesStableIdentityAndMessageSeparators() {
        let hash = String(repeating: "ab", count: 20)
        let output = "stash@{1}\(f)On feature: first\(f)second\(f)\(hash)\n"
        let entry = GitParsers.parseStash(output).first

        XCTAssertEqual(entry?.objectID, hash)
        XCTAssertEqual(entry?.message, "first\(f)second")
        XCTAssertEqual(entry?.branch, "feature")
    }

    // MARK: - Name-status (commit files)

    func testParseNameStatus() {
        let output = "M\tSources/App.swift\nA\tREADME.md\nR100\told.txt\tnew.txt\nD\tgone.txt\n"
        let files = GitParsers.parseNameStatus(output)
        XCTAssertEqual(files.count, 4)
        XCTAssertEqual(files[0].status, .modified)
        XCTAssertEqual(files[1].status, .added)
        XCTAssertEqual(files[2].status, .renamed)
        XCTAssertEqual(files[2].originalPath, "old.txt")
        XCTAssertEqual(files[2].path, "new.txt")
        XCTAssertEqual(files[3].status, .deleted)
    }

    // MARK: - Commit detail

    func testParseCommitDetail() {
        let header = ["abc123", "Lukas", "l@example.com", "2026-08-17T19:00:00+02:00",
                      "p1 p2", "Merge branch 'x'", "Body line one\n\nBody line two"]
            .joined(separator: f)
        let output = header + r + "M\tSources/App.swift\nA\tNew.swift\n"
        guard let detail = GitParsers.parseCommitDetail(output) else {
            XCTFail("expected a parsed detail")
            return
        }
        XCTAssertEqual(detail.hash, "abc123")
        XCTAssertEqual(detail.parents, ["p1", "p2"])
        XCTAssertEqual(detail.subject, "Merge branch 'x'")
        XCTAssertEqual(detail.body, "Body line one\n\nBody line two")
        XCTAssertEqual(detail.files.count, 2)
        XCTAssertEqual(detail.files[1].path, "New.swift")
    }

    // MARK: - Quoted paths

    func testUnquoteGitPath() {
        XCTAssertEqual(GitParsers.unquoteGitPath("plain.txt"), "plain.txt")
        XCTAssertEqual(GitParsers.unquoteGitPath("\"with space.txt\""), "with space.txt")
        XCTAssertEqual(GitParsers.unquoteGitPath("\"tab\\tname.txt\""), "tab\tname.txt")
        XCTAssertEqual(GitParsers.unquoteGitPath("\"quote\\\"name.txt\""), "quote\"name.txt")
        XCTAssertEqual(GitParsers.unquoteGitPath("\"back\\\\slash.txt\""), "back\\slash.txt")
        // core.quotepath renders non-ASCII as octal UTF-8 bytes: “ü” = \303\274.
        XCTAssertEqual(GitParsers.unquoteGitPath("\"m\\303\\274nchen.txt\""), "münchen.txt")
    }

    /// `unquoteGitPath` is **not idempotent**, which is why every path may pass
    /// through it exactly once. It strips the outer quotes of whatever it is
    /// handed, so a name that itself begins and ends with `"` survives the
    /// first pass still looking quoted and loses its real characters on a
    /// second. Pinned here as a property of the function, next to the status
    /// test that pins the one call path that used to run it twice.
    func testUnquoteGitPathIsNotIdempotent() {
        let once = GitParsers.unquoteGitPath("\"\\\"quoted\\\"\"")
        XCTAssertEqual(once, "\"quoted\"")
        XCTAssertEqual(GitParsers.unquoteGitPath(once), "quoted",
                       "a second pass eats the name's own quotes")
    }

    /// A rename destination is C-unquoted exactly once.
    ///
    /// The status line is verbatim from git 2.43 after
    /// `git mv plain.txt '"quoted"'`. The destination used to be unquoted at
    /// the call site and again inside `makeChange`, so it came back as
    /// `quoted` — a path not in the repository, which stage and unstage then
    /// fail on and discard silently acts on.
    func testStatusRenameDestinationIsUnquotedExactlyOnce() {
        let output = """
        # branch.oid 1234567890abcdef
        # branch.head main
        2 R. N... 100644 100644 100644 5626abf 5626abf R100 "\\"quoted\\""\tplain.txt

        """
        let status = GitParsers.parseStatus(output)

        XCTAssertEqual(status.staged.map(\.path), ["\"quoted\""])
        // The other direction of the same mistake: moving the unquote must not
        // stop it running on the source half.
        XCTAssertEqual(status.staged.first?.originalPath, "plain.txt")
    }

    /// Both halves of a rename are quoted independently, so both must be
    /// unquoted — the source is not merely passed through.
    func testStatusRenameUnquotesBothHalves() {
        let output = """
        # branch.oid 1234567890abcdef
        # branch.head main
        2 R. N... 100644 100644 100644 5626abf 5626abf R100 "n\\303\\244w.txt"\t"\\303\\244ld.txt"

        """
        let status = GitParsers.parseStatus(output)

        XCTAssertEqual(status.staged.first?.path, "näw.txt")
        XCTAssertEqual(status.staged.first?.originalPath, "äld.txt")
    }

    // MARK: - Diff parser

    func testDiffParserClassifiesLines() {
        let diff = """
        diff --git a/a.swift b/a.swift
        index 111..222 100644
        --- a/a.swift
        +++ b/a.swift
        @@ -1,2 +1,2 @@
         context
        -removed
        +added
        \\ No newline at end of file
        """
        let lines = DiffParser.parse(diff)
        XCTAssertEqual(lines.map(\.kind), [
            .fileHeader, .fileHeader, .fileHeader, .fileHeader,
            .hunk, .context, .deletion, .addition, .meta,
        ])
    }

    func testDiffParserTruncatesHugeDiffs() {
        let big = (0..<5000).map { "line \($0)" }.joined(separator: "\n")
        let lines = DiffParser.parse(big, maxLines: 100)
        XCTAssertEqual(lines.count, 101)
        XCTAssertEqual(lines.last?.kind, .meta)
    }
}
