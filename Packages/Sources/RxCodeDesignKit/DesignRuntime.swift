import Observation
import RxCodeCore
import SwiftUI

@MainActor @Observable
public final class DesignRuntime {
    public struct Sheet: Identifiable, Equatable {
        public let id: String
        public let detent: DesignMock.Detent
    }

    public let mock: DesignMock
    public private(set) var state: [String: JSONValue]
    public private(set) var baseScreenID: String
    public var path: [String] = []
    public var sheet: Sheet?
    public var sheetPath: [String] = []
    public private(set) var selectedTabs: [String: String] = [:]

    public init(_ mock: DesignMock) {
        self.mock = mock
        state = mock.initialState
        baseScreenID = mock.startScreenID
    }

    public var screenID: String { path.last ?? baseScreenID }
    public var visibleScreenID: String {
        var id = sheetPath.last ?? sheet?.id ?? screenID
        var seen = Set<String>()
        while seen.insert(id).inserted, let node = mock.screen(id)?.root, node.kind == .tabView,
              let tab = selectedTab(node), !seen.contains(tab) { id = tab }
        return id
    }

    public func selectedTab(_ node: DesignMock.Node) -> String? {
        selectedTabs[node.id] ?? node.tabs.first?["screenID"]?.stringValue
    }

    public func selectTab(_ id: String, in node: DesignMock.Node) { selectedTabs[node.id] = id }

    public func show(_ id: String) {
        guard mock.screen(id) != nil else { return }
        sheet = nil
        sheetPath = []
        path = []
        baseScreenID = id
    }

    public func run(_ actions: [DesignMock.Action]) {
        for action in actions {
            switch action {
            case .navigate(let id):
                guard mock.screen(id) != nil else { continue }
                if sheet != nil { sheetPath.append(id) } else { path.append(id) }
            case .back:
                if sheet != nil {
                    if !sheetPath.isEmpty { sheetPath.removeLast() }
                } else if !path.isEmpty { path.removeLast() }
            case .presentSheet(let id, let detent):
                guard mock.screen(id) != nil else { continue }
                sheetPath = []
                sheet = Sheet(id: id, detent: detent)
            case .dismiss:
                sheet = nil
                sheetPath = []
            case .setState(let key, let value):
                if state[key] != nil { state[key] = value }
            case .toggleState(let key):
                if let value = state[key]?.boolValue { state[key] = .bool(!value) }
            }
        }
    }
}

public enum DesignDevice: String, CaseIterable, Identifiable, Sendable {
    case mac, iPhone, iPad, foldable
    public var id: Self { self }
    public var name: String {
        switch self { case .mac: "Mac"; case .iPhone: "iPhone"; case .iPad: "iPad"; case .foldable: "iPhone Duo" }
    }
    public var size: CGSize {
        switch self {
        case .mac: CGSize(width: 1024, height: 700)
        case .iPhone: CGSize(width: 393, height: 852)
        case .iPad: CGSize(width: 834, height: 1112)
        case .foldable: CGSize(width: 786, height: 820)
        }
    }
}

public extension EnvironmentValues {
    @Entry var designDevice: DesignDevice = .iPhone
}

public enum DesignInteraction: String, CaseIterable, Sendable { case select, interact }

