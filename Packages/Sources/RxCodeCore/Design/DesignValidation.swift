import Foundation

public struct DesignFormatError: LocalizedError, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

extension DesignMock {
    public func validate() -> [DesignIssue] {
        var issues: [DesignIssue] = []
        let ids = Set(screens.map(\.id))
        func error(_ message: String) { issues.append(.init(severity: .error, screenID: nil, nodeID: nil, message: message)) }
        if schemaVersion != 1 { error("Unsupported design schema version \(schemaVersion).") }
        if screens.isEmpty || screens.count > Self.screenLimit { error("A design must contain 1–12 screens.") }
        if ids.count != screens.count || ids.contains("") { error("Screen IDs must be unique and nonempty.") }
        if !ids.contains(startScreenID) { error("Missing start screen \(startScreenID).") }
        var visited = Set<String>()
        for screen in screens {
            issues += Self.issues(in: screen, screenIDs: ids, stateKeys: Set(initialState.keys), visited: &visited)
        }
        return issues
    }

    public static func issues(in screen: Screen, screenIDs: Set<String>, stateKeys: Set<String>, visited: inout Set<String>) -> [DesignIssue] {
        var result: [DesignIssue] = []
        var count = 0
        func visit(_ node: Node, depth: Int) {
            func report(_ message: String, _ severity: DesignIssue.Severity = .error) {
                result.append(.init(severity: severity, screenID: screen.id, nodeID: node.id, message: message))
            }
            func link(_ id: String?) {
                if !screenIDs.contains(id ?? "") { report("Missing screen \(id ?? "(unspecified)") referenced by \(node.id).") }
            }
            func state(_ key: String) {
                if !stateKeys.contains(key) { report("Unknown state key \(key) on \(node.id).") }
            }
            count += 1
            guard depth <= depthLimit else { report("Nesting exceeds 16 levels on \(screen.id)."); return }
            if node.id.isEmpty || !visited.insert(node.id).inserted { report("Empty or duplicate node ID '\(node.id)'.") }
            if case .unsupported(let name) = node.kind { report("\(name) (not mockable)", .warning) }
            if let condition = node.visibleWhen { state(condition.key) }
            if let key = node.stateKey { state(key) }
            if node.kind == .tabView { for tab in node.tabs { link(tab["screenID"]?.stringValue) } }
            var actions = node.actions
            for button in node.toolbar("leadingToolbar") + node.toolbar("trailingToolbar") {
                do { actions += try toolbarActions(button) } catch { report("Invalid toolbar action on \(node.id).") }
            }
            for action in actions {
                switch action {
                case .navigate(let id), .presentSheet(let id, _): link(id)
                case .setState(let key, _), .toggleState(let key): state(key)
                case .dismiss, .back: break
                }
            }
            for child in node.children { visit(child, depth: depth + 1) }
        }
        visit(screen.root, depth: 1)
        if count > nodeLimit {
            result.append(.init(severity: .error, screenID: screen.id, nodeID: nil, message: "Screen \(screen.id) exceeds 64 nodes."))
        }
        return result
    }

    /// Inspect the untyped document before recursively constructing Nodes or JSONValues.
    public static func preflight(_ data: Data, byteLimit: Int) throws {
        guard data.count <= byteLimit else { throw DesignFormatError("JSON exceeds \(byteLimit) UTF-8 bytes.") }
        var depth = 0, quoted = false, escaped = false
        for byte in data {
            if escaped { escaped = false; continue }
            if quoted && byte == 92 { escaped = true; continue }
            if byte == 34 { quoted.toggle(); continue }
            guard !quoted else { continue }
            if byte == 123 || byte == 91 { depth += 1 }
            if byte == 125 || byte == 93 { depth -= 1 }
            guard depth <= depthLimit * 2 + 12 else { throw DesignFormatError("JSON nesting exceeds the design limit.") }
        }
        let json = try JSONSerialization.jsonObject(with: data)
        func check(_ value: Any?, depth: Int, count: inout Int) throws {
            guard let node = value as? [String: Any] else { return }
            count += 1
            guard depth <= depthLimit else { throw DesignFormatError("Nesting exceeds 16 levels.") }
            guard count <= nodeLimit else { throw DesignFormatError("A screen exceeds 64 nodes.") }
            for child in node["children"] as? [Any] ?? [] { try check(child, depth: depth + 1, count: &count) }
        }
        if let object = json as? [String: Any] {
            let screens = object["screens"] as? [[String: Any]] ?? [object]
            guard screens.count <= screenLimit else { throw DesignFormatError("A design exceeds 12 screens.") }
            for screen in screens {
                var count = 0
                try check(screen["root"], depth: 1, count: &count)
            }
        }
    }

    public static func load(_ data: Data) throws -> Self {
        // Encoded versions include default arrays omitted in compact agent replies.
        try preflight(data, byteLimit: replyByteLimit * (screenLimit + 1) * 4)
        let mock = try JSONDecoder().decode(Self.self, from: data)
        if let issue = mock.validate().first(where: { $0.severity == .error }) { throw DesignFormatError(issue.message) }
        return mock
    }
}

