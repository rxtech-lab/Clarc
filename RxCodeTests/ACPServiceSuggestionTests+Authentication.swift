import Foundation
import AppKit
import SwiftUI
import XCTest
import RxCodeCore
@testable import RxCode

extension ACPServiceSuggestionTests {
    func testLogoutUsesAdvertisedACPCapability() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-acp-logout-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let script = directory.appendingPathComponent("mock_acp.py")
        let marker = directory.appendingPathComponent("logged-out")
        try """
        import json, os, sys

        for line in sys.stdin:
            request = json.loads(line)
            method = request.get("method")
            request_id = request.get("id")
            if method == "initialize":
                capabilities = {"auth": {"logout": {}}} if os.environ.get("SUPPORTS_LOGOUT") == "1" else {}
                print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": {
                    "agentCapabilities": capabilities
                }}), flush=True)
            elif method == "logout":
                open(os.environ["LOGOUT_MARKER"], "w").close()
                print(json.dumps({"jsonrpc": "2.0", "id": request_id, "result": {}}), flush=True)
        """.write(to: script, atomically: true, encoding: .utf8)

        let service = ACPService()
        func spec(supportsLogout: Bool) -> ACPClientSpec {
            ACPClientSpec(displayName: "Mock ACP", launch: .binary(
                path: "/usr/bin/python3", args: ["-u", script.path], env: [
                    "SUPPORTS_LOGOUT": supportsLogout ? "1" : "0",
                    "LOGOUT_MARKER": marker.path
                ]
            ))
        }

        let unsupported = try await service.supportsLogout(spec: spec(supportsLogout: false), cwd: directory.path)
        XCTAssertFalse(unsupported)
        do {
            try await service.signOut(spec: spec(supportsLogout: false), cwd: directory.path)
            XCTFail("Logout should be rejected without the advertised capability")
        } catch ACPError.protocolMismatch {
            XCTAssertFalse(FileManager.default.fileExists(atPath: marker.path))
        }

        let supported = try await service.supportsLogout(spec: spec(supportsLogout: true), cwd: directory.path)
        XCTAssertTrue(supported)
        try await service.signOut(spec: spec(supportsLogout: true), cwd: directory.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
    }

    func testTerminalLoginUsesInstalledAgentBinary() {
        let executable = "/Applications/RxCode/acp-binaries/opencode/1.18.32/opencode"
        XCTAssertEqual(
            ACPService.terminalLoginCommand(
                executable: executable, launchArgs: ["acp"], extraArgs: [],
                command: "opencode", args: ["auth", "login"]
            ),
            [executable, "auth", "login"]
        )
        XCTAssertEqual(
            ACPService.terminalLoginCommand(
                executable: executable, launchArgs: ["acp"], extraArgs: [],
                command: "/usr/local/bin/opencode", args: ["auth", "login"]
            ),
            ["/usr/local/bin/opencode", "auth", "login"]
        )
    }

    func testTerminalLoginPreparesInteractiveEnvironmentAndLaunch() async throws {
        let service = ACPService()
        let spec = ACPClientSpec(displayName: "Mock ACP", launch: .binary(
            path: "/usr/bin/python3", args: ["acp"], env: ["BASE_VALUE": "base"]
        ), extraEnv: ["BASE_VALUE": "override"])
        let state = try await service.terminalLogin(
            spec: spec, command: nil, args: ["--login"], env: ["AUTH_VALUE": "auth"]
        )
        XCTAssertEqual(state.executable, "/usr/bin/python3")
        XCTAssertEqual(state.arguments, ["acp", "--login"])
        let environment = Dictionary(uniqueKeysWithValues: try XCTUnwrap(state.environment).map {
            let parts = $0.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            return (String(parts[0]), String(parts[1]))
        })
        XCTAssertEqual(environment["TERM"], "xterm-256color")
        XCTAssertEqual(environment["COLORTERM"], "truecolor")
        XCTAssertEqual(environment["BASE_VALUE"], "override")
        XCTAssertEqual(environment["AUTH_VALUE"], "auth")
        XCTAssertFalse(state.reportToChat)
    }

    func testInteractiveAuthRemovesInheritedNoninteractiveFlags() {
        let environment = ACPService.interactiveAuthEnvironment([
            "TERM": "dumb", "CI": "1", "NO_COLOR": "1",
            "TERM_PROGRAM": "external", "TERM_PROGRAM_VERSION": "1",
            "PATH": "/usr/bin", "API_KEY": "test-value"
        ])
        XCTAssertNil(environment["CI"])
        XCTAssertNil(environment["NO_COLOR"])
        XCTAssertNil(environment["TERM_PROGRAM"])
        XCTAssertNil(environment["TERM_PROGRAM_VERSION"])
        XCTAssertEqual(environment["TERM"], "xterm-256color")
        XCTAssertEqual(environment["PATH"], "/usr/bin")
        XCTAssertEqual(environment["API_KEY"], "test-value")
    }

    @MainActor
    func testEmbeddedLoginConnectsAllStandardStreamsToTerminal() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("rxcode-auth-pty-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let marker = directory.appendingPathComponent("tty-result")
        let script = """
        import os, pathlib, sys
        interactive = all(os.isatty(fd) for fd in (0, 1, 2))
        pathlib.Path(sys.argv[1]).write_text("interactive" if interactive else "not interactive")
        sys.exit(0 if interactive else 1)
        """
        let exited = expectation(description: "Interactive login exits")
        let process = TerminalProcess()
        let terminal = EmbeddedTerminalView(
            executable: "/usr/bin/python3", arguments: ["-c", script, marker.path],
            onProcessTerminated: { code in
                XCTAssertEqual(code, 0)
                exited.fulfill()
            }, process: process
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: terminal)
        window.contentView?.layoutSubtreeIfNeeded()
        defer {
            process.terminate()
            window.close()
        }
        await fulfillment(of: [exited], timeout: 15)
        XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "interactive")
    }

    func testOpenCodeLogoutRunsAuthInsteadOfACP() {
        XCTAssertEqual(
            ACPService.openCodeLogoutCommand(
                executable: "/Applications/RxCode/acp-binaries/opencode/opencode",
                launchArgs: ["acp"]
            ),
            ["/Applications/RxCode/acp-binaries/opencode/opencode", "auth", "logout"]
        )
        XCTAssertEqual(
            ACPService.openCodeLogoutCommand(
                executable: "/usr/bin/env",
                launchArgs: ["npx", "-y", "opencode-ai@1.18.32", "acp"]
            ),
            ["/usr/bin/env", "npx", "-y", "opencode-ai@1.18.32", "auth", "logout"]
        )
    }
}
