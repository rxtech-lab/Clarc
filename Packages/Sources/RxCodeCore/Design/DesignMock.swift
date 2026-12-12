import Foundation

public struct DesignMock: Codable, Equatable, Sendable {
    public static let replyByteLimit = 8 * 1024
    public static let screenLimit = 12
    public static let nodeLimit = 64
    public static let depthLimit = 16

    public var schemaVersion: Int
    public var title: String
    public var startScreenID: String
    public var screens: [Screen]
    public var initialState: [String: JSONValue]

    public init(schemaVersion: Int = 1, title: String, startScreenID: String, screens: [Screen], initialState: [String: JSONValue] = [:]) {
        self.schemaVersion = schemaVersion
        self.title = title
        self.startScreenID = startScreenID
        self.screens = screens
        self.initialState = initialState
    }

    public struct Screen: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let name: String
        public var root: Node

        public init(id: String, name: String, root: Node) {
            self.id = id
            self.name = name
            self.root = root
        }
    }

    public enum Kind: Equatable, Sendable, Codable {
        case vstack, hstack, zstack, scroll, list, section, grid, navigationStack, navigationSplitView, tabView
        case text, image, button, toggle, textField, picker, slider, spacer, divider, shape
        case unsupported(String)

        public var name: String {
            if case .unsupported(let name) = self { return name }
            return String(describing: self)
        }

        public init(_ name: String) {
            let known: [Self] = [.vstack, .hstack, .zstack, .scroll, .list, .section, .grid, .navigationStack,
                                 .navigationSplitView, .tabView, .text, .image, .button, .toggle, .textField,
                                 .picker, .slider, .spacer, .divider, .shape]
            self = known.first { $0.name == name } ?? .unsupported(name)
        }

        public init(from decoder: Decoder) throws { self.init(try decoder.singleValueContainer().decode(String.self)) }
        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(name)
        }

        public var isContainer: Bool {
            switch self {
            case .vstack, .hstack, .zstack, .scroll, .list, .section, .grid, .navigationStack, .navigationSplitView, .tabView: true
            default: false
            }
        }
    }

    public struct Node: Codable, Equatable, Identifiable, Sendable {
        public let id: String
        public let kind: Kind
        public var props: [String: JSONValue]
        public var modifiers: [Modifier]
        public var children: [Node]
        public var actions: [Action]
        public var visibleWhen: Condition?

        public init(id: String, kind: Kind, props: [String: JSONValue] = [:], modifiers: [Modifier] = [],
                    children: [Node] = [], actions: [Action] = [], visibleWhen: Condition? = nil) {
            self.id = id
            self.kind = kind
            self.props = props
            self.modifiers = modifiers
            self.children = children
            self.actions = actions
            self.visibleWhen = visibleWhen
        }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            self.init(id: try c.decode(String.self, forKey: .id), kind: try c.decode(Kind.self, forKey: .kind),
                      props: try c.decodeIfPresent([String: JSONValue].self, forKey: .props) ?? [:],
                      modifiers: try c.decodeIfPresent([Modifier].self, forKey: .modifiers) ?? [],
                      children: try c.decodeIfPresent([Node].self, forKey: .children) ?? [],
                      actions: try c.decodeIfPresent([Action].self, forKey: .actions) ?? [],
                      visibleWhen: try c.decodeIfPresent(Condition.self, forKey: .visibleWhen))
        }

        public var label: String {
            for key in ["label", "text", "navTitle", "title", "placeholder", "symbol"] {
                if let value = props[key]?.stringValue { return value }
            }
            return kind.name
        }

        public var stateKey: String? { props["stateKey"]?.stringValue }
        public var tabs: [JSONValue] { props["tabs"]?.arrayValue ?? [] }
        public func toolbar(_ key: String) -> [JSONValue] { props[key]?.arrayValue ?? [] }

        public func node(id: String) -> Node? {
            if self.id == id { return self }
            for child in children {
                if let match = child.node(id: id) { return match }
            }
            return nil
        }
    }

    public struct Modifier: Codable, Equatable, Sendable {
        public var name: String
        public var value: JSONValue
    }

    public struct Condition: Codable, Equatable, Sendable {
        public var key: String
        public var equals: JSONValue
    }

    public enum Detent: String, Codable, Sendable { case medium, large }

    public enum Action: Codable, Equatable, Sendable {
        case navigate(String), back, presentSheet(String, detent: Detent), dismiss, setState(String, JSONValue), toggleState(String)

        private enum Key: String, CodingKey { case type, screenID, detent, key, value }
        private enum Operation: String, Codable { case navigate, back, presentSheet, dismiss, setState, toggleState }

        public init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: Key.self)
            switch try c.decode(Operation.self, forKey: .type) {
            case .navigate: self = .navigate(try c.decode(String.self, forKey: .screenID))
            case .back: self = .back
            case .presentSheet: self = .presentSheet(try c.decode(String.self, forKey: .screenID), detent: try c.decode(Detent.self, forKey: .detent))
            case .dismiss: self = .dismiss
            case .setState: self = .setState(try c.decode(String.self, forKey: .key), try c.decode(JSONValue.self, forKey: .value))
            case .toggleState: self = .toggleState(try c.decode(String.self, forKey: .key))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.container(keyedBy: Key.self)
            let operation: Operation
            switch self {
            case .navigate(let screen): operation = .navigate; try c.encode(screen, forKey: .screenID)
            case .back: operation = .back
            case .presentSheet(let screen, let detent):
                operation = .presentSheet
                try c.encode(screen, forKey: .screenID)
                try c.encode(detent, forKey: .detent)
            case .dismiss: operation = .dismiss
            case .setState(let key, let value):
                operation = .setState
                try c.encode(key, forKey: .key)
                try c.encode(value, forKey: .value)
            case .toggleState(let key): operation = .toggleState; try c.encode(key, forKey: .key)
            }
            try c.encode(operation, forKey: .type)
        }
    }

    public func screen(_ id: String) -> Screen? { screens.first { $0.id == id } }
    public func screen(containing nodeID: String) -> Screen? { screens.first { $0.root.node(id: nodeID) != nil } }

    public static func toolbarActions(_ button: JSONValue) throws -> [Action] {
        try JSONDecoder().decode([Action].self, from: JSONEncoder().encode(button["actions"] ?? []))
    }
}

