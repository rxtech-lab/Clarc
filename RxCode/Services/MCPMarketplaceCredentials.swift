import Foundation
import RxCodeCore

extension MCPServerRecord {
    /// Resolve the saved credentials only when opening a connection.
    nonisolated func applyingMarketplaceCredentials(_ values: [String: String]) throws -> Self {
        var record = self
        for field in marketplace?.fields ?? [] {
            guard let raw = values[field.id], !raw.isEmpty else {
                if field.required {
                    throw MCPOAuthService.AuthError.invalid("Complete Authentication to use this MCP server.")
                }
                continue
            }
            let value = (field.prefix ?? "") + raw
            switch field.target {
            case .header:
                let headerName = CharacterSet(charactersIn: "!#$%&'*+-.^_`|~0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz")
                guard !field.key.isEmpty, field.key.unicodeScalars.allSatisfy(headerName.contains),
                      value.rangeOfCharacter(from: .controlCharacters) == nil else {
                    throw MCPService.MCPError.probeFailed("Invalid MCP authentication header.")
                }
                record.headers = record.headers.filter { $0.key.caseInsensitiveCompare(field.key) != .orderedSame }
                record.headers[field.key] = value
            case .env:
                guard !field.key.contains("="), !field.key.contains("\\0"), !value.contains("\\0") else {
                    throw MCPService.MCPError.probeFailed("Invalid MCP authentication environment variable.")
                }
                record.env[field.key] = value
            case .arg:
                guard !value.contains("\\0") else {
                    throw MCPService.MCPError.probeFailed("Invalid MCP authentication argument.")
                }
                record.args.append(contentsOf: [field.key, value])
            case .query:
                guard let url = record.url, var components = URLComponents(string: url) else {
                    throw MCPService.MCPError.probeFailed("Invalid MCP authentication URL.")
                }
                var parameter = URLComponents()
                parameter.queryItems = [URLQueryItem(name: field.key, value: value)]
                guard let encoded = parameter.percentEncodedQuery else {
                    throw MCPService.MCPError.probeFailed("Invalid MCP authentication query parameter.")
                }
                let existing = (components.percentEncodedQuery ?? "").split(separator: "&").filter { pair in
                    pair.split(separator: "=", maxSplits: 1).first?.removingPercentEncoding != field.key
                }
                // Form-style query decoders treat an unescaped plus as a space.
                components.percentEncodedQuery = (existing.map(String.init) + [
                    encoded.replacingOccurrences(of: "+", with: "%2B")
                ]).joined(separator: "&")
                record.url = components.url?.absoluteString
            }
        }
        return record
    }
}
