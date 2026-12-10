import Foundation
import Testing
@testable import RxCodeCore

struct ThreadDeepLinkTests {
    @Test func markdownLinkRoundTripsAnOpaqueSessionID() throws {
        let target = ThreadDeepLink(sessionID: "acp/session #(build)?id=a&name=你好", projectID: UUID())
        let markdown = "[Review approval](\(target.url.absoluteString))"
        let text = try AttributedString(markdown: markdown)

        #expect(text.runs.compactMap(\.link).compactMap(ThreadDeepLink.init) == [target])
    }

    @Test func rejectsMissingAmbiguousAndUnrelatedRoutes() {
        let project = UUID().uuidString
        let urls = [
            "rxcode://thread/open?projectId=\(project)",
            "rxcode://thread/open?sessionId=&projectId=\(project)",
            "rxcode://thread/open?sessionId=a&sessionId=b&projectId=\(project)",
            "rxcode://thread/open?sessionId=a&projectId=invalid",
            "rxcode://thread/approve?sessionId=a&projectId=\(project)",
            "https://thread/open?sessionId=a&projectId=\(project)",
        ]
        for url in urls {
            #expect(URL(string: url).flatMap(ThreadDeepLink.init) == nil)
        }
    }
}
