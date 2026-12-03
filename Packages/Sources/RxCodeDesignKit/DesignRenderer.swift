import SwiftUI
import RxCodeCore

/// The player supplies native presentation. Quick mode keeps navigation and sheets inside its frame.
public struct DesignRenderer: View {
    @Bindable var runtime: DesignRuntime
    public init(runtime: DesignRuntime) { self.runtime = runtime }

    public var body: some View {
        #if os(iOS)
        NavigationStack(path: $runtime.path) {
            screen(runtime.baseScreenID)
                .navigationDestination(for: String.self) { screen($0) }
        }
        .sheet(item: $runtime.sheet, onDismiss: { runtime.sheetPath = [] }) { sheet in
            NavigationStack(path: $runtime.sheetPath) {
                screen(sheet.id).navigationDestination(for: String.self) { screen($0) }
            }
            .presentationDetents([sheet.detent == .medium ? .medium : .large])
            .presentationDragIndicator(.visible)
        }
        .sensoryFeedback(.selection, trigger: runtime.state)
        #else
        GeometryReader { proxy in
            ZStack(alignment: .bottom) {
                screen(runtime.screenID)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                if let sheet = runtime.sheet {
                    Color.black.opacity(0.24).onTapGesture { runtime.run([.dismiss]) }
                    VStack(spacing: 8) {
                        Capsule().fill(.secondary.opacity(0.45)).frame(width: 36, height: 5).padding(.top, 8)
                            .onTapGesture { runtime.run([.dismiss]) }
                        screen(runtime.sheetPath.last ?? sheet.id)
                            .environment(\.designSheetLayer, true)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    }
                    .frame(height: proxy.size.height * (sheet.detent == .medium ? 0.5 : 0.93))
                    .background(.background, in: .rect(topLeadingRadius: 20, topTrailingRadius: 20))
                    .clipShape(.rect(topLeadingRadius: 20, topTrailingRadius: 20))
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        #endif
    }

    @ViewBuilder private func screen(_ id: String) -> some View {
        if let s = runtime.mock.screen(id) {
            VStack(alignment: .leading, spacing: 0) {
                #if os(macOS)
                if s.root.kind != .navigationStack && !(runtime.sheet == nil ? runtime.path : runtime.sheetPath).isEmpty {
                    Button("Back", systemImage: "chevron.left") { runtime.run([.back]) }.padding(10)
                }
                #endif
                DesignNodeView(node: s.root, runtime: runtime, ancestry: [id], depth: 0)
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var designSheetLayer: Bool = false
}

struct DesignNodeAnchor {
    let id: String
    let depth: Int
    let sheet: Bool
    let bounds: Anchor<CGRect>
}

struct DesignNodeFrames: PreferenceKey {
    static var defaultValue: [DesignNodeAnchor] { [] }
    static func reduce(value: inout [DesignNodeAnchor], nextValue: () -> [DesignNodeAnchor]) { value += nextValue() }
}

struct DesignNodeView: View {
    let node: DesignMock.Node
    let runtime: DesignRuntime
    let ancestry: Set<String>
    let depth: Int
    @Environment(\.designDevice) var device
    @Environment(\.designSheetLayer) private var sheetLayer
    @State private var compactDetail = false

    var body: some View {
        if node.visibleWhen.map({ runtime.state[$0.key] == $0.equals }) ?? true {
            let tagged = styled
            Group {
                if node.kind.isContainer { tagged.accessibilityElement(children: .contain) }
                else { tagged }
            }
            .accessibilityIdentifier("design-node-\(node.id)")
            #if os(macOS)
            .transformAnchorPreference(key: DesignNodeFrames.self, value: .bounds) { anchors, bounds in
                anchors.append(.init(id: node.id, depth: depth, sheet: sheetLayer, bounds: bounds))
            }
            #endif
        }
    }

    private var styled: AnyView {
        var content = AnyView(element)
        for modifier in node.modifiers {
            switch modifier.name {
            case "padding": content = AnyView(content.padding(CGFloat(modifier.value.numberValue ?? 12)))
            case "background": content = AnyView(content.background(designColor(modifier.value.stringValue)))
            case "foreground": content = AnyView(content.foregroundStyle(designColor(modifier.value.stringValue)))
            case "cornerRadius": content = AnyView(content.clipShape(.rect(cornerRadius: modifier.value.numberValue ?? 8)))
            case "font":
                let font: Font = switch modifier.value.stringValue {
                case "largeTitle": .largeTitle; case "title": .title; case "headline": .headline; case "caption": .caption; default: .body
                }
                content = AnyView(content.font(font))
            case "width": content = AnyView(content.frame(width: max(0, modifier.value.numberValue ?? 0)))
            case "height": content = AnyView(content.frame(height: max(0, modifier.value.numberValue ?? 0)))
            default: break
            }
        }
        return content
    }

    private var spacing: CGFloat { node.props["spacing"]?.numberValue ?? 10 }
    @ViewBuilder var children: some View { ForEach(node.children) { child($0) } }
    func child(_ n: DesignMock.Node) -> DesignNodeView {
        DesignNodeView(node: n, runtime: runtime, ancestry: ancestry, depth: depth + 1)
    }

    @ViewBuilder private var element: some View {
        switch node.kind {
        case .vstack: VStack(alignment: .leading, spacing: spacing) { children }
        case .hstack: HStack(spacing: spacing) { children }
        case .zstack: ZStack { children }
        case .scroll: ScrollView { VStack(alignment: .leading, spacing: spacing) { children }.frame(maxWidth: .infinity, alignment: .leading) }
        case .grid:
            let columns = max(1, min(12, node.props["columns"]?.numberValue ?? 2))
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: Int(columns)), spacing: spacing) { children }
        case .list: designList
        case .section: designSection
        case .navigationStack: navigation
        case .navigationSplitView: split
        case .tabView: tabs
        case .text: Text(verbatim: node.props["text"]?.stringValue ?? node.label)
        case .image:
            if let symbol = node.props["symbol"]?.stringValue { Image(systemName: symbol).accessibilityLabel(node.label) }
            else { placeholder("Photo", symbol: "photo") }
        case .spacer: Spacer(minLength: 0)
        case .divider: Divider()
        case .shape:
            RoundedRectangle(cornerRadius: node.props["radius"]?.numberValue ?? 8)
                .fill(designColor(node.props["color"]?.stringValue))
                .frame(height: max(0, node.props["height"]?.numberValue ?? 40))
        case .unsupported(let name): placeholder("\(name) (not mockable)", symbol: "square.dashed")
        default: controls
        }
    }

    private func placeholder(_ name: String, symbol: String) -> some View {
        Label(name, systemImage: symbol).foregroundStyle(.secondary).padding(12)
            .overlay { RoundedRectangle(cornerRadius: 8).stroke(style: StrokeStyle(dash: [4, 3])).foregroundStyle(.secondary) }
    }

    @ViewBuilder private var designList: some View {
        #if os(iOS)
        List { children }.listStyle(.insetGrouped)
        #else
        if device == .mac { List { children } }
        else {
            ScrollView { VStack(alignment: .leading, spacing: 16) { children }.padding(16).frame(maxWidth: .infinity, alignment: .leading) }
                .background(.secondary.opacity(0.08))
        }
        #endif
    }

    @ViewBuilder private var designSection: some View {
        #if os(macOS)
        if device != .mac {
            VStack(alignment: .leading, spacing: 6) {
                if let title = node.props["title"]?.stringValue { Text(title).font(.caption).foregroundStyle(.secondary) }
                VStack(alignment: .leading, spacing: 12) { children }
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading).background(.background, in: .rect(cornerRadius: 12))
            }
        } else { Section(node.props["title"]?.stringValue ?? "") { children } }
        #else
        Section(node.props["title"]?.stringValue ?? "") { children }
        #endif
    }

    @ViewBuilder private var navigation: some View {
        let title = node.props["navTitle"]?.stringValue ?? ""
        let inline = node.props["navTitleDisplayMode"]?.stringValue == "inline"
        #if os(iOS)
        VStack(alignment: .leading, spacing: spacing) { children }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .navigationTitle(title).navigationBarTitleDisplayMode(inline ? .inline : .large)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) { toolbarButtons("leadingToolbar") }
                ToolbarItemGroup(placement: .topBarTrailing) { toolbarButtons("trailingToolbar") }
            }
        #else
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if !(sheetLayer ? runtime.sheetPath : runtime.path).isEmpty {
                    Button("Back", systemImage: "chevron.left") { runtime.run([.back]) }.labelStyle(.iconOnly)
                }
                toolbarButtons("leadingToolbar")
                Spacer()
                if inline || device == .mac { Text(title).font(.headline) }
                Spacer()
                toolbarButtons("trailingToolbar")
            }.frame(minHeight: 36).padding(.horizontal, 12)
            if !inline && device != .mac { Text(title).font(.largeTitle.bold()).padding(.horizontal, 16).padding(.bottom, 8) }
            Divider()
            VStack(alignment: .leading, spacing: spacing) { children }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        #endif
    }

