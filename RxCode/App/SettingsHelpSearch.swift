import AppKit
import SwiftUI

nonisolated enum SettingsPane: CaseIterable, Identifiable, Sendable {
    case general, notifications, agent, memory, media, message, commands, skills, extensions, mcp, mobile, flowcy, tasks, developer

    var id: Self { self }

    var label: (title: LocalizedStringResource, icon: String) {
        switch self {
        case .general: ("General", "slider.horizontal.3")
        case .notifications: ("Notifications", "bell.badge")
        case .agent: ("Agent", "person.crop.rectangle.stack")
        case .memory: ("Memory", "brain")
        case .media: ("Media", "photo.on.rectangle")
        case .message: ("Message", "bubble.left.and.bubble.right")
        case .commands: ("Commands", "command")
        case .skills: ("Skills", "brain.head.profile")
        case .extensions: ("Extensions", "puzzlepiece")
        case .mcp: ("MCP", "puzzlepiece.extension")
        case .mobile: ("Mobile", "iphone.gen3")
        case .flowcy: ("Flowcy", "paperplane.circle")
        case .tasks: ("Tasks", "checklist")
        case .developer: ("Developer", "hammer")
        }
    }
}

nonisolated enum SettingsSection: Hashable, Sendable {
    case theme, fontSize, browser, pet, githubActions, menuBar, searchIndex, storage, prompts, hooks, contextMenus
    case defaultModel, summarization, generalAI, permissionMode, autoReview, effort, focusMode, autoPreview, archive, autoDelete

    static let general: [Self] = [
        .theme, .fontSize, .browser, .pet, .githubActions, .menuBar, .searchIndex, .storage, .prompts, .hooks, .contextMenus,
    ]
    static let message: [Self] = [
        .defaultModel, .summarization, .generalAI, .permissionMode, .autoReview, .effort, .focusMode, .autoPreview, .archive, .autoDelete,
    ]

    var title: LocalizedStringResource {
        switch self {
        case .theme: "Theme"
        case .fontSize: "Font Size"
        case .browser: "In-App Browser"
        case .pet: "Desktop Pet & Voice Companion"
        case .githubActions: "GitHub Actions"
        case .menuBar: "Menu Bar"
        case .searchIndex: "Search Index"
        case .storage: "Storage and Cache"
        case .prompts: "Agent Prompts"
        case .hooks: "Hooks"
        case .contextMenus: "Context Menus"
        case .defaultModel: "Default Model"
        case .summarization: "Summarization Model"
        case .generalAI: "General AI Tasks"
        case .permissionMode: "Default Permission Mode"
        case .autoReview: "Auto Review"
        case .effort: "Default Effort Level"
        case .focusMode: "Focus Mode"
        case .autoPreview: "Auto-preview Attachments"
        case .archive: "Archive"
        case .autoDelete: "Auto-delete"
        }
    }
}

@Observable
final class SettingsNavigation {
    struct Request: Equatable {
        let id = UUID()
        let pane: SettingsPane
        let section: SettingsSection?
    }

    var request: Request?
    var openSettings: OpenSettingsAction?

    func open(_ pane: SettingsPane, section: SettingsSection?, using action: OpenSettingsAction? = nil) {
        request = Request(pane: pane, section: section)
        (action ?? openSettings)?()
    }
}

/// Adds Settings results to the native Help search alongside AppKit's menu results.
nonisolated final class SettingsHelpSearch: NSObject, NSUserInterfaceItemSearching {
    private struct Entry: Sendable {
        let pane: SettingsPane
        let section: SettingsSection?

        var titles: [String] {
            let path = [String(localized: "Settings"), String(localized: pane.label.title)]
            if let section { return path + [String(localized: section.title)] }
            return path
        }
    }

    private static let entries = SettingsPane.allCases.map { Entry(pane: $0, section: nil) }
        + SettingsSection.general.map { Entry(pane: .general, section: $0) }
        + SettingsSection.message.map { Entry(pane: .message, section: $0) }

    private let navigation: SettingsNavigation

    init(navigation: SettingsNavigation) {
        self.navigation = navigation
    }

    func searchForItems(
        withSearch search: String,
        resultLimit: Int,
        matchedItemHandler: ([Any]) -> Void
    ) {
        let words = search.split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty, resultLimit > 0 else {
            matchedItemHandler([])
            return
        }

        let matches = Self.entries.lazy.filter { entry in
            let title = entry.titles.joined(separator: " ")
            return words.allSatisfy { word in
                title.range(of: word, options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) != nil
            }
        }
        matchedItemHandler(Array(matches.prefix(resultLimit)))
    }

    func localizedTitles(forItem item: Any) -> [String] {
        (item as? Entry)?.titles ?? []
    }

    func performAction(forItem item: Any) {
        guard let entry = item as? Entry else { return }
        Task { @MainActor in
            navigation.open(entry.pane, section: entry.section)
        }
    }
}

struct SettingsOpeningAction: ViewModifier {
    let navigation: SettingsNavigation
    @Environment(\.openSettings) private var openSettings

    func body(content: Content) -> some View {
        content.onAppear { navigation.openSettings = openSettings }
    }
}

struct SettingsScrollView<Content: View>: View {
    let request: SettingsNavigation.Request?
    let firstSection: SettingsSection
    @ViewBuilder let content: () -> Content

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView { content() }
                .onChange(of: request, initial: true) { _, request in
                    if let request {
                        proxy.scrollTo(request.section ?? firstSection, anchor: .top)
                    }
                }
        }
    }
}
