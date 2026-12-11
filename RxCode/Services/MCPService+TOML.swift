import Foundation

extension MCPService {
    func tomlString(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\n")
        return "\"\(escaped)\""
    }

    func tomlArray(_ values: [String]) -> String {
        "[\(values.map(tomlString).joined(separator: ","))]"
    }
}
