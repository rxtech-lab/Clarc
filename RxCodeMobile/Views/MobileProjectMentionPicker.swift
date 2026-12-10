import RxCodeCore
import SwiftUI

/// Cursor-aware helper bridging SwiftUI `TextSelection` with `ProjectMentionMatcher`.
enum MobileProjectMentionHelper {
    /// Extracts the cursor's UTF-16 offset from a SwiftUI `TextSelection`, defaulting to the end of `text`.
    static func cursorUTF16Offset(in text: String, selection: TextSelection?) -> Int {
        guard let selection else { return text.utf16.count }
        switch selection.indices {
        case .selection(let range):
            return ProjectMentionMatcher.utf16Offset(of: range.upperBound, in: text)
        case .multiSelection(let rangeSet):
            guard let last = rangeSet.ranges.last else { return text.utf16.count }
            return ProjectMentionMatcher.utf16Offset(of: last.upperBound, in: text)
        @unknown default:
            return text.utf16.count
        }
    }

    /// Replaces only `active` with `@<candidate.name> `, places the insertion point right after it,
    /// and updates the tracked selections list.
    static func apply(
        _ candidate: ProjectMentionCandidate,
        active: ActiveAtMention,
        text: inout String,
        selection: inout TextSelection?,
        selectedMentions: inout [ProjectMentionSelection]
    ) {
        let result = ProjectMentionMatcher.applySelection(
            candidate,
            in: text,
            activeMention: active,
            existingSelections: selectedMentions
        )
        text = result.text
        selectedMentions = result.selections
        if let index = ProjectMentionMatcher.stringIndex(forUTF16Offset: result.cursorUTF16Offset, in: result.text) {
            selection = TextSelection(insertionPoint: index)
        }
    }
}

/// Capped, scrollable floating project suggestion list displayed above mobile composers.
struct MobileProjectMentionList: View {
    let candidates: [ProjectMentionCandidate]
    let allCandidates: [ProjectMentionCandidate]
    let onSelect: (ProjectMentionCandidate) -> Void

    private var detailsByID: [String: String?] {
        ProjectMentionCandidate.displayDetails(for: allCandidates)
    }

    var body: some View {
        let details = detailsByID
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text("Projects")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(candidates.count)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .monospacedDigit()
            }
            .padding(.horizontal, 14)
            .padding(.top, 10)
            .padding(.bottom, 6)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(candidates) { candidate in
                        Button {
                            MobileHaptics.buttonTap()
                            onSelect(candidate)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: candidate.scope == .flowcyAccount ? "cloud" : "folder.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.tint)
                                    .frame(width: 20)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(candidate.name)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    if let detail = details[candidate.id] ?? candidate.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                    }
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("project-mention-row-\(candidate.id)")

                        if candidate.id != candidates.last?.id {
                            Divider().padding(.leading, 44)
                        }
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
            .frame(maxHeight: 220)
        }
        .fixedSize(horizontal: false, vertical: true)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.separator.opacity(0.4), lineWidth: 0.5)
        )
        .shadow(color: .black.opacity(0.14), radius: 12, y: -2)
        .accessibilityIdentifier("project-mention-picker")
    }
}

extension View {
    /// Floats project suggestions directly above a composer without changing its height.
    func floatingProjectMentions(
        text: Binding<String>,
        selection: Binding<TextSelection?>,
        selectedMentions: Binding<[ProjectMentionSelection]>,
        candidates: [ProjectMentionCandidate] = [],
        cloudAccountID: String? = nil,
        isEnabled: Bool = true
    ) -> some View {
        modifier(MobileProjectMentionPicker(
            text: text, selection: selection, selectedMentions: selectedMentions,
            candidates: candidates, cloudAccountID: cloudAccountID, isEnabled: isEnabled
        ))
    }
}

private struct MobileProjectMentionPicker: ViewModifier {
    @Environment(MobileCloudState.self) private var cloud
    @Binding var text: String
    @Binding var selection: TextSelection?
    @Binding var selectedMentions: [ProjectMentionSelection]
    let candidates: [ProjectMentionCandidate]
    let cloudAccountID: String?
    let isEnabled: Bool

    private struct Search: Hashable, Sendable {
        let accountID: String
        let query: String
    }

    @State private var result: (search: Search, candidates: [ProjectMentionCandidate])?

    func body(content: Content) -> some View {
        let active = activeMention
        let search = active.flatMap(searchRequest)
        let matches = matches(for: active, search: search)

        content
            .overlay(alignment: .top) {
                if active != nil, !matches.isEmpty {
                    MobileProjectMentionList(
                        candidates: matches,
                        allCandidates: cloudAccountID == nil ? candidates : matches
                    ) { chosen in
                        guard active == activeMention else { return }
                        apply(chosen)
                    }
                    .padding(.horizontal, 12)
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                    .transition(.opacity.combined(with: .offset(y: 6)))
                }
            }
            .task(id: search) {
                guard !Task.isCancelled else { return }
                result = nil
                guard let search else { return }
                do {
                    try await Task.sleep(for: .milliseconds(250))
                    let candidates = try await cloud.searchProjectMentions(search.query, accountID: search.accountID)
                    try Task.checkCancellation()
                    result = (search, candidates)
                } catch {
                    // Suggestions are optional. A new query starts a fresh request.
                }
            }
            .onChange(of: text) { _, newValue in
                let reconciled = ProjectMentionMatcher.reconcileSelections(selectedMentions, in: newValue)
                if reconciled != selectedMentions { selectedMentions = reconciled }
            }
    }

    private var activeMention: ActiveAtMention? {
        guard isEnabled, text.contains("@"), cloudAccountID != nil || !candidates.isEmpty else { return nil }
        return ProjectMentionMatcher.activeMention(
            in: text,
            cursorUTF16Offset: MobileProjectMentionHelper.cursorUTF16Offset(in: text, selection: selection),
            candidates: candidates,
            selectedMentions: selectedMentions,
            searchesRemotely: cloudAccountID != nil
        )
    }

    private func searchRequest(for active: ActiveAtMention) -> Search? {
        guard let cloudAccountID else { return nil }
        let query = active.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard query.utf16.count <= 200 else { return nil }
        return Search(accountID: cloudAccountID, query: query)
    }

    private func matches(for active: ActiveAtMention?, search: Search?) -> [ProjectMentionCandidate] {
        guard let active else { return [] }
        if cloudAccountID == nil {
            return ProjectMentionMatcher.matchingCandidates(for: active.query, in: candidates)
        }
        guard let result, result.search == search else { return [] }
        return result.candidates
    }

    private func apply(_ candidate: ProjectMentionCandidate) {
        guard let active = activeMention else { return }
        var draft = text
        var cursor = selection
        var tracked = selectedMentions
        MobileProjectMentionHelper.apply(
            candidate, active: active, text: &draft, selection: &cursor, selectedMentions: &tracked
        )
        text = draft
        selection = cursor
        selectedMentions = tracked
    }
}
