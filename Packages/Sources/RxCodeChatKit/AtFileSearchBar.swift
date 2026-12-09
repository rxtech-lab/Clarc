import SwiftUI
import RxCodeCore

#if os(macOS)

enum AtMentionCategory: String, CaseIterable, Identifiable {
    case all, mcp, files, projects, shortcuts

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .all: "All"
        case .mcp: "MCP"
        case .files: "Files"
        case .projects: "Projects"
        case .shortcuts: "Shortcuts"
        }
    }

    func offset(by step: Int) -> Self {
        let categories = Self.allCases
        let index = categories.firstIndex(of: self) ?? 0
        return categories[(index + step + categories.count) % categories.count]
    }

    func includes(_ category: Self) -> Bool { self == .all || self == category }
}

enum AtMentionSuggestion: Identifiable {
    enum ID: Hashable {
        case shortcut(UUID), server(String), file(String), project(String)
    }

    case shortcut(ChatShortcut)
    case server(String)
    case file(AtFileEntry)
    case project(ProjectMentionCandidate, detail: String?)

    var id: ID {
        switch self {
        case .shortcut(let shortcut): .shortcut(shortcut.id)
        case .server(let name): .server(name)
        case .file(let file): .file(file.relativePath)
        case .project(let project, _): .project(project.id)
        }
    }
}

struct AtMentionSection: Identifiable {
    let category: AtMentionCategory
    let suggestions: [AtMentionSuggestion]

    var id: AtMentionCategory { category }

    var icon: String {
        switch category {
        case .all: "list.bullet"
        case .mcp: "server.rack"
        case .files: "doc.text.magnifyingglass"
        case .projects: "folder"
        case .shortcuts: "bolt.fill"
        }
    }
}

nonisolated struct AtMentionPopupPlacement: Equatable {
    static let coordinateSpace = "chat-mention-viewport"
    private static let preferredHeight: CGFloat = 320
    private static let spacing: CGFloat = 4

    let height: CGFloat
    let top: CGFloat

    init(composerHeight: CGFloat, viewport: CGRect?) {
        let gap = Self.spacing
        let above = viewport.map { max(0, -$0.minY - gap) } ?? Self.preferredHeight
        let below = viewport.map { max(0, $0.maxY - composerHeight - gap) } ?? 0
        let opensBelow = above < Self.preferredHeight && below > above
        height = min(Self.preferredHeight, opensBelow ? below : above)
        top = opensBelow ? composerHeight + gap : -gap - height
    }
}

struct AtMentionPopup: View {
    let height: CGFloat
    let category: AtMentionCategory
    let sections: [AtMentionSection]
    let selectedID: AtMentionSuggestion.ID?
    let isSearchingFiles: Bool
    let onSelectCategory: (AtMentionCategory) -> Void
    let onSelectSuggestion: (AtMentionSuggestion) -> Void

    var body: some View {
        VStack(spacing: 0) {
            categoryBar
            Divider()

            if sections.isEmpty {
                Group {
                    if isSearchingFiles {
                        ProgressView()
                            .controlSize(.small)
                            .accessibilityLabel(Text("Searching files", bundle: .module))
                    } else {
                        Text("No matches", bundle: .module)
                            .font(.system(size: ClaudeTheme.size(12)))
                            .foregroundStyle(ClaudeTheme.textTertiary)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(sections) { section in
                                if category == .all { sectionHeader(section) }
                                ForEach(section.suggestions) { suggestion in
                                    suggestionButton(suggestion)
                                        .id(suggestion.id)
                                }
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .onChange(of: selectedID) { _, newValue in
                        guard let newValue else { return }
                        proxy.scrollTo(newValue)
                    }
                }
                .id(category)
            }
        }
        .frame(height: height)
        .background(ClaudeTheme.surfaceElevated)
        .clipShape(RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium))
        .overlay(
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
        .shadow(color: ClaudeTheme.shadowColor, radius: 12, y: -4)
    }

    private var categoryBar: some View {
        HStack(spacing: 4) {
            categoryArrow(-1, icon: "chevron.left", label: "Previous category")
            ForEach(AtMentionCategory.allCases) { item in
                Button {
                    onSelectCategory(item)
                } label: {
                    Text(item.title, bundle: .module)
                        .lineLimit(1)
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .foregroundStyle(category == item ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(category == item ? ClaudeTheme.accentSubtle : Color.clear, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(category == item ? .isSelected : [])
            }
            Spacer(minLength: 0)
            categoryArrow(1, icon: "chevron.right", label: "Next category")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
    }

    private func categoryArrow(_ step: Int, icon: String, label: LocalizedStringKey) -> some View {
        Button {
            onSelectCategory(category.offset(by: step))
        } label: {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(10), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(label, bundle: .module))
    }

    private func sectionHeader(_ section: AtMentionSection) -> some View {
        HStack {
            Image(systemName: section.icon)
            Text(section.category.title, bundle: .module)
            Spacer()
            Text("\(section.suggestions.count)")
        }
        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
        .foregroundStyle(ClaudeTheme.textTertiary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(ClaudeTheme.surfaceElevated)
    }

    private func suggestionButton(_ suggestion: AtMentionSuggestion) -> some View {
        let isSelected = suggestion.id == selectedID
        return Button {
            onSelectSuggestion(suggestion)
        } label: {
            switch suggestion {
            case .shortcut(let shortcut):
                row(shortcut.name, detail: shortcut.message, icon: shortcut.isTerminalCommand ? "terminal" : "bolt",
                    color: ClaudeTheme.textTertiary, isSelected: isSelected, isTerminal: shortcut.isTerminalCommand)
            case .server(let name):
                row(name, icon: "server.rack", color: ClaudeTheme.textTertiary, isSelected: isSelected)
            case .file(let file):
                row(file.name, detail: file.directory, icon: file.icon, color: file.iconColor, isSelected: isSelected)
            case .project(let project, let detail):
                row(project.name, detail: detail ?? "", icon: "folder", color: ClaudeTheme.textTertiary, isSelected: isSelected)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(isSelected ? ClaudeTheme.accentSubtle : Color.clear)
    }

    private func row(
        _ title: String,
        detail: String = "",
        icon: String,
        color: Color,
        isSelected: Bool,
        isTerminal: Bool = false
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: ClaudeTheme.size(13)))
                .foregroundStyle(isSelected ? ClaudeTheme.accent : color)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                    .foregroundStyle(isSelected ? ClaudeTheme.accent : ClaudeTheme.textPrimary)
                    .lineLimit(1)

                if !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: ClaudeTheme.size(11), design: isTerminal ? .monospaced : .default))
                        .foregroundStyle(ClaudeTheme.textTertiary)
                        .lineLimit(1)
                }
            }

            Spacer()

            if isTerminal {
                Text("terminal", bundle: .module)
                    .font(.system(size: ClaudeTheme.size(9)))
                    .foregroundStyle(ClaudeTheme.textTertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(ClaudeTheme.surfaceSecondary, in: Capsule())
            }
        }
        .contentShape(Rectangle())
    }
}

#endif
