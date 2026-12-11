import Foundation

/// Editor-facing features an agent backend may natively support. A backend
/// that lacks a capability gets it polyfilled via the IDE-side MCP server
/// (Phase 2+) so the user-visible behavior is uniform across providers.
public enum BackendCapability: String, Sendable, Hashable, CaseIterable, Codable {
    case askUserQuestion
    case todos
    case planMode
    case fileEdit
    case getUsage
    case customSlashCommands
    case attachments
    case hooks
    case mcpServers
    case skills
    /// Native documentation search. No backend declares this yet, so the
    /// `ide__search_docs` polyfill is exposed to every agent (it calls
    /// github-pm's docs API). A backend that ships its own docs search can
    /// declare this to suppress the polyfill.
    case docsSearch
}

public typealias CapabilitySet = Set<BackendCapability>

public extension AgentProvider {
    /// Compile-time defaults. Phase 1 ships with these; backends may later
    /// override at runtime via `AgentBackend.capabilities(for:)` once handshake
    /// negotiation lands (Phase 2+).
    var staticCapabilities: CapabilitySet {
        switch self {
        case .claudeCode:
            return [
                .askUserQuestion, .todos, .planMode, .fileEdit, .hooks,
                .mcpServers, .skills, .attachments, .customSlashCommands, .getUsage,
            ]
        case .codex:
            return [
                .askUserQuestion, .todos, .planMode, .fileEdit,
                .mcpServers, .skills, .attachments, .getUsage,
            ]
        case .antigravity:
            return [
                .planMode, .fileEdit, .skills, .attachments, .getUsage,
            ]
        case .acp:
            return [
                .planMode, .fileEdit, .mcpServers, .skills, .attachments, .getUsage,
            ]
        case .flowcy:
            return [.fileEdit]
        case .localAgent:
            // The harness ships its own todowrite, question and plan-mode
            // handling; usage comes from the local server, so there is no
            // account quota to fetch.
            return [.askUserQuestion, .todos, .planMode, .fileEdit, .mcpServers, .attachments]
        }
    }
}
