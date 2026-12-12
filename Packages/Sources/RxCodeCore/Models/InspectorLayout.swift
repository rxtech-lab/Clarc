import Foundation

// MARK: - Tab kinds

/// A side chat that lives only in the right inspector and belongs to one main thread.
public struct InspectorSideChat: Codable, Hashable, Sendable {
    /// The main thread whose conversation the side chat can see.
    public var parentSessionID: String
    /// The side chat's own hidden thread, once its first message has been sent.
    public var sessionID: String?

    public init(parentSessionID: String, sessionID: String? = nil) {
        self.parentSessionID = parentSessionID
        self.sessionID = sessionID
    }
}

/// What an inspector tab shows.
public enum InspectorTabKind: Codable, Hashable, Sendable {
    /// The working tree changes. Always present and never closed.
    case changes
    case preview
    case browser
    case tool(InspectorTab)
    /// An existing conversation that stays open across main-thread changes.
    case thread(String)
    case sideChat(InspectorSideChat)
    /// The "New tab" page that lists what the tab can become.
    case launcher

    /// Kinds that share one tab per window. Opening one again reveals the existing tab.
    public var isSingleton: Bool {
        switch self {
        case .changes, .preview, .browser, .thread: true
        case .tool(let tool): tool != .terminal
        case .sideChat, .launcher: false
        }
    }

    public var isClosable: Bool { self != .changes }

    public var threadID: String? {
        if case .thread(let id) = self { id } else { nil }
    }

    public var sideChat: InspectorSideChat? {
        if case .sideChat(let chat) = self { chat } else { nil }
    }

    public var title: LocalizedStringResource {
        switch self {
        case .changes: "Changes"
        case .preview: "Preview"
        case .browser: "Browser"
        case .tool(let tool): tool.title
        case .thread: "Thread"
        case .sideChat: "Side Chat"
        case .launcher: "New Tab"
        }
    }

    public var titleText: String { String(localized: title) }

    public var icon: String {
        switch self {
        case .changes: "arrow.triangle.branch"
        case .preview: "rectangle.on.rectangle"
        case .browser: "globe"
        case .tool(let tool): tool == .run ? "play" : tool.icon
        case .thread: "bubble.left"
        case .sideChat: "plus.bubble"
        case .launcher: "plus"
        }
    }
}

/// One tab in the right inspector.
public struct InspectorPanelTab: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public fileprivate(set) var kind: InspectorTabKind

    fileprivate init(kind: InspectorTabKind) {
        id = UUID()
        self.kind = kind
    }
}

public typealias InspectorTabLayout = InspectorPaneLayout<InspectorPanelTab>

// MARK: - InspectorLayout

/// The window's inspector tabs: a fixed Changes tab followed by tabs the user
/// opens, split vertically into panes.
public struct InspectorLayout: Codable, Equatable {
    public var tabs: InspectorTabLayout
    public private(set) var browserID = UUID()
    public private(set) var previousBrowserIDs: [UUID] = []

    /// The selected tab's kind in the focused pane.
    public var selection: InspectorTabKind? { tabs.selectedTab?.kind }

    public init(selected kind: InspectorTabKind = .changes) {
        tabs = InspectorTabLayout(selected: kind)
    }

    private enum CodingKeys: CodingKey {
        case tabs, browserID, previousBrowserIDs
        // Fixed-destination layouts saved before tabs could be opened and closed.
        case mode, tools
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        browserID = try values.decodeIfPresent(UUID.self, forKey: .browserID) ?? UUID()
        previousBrowserIDs = try values.decodeIfPresent([UUID].self, forKey: .previousBrowserIDs) ?? []
        if let saved = try? values.decode(InspectorTabLayout.self, forKey: .tabs), saved.isValidInspector {
            tabs = saved
            return
        }
        guard values.contains(.mode) || values.contains(.tabs) else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                    debugDescription: "Not an inspector layout"))
        }
        let mode = (try? values.decode(InspectorMode.self, forKey: .mode)) ?? .changes
        let tool = (try? values.decode(LegacyToolLayout.self, forKey: .tools))?.selectedTool ?? .terminal
        tabs = InspectorTabLayout(selected: InspectorTabKind(legacy: mode, tool: tool))
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(tabs, forKey: .tabs)
        try values.encode(browserID, forKey: .browserID)
        try values.encode(previousBrowserIDs, forKey: .previousBrowserIDs)
    }

    public static func restore(from data: Data) -> Self? {
        let decoder = JSONDecoder()
        if var layout = try? decoder.decode(Self.self, from: data) {
            if !ExtensionFeatures.isV2Enabled {
                for tab in layout.tabs.allTabs where tab.kind == .tool(.extensions) { layout.tabs.close(tab.id) }
            }
            return layout
        }
        guard let legacy = try? decoder.decode(LegacyInspectorLayout.self, from: data) else { return nil }
        let selected = legacy.selected
        var layout = Self(selected: InspectorTabKind(
            legacy: selected?.mode ?? .changes,
            tool: legacy.preferred(.inspector)?.tool ?? .terminal
        ))
        if let browser = legacy.preferred(.browser) {
            let others = legacy.panes.flatMap(\.tabs).filter { $0.mode == .browser && $0.id != browser.id }
            if others.isEmpty {
                layout.browserID = browser.id
            } else {
                // A new session key makes consolidating the old browser panes idempotent.
                layout.previousBrowserIDs = [browser.id] + others.map(\.id)
            }
        }
        return layout
    }
}

