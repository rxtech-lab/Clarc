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

    static func activeMention(
        in text: String,
        selection: TextSelection?,
        candidates: [ProjectMentionCandidate],
        selectedMentions: [ProjectMentionSelection]
    ) -> ActiveAtMention? {
        guard !candidates.isEmpty, text.contains("@") else { return nil }
        let offset = cursorUTF16Offset(in: text, selection: selection)
        return ProjectMentionMatcher.activeMention(
            in: text,
            cursorUTF16Offset: offset,
            candidates: candidates,
            selectedMentions: selectedMentions
        )
    }

    static func matchingCandidates(
        in text: String,
        selection: TextSelection?,
        candidates: [ProjectMentionCandidate],
        selectedMentions: [ProjectMentionSelection]
    ) -> (active: ActiveAtMention, matches: [ProjectMentionCandidate])? {
        guard let active = activeMention(
            in: text,
            selection: selection,
            candidates: candidates,
            selectedMentions: selectedMentions
        ) else { return nil }
        let matches = ProjectMentionMatcher.matchingCandidates(for: active.query, in: candidates)
        guard !matches.isEmpty else { return nil }
        return (active, matches)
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
    /// Floats a capped, scrollable project suggestion list directly above a mobile composer
    /// without altering the composer's layout height or dismissing the keyboard.
    func floatingProjectMentions(
        text: Binding<String>,
        selection: Binding<TextSelection?>,
        selectedMentions: Binding<[ProjectMentionSelection]>,
        candidates: [ProjectMentionCandidate],
        isEnabled: Bool = true
    ) -> some View {
        let match = isEnabled
            ? MobileProjectMentionHelper.matchingCandidates(
                in: text.wrappedValue,
                selection: selection.wrappedValue,
                candidates: candidates,
                selectedMentions: selectedMentions.wrappedValue
            )
            : nil

        return self
            .overlay(alignment: .top) {
                if let match {
                    MobileProjectMentionList(
                        candidates: match.matches,
                        allCandidates: candidates
                    ) { chosen in
                        var draft = text.wrappedValue
                        var sel = selection.wrappedValue
                        var tracked = selectedMentions.wrappedValue
                        MobileProjectMentionHelper.apply(
                            chosen,
                            active: match.active,
                            text: &draft,
                            selection: &sel,
                            selectedMentions: &tracked
                        )
                        text.wrappedValue = draft
                        selection.wrappedValue = sel
                        selectedMentions.wrappedValue = tracked
                    }
                    .padding(.horizontal, 12)
                    .alignmentGuide(.top) { $0[.bottom] + 8 }
                    .transition(.opacity.combined(with: .offset(y: 6)))
                }
            }
            .onChange(of: text.wrappedValue) { _, newValue in
                let reconciled = ProjectMentionMatcher.reconcileSelections(selectedMentions.wrappedValue, in: newValue)
                if reconciled != selectedMentions.wrappedValue {
                    selectedMentions.wrappedValue = reconciled
                }
            }
    }
}
