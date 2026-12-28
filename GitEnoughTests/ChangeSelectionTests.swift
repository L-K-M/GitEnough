import XCTest
@testable import GitEnough

final class ChangeSelectionTests: XCTestCase {

    private let both = FileChange(path: "App.swift", originalPath: nil,
                                  stagedStatus: .modified, unstagedStatus: .modified)

    func testStagedAndUnstagedRowsHaveDifferentIdentity() {
        XCTAssertNotEqual(ChangeSelection(file: both, isStaged: true),
                          ChangeSelection(file: both, isStaged: false))
    }

    func testPartiallyStagedSelectionPreservesChosenSide() throws {
        let status = RepoStatus(staged: [both], unstaged: [both])

        XCTAssertTrue(try XCTUnwrap(
            ChangeSelection(file: both, isStaged: true).updated(for: status)).isStaged)
        XCTAssertFalse(try XCTUnwrap(
            ChangeSelection(file: both, isStaged: false).updated(for: status)).isStaged)
    }

    func testSelectionFollowsFileBetweenSectionsAndClearsWhenGone() throws {
        let selected = ChangeSelection(file: both, isStaged: true)
        let unstagedOnly = FileChange(path: "App.swift", originalPath: nil,
                                       stagedStatus: nil, unstagedStatus: .modified)

        let followed = try XCTUnwrap(selected.updated(
            for: RepoStatus(unstaged: [unstagedOnly])))
        XCTAssertFalse(followed.isStaged)
        XCTAssertNil(followed.updated(for: .empty))
    }

    func testSelectionFollowsRenamePastAnUntrackedReplacement() throws {
        let status = GitParsers.parseStatus("""
            2 RM N... 100644 100644 100644 abc abc R100 Renamed.swift\tApp.swift
            ? App.swift
            """)
        let moved = try XCTUnwrap(status.staged.first)
        let replacement = try XCTUnwrap(status.unstaged.last)
        for staged in [false, true] {
            let selection = ChangeSelection(file: both, isStaged: staged)
            XCTAssertEqual(selection.updated(for: status),
                           ChangeSelection(file: moved, isStaged: staged))
        }

        // Selecting the replacement explicitly must survive the next refresh.
        let selected = ChangeSelection(file: replacement, isStaged: false)
        XCTAssertEqual(selected.updated(for: status), selected)
    }

    func testSelectionFollowsAStagedRenameButNotACopy() {
        let selected = ChangeSelection(file: both, isStaged: false)
        let moved = FileChange(path: "Moved.swift", originalPath: both.path,
                               stagedStatus: .renamed, unstagedStatus: nil)
        XCTAssertEqual(selected.updated(for: RepoStatus(staged: [moved])),
                       ChangeSelection(file: moved, isStaged: true))

        let copy = FileChange(path: "Copy.swift", originalPath: both.path,
                              stagedStatus: .copied, unstagedStatus: nil)
        XCTAssertNil(selected.updated(for: RepoStatus(staged: [copy])))
        XCTAssertEqual(selected.updated(for: RepoStatus(staged: [copy, both], unstaged: [both])),
                       selected)
    }
}
