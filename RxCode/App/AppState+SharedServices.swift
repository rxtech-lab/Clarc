import Foundation
import RxAuthSwift
import RxCodeCore

extension AppState {
    var workspaceRegistry: WorkspaceRegistry { core.workspaceRegistry }
    var metaStore: SessionMetaStore { core.metaStore }
    var cliStore: CLISessionStore { core.cliStore }
    var claude: ClaudeService { core.claude }

    /// Single source of truth for sign-in status. Reads through to the
    /// shared `OAuthManager`, so every UI surface (toolbar sheet, settings
    /// tab, sidebar) stays in sync regardless of which one triggered the
    /// state change. `OAuthManager` is `@Observable`, so SwiftUI tracks
    /// these reads transitively.
    var isSignedIn: Bool { rxAuth.manager.authState == .authenticated }
    var rxUser: User? { rxAuth.manager.currentUser }

    var latestRateLimitUsage: RateLimitUsage? { cachedRateLimitUsage(for: .claudeCode) }
    var latestCodexRateLimitUsage: RateLimitUsage? { cachedRateLimitUsage(for: .codex) }
    var desktopClaudeUsageDate: Date? { core.accountRateLimits[.claudeCode]?.measuredAt }
    var desktopCodexUsageDate: Date? { core.accountRateLimits[.codex]?.measuredAt }
}
