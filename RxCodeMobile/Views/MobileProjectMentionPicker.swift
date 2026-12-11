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
    let detailsByID: [String: String?]
    let rowHeight: CGFloat
    let headerHeight: CGFloat
    let usesSingleLine: Bool
    let onSelect: (ProjectMentionCandidate) -> Void

    var body: some View {
        Group {
            if usesSingleLine {
                ScrollView(.horizontal) {
                    HStack(spacing: 0) {
                        ForEach(candidates) { candidate in
                            suggestionButton(candidate)
                                .frame(maxWidth: 220)
                        }
                    }
                }
                .scrollIndicators(.hidden)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    if headerHeight > 0 {
                        Text("Projects")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 14)
                            .frame(height: headerHeight)
                            .accessibilityAddTraits(.isHeader)
                    }
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(candidates) { suggestionButton($0) }
                        }
                    }
                }
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color(uiColor: .secondarySystemGroupedBackground))
        .clipShape(.rect(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .strokeBorder(.separator.opacity(0.5), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
        .shadow(color: .black.opacity(0.14), radius: 14, y: 4)
        .accessibilityIdentifier("project-mention-picker")
    }

    private func suggestionButton(_ candidate: ProjectMentionCandidate) -> some View {
        let iconSize: CGFloat = usesSingleLine ? 22 : 32
        return Button {
            MobileHaptics.buttonTap()
            onSelect(candidate)
        } label: {
            HStack(spacing: 10) {
                Image(systemName: candidate.scope == .flowcyAccount ? "cloud" : "folder.fill")
                    .font(usesSingleLine ? .caption : .subheadline)
                    .foregroundStyle(.tint)
                    .frame(width: iconSize, height: iconSize)
                    .background(.tint.opacity(0.1), in: .rect(cornerRadius: 9))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(candidate.name)
                        .font((usesSingleLine ? Font.caption : .subheadline).weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !usesSingleLine, let detail = detailsByID[candidate.id] ?? candidate.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: usesSingleLine ? nil : .infinity, alignment: .leading)
            .frame(height: rowHeight)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("project-mention-row-\(candidate.id)")
        .overlay(alignment: usesSingleLine ? .trailing : .bottom) {
            if candidate.id != candidates.last?.id {
                if usesSingleLine {
                    Rectangle()
                        .fill(.separator)
                        .frame(width: 1)
                        .padding(.vertical, 7)
                        .allowsHitTesting(false)
                } else {
                    Divider().padding(.leading, 56).allowsHitTesting(false)
                }
            }
        }
    }
}

extension View {
    /// Publishes suggestions and the input capsule's bounds to the conversation overlay.
    func projectMentionSuggestions(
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

    /// Hosts the popup in the conversation viewport so the rows stay tappable
    /// outside the composer, even when the keyboard shrinks the safe area.
    func mobileProjectMentionOverlay() -> some View {
        overlayPreferenceValue(MobileProjectMentionAnchor.self) { suggestion in
            if let suggestion {
                MobileProjectMentionOverlay(suggestion: suggestion)
            }
        }
    }
}

private struct MobileProjectMentionAnchor: PreferenceKey {
    struct Suggestion {
        let bounds: Anchor<CGRect>
        let candidates: [ProjectMentionCandidate]
        let detailsByID: [String: String?]
        let onSelect: (ProjectMentionCandidate) -> Void
    }

    static var defaultValue: Suggestion? { nil }

    static func reduce(value: inout Suggestion?, nextValue: () -> Suggestion?) {
        value = nextValue() ?? value
    }
}

private struct MobileProjectMentionOverlay: View {
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 50
    @ScaledMetric(relativeTo: .caption) private var headerHeight: CGFloat = 28
    let suggestion: MobileProjectMentionAnchor.Suggestion

    var body: some View {
        GeometryReader { proxy in
            let composer = proxy[suggestion.bounds]
            let bottom = composer.minY - 8
            // The overlay's origin is already inside the conversation viewport.
            let availableHeight = bottom - 4
            let width = min(composer.width, 480)
            let rowLimit = verticalSizeClass == .compact ? 2 : 4
            let singleLine = availableHeight < rowHeight
            let heading = availableHeight >= rowHeight + headerHeight ? headerHeight : 0
            let visibleRows = min(CGFloat(min(suggestion.candidates.count, rowLimit)), floor((availableHeight - heading) / rowHeight))
            let height = singleLine ? availableHeight : heading + visibleRows * rowHeight

            if width > 0, height > 0 {
                MobileProjectMentionList(
                    candidates: suggestion.candidates,
                    detailsByID: suggestion.detailsByID,
                    rowHeight: singleLine ? height : rowHeight,
                    headerHeight: heading,
                    usesSingleLine: singleLine,
                    onSelect: suggestion.onSelect
                )
                .frame(width: width, height: height)
                .position(x: composer.minX + width / 2, y: bottom - height / 2)
            }
        }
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
            .anchorPreference(key: MobileProjectMentionAnchor.self, value: .bounds) { bounds in
                guard active != nil, !matches.isEmpty else { return nil }
                return MobileProjectMentionAnchor.Suggestion(
                    bounds: bounds,
                    candidates: matches,
                    detailsByID: ProjectMentionCandidate.displayDetails(for: cloudAccountID == nil ? candidates : matches)
                ) { chosen in
                    guard active == activeMention else { return }
                    apply(chosen)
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
