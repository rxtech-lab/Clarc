import Foundation

/// Identifies which directory of projects a mention or card action belongs to.
public enum ProjectMentionScope: String, Codable, Sendable, Hashable {
    case macWorkspace
    case flowcyAccount
}

/// A project selectable via `@` mention or resolvable from a structured card action.
public struct ProjectMentionCandidate: Identifiable, Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let detail: String?
    public let scope: ProjectMentionScope
    public let scopeID: String?

    public init(
        id: String,
        name: String,
        detail: String? = nil,
        scope: ProjectMentionScope,
        scopeID: String? = nil
    ) {
        self.id = id
        self.name = name
        let trimmedDetail = detail?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.detail = trimmedDetail?.isEmpty == false ? trimmedDetail : nil
        self.scope = scope
        self.scopeID = scopeID
    }

    /// Builds workspace-scoped candidates from Mac `Project` records.
    public static func from(projects: [Project], scopeID: String? = nil) -> [ProjectMentionCandidate] {
        projects
            .filter { !$0.isGlobalChat && !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { project in
                ProjectMentionCandidate(
                    id: project.id.uuidString,
                    name: project.name,
                    detail: abbreviatedPath(project.path),
                    scope: .macWorkspace,
                    scopeID: scopeID
                )
            }
    }

    /// Builds account-scoped candidates from Flowcy `CloudProject` records.
    public static func from(cloudProjects: [CloudProject], scopeID: String? = nil) -> [ProjectMentionCandidate] {
        cloudProjects
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { project in
                let detail = project.repositoryFullName ?? project.description ?? project.type
                return ProjectMentionCandidate(
                    id: project.id,
                    name: project.title,
                    detail: detail,
                    scope: .flowcyAccount,
                    scopeID: scopeID
                )
            }
    }

    /// Returns disambiguating display details keyed by candidate ID.
    /// Candidates sharing a case-insensitive name always receive a non-empty detail.
    public static func displayDetails(for candidates: [ProjectMentionCandidate]) -> [String: String?] {
        let countsByName = Dictionary(grouping: candidates) { $0.name.lowercased() }.mapValues(\.count)
        let countsByNameAndDetail = Dictionary(grouping: candidates) {
            "\($0.name.lowercased())|\(($0.detail ?? "").lowercased())"
        }.mapValues(\.count)

        var result: [String: String?] = [:]
        for candidate in candidates {
            let key = candidate.name.lowercased()
            let isDuplicateName = (countsByName[key] ?? 0) > 1
            let pairKey = "\(key)|\((candidate.detail ?? "").lowercased())"
            let isDuplicatePair = (countsByNameAndDetail[pairKey] ?? 0) > 1
            if isDuplicatePair {
                let shortID = String(candidate.id.prefix(8))
                if let detail = candidate.detail {
                    result[candidate.id] = "\(detail) · \(shortID)"
                } else {
                    result[candidate.id] = shortID
                }
            } else if isDuplicateName {
                result[candidate.id] = candidate.detail ?? String(candidate.id.prefix(8))
            } else {
                result[candidate.id] = candidate.detail
            }
        }
        return result
    }

    private static func abbreviatedPath(_ path: String) -> String? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        #if os(macOS)
        return (trimmed as NSString).abbreviatingWithTildeInPath
        #else
        if let range = trimmed.range(of: "/Users/") {
            let remainder = trimmed[range.upperBound...]
            if let slash = remainder.firstIndex(of: "/") {
                return "~" + remainder[slash...]
            }
        }
        return trimmed
        #endif
    }
}

/// Account- and workspace-scoped project lookup shared by mentions and card actions.
public struct ScopedProjectLookup: Sendable {
    public let scope: ProjectMentionScope
    public let scopeID: String?
    public let candidates: [ProjectMentionCandidate]

    public init(scope: ProjectMentionScope, scopeID: String? = nil, candidates: [ProjectMentionCandidate]) {
        self.scope = scope
        self.scopeID = scopeID
        self.candidates = candidates
    }

    /// Resolves a project ID strictly within the matching scope and scopeID.
    public func project(id: String, expectedScope: ProjectMentionScope? = nil, expectedScopeID: String? = nil) -> ProjectMentionCandidate? {
        if let expectedScope, expectedScope != scope { return nil }
        if let expectedScopeID, let scopeID, expectedScopeID != scopeID { return nil }
        let normalized = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return nil }
        return candidates.first { candidate in
            candidate.scope == scope
                && (candidate.id == normalized || candidate.id.caseInsensitiveCompare(normalized) == .orderedSame)
        }
    }
}