private extension InspectorTabKind {
    init(legacy mode: InspectorMode, tool: InspectorTab) {
        switch mode {
        case .changes: self = .changes
        case .preview: self = .preview
        case .browser: self = .browser
        case .inspector: self = .tool(tool)
        }
    }
}

private struct LegacyToolLayout: Decodable {
    struct Tab: Decodable {
        let id: UUID
        let tool: InspectorTab
    }

    struct Pane: Decodable {
        let id: UUID
        let tabs: [Tab]
        let selectedTabID: UUID?
    }

    let panes: [Pane]
    let focusedPaneID: UUID

    var selectedTool: InspectorTab? {
        let pane = panes.first { $0.id == focusedPaneID }
        return pane?.tabs.first { $0.id == pane?.selectedTabID }?.tool
    }
}

private struct LegacyInspectorLayout: Decodable {
    struct Tab: Decodable {
        let id: UUID
        let mode: InspectorMode
        let tool: InspectorTab?
    }

    struct Pane: Decodable {
        let id: UUID
        let tabs: [Tab]
        let selectedTabID: UUID?
        var selected: Tab? { tabs.first { $0.id == selectedTabID } }
    }

    let panes: [Pane]
    let focusedPaneID: UUID
    var selected: Tab? { panes.first { $0.id == focusedPaneID }?.selected }

    func preferred(_ mode: InspectorMode) -> Tab? {
        if let selected, selected.mode == mode { return selected }
        return panes.compactMap(\.selected).first { $0.mode == mode }
            ?? panes.lazy.flatMap(\.tabs).first { $0.mode == mode }
    }
}

public enum InspectorSplitEdge: CaseIterable {
    case above, below
}

/// Ordered, vertically split panes with a selected tab in each pane.
public struct InspectorPaneLayout<Item: Identifiable & Codable & Equatable>: Codable, Equatable where Item.ID: Codable {
    public typealias Tab = Item
    public typealias SplitEdge = InspectorSplitEdge

    public struct Pane: Codable, Equatable, Identifiable {
        public let id: UUID
        public fileprivate(set) var tabs: [Tab]
        public fileprivate(set) var selectedTabID: Tab.ID?
        fileprivate var previousTabID: Tab.ID?

        public var selectedTab: Tab? { tabs.first { $0.id == selectedTabID } }

        fileprivate init(tabs: [Tab], selectedTabID: Tab.ID?) {
            id = UUID()
            self.tabs = tabs
            self.selectedTabID = selectedTabID
        }

        fileprivate mutating func select(_ id: Tab.ID) {
            guard selectedTabID != id else { return }
            previousTabID = selectedTabID
            selectedTabID = id
        }

        fileprivate mutating func removeTab(at index: Int) -> Tab {
            let tab = tabs.remove(at: index)
            if previousTabID == tab.id { previousTabID = nil }
            if selectedTabID == tab.id {
                selectedTabID = previousTabID ?? (tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id)
                previousTabID = nil
            }
            return tab
        }
    }

    public private(set) var panes: [Pane]
    public private(set) var focusedPaneID: UUID
    public var selectedTab: Tab? { panes.first { $0.id == focusedPaneID }?.selectedTab }
    public var tabIDs: Set<Tab.ID> { Set(panes.flatMap { $0.tabs.map(\.id) }) }

    private init(tabs: [Tab], selectedTabID: Tab.ID?) {
        let pane = Pane(tabs: tabs, selectedTabID: selectedTabID)
        panes = [pane]
        focusedPaneID = pane.id
    }

