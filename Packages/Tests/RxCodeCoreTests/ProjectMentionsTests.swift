import Foundation
import Testing
@testable import RxCodeCore

@Suite("Project @ mentions")
struct ProjectMentionsTests {
    @Test("Cloud search can start before candidates arrive and stops after a selected chip")
    func remoteSearchWithSpaces() throws {
        let draft = "Open @Cloud Work"
        let active = try #require(ProjectMentionMatcher.activeMention(
            in: draft, cursorUTF16Offset: draft.utf16.count, searchesRemotely: true
        ))
        #expect(active.query == "Cloud Work")
        let candidate = ProjectMentionCandidate(id: "cloud", name: "Cloud Workspace", scope: .flowcyAccount)
        let selection = ProjectMentionMatcher.applySelection(candidate, in: draft, activeMention: active, existingSelections: [])
        let continued = selection.text + "please"
        #expect(ProjectMentionMatcher.activeMention(
            in: continued, cursorUTF16Offset: continued.utf16.count,
            selectedMentions: selection.selections, searchesRemotely: true
        ) == nil)
        let email = "me@example.com"
        #expect(ProjectMentionMatcher.activeMention(
            in: email, cursorUTF16Offset: email.utf16.count, searchesRemotely: true
        ) == nil)
    }

    private func makeCandidates() -> [ProjectMentionCandidate] {
        [
            ProjectMentionCandidate(
                id: "11111111-1111-1111-1111-111111111111",
                name: "Alpha",
                detail: "/Users/dev/work/Alpha",
                scope: .macWorkspace,
                scopeID: "mac-a"
            ),
            ProjectMentionCandidate(
                id: "22222222-2222-2222-2222-222222222222",
                name: "Alpha",
                detail: "/Users/dev/personal/Alpha",
                scope: .macWorkspace,
                scopeID: "mac-a"
            ),
            ProjectMentionCandidate(
                id: "33333333-3333-3333-3333-333333333333",
                name: "My Mobile App",
                detail: "/Users/dev/My Mobile App",
                scope: .macWorkspace,
                scopeID: "mac-a"
            ),
            ProjectMentionCandidate(
                id: "44444444-4444-4444-4444-444444444444",
                name: "Beta Service",
                detail: "/Users/dev/Beta Service",
                scope: .macWorkspace,
                scopeID: "mac-a"
            ),
        ]
    }

    @Test("Duplicate project names get disambiguating details")
    func duplicateDisambiguation() {
        let candidates = makeCandidates()
        let details = ProjectMentionCandidate.displayDetails(for: candidates)
        #expect(details["11111111-1111-1111-1111-111111111111"] == "/Users/dev/work/Alpha")
        #expect(details["22222222-2222-2222-2222-222222222222"] == "/Users/dev/personal/Alpha")
    }

    @Test("Active mention ignores email addresses and preserves words with spaces")
    func emailAndSpaceMatching() {
        let candidates = makeCandidates()
        let email = "Send report to user@example.com please"
        let emailCursor = (email as NSString).range(of: "example").upperBound
        #expect(ProjectMentionMatcher.activeMention(in: email, cursorUTF16Offset: emailCursor, candidates: candidates) == nil)

        let spaced = "Check @My Mob"
        let mention = ProjectMentionMatcher.activeMention(
            in: spaced,
            cursorUTF16Offset: (spaced as NSString).length,
            candidates: candidates
        )
        #expect(mention?.query == "My Mob")

        let matches = ProjectMentionMatcher.matchingCandidates(
            for: mention?.query ?? "",
            in: candidates
        )
        #expect(matches.map(\.name) == ["My Mobile App"])
    }

    @Test("Mid-sentence second mention replaces only the active mention and places cursor after it")
    func midSentenceReplacementAndMultipleMentions() throws {
        let candidates = makeCandidates()
        let initial = "Compare @Alpha with @Be today"
        let cursor = (initial as NSString).range(of: "@Be").upperBound
        let active = try #require(
            ProjectMentionMatcher.activeMention(in: initial, cursorUTF16Offset: cursor, candidates: candidates)
        )
        #expect(active.query == "Be")

        let beta = try #require(candidates.first { $0.name == "Beta Service" })
        let alpha = try #require(candidates.first { $0.id == "11111111-1111-1111-1111-111111111111" })

        let existingSelections = [ProjectMentionSelection(
            id: alpha.id,
            name: alpha.name,
            scope: alpha.scope,
            scopeID: alpha.scopeID,
            detail: alpha.detail,
            utf16Location: (initial as NSString).range(of: "@Alpha").location
        )]
        let result = ProjectMentionMatcher.applySelection(
            beta,
            in: initial,
            activeMention: active,
            existingSelections: existingSelections
        )
        #expect(result.text == "Compare @Alpha with @Beta Service today")
        #expect(result.selections.map(\.id) == [alpha.id, beta.id])

        // Cursor sits right after "@Beta Service " before "today".
        let afterToken = (result.text as NSString).substring(from: result.cursorUTF16Offset)
        #expect(afterToken == "today")
    }

    @Test("Editing away a mention clears its project ID while keeping surviving ones")
    func editAwayClearsSelection() throws {
        let candidates = makeCandidates()
        let alpha = try #require(candidates.first { $0.id == "11111111-1111-1111-1111-111111111111" })
        let mobile = try #require(candidates.first { $0.name == "My Mobile App" })

        let selections = [
            ProjectMentionSelection(id: alpha.id, name: alpha.name, scope: alpha.scope, scopeID: alpha.scopeID),
            ProjectMentionSelection(id: mobile.id, name: mobile.name, scope: mobile.scope, scopeID: mobile.scopeID),
        ]
        let editedText = "Only check @My Mobile App and @mcp-server"
        let reconciled = ProjectMentionMatcher.reconcileSelections(selections, in: editedText)
        #expect(reconciled.map(\.id) == [mobile.id])
    }

    @Test("Scoped lookup rejects IDs from a different workspace or account")
    func scopedLookupIsolation() {
        let macCandidates = makeCandidates()
        let lookup = ScopedProjectLookup(scope: .macWorkspace, scopeID: "mac-a", candidates: macCandidates)
        #expect(lookup.project(id: "11111111-1111-1111-1111-111111111111") != nil)
        #expect(lookup.project(id: "11111111-1111-1111-1111-111111111111", expectedScope: .macWorkspace, expectedScopeID: "mac-b") == nil)
        #expect(lookup.project(id: "99999999-9999-9999-9999-999999999999") == nil)

        let foreign = ProjectMentionCandidate(
            id: "55555555-5555-5555-5555-555555555555",
            name: "Foreign",
            detail: "Other account",
            scope: .flowcyAccount,
            scopeID: "account-b"
        )
        let mixed = ScopedProjectLookup(scope: .flowcyAccount, scopeID: "account-a", candidates: [foreign])
        #expect(mixed.project(id: foreign.id, expectedScope: .flowcyAccount, expectedScopeID: "account-b") == nil)
    }
}
