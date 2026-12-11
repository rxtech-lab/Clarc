import Foundation
import RxCodeCore

/// Pure, non-isolated diff builders. Lifted out of the macOS-only
/// `FileDiffView` so mobile and any other surface can share the exact same
/// computation pipeline.
public enum DiffComputation {

    // MARK: - Hunks → DiffLine

    /// Renders a series of old/new replacement hunks as a removed-then-added
    /// block. Multiple hunks get a separator header. Common leading indentation
    /// is stripped so the diff doesn't visually shift right.
    ///
    /// A hunk with empty `oldString` (file creation) renders as all-green `+`
    /// lines numbered from 1 — no spurious empty `-` row. A hunk with empty
    /// `newString` (file deletion) renders as all-red `-` lines numbered from
    /// 1 — no spurious empty `+` row. This keeps the rendered diff in sync
    /// with the sidebar's "+N" / "-N" counts.
    public nonisolated static func buildEditDiffLines(from hunks: [PreviewFile.EditHunk]) -> [DiffLine] {
        var lines: [DiffLine] = []
        // Pure-create / pure-delete numbering is cumulative across hunks so a
        // multi-hunk file creation still numbers from 1 → N across the file.
        var createNumber = 1
        var deleteNumber = 1
        for (index, hunk) in hunks.enumerated() {
            if hunks.count > 1 {
                lines.append(DiffLine(text: "@@ edit \(index + 1) of \(hunks.count) @@", kind: .hunk))
            }
            if hunk.newLineOffset != nil {
                lines.append(contentsOf: unpositionedChanges(in: hunk))
                continue
            }
            let oldLines = contentLines(hunk.oldString)
            let newLines = contentLines(hunk.newString)
            let (trimmedOld, trimmedNew) = stripCommonIndent(old: oldLines, new: newLines)

            let isPureCreate = oldLines.isEmpty && !newLines.isEmpty
            let isPureDelete = !oldLines.isEmpty && newLines.isEmpty

            for text in trimmedOld {
                let number = isPureDelete ? deleteNumber : nil
                lines.append(DiffLine(
                    text: "-" + text,
                    kind: .removed,
                    oldLineNumber: number,
                    newLineNumber: nil
                ))
                if isPureDelete { deleteNumber += 1 }
            }
            for text in trimmedNew {
                let number = isPureCreate ? createNumber : nil
                lines.append(DiffLine(
                    text: "+" + text,
                    kind: .added,
                    oldLineNumber: nil,
                    newLineNumber: number
                ))
                if isPureCreate { createNumber += 1 }
            }
        }
        return lines
    }

    // MARK: - Snapshot ↔ current → DiffLine

    /// Exact unified diff between two full-file snapshots — used when a
    /// pre-edit snapshot is available so we never reverse-apply hunks. Both
    /// gutter columns get accurate line numbers.
    public nonisolated static func buildSnapshotDiffLines(original: String, current: String) -> [DiffLine] {
        let originalLines = contentLines(original)
        let currentLines = contentLines(current)
        return computeUnifiedDiffLines(old: originalLines, new: currentLines)
    }

    // MARK: - Thread edit: snapshot pair with hunk fallback

    /// Picks the best in-memory diff for a thread-edited file using only the
    /// snapshots and hunks the thread already recorded. Prefers the exact
    /// snapshot-pair diff (`buildSnapshotDiffLines`) unless `preferHunks` is
    /// true (set when another thread interleaved edits on the same file between
    /// two turns of this thread, so `modifiedContent` also holds the other
    /// thread's lines). When `preferHunks` is true, reverse-applying `hunks`
    /// onto `modifiedContent` treats the other thread's lines as `.context`
    /// rather than attributing them to this thread.
    public nonisolated static func buildThreadEditDiff(
        originalContent: String?,
        modifiedContent: String?,
        hunks: [PreviewFile.EditHunk],
        preferHunks: Bool = false
    ) -> [DiffLine] {
        if !preferHunks || hunks.isEmpty, let modifiedContent,
           originalContent != nil || hunks.isEmpty {
            let snapshotLines = buildSnapshotDiffLines(
                original: originalContent ?? "",
                current: modifiedContent
            )
            // A collapsed snapshot pair (original == modified) still produces
            // a full list of context lines — that's "no real change", so
            // require at least one +/- line before trusting the snapshot diff.
            let hasRealChange = snapshotLines.contains { $0.kind == .added || $0.kind == .removed }
            if hasRealChange {
                return snapshotLines
            }
        }
        if let modifiedContent, !modifiedContent.isEmpty, !hunks.isEmpty {
            let fullLines = buildFullFileEditDiffLines(currentContent: modifiedContent, hunks: hunks)
            if fullLines.contains(where: {
                ($0.kind == .added && $0.newLineNumber != nil) || ($0.kind == .removed && $0.oldLineNumber != nil)
            }) {
                return fullLines
            }
        }
        return buildEditDiffLines(from: hunks)
    }