    fileprivate var isValid: Bool {
        guard panes.contains(where: { $0.id == focusedPaneID }),
              Set(panes.map(\.id)).count == panes.count,
              panes.allSatisfy({ pane in
                  if let previous = pane.previousTabID,
                     previous == pane.selectedTabID || !pane.tabs.contains(where: { $0.id == previous }) { return false }
                  return pane.selectedTab != nil || (panes.count == 1 && pane.tabs.isEmpty && pane.selectedTabID == nil)
              }) else { return false }
        return tabIDs.count == panes.reduce(0) { $0 + $1.tabs.count }
    }

    public mutating func select(_ tabID: Tab.ID) {
        guard let source = location(of: tabID) else { return }
        panes[source.pane].select(tabID)
        focusedPaneID = panes[source.pane].id
    }

    /// Inserts before the anchor, or at the end when the strip is empty or has room after its last tab.
    public mutating func move(_ tabID: Tab.ID, to paneID: UUID, before anchor: Tab.ID? = nil) {
        guard tabID != anchor, let source = location(of: tabID),
              let destination = panes.firstIndex(where: { $0.id == paneID }),
              anchor == nil || panes[destination].tabs.contains(where: { $0.id == anchor }) else { return }
        let samePane = source.pane == destination
        let tab = samePane ? panes[source.pane].tabs.remove(at: source.tab) : panes[source.pane].removeTab(at: source.tab)
        let index = panes[destination].tabs.firstIndex { $0.id == anchor } ?? panes[destination].tabs.endIndex
        panes[destination].tabs.insert(tab, at: index)
        if !samePane {
            panes[destination].select(tabID)
            focusedPaneID = paneID
            removePaneIfEmpty(at: source.pane)
        }
    }

    public func canSplit(_ tabID: Tab.ID, beside paneID: UUID) -> Bool {
        guard let source = location(of: tabID), panes.contains(where: { $0.id == paneID }) else { return false }
        return panes[source.pane].id != paneID || panes[source.pane].tabs.count > 1
    }

    public mutating func split(_ tabID: Tab.ID, beside paneID: UUID, edge: SplitEdge) {
        guard canSplit(tabID, beside: paneID), let source = location(of: tabID),
              let destination = panes.firstIndex(where: { $0.id == paneID }) else { return }
        var insertion = edge == .above ? destination : destination + 1
        let pane: Pane
        if panes[source.pane].tabs.count == 1 {
            // Moving the whole pane keeps its native content and divider identity.
            pane = panes.remove(at: source.pane)
            if source.pane < insertion { insertion -= 1 }
        } else {
            let tab = panes[source.pane].removeTab(at: source.tab)
            pane = Pane(tabs: [tab], selectedTabID: tabID)
        }
        panes.insert(pane, at: insertion)
        focusedPaneID = pane.id
    }

    private func location(of tabID: Tab.ID) -> (pane: Int, tab: Int)? {
        for (pane, item) in panes.enumerated() {
            if let tab = item.tabs.firstIndex(where: { $0.id == tabID }) { return (pane, tab) }
        }
        return nil
    }

    private mutating func removePaneIfEmpty(at index: Int) {
        guard panes.count > 1, panes[index].tabs.isEmpty else { return }
        let pane = panes.remove(at: index)
        if focusedPaneID == pane.id { focusedPaneID = panes[min(index, panes.count - 1)].id }
    }
}

extension InspectorPaneLayout where Item == InspectorPanelTab {
    /// Changes first, then the selected kind when it is another tab.
    public init(selected kind: InspectorTabKind = .changes) {
        var tabs = [Tab(kind: .changes)]
        if kind != .changes { tabs.append(Tab(kind: kind)) }
        self.init(tabs: tabs, selectedTabID: tabs.last?.id)
    }

    public var allTabs: [Tab] { panes.flatMap(\.tabs) }

    public func tab(_ id: UUID) -> Tab? { allTabs.first { $0.id == id } }

    /// Exactly one Changes tab, in a structurally valid layout.
    fileprivate var isValidInspector: Bool {
        isValid && allTabs.filter { $0.kind == .changes }.count == 1
    }

