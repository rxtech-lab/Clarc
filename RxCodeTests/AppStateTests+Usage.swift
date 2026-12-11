import RxCodeChatKit
import RxCodeCore
import SwiftUI
import XCTest
@testable import RxCode

extension AppStateTests {
    func testChatFooterSharesMenuBarUsageAcrossWorkspaces() async {
        let workspace = AppWorkspace(id: UUID().uuidString, name: "Second workspace", createdAt: .now, updatedAt: .now)
        let other = AppState(core: appState.core, workspace: workspace, persistence: persistence, startBackgroundServices: false)
        let bridge = ChatBridge()
        window.sessionAgentProvider = .claudeCode
        appState.setupChatBridge(bridge, for: window)
        XCTAssertNil(bridge.rateLimitUsage)

        let usage = RateLimitUsage(fiveHourPercent: 18, sevenDayPercent: 31,
                                   fiveHourResetsAt: nil, sevenDayResetsAt: nil)
        _ = await other.core.accountRateLimits.refresh(for: .claudeCode) { usage }
        XCTAssertEqual(bridge.rateLimitUsage, usage)
        XCTAssertEqual(other.cachedRateLimitUsage(for: .claudeCode), bridge.rateLimitUsage)

        // The Claude service returns no live reading in unit tests.
        let afterFailedRefresh = await other.rateLimitUsage(for: .claudeCode, forceRefresh: true)
        XCTAssertEqual(afterFailedRefresh, usage)
        XCTAssertEqual(appState.latestRateLimitUsage, bridge.rateLimitUsage)
        XCTAssertNil(other.cachedRateLimitUsage(for: .codex))
    }