    /// Computes `(added, removed)` line counts matching `buildThreadEditDiff`
    /// so sidebar badges and `ThreadDiffBanner` never include another thread's
    /// interleaved edits when `preferHunks` is true.
    public nonisolated static func threadEditStat(
        originalContent: String?,
        modifiedContent: String?,
        hunks: [PreviewFile.EditHunk],
        preferHunks: Bool = false
    ) -> (added: Int, removed: Int) {
        let lines = buildThreadEditDiff(
            originalContent: originalContent,
            modifiedContent: modifiedContent,
            hunks: hunks,
            preferHunks: preferHunks
        )
        var added = 0
        var removed = 0
        for line in lines {
            switch line.kind {
            case .added: added += 1
            case .removed: removed += 1
            default: break
            }
        }
        return (added, removed)
    }

    // MARK: - Hunks reverse-applied to current → DiffLine

    /// Renders the full current file with the supplied hunks highlighted as
    /// edits on top of it. Works by reverse-applying each hunk's `newString` →
    /// `oldString` against the current content to reconstruct the pre-edit
    /// state, then running a line diff against the current lines. Unmatched
    /// edits are shown after the numbered file rows without line numbers.
    public nonisolated static func buildFullFileEditDiffLines(
        currentContent: String,
        hunks: [PreviewFile.EditHunk]
    ) -> [DiffLine] {
        let currentLines = contentLines(currentContent)
        guard !currentLines.isEmpty else {
            return buildEditDiffLines(from: hunks)
        }

        var reconstructed = currentContent
        var orphans: [PreviewFile.EditHunk] = []

        for hunk in hunks.reversed() {
            if let offset = hunk.newLineOffset {
                var lines = contentLines(reconstructed)
                let newLines = contentLines(hunk.newString)
                guard let range = matchingRange(for: newLines, at: offset, in: lines) else {
                    orphans.append(hunk)
                    continue
                }
                lines.replaceSubrange(range, with: contentLines(hunk.oldString))
                // Terminate the last row so a trailing blank line survives the next split.
                reconstructed = lines.isEmpty ? "" : lines.joined(separator: "\n") + "\n"
            } else if !hunk.newString.isEmpty, let range = reconstructed.range(of: hunk.newString) {
                reconstructed.replaceSubrange(range, with: hunk.oldString)
            } else if hunk.oldString != hunk.newString {
                orphans.append(hunk)
            }
        }

        let preEditLines = contentLines(reconstructed)
        var result = computeUnifiedDiffLines(old: preEditLines, new: currentLines)
        for (idx, orphan) in orphans.reversed().enumerated() {
            let header = orphans.count > 1
                ? "@@ unmatched change \(idx + 1)/\(orphans.count) @@"
                : "@@ unmatched change @@"
            result.append(DiffLine(text: header, kind: .hunk))
            result.append(contentsOf: unpositionedChanges(in: orphan))
        }
        return result
    }

    private nonisolated static func matchingRange(
        for needle: [String], at offset: Int, in lines: [String]
    ) -> Range<Int>? {
        let lastStart = lines.count - needle.count
        guard lastStart >= 0 else { return nil }
        if (0...lastStart).contains(offset), lines[offset...].starts(with: needle) {
            return offset..<(offset + needle.count)
        }
        guard let first = needle.first else { return nil }
        var match: Range<Int>?
        for start in 0...lastStart where lines[start] == first && lines[start...].starts(with: needle) {
            guard match == nil else { return nil }
            match = start..<(start + needle.count)
        }
        return match
    }

    private nonisolated static func unpositionedChanges(in hunk: PreviewFile.EditHunk) -> [DiffLine] {
        let old = contentLines(hunk.oldString)
        let new = contentLines(hunk.newString)
        if hunk.newLineOffset != nil {
            return computeUnifiedDiffLines(old: old, new: new).compactMap { line in
                guard line.kind == .added || line.kind == .removed else { return nil }
                return DiffLine(text: line.text, kind: line.kind)
            }
        }
        return old.map { DiffLine(text: "-\($0)", kind: .removed) }
            + new.map { DiffLine(text: "+\($0)", kind: .added) }
    }

    // MARK: - Unified diff text → DiffLine

