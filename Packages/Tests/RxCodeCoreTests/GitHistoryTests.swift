import Foundation
import Testing
@testable import RxCodeCore

@Suite("Git history parsing")
struct GitHistoryParsingTests {
    @Test("Log records keep multi-line bodies, parents, and decorations")
    func parsesLog() {
        let raw = "aaa\u{1F}bbb ccc\u{1F}Ada\u{1F}ada@example.com\u{1F}1700000000\u{1F}HEAD -> refs/heads/main, refs/remotes/origin/main, tag: refs/tags/v1\u{1F}Merge feature\u{1F}Line one\nLine two\n\u{1E}\n"
            + "bbb\u{1F}\u{1F}Ada\u{1F}ada@example.com\u{1F}1690000000\u{1F}\u{1F}Initial\u{1F}\u{1E}"
        let commits = GitHistoryParser.parseLog(raw)
        #expect(commits.count == 2)
        #expect(commits[0].parents == ["bbb", "ccc"])
        #expect(commits[0].isMerge)
        #expect(commits[0].body == "Line one\nLine two")
        #expect(commits[0].fullMessage == "Merge feature\n\nLine one\nLine two")
        #expect(commits[0].refs.first == GitRef(kind: .localBranch, name: "main", isCurrent: true))
        #expect(commits[0].refs.contains(GitRef(kind: .remoteBranch, name: "origin/main")))
        #expect(commits[0].refs.contains(GitRef(kind: .tag, name: "v1")))
        #expect(commits[1].parents.isEmpty)
        #expect(commits[1].refs.isEmpty)
    }

    @Test("Detached HEAD and remote HEAD decorations")
    func parsesDetachedDecorations() {
        let refs = GitHistoryParser.parseDecorations("HEAD, refs/remotes/origin/HEAD, refs/remotes/origin/dev")
        #expect(refs == [GitRef(kind: .head, name: "HEAD"), GitRef(kind: .remoteBranch, name: "origin/dev")])
    }

    @Test("Name-status output with renames")
    func parsesNameStatus() {
        let files = GitHistoryParser.parseNameStatus("M\0a.swift\0R087\0old.swift\0new.swift\0A\0dir/b.txt\0")
        #expect(files == [
            GitCommitFile(status: "M", path: "a.swift"),
            GitCommitFile(status: "R", path: "new.swift", originalPath: "old.swift"),
            GitCommitFile(status: "A", path: "dir/b.txt"),
        ])
    }

    @Test("Upstream tracking counts")
    func parsesTrack() {
        #expect(GitHistoryParser.parseTrack("[ahead 2, behind 1]") == (2, 1))
        #expect(GitHistoryParser.parseTrack("[behind 4]") == (0, 4))
        #expect(GitHistoryParser.parseTrack("[gone]") == (0, 0))
        #expect(GitHistoryParser.parseTrack("") == (0, 0))
    }

    @Test("Numstat preserves unusual paths, renames and binary changes")
    func parsesNumstat() {
        let raw = "2\t3\ttab\tand\nnewline\0-\t-\timage.png\0" + "0\t0\t\0old\0folder/new\0"
        #expect(GitLineChanges.parseNumstat(raw) == [
            "tab\tand\nnewline": .text(added: 2, deleted: 3),
            "image.png": .binary,
            "folder/new": .text(added: 0, deleted: 0),
        ])
    }

    @Test("Folder selection includes descendants once and keeps sibling paths and replacement files distinct")
    func folderSelection() {
        let tree = GitPathTree(paths: ["Src/Old", "Src/Old/new.swift", "Src/a.swift", "SrcTests/a.swift", "top.txt"])
        #expect(tree.roots.map(\.id) == ["Src/", "SrcTests/", "top.txt"])
        #expect(tree.roots.first?.fileCount == 3)
        #expect(tree.folders == ["Src/", "Src/Old/", "SrcTests/"])
        #expect(tree.visibleRows(collapsing: ["Src/"]).map(\.id) == ["Src/", "SrcTests/", "SrcTests/a.swift", "top.txt"])
        #expect(tree.visibleRows(collapsing: []).first { $0.id == "Src/Old/new.swift" }?.depth == 2)
        #expect(tree.filePaths(in: ["Src/Old/"]) == ["Src/Old/new.swift"])
        #expect(tree.filePaths(in: ["Src/Old"]) == ["Src/Old"])
        #expect(Set(tree.filePaths(in: ["Src/", "Src/Old/", "Src/a.swift", "top.txt"])) == ["Src/Old", "Src/Old/new.swift", "Src/a.swift", "top.txt"])
        #expect(tree.filePaths(in: ["Src/", "Src/Old/"]).count == 3)
        #expect(tree.filePaths(in: []).isEmpty)
    }
}