    func testThreadUsageHidesMirroredFiveHourLimitsPerProvider() async throws {
        let threadID = UUID().uuidString
        let reset = Date.now
        for provider in [AgentProvider.codex, .claudeCode] {
            appState.threadStore.recordRateLimitTaskCost(RateLimitTaskCost(
                providerRaw: provider.rawValue, model: nil, projectId: nil, threadId: threadID, threadTitle: "",
                startedAt: reset, endedAt: reset, fiveHourDelta: nil, sevenDayDelta: 1, concurrentRuns: 0
            ))
        }
        let accounts = appState.core.accountRateLimits
        _ = await accounts.refresh(for: .claudeCode) {
            RateLimitUsage(fiveHourPercent: 42, sevenDayPercent: 42,
                           fiveHourResetsAt: reset, sevenDayResetsAt: reset.addingTimeInterval(86_400))
        }
        let usage = await appState.threadStoreReader.loadThreadRateLimitUsage(threadId: threadID)
        let host = NSHostingView(rootView: VStack {
            ThreadUsageChip(threadID: threadID, preferredProvider: .codex)
            ThreadUsagePopover(usage: usage)
        }.environment(appState))
        let panel = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 320, height: 480),
                             styleMask: [.borderless], backing: .buffered, defer: false)
        panel.contentView = host
        panel.orderBack(nil)
        defer { panel.orderOut(nil) }

        // SwiftUI creates the accessibility tree when the app first receives an accessibility query.
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(AXUIElementCreateApplication(getpid()), kAXRoleAttribute as CFString, &role)
        func elements() -> [AnyObject] {
            host.layoutSubtreeIfNeeded()
            return (host.accessibilityChildren() ?? []).map { $0 as AnyObject }
        }
        func checkChip(showsFiveHour: Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            var label = ""
            repeat {
                let button = elements().first { $0.accessibilityIdentifier?() == "thread-usage-footer" }
                label = button?.accessibilityLabel?() ?? ""
                if label.contains(BriefingRateLimitStatsView.formatDelta(1)), label.contains("5h") == showsFiveHour { break }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            XCTAssertTrue(label.contains("7d") && label.contains(BriefingRateLimitStatsView.formatDelta(1)), label)
            XCTAssertEqual(label.contains("5h"), showsFiveHour, label)
            if !showsFiveHour {
                XCTAssertFalse(label.contains("·") || label.contains("*"), label)
            }
        }
        try await checkChip(showsFiveHour: true)
        _ = await accounts.refresh(for: .codex) {
            RateLimitUsage(fiveHourPercent: 42, sevenDayPercent: 42,
                           fiveHourResetsAt: reset, sevenDayResetsAt: reset)
        }
        try await checkChip(showsFiveHour: false)

        let labels = elements().compactMap { node -> String? in
            guard node.accessibilityRole?() == .staticText else { return nil }
            return node.accessibilityValue?()
        }
        let weekly = String(localized: "Weekly limit")
        let expected = [AgentProvider.claudeCode.displayNameText, String(localized: "5-hour limit"),
                        String(localized: "Partial"), weekly, AgentProvider.codex.displayNameText, weekly]
        XCTAssertEqual(labels.filter { expected.contains($0) }, expected)
    }

    func testClaudeRateLimitServiceParsesControlResponseAndFetchesFromCLI() async throws {
        // 1. Live `get_usage` response shape with fractional ISO8601 and precise utilization.
        let livePayload = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {
          "subscription_type": "pro",
          "rate_limits_available": true,
          "rate_limits": {
            "five_hour": {
              "utilization": 12,
              "utilization_precise": 12.4,
              "resets_at": "2026-12-12T00:00:00.000000+00:00"
            },
            "seven_day": {
              "utilization": 29,
              "utilization_precise": 28.5,
              "resets_at": "2026-12-16T19:00:00.031313+00:00"
            }
          }
        }
        """#.utf8))
        let parsed = try XCTUnwrap(RateLimitService.parseUsage(from: livePayload))
        XCTAssertEqual(parsed.fiveHourPercent, 12.4, accuracy: 0.001)
        XCTAssertEqual(parsed.sevenDayPercent, 28.5, accuracy: 0.001)
        XCTAssertNotNil(parsed.fiveHourResetsAt)
        XCTAssertNotNil(parsed.sevenDayResetsAt)

        // 2. Unavailable limits (e.g. API key or signed out) return nil.
        let unavailablePayload = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {"rate_limits_available": false, "rate_limits": null}
        """#.utf8))
        XCTAssertNil(RateLimitService.parseUsage(from: unavailablePayload))

        // 3. Fallback to `limits` array when `five_hour`/`seven_day` objects are omitted.
        let limitsOnlyPayload = try JSONDecoder().decode(JSONValue.self, from: Data(#"""
        {
          "rate_limits_available": true,
          "rate_limits": {
            "limits": [
              {"kind": "session", "group": "session", "percent": 15, "percent_precise": 15.2, "resets_at": null},
              {"kind": "weekly_all", "group": "weekly", "percent": 40, "percent_precise": 39.8, "resets_at": "2026-12-16T19:00:00Z"}
            ]
          }
        }
        """#.utf8))
        let fromLimits = try XCTUnwrap(RateLimitService.parseUsage(from: limitsOnlyPayload))
        XCTAssertEqual(fromLimits.fiveHourPercent, 15.2, accuracy: 0.001)
        XCTAssertEqual(fromLimits.sevenDayPercent, 39.8, accuracy: 0.001)
        XCTAssertNil(fromLimits.fiveHourResetsAt)
        XCTAssertNotNil(fromLimits.sevenDayResetsAt)

        // 4. End-to-end handshake with mock `claude` CLI over stream-json control requests.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-usage-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let binary = dir.appendingPathComponent("claude")
        let script = #"""
        #!/usr/bin/python3
        import json, sys

        saw_init = False
        for line in sys.stdin:
            msg = json.loads(line)
            if msg.get("type") != "control_request":
                continue
            rid = msg["request_id"]
            subtype = (msg.get("request") or {}).get("subtype")
            if subtype == "initialize":
                saw_init = True
                print(json.dumps({
                    "type": "control_response",
                    "response": {"subtype": "success", "request_id": rid, "response": {"models": []}}
                }), flush=True)
            elif subtype == "get_usage":
                if not saw_init:
                    print(json.dumps({
                        "type": "control_response",
                        "response": {"subtype": "error", "request_id": rid, "error": "not initialized"}
                    }), flush=True)
                    break
                print(json.dumps({
                    "type": "control_response",
                    "response": {
                        "subtype": "success",
                        "request_id": rid,
                        "response": {
                            "rate_limits_available": True,
                            "rate_limits": {
                                "five_hour": {"utilization": 8, "utilization_precise": 7.5, "resets_at": "2026-12-12T03:00:00Z"},
                                "seven_day": {"utilization": 22, "utilization_precise": 21.5, "resets_at": "2026-12-18T00:00:00.500000+00:00"}
                            }
                        }
                    }
                }), flush=True)
                break
        """#
        try script.write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let service = RateLimitService(executableURL: binary)
        let fetched = await service.fetchUsage(forceRefresh: true, timeout: .seconds(5))
        let usage = try XCTUnwrap(fetched)
        XCTAssertEqual(usage.fiveHourPercent, 7.5, accuracy: 0.001)
        XCTAssertEqual(usage.sevenDayPercent, 21.5, accuracy: 0.001)
        XCTAssertNotNil(usage.fiveHourResetsAt)
        XCTAssertNotNil(usage.sevenDayResetsAt)
    }
}