public struct DesignIssue: Codable, Equatable, Hashable, Identifiable, Sendable {
    public enum Severity: String, Codable, Sendable { case error, warning }
    public let severity: Severity
    public let screenID: String?
    public let nodeID: String?
    public let message: String
    public var id: String { [screenID ?? "", nodeID ?? "", message].joined(separator: "\n") }
}

public struct DesignComment: Identifiable, Equatable, Codable, Sendable {
    public enum Source: String, Codable, Sendable { case canvas, tree, simulator, web }
    public enum Status: String, Codable, Sendable { case open, sent, resolved, orphaned }
    public var id: UUID
    public var planID: UUID
    public var versionID: UUID
    public var screenID: String
    public var nodeID: String
    public var nodeLabel: String
    public var text: String
    public var source: Source
    public var status: Status
    public var originVersionNumber: Int?
    public var originPagePath: String?
    public var originPageName: String?

    public init(
        id: UUID = UUID(),
        planID: UUID,
        versionID: UUID,
        screenID: String,
        nodeID: String,
        nodeLabel: String,
        text: String,
        source: Source = .canvas,
        status: Status = .open,
        originVersionNumber: Int? = nil,
        originPagePath: String? = nil,
        originPageName: String? = nil
    ) {
        self.id = id
        self.planID = planID
        self.versionID = versionID
        self.screenID = screenID
        self.nodeID = nodeID
        self.nodeLabel = nodeLabel
        self.text = text
        self.source = source
        self.status = status
        self.originVersionNumber = originVersionNumber
        self.originPagePath = originPagePath
        self.originPageName = originPageName
    }

    /// Formatted origin context for Web comments, e.g. "v1 · /pricing".
    public var webOriginSummary: String? {
        guard source == .web || originVersionNumber != nil || originPagePath != nil else { return nil }
        var parts: [String] = []
        if let version = originVersionNumber { parts.append("v\(version)") }
        if let name = originPageName, !name.isEmpty, let path = originPagePath, !path.isEmpty {
            parts.append("\(name) (\(path))")
        } else if let path = originPagePath, !path.isEmpty {
            parts.append(path)
        } else if !screenID.isEmpty {
            parts.append(screenID)
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

extension DesignMock {
    public static func carryForward(comments: [DesignComment], to mock: Self) -> [DesignComment] {
        comments.map { original in
            var comment = original
            if let screen = mock.screen(containing: original.nodeID), let node = screen.root.node(id: original.nodeID) {
                comment.screenID = screen.id
                comment.nodeLabel = node.label
                if comment.status == .orphaned { comment.status = .open }
            } else {
                comment.status = .orphaned
            }
            return comment
        }
    }
}