@Suite("Git graph layout")
struct GitGraphLayoutTests {
    private func commit(_ id: String, _ parents: [String]) -> GitCommit {
        GitCommit(id: id, parents: parents, authorName: "", authorEmail: "", authorDate: .now, subject: id)
    }

    @Test("Linear history stays in one lane")
    func linear() {
        let rows = GitGraphLayout.layout([commit("c", ["b"]), commit("b", ["a"]), commit("a", [])])
        #expect(rows.map(\.column) == [0, 0, 0])
        #expect(rows.map(\.width) == [1, 1, 1])
        #expect(!rows[2].segments.contains { $0.to == .bottom })
    }

    @Test("A merge opens a second lane that rejoins at the fork point")
    func mergeAndFork() {
        // m merges f into b; both descend from a.
        let rows = GitGraphLayout.layout([
            commit("m", ["b", "f"]),
            commit("f", ["a"]),
            commit("b", ["a"]),
            commit("a", []),
        ])
        #expect(rows.map(\.column) == [0, 1, 0, 0])
        #expect(rows[0].segments.contains(.init(fromColumn: 0, from: .center, toColumn: 1, to: .bottom, colorIndex: rows[1].colorIndex)))
        // b's row passes lane 1 through, then a collects both lanes.
        #expect(rows[2].segments.contains { $0.fromColumn == 1 && $0.toColumn == 1 && $0.from == .top && $0.to == .bottom })
        let incoming = rows[3].segments.filter { $0.to == .center }
        #expect(Set(incoming.map(\.fromColumn)) == [0, 1])
        #expect(rows[3].width == 2)
    }

    @Test("Separate branch tips get separate lanes")
    func twoTips() {
        let rows = GitGraphLayout.layout([commit("x", ["a"]), commit("y", ["a"]), commit("a", [])])
        #expect(rows[0].column == 0)
        #expect(rows[1].column == 1)
        // y's lane merges into the lane already waiting for a.
        #expect(rows[1].segments.contains(.init(fromColumn: 1, from: .center, toColumn: 0, to: .bottom, colorIndex: rows[1].colorIndex)))
        #expect(rows[2].column == 0)
    }
}

@Suite("Interactive rebase plan")
struct GitRebasePlanTests {
    @Test("Todo turns rewords into pick plus amend exec")
    func todo() {
        let steps = [
            GitRebaseStep(commit: "a1", subject: "First", action: .reword, message: "New"),
            GitRebaseStep(commit: "b2", subject: "Second", action: .squash),
            GitRebaseStep(commit: "c3", subject: "Third", action: .drop),
        ]
        let todo = GitRebasePlan.todo(for: steps) { _ in "/tmp/it's here.txt" }
        #expect(todo == """
        pick a1 First
        exec git commit --amend --allow-empty --only --cleanup=strip -F '/tmp/it'\\''s here.txt'
        squash b2 Second
        drop c3 Third

        """)
    }

    @Test("Validation")
    func validation() {
        #expect(GitRebasePlan.validate([GitRebaseStep(commit: "a", subject: "", action: .drop)]) == .empty)
        #expect(GitRebasePlan.validate([
            GitRebaseStep(commit: "a", subject: "", action: .drop),
            GitRebaseStep(commit: "b", subject: "", action: .fixup),
        ]) == .squashWithoutTarget)
        #expect(GitRebasePlan.validate([GitRebaseStep(commit: "a", subject: "", action: .reword, message: " ")]) == .emptyRewordMessage)
        #expect(GitRebasePlan.validate([GitRebaseStep(commit: "a", subject: ""), GitRebaseStep(commit: "b", subject: "", action: .squash)]) == nil)
    }
}
