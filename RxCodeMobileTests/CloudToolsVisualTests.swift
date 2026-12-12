import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest

@MainActor
final class CloudToolsVisualTests: XCTestCase {
    func testMarketplace() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ToolFixture.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let api = CloudAgentClient(baseURL: URL(string: "https://tools.example")!, session: session) { _ in "fixture" }
        let agent = try JSONDecoder().decode(CloudAgentContact.self, from: Data("""
            {"id":"a","name":"Researcher","slug":"researcher","instructions":"","status":"active",
             "tag":"Research","initials":"R","avatarStatus":"none","flowcyToolsEnabled":true}
            """.utf8))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack {
            CloudToolsMarketplace(agent: agent, api: api)
        })
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(650))
        let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
            window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = "iPhone Cloud Tools"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

private final class ToolFixture: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url else { return }
        let body = switch url.lastPathComponent {
        case "mcp-marketplace":
            """
            {"items":[
              {"id":"notes","slug":"notes","title":"Notion","category":"Productivity","transport":"http","authType":"oauth"},
              {"id":"design","slug":"design","title":"Figma","category":"Design","transport":"http","authType":"oauth"},
              {"id":"code","slug":"code","title":"GitHub","category":"Developer Tools","transport":"http","authType":"bearer"}]}
            """
        case "mcp-connections":
            """
            {"connections":[{"id":"docs","marketplaceEntryId":"documents","label":"Team documents",
            "status":"connected","discoveredTools":[{"name":"search"},{"name":"read"},{"name":"list"}]}]}
            """
        default:
            """
            {"grants":[{"grant":{"agentId":"a","connectionId":"docs","enabled":true},
            "entry":{"id":"documents","slug":"documents","title":"Documents"},
            "connection":{"id":"docs","label":"Team documents","status":"connected"}}]}
            """
        }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!,
                            cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
