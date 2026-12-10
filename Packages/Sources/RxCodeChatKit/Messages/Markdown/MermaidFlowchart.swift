import Foundation

/// The planning prompt asks for a top-down path. Reject other graphs as a whole
/// so that unsupported edges are never silently omitted from a plan.
struct MermaidFlowchart {
    struct Node {
        let label: String
        let declaration: String
    }

    let steps: [Node]

    init?(_ code: String) {
        let lines = code.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("%%") }
        guard let header = lines.first,
              ["flowchart TD", "flowchart TB", "graph TD", "graph TB"].contains(header) else { return nil }

        var nodes: [String: Node] = [:]
        var successors: [String: String] = [:]
        var destinations = Set<String>()
        var ids = Set<String>()
        for line in lines.dropFirst() {
            var previous: String?
            for token in line.components(separatedBy: "-->") {
                let declaration = token.trimmingCharacters(in: .whitespaces)
                guard let match = declaration.wholeMatch(of: #/([A-Za-z_][A-Za-z0-9_]*)(?:\[(?:"([^"\n]+)"|([^\[\]"\n]+))\])?/#) else { return nil }
                let id = String(match.1)
                ids.insert(id)
                if let value = match.2 ?? match.3 {
                    let label = value.trimmingCharacters(in: .whitespaces)
                    guard !label.isEmpty, nodes[id].map({ $0.label == label }) ?? true else { return nil }
                    nodes[id] = Node(label: label, declaration: declaration)
                }
                if let previous {
                    guard successors[previous] == nil, destinations.insert(id).inserted else { return nil }
                    successors[previous] = id
                }
                previous = id
            }
        }
        let roots = ids.subtracting(destinations)
        guard ids.count >= 2, roots.count == 1 else { return nil }
        var next = roots.first
        var ordered: [Node] = []
        while let id = next {
            ordered.append(nodes[id] ?? Node(label: id, declaration: id))
            next = successors[id]
        }
        guard ordered.count == ids.count else { return nil }
        steps = ordered
    }
}