    private func toolbarButtons(_ key: String) -> some View {
        ForEach(Array(node.toolbar(key).enumerated()), id: \.offset) { _, item in
            Button { runtime.run((try? DesignMock.toolbarActions(item)) ?? []) } label: {
                if let symbol = item["symbol"]?.stringValue { Image(systemName: symbol) } else { Text(item["title"]?.stringValue ?? "") }
            }.accessibilityLabel(item["title"]?.stringValue ?? "")
        }
    }

    @ViewBuilder private var split: some View {
        if let first = node.children.first, let detail = node.children.dropFirst().first {
            if device == .iPhone {
                #if os(iOS)
                VStack(alignment: .leading) {
                    child(first)
                    NavigationLink(detail.label) { child(detail) }
                }
                #else
                VStack(alignment: .leading) {
                    Button(compactDetail ? "Back" : detail.label, systemImage: compactDetail ? "chevron.left" : "chevron.right") { compactDetail.toggle() }
                    child(compactDetail ? detail : first)
                }
                #endif
            } else {
                #if os(iOS)
                NavigationSplitView { child(first) } detail: { child(detail) }
                #else
                HStack(spacing: 0) {
                    child(first).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    Divider()
                    child(detail).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
                #endif
            }
        } else { VStack { children } }
    }

    @ViewBuilder private func tabContent(_ id: String) -> some View {
        if !ancestry.contains(id), let screen = runtime.mock.screen(id) {
            DesignNodeView(node: screen.root, runtime: runtime, ancestry: ancestry.union([id]), depth: depth + 1)
        }
    }

    @ViewBuilder private var tabs: some View {
        let items = node.tabs
        let selection = Binding(get: { runtime.selectedTab(node) ?? "" }, set: { runtime.selectTab($0, in: node) })
        #if os(iOS)
        TabView(selection: selection) {
            ForEach(items, id: \.self) { item in
                let id = item["screenID"]?.stringValue ?? ""
                Tab(item["title"]?.stringValue ?? id, systemImage: item["symbol"]?.stringValue ?? "circle", value: id) {
                    NavigationStack { tabContent(id) }
                }
            }
        }
        #else
        if device == .mac {
            VStack(spacing: 0) {
                Picker("Tabs", selection: selection) {
                    ForEach(items, id: \.self) { item in
                        let id = item["screenID"]?.stringValue ?? ""
                        Text(item["title"]?.stringValue ?? id).tag(id)
                    }
                }.labelsHidden().pickerStyle(.segmented).fixedSize().padding(8)
                tabContent(selection.wrappedValue).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        } else { quickTabs(items, selection: selection) }
        #endif
    }

    #if os(macOS)
    private func quickTabs(_ items: [JSONValue], selection: Binding<String>) -> some View {
        VStack(spacing: 0) {
            tabContent(selection.wrappedValue).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            Divider()
            HStack {
                ForEach(items, id: \.self) { item in
                    let id = item["screenID"]?.stringValue ?? ""
                    Button { selection.wrappedValue = id } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item["symbol"]?.stringValue ?? "circle")
                            Text(item["title"]?.stringValue ?? id).font(.caption)
                        }.frame(maxWidth: .infinity)
                    }.buttonStyle(.plain).foregroundStyle(id == selection.wrappedValue ? Color.accentColor : .secondary)
                }
            }.padding(8).background(.bar)
        }
    }
    #endif
}

private func designColor(_ name: String?) -> Color {
    switch name {
    case "red": .red; case "orange": .orange; case "yellow": .yellow; case "green": .green; case "blue": .blue
    case "purple": .purple; case "pink": .pink; case "secondary": .secondary; case "primary": .primary
    case "background": Color(.init(gray: 0.5, alpha: 0.12)); default: .accentColor
    }
}