/// A project chosen via `@` mention, retained alongside the draft through send and retry.
public struct ProjectMentionSelection: Codable, Sendable, Hashable {
    public let id: String
    public let name: String
    public let scope: ProjectMentionScope
    public let scopeID: String?
    public let detail: String?
    /// UTF-16 offset of the leading `@` in the draft text, used to disambiguate duplicate names during edits.
    public var utf16Location: Int?

    public init(
        id: String,
        name: String,
        scope: ProjectMentionScope,
        scopeID: String? = nil,
        detail: String? = nil,
        utf16Location: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.scope = scope
        self.scopeID = scopeID
        self.detail = detail
        self.utf16Location = utf16Location
    }

    public var uuid: UUID? { UUID(uuidString: id) }
}

/// An active `@query` immediately before the cursor.
public struct ActiveAtMention: Equatable, Sendable {
    public let range: Range<String.Index>
    public let utf16Range: NSRange
    public let query: String

    public init(range: Range<String.Index>, utf16Range: NSRange, query: String) {
        self.range = range
        self.utf16Range = utf16Range
        self.query = query
    }
}

/// Cursor-aware `@` mention matching, replacement, and edit reconciliation shared across desktop and mobile composers.
public enum ProjectMentionMatcher {
    private static let leadingBoundaryCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "([{\"'"))
    private static let trailingBoundaryCharacters = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".,:;!?)]}\"'"))

    /// Detects an active `@query` directly preceding `cursorUTF16Offset`.
    /// Preserves email addresses, supports spaces in project names when matching candidates,
    /// and ignores already-completed mentions followed by space.
    public static func activeMention(
        in text: String,
        cursorUTF16Offset: Int,
        candidates: [ProjectMentionCandidate] = [],
        selectedMentions: [ProjectMentionSelection] = [],
        allowSpaceInQuery: Bool = true,
        searchesRemotely: Bool = false
    ) -> ActiveAtMention? {
        let clampedOffset = max(0, min(cursorUTF16Offset, text.utf16.count))
        guard let cursorIndex = stringIndex(forUTF16Offset: clampedOffset, in: text) else { return nil }

        // Scan backwards on the current line to find the nearest valid `@` boundary.
        var scan = cursorIndex
        var foundAt: String.Index?
        while scan > text.startIndex {
            let prev = text.index(before: scan)
            let ch = text[prev]
            if ch == "\n" || ch == "\r" { break }
            if ch == "@" {
                if isValidStartBoundary(at: prev, in: text) {
                    foundAt = prev
                }
                // Whether valid or part of an email address (e.g. `foo@bar`), stop at this `@`.
                break
            }
            scan = prev
        }

        guard let atIndex = foundAt else { return nil }
        let queryStart = text.index(after: atIndex)
        let query = String(text[queryStart..<cursorIndex])

        let range = atIndex..<cursorIndex
        let utf16Range = NSRange(range, in: text)
        if searchesRemotely {
            // Keep a selected chip closed when the user continues typing after it.
            let followsSelection = selectedMentions.contains {
                $0.utf16Location == utf16Range.location && query.hasPrefix($0.name + " ")
            }
            guard !followsSelection else { return nil }
        }

        if query.contains(where: \.isWhitespace) {
            guard allowSpaceInQuery else { return nil }
            if searchesRemotely {
                return ActiveAtMention(range: range, utf16Range: utf16Range, query: query)
            }
            // A trailing space after an already-selected mention closes the picker unless
            // another project name continues beyond that prefix.
            let trimmedRight = query.replacingOccurrences(of: #"\s+$"#, with: "", options: .regularExpression)
            let hasTrailingSpace = query.last?.isWhitespace == true
            let matchesSelected = selectedMentions.contains {
                $0.name.caseInsensitiveCompare(trimmedRight) == .orderedSame
            }
            let matching = matchingCandidates(for: query, in: candidates)
            if hasTrailingSpace && matchesSelected {
                let hasLongerCandidate = matching.contains {
                    $0.name.count > trimmedRight.count && $0.name.lowercased().hasPrefix(query.lowercased())
                }
                if !hasLongerCandidate { return nil }
            }
            guard !matching.isEmpty else { return nil }
        }

        return ActiveAtMention(range: range, utf16Range: utf16Range, query: query)
    }

    /// Filters and ranks project candidates for a query string.
    public static func matchingCandidates(
        for query: String,
        in candidates: [ProjectMentionCandidate]
    ) -> [ProjectMentionCandidate] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty {
            return candidates.sorted { lhs, rhs in
                let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return (lhs.detail ?? "").localizedCaseInsensitiveCompare(rhs.detail ?? "") == .orderedAscending
            }
        }

        let raw = query
        var prefixMatches: [ProjectMentionCandidate] = []
        var nameMatches: [ProjectMentionCandidate] = []
        var detailMatches: [ProjectMentionCandidate] = []

        for candidate in candidates {
            if candidate.name.range(of: raw, options: [.caseInsensitive, .diacriticInsensitive, .anchored]) != nil {
                prefixMatches.append(candidate)
            } else if candidate.name.range(of: raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                nameMatches.append(candidate)
            } else if let detail = candidate.detail,
                      detail.range(of: raw, options: [.caseInsensitive, .diacriticInsensitive]) != nil {
                detailMatches.append(candidate)
            }
        }

        let sortBlock: (ProjectMentionCandidate, ProjectMentionCandidate) -> Bool = { lhs, rhs in
            let cmp = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            if cmp != .orderedSame { return cmp == .orderedAscending }
            return (lhs.detail ?? "").localizedCaseInsensitiveCompare(rhs.detail ?? "") == .orderedAscending
        }
        return prefixMatches.sorted(by: sortBlock)
            + nameMatches.sorted(by: sortBlock)
            + detailMatches.sorted(by: sortBlock)
    }

    /// Replaces only `activeMention` with `@<candidate.name> `, places the cursor right after the selection,
    /// and updates the tracked selections list.
    public static func applySelection(
        _ candidate: ProjectMentionCandidate,
        in text: String,
        activeMention: ActiveAtMention,
        existingSelections: [ProjectMentionSelection]
    ) -> (text: String, cursorUTF16Offset: Int, selections: [ProjectMentionSelection]) {
        let hasFollowingSpace = activeMention.range.upperBound < text.endIndex
            && text[activeMention.range.upperBound] == " "
        let insertion = hasFollowingSpace ? "@\(candidate.name)" : "@\(candidate.name) "
        var updated = text
        updated.replaceSubrange(activeMention.range, with: insertion)

        let insertionUTF16Length = insertion.utf16.count
        let delta = insertionUTF16Length - activeMention.utf16Range.length
        let newCursorOffset = activeMention.utf16Range.location + insertionUTF16Length + (hasFollowingSpace ? 1 : 0)

        var shifted = existingSelections.map { selection -> ProjectMentionSelection in
            var copy = selection
            if let loc = copy.utf16Location, loc >= activeMention.utf16Range.location + activeMention.utf16Range.length {
                copy.utf16Location = loc + delta
            }
            return copy
        }
        // Remove any previous selection that occupied the exact replaced mention location.
        shifted.removeAll { $0.utf16Location == activeMention.utf16Range.location }
        shifted.append(ProjectMentionSelection(
            id: candidate.id,
            name: candidate.name,
            scope: candidate.scope,
            scopeID: candidate.scopeID,
            detail: candidate.detail,
            utf16Location: activeMention.utf16Range.location
        ))

        let reconciled = reconcileSelections(shifted, in: updated)
        return (updated, min(newCursorOffset, updated.utf16.count), reconciled)
    }

    /// Replaces only `activeMention` with a plain `@<token> ` (for MCP servers, files, shortcuts),
    /// returning the updated text and cursor offset right after the inserted token.
    public static func applyToken(
        _ token: String,
        in text: String,
        activeMention: ActiveAtMention
    ) -> (text: String, cursorUTF16Offset: Int) {
        let hasFollowingSpace = activeMention.range.upperBound < text.endIndex
            && text[activeMention.range.upperBound] == " "
        let insertion = hasFollowingSpace ? "@\(token)" : "@\(token) "
        var updated = text
        updated.replaceSubrange(activeMention.range, with: insertion)
        let newCursorOffset = activeMention.utf16Range.location + insertion.utf16.count + (hasFollowingSpace ? 1 : 0)
        return (updated, min(newCursorOffset, updated.utf16.count))
    }

    /// Reconciles tracked selections against edited text: drops any selection whose `@name`
    /// was edited away, and updates stored UTF-16 locations for remaining mentions.
    public static func reconcileSelections(
        _ selections: [ProjectMentionSelection],
        in text: String
    ) -> [ProjectMentionSelection] {
        guard !selections.isEmpty, text.contains("@") else { return [] }

        // Group token occurrences in `text` by lowercased name.
        var occurrencesByName: [String: [Int]] = [:]
        for name in Set(selections.map { $0.name.lowercased() }) {
            if let sample = selections.first(where: { $0.name.lowercased() == name })?.name {
                occurrencesByName[name] = mentionLocations(of: sample, in: text)
            }
        }

        // Match selections to available locations, preferring closest stored location.
        var usedLocationsByName: [String: Set<Int>] = [:]
        var kept: [ProjectMentionSelection] = []

        // First pass: exact location matches so untouched duplicate mentions keep their exact IDs.
        var unmatchedIndices: [Int] = []
        var matchedByIndex: [Int: ProjectMentionSelection] = [:]

        for (index, selection) in selections.enumerated() {
            let key = selection.name.lowercased()
            let locations = occurrencesByName[key] ?? []
            if let loc = selection.utf16Location, locations.contains(loc),
               usedLocationsByName[key, default: []].insert(loc).inserted {
                matchedByIndex[index] = selection
            } else {
                unmatchedIndices.append(index)
            }
        }

        // Second pass: match shifted mentions (e.g. text inserted earlier in the draft) to nearest unused occurrence.
        for index in unmatchedIndices {
            var selection = selections[index]
            let key = selection.name.lowercased()
            let available = (occurrencesByName[key] ?? []).filter { !usedLocationsByName[key, default: []].contains($0) }
            guard !available.isEmpty else { continue }
            let chosen: Int
            if let previous = selection.utf16Location {
                chosen = available.min(by: { abs($0 - previous) < abs($1 - previous) }) ?? available[0]
            } else {
                chosen = available[0]
            }
            usedLocationsByName[key, default: []].insert(chosen)
            selection.utf16Location = chosen
            matchedByIndex[index] = selection
        }

        for index in selections.indices {
            if let selection = matchedByIndex[index] {
                kept.append(selection)
            }
        }
        return kept.sorted { ($0.utf16Location ?? .max) < ($1.utf16Location ?? .max) }
    }

    /// Formats resolved project mentions as structured prompt context for the agent runtime.
    public static func promptContext(
        for projectIDs: [String],
        lookup: ScopedProjectLookup
    ) -> String? {
        var seen: Set<String> = []
        var lines: [String] = []
        for id in projectIDs {
            guard let project = lookup.project(id: id), seen.insert(project.id).inserted else { continue }
            if let detail = project.detail {
                lines.append("- \(project.name) (project_id: \(project.id), location: \(detail))")
            } else {
                lines.append("- \(project.name) (project_id: \(project.id))")
            }
        }
        guard !lines.isEmpty else { return nil }
        return "Projects explicitly referenced by the user via @mention:\n" + lines.joined(separator: "\n")
    }

    /// Converts a UTF-16 offset into a `String.Index` safely.
    public static func stringIndex(forUTF16Offset offset: Int, in text: String) -> String.Index? {
        let clamped = max(0, min(offset, text.utf16.count))
        let utf16Index = text.utf16.index(text.utf16.startIndex, offsetBy: clamped)
        return utf16Index.samePosition(in: text)
            ?? String.Index(utf16Index, within: text)
    }

    /// Converts a `String.Index` into a UTF-16 offset.
    public static func utf16Offset(of index: String.Index, in text: String) -> Int {
        text.utf16.distance(from: text.utf16.startIndex, to: index.samePosition(in: text.utf16) ?? text.utf16.endIndex)
    }

    // MARK: - Helpers

    private static func isValidStartBoundary(at atIndex: String.Index, in text: String) -> Bool {
        guard atIndex > text.startIndex else { return true }
        let prev = text[text.index(before: atIndex)]
        return prev.unicodeScalars.allSatisfy { leadingBoundaryCharacters.contains($0) }
    }

    private static func isValidEndBoundary(at endIndex: String.Index, in text: String) -> Bool {
        guard endIndex < text.endIndex else { return true }
        let next = text[endIndex]
        return next.unicodeScalars.allSatisfy { trailingBoundaryCharacters.contains($0) }
    }

    /// Finds UTF-16 start offsets of all valid `@<name>` mentions in `text`.
    private static func mentionLocations(of name: String, in text: String) -> [Int] {
        guard !name.isEmpty else { return [] }
        let needle = "@\(name)"
        var locations: [Int] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: needle, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            if isValidStartBoundary(at: range.lowerBound, in: text)
                && isValidEndBoundary(at: range.upperBound, in: text) {
                locations.append(utf16Offset(of: range.lowerBound, in: text))
            }
            searchStart = text.index(after: range.lowerBound)
        }
        return locations
    }
}