    /// Selects the tab showing `kind`, preferring the focused pane, or opens one.
    @discardableResult
    public mutating func reveal(_ kind: InspectorTabKind) -> UUID {
        let matches: (Tab) -> Bool = { $0.kind == kind }
        let focused = panes.first { $0.id == focusedPaneID }
        let existing = focused?.selectedTab.flatMap { matches($0) ? $0 : nil }
            ?? panes.lazy.compactMap(\.selectedTab).first(where: matches)
            ?? focused?.tabs.first(where: matches)
            ?? panes.lazy.flatMap(\.tabs).first(where: matches)
        if let existing {
            select(existing.id)
            return existing.id
        }
        return open(kind)
    }

    /// Opens a new tab after the selected tab of `paneID` (the focused pane by default).
    /// Singleton kinds reveal their existing tab instead.
    @discardableResult
    public mutating func open(_ kind: InspectorTabKind, in paneID: UUID? = nil) -> UUID {
        if kind.isSingleton, let existing = allTabs.first(where: { $0.kind == kind }) {
            select(existing.id)
            return existing.id
        }
        let index = panes.firstIndex { $0.id == (paneID ?? focusedPaneID) } ?? 0
        let tab = Tab(kind: kind)
        let insertion = panes[index].selectedTabID
            .flatMap { selected in panes[index].tabs.firstIndex { $0.id == selected } }
            .map { $0 + 1 } ?? panes[index].tabs.endIndex
        panes[index].tabs.insert(tab, at: insertion)
        panes[index].select(tab.id)
        focusedPaneID = panes[index].id
        return tab.id
    }

    /// Turns a tab (usually the New Tab page) into `kind`. A singleton that is
    /// already open elsewhere is revealed and the replaced tab closes.
    @discardableResult
    public mutating func replace(_ tabID: UUID, with kind: InspectorTabKind) -> UUID {
        guard let source = location(of: tabID), panes[source.pane].tabs[source.tab].kind.isClosable else {
            return open(kind)
        }
        if kind.isSingleton, let existing = allTabs.first(where: { $0.kind == kind && $0.id != tabID }) {
            close(tabID)
            select(existing.id)
            return existing.id
        }
        panes[source.pane].tabs[source.tab].kind = kind
        select(tabID)
        return tabID
    }

    /// Closes a tab. The Changes tab stays open.
    public mutating func close(_ tabID: UUID) {
        guard let source = location(of: tabID), panes[source.pane].tabs[source.tab].kind.isClosable else { return }
        _ = panes[source.pane].removeTab(at: source.tab)
        removePaneIfEmpty(at: source.pane)
    }

    /// Keep restored tabs pointing at the provider's current session after an ID change.
    public mutating func updateThreadID(_ sessionID: String, for tabID: UUID) {
        guard let source = location(of: tabID),
              let previous = panes[source.pane].tabs[source.tab].kind.threadID,
              previous != sessionID else { return }
        panes[source.pane].tabs[source.tab].kind = .thread(sessionID)
    }

    /// Records the hidden thread a side chat created with its first message.
    public mutating func setSideChatSession(_ sessionID: String, for tabID: UUID) {
        guard let source = location(of: tabID),
              case .sideChat(var chat) = panes[source.pane].tabs[source.tab].kind,
              chat.sessionID != sessionID else { return }
        chat.sessionID = sessionID
        panes[source.pane].tabs[source.tab].kind = .sideChat(chat)
    }

    /// The side chat to ask in for `parentSessionID`: the selected one, any
    /// open one, or a new tab.
    @discardableResult
    public mutating func revealSideChat(for parentSessionID: String) -> UUID {
        let matches: (Tab) -> Bool = { $0.kind.sideChat?.parentSessionID == parentSessionID }
        let existing = panes.first { $0.id == focusedPaneID }?.selectedTab.flatMap { matches($0) ? $0 : nil }
            ?? panes.lazy.compactMap(\.selectedTab).first(where: matches)
            ?? allTabs.last(where: matches)
        if let existing {
            select(existing.id)
            return existing.id
        }
        return open(.sideChat(InspectorSideChat(parentSessionID: parentSessionID)))
    }

    /// Moves each pane's selection off tabs that are hidden, such as side chats
    /// that belong to another thread.
    public mutating func selectVisibleTabs(where isVisible: (InspectorTabKind) -> Bool) {
        for index in panes.indices {
            guard let selected = panes[index].selectedTab, !isVisible(selected.kind) else { continue }
            let visible = panes[index].tabs.filter { isVisible($0.kind) }
            let previous = panes[index].previousTabID.flatMap { id in visible.first { $0.id == id } }
            if let fallback = previous ?? visible.first(where: { $0.kind == .changes }) ?? visible.first {
                panes[index].select(fallback.id)
            }
        }
    }
}