    /// Parses raw unified-diff text (`git diff` output) into `DiffLine`s with
    /// gutter line numbers reconstructed from `@@ ... @@` hunk headers.
    public nonisolated static func parseUnifiedDiff(_ raw: String) -> [DiffLine] {
        guard !raw.isEmpty else { return [] }
        var lines = raw.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        var oldLine: Int? = 1
        var newLine: Int? = 1
        var isInHunk = false
        var result: [DiffLine] = []
        result.reserveCapacity(lines.count)
        for line in lines {
            if line.hasPrefix("@@") {
                isInHunk = true
                let range = parseHunkHeader(line)
                oldLine = range?.oldStart
                newLine = range?.newStart
                result.append(DiffLine(text: line, kind: .hunk))
            } else if line.hasPrefix("diff ") || line.hasPrefix("index ") || line.hasPrefix("\\ No newline") {
                result.append(DiffLine(text: line, kind: .meta))
                if line.hasPrefix("diff ") { isInHunk = false }
            } else if !isInHunk, line.hasPrefix("+++ ") || line.hasPrefix("--- ") {
                result.append(DiffLine(text: line, kind: .meta))
            } else if line.hasPrefix("+") {
                result.append(DiffLine(text: line, kind: .added, oldLineNumber: nil, newLineNumber: newLine))
                newLine = newLine.map { $0 + 1 }
            } else if line.hasPrefix("-") {
                result.append(DiffLine(text: line, kind: .removed, oldLineNumber: oldLine, newLineNumber: nil))
                oldLine = oldLine.map { $0 + 1 }
            } else {
                result.append(DiffLine(text: line, kind: .context, oldLineNumber: oldLine, newLineNumber: newLine))
                oldLine = oldLine.map { $0 + 1 }
                newLine = newLine.map { $0 + 1 }
            }
        }
        return result
    }

    // MARK: - Helpers

    private nonisolated static func parseHunkHeader(_ line: String) -> (oldStart: Int, newStart: Int)? {
        let scanner = Scanner(string: line)
        scanner.charactersToBeSkipped = nil
        guard scanner.scanString("@@") != nil,
              scanner.scanString(" -") != nil,
              let oldStart = scanner.scanInt() else { return nil }
        _ = scanner.scanString(",")
        _ = scanner.scanInt()
        guard scanner.scanString(" +") != nil,
              let newStart = scanner.scanInt() else { return nil }
        return (oldStart, newStart)
    }

    private nonisolated static func computeUnifiedDiffLines(old: [String], new: [String]) -> [DiffLine] {
        let diff = new.difference(from: old)
        var removalIndices = Set<Int>()
        var insertionElements: [Int: String] = [:]
        for change in diff {
            switch change {
            case .remove(let offset, _, _):
                removalIndices.insert(offset)
            case .insert(let offset, let element, _):
                insertionElements[offset] = element
            }
        }

        var lines: [DiffLine] = []
        var oldIdx = 0
        var newIdx = 0

        while oldIdx < old.count || newIdx < new.count {
            if oldIdx < old.count, removalIndices.contains(oldIdx) {
                lines.append(DiffLine(
                    text: "-\(old[oldIdx])",
                    kind: .removed,
                    oldLineNumber: oldIdx + 1,
                    newLineNumber: nil
                ))
                oldIdx += 1
            } else if newIdx < new.count, let added = insertionElements[newIdx] {
                lines.append(DiffLine(
                    text: "+\(added)",
                    kind: .added,
                    oldLineNumber: nil,
                    newLineNumber: newIdx + 1
                ))
                newIdx += 1
            } else if oldIdx < old.count, newIdx < new.count {
                lines.append(DiffLine(
                    text: " \(new[newIdx])",
                    kind: .context,
                    oldLineNumber: oldIdx + 1,
                    newLineNumber: newIdx + 1
                ))
                oldIdx += 1
                newIdx += 1
            } else if oldIdx < old.count {
                lines.append(DiffLine(
                    text: " \(old[oldIdx])",
                    kind: .context,
                    oldLineNumber: oldIdx + 1,
                    newLineNumber: nil
                ))
                oldIdx += 1
            } else if newIdx < new.count {
                lines.append(DiffLine(
                    text: " \(new[newIdx])",
                    kind: .context,
                    oldLineNumber: nil,
                    newLineNumber: newIdx + 1
                ))
                newIdx += 1
            }
        }

        return lines
    }

    private nonisolated static func contentLines(_ content: String) -> [String] {
        guard !content.isEmpty else { return [] }
        var lines = content.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    private nonisolated static func stripCommonIndent(old: [String], new: [String]) -> (old: [String], new: [String]) {
        let combined = old + new
        let commonIndent = combined
            .filter { !$0.allSatisfy(\.isWhitespace) }
            .map { $0.prefix(while: { $0 == " " || $0 == "\t" }).count }
            .min() ?? 0
        guard commonIndent > 0 else { return (old, new) }
        func strip(_ line: String) -> String {
            line.count >= commonIndent ? String(line.dropFirst(commonIndent)) : line
        }
        return (old.map(strip), new.map(strip))
    }
}
