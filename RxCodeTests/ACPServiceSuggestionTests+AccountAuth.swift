import Foundation
import AppKit
import SwiftUI
import XCTest
import RxCodeCore
@testable import RxCode

extension ACPServiceSuggestionTests {
    func testCursorUsesInstalledCLIForBrowserLoginAndLogout() async throws {
        let spec = ACPClientSpec(registryId: "cursor", displayName: "Cursor", launch: .binary(
            path: "/nonexistent/installed/cursor-agent", args: ["acp"], env: [:]
        ))
        let service = ACPService()
        let methods = try await service.authMethods(spec: spec, cwd: "/nonexistent")
        XCTAssertEqual(methods.map(\.id), ["cursor_login"])
        guard case .terminal(let command, let args, let env) = methods[0].kind else {
            return XCTFail("Cursor must run CLI login instead of ACP authenticate")
        }
        let login = try await service.terminalLogin(spec: spec, command: command, args: args, env: env)
        XCTAssertEqual(login.executable, "/nonexistent/installed/cursor-agent")
        XCTAssertEqual(login.arguments, ["login"])
        let logout = try await service.cursorTerminalLogout(spec: spec)
        XCTAssertEqual(logout.executable, login.executable)
        XCTAssertEqual(logout.arguments, ["logout"])
        XCTAssertEqual(logout.title, "Sign Out of Cursor")
        XCTAssertFalse(logout.reportToChat)
        XCTAssertEqual(ACPService.terminalLoginCommand(
            executable: "/usr/bin/env", launchArgs: ["cursor-agent", "acp"], extraArgs: [],
            command: "cursor-agent", args: ["login"]
        ), ["/usr/bin/env", "cursor-agent", "login"])
    }

    @MainActor
    func testCursorTerminalAuthRemembersAndClearsSignInAfterCompletion() async throws {
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let spec = ACPClientSpec(registryId: "cursor", displayName: "Cursor", launch: .binary(
            path: "/nonexistent/cursor-agent", args: ["acp"], env: [:]
        ))
        appState.acpClients = [spec]
        let supportsLogout = await appState.acpClientSupportsLogout(spec)
        XCTAssertTrue(supportsLogout)
        _ = try await appState.acpCursorTerminalLogout(id: spec.id)
        XCTAssertNil(appState.acpClients.first?.authMethodId, "Preparing a command must not mark authentication complete")
        await appState.completeACPTerminalLogin(id: spec.id, methodId: "cursor_login")
        XCTAssertEqual(appState.acpClients.first?.authMethodId, "cursor_login")
        await appState.completeACPTerminalLogout(id: spec.id)
        XCTAssertNil(appState.acpClients.first?.authMethodId)
    }

    func testOpenCodeAccountCommandsMatchInstalledMajorVersion() {
        XCTAssertEqual(ACPService.openCodeAccountAuthArguments(version: "1.19.3"), ["console", "login"])
        XCTAssertEqual(ACPService.openCodeAccountAuthArguments(version: "v2.0.1"), ["auth", "login", "opencode"])
        XCTAssertEqual(ACPService.openCodeAccountAuthArguments(version: "2.0.1", action: "logout"), ["auth", "logout", "opencode"])
        XCTAssertEqual(ACPService.openCodeAccountAuthArguments(version: "1.19.3", action: "logout"), ["console", "logout"])
    }

    func testUnknownOpenCodeVersionIsDetectedUsingTheInstalledCommand() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rxcode-account-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let script = directory.appendingPathComponent("mock opencode.sh")
        for version in ["1.19.3", "2.0.1"] {
            try """
            if [ "$1" = '--version' ]; then
                printf '%s\\n' '\(version)'
            else
                printf '%s\\n' "$@"
            fi
            """.write(to: script, atomically: true, encoding: .utf8)
            for action in ["login", "logout"] {
                let argv = ACPService.openCodeAccountAuthCommand(
                    argv: ["/bin/sh", script.path, "auth", action, "opencode"], version: nil, action: action
                )
                let process = Process()
                process.executableURL = URL(fileURLWithPath: argv[0])
                process.arguments = Array(argv.dropFirst())
                let pipe = Pipe()
                process.standardOutput = pipe
                try process.run()
                process.waitUntilExit()
                XCTAssertEqual(process.terminationStatus, 0)
                let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                XCTAssertEqual(output.split(separator: "\n").map(String.init),
                               ACPService.openCodeAccountAuthArguments(version: version, action: action))
            }
        }
    }

    @MainActor
    func testCompletedOpenCodeAccountLoginIsRemembered() async {
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let spec = ACPClientSpec(registryId: "opencode", displayName: "OpenCode",
                                 launch: .binary(path: "/nonexistent/opencode", args: ["acp"], env: [:]),
                                 extraEnv: ["OPENCODE_API_KEY": "obsolete-test-key", "OTHER_SETTING": "keep"])
        appState.acpClients = [spec]
        await appState.completeACPTerminalLogin(id: spec.id, methodId: "rxcode-opencode-account")
        XCTAssertEqual(appState.acpClients.first?.authMethodId, "rxcode-opencode-account")
        XCTAssertNil(appState.acpClients.first?.extraEnv["OPENCODE_API_KEY"])
        XCTAssertEqual(appState.acpClients.first?.extraEnv["OTHER_SETTING"], "keep")
    }

    func testOpenCodeKeyEntryDoesNotLaunchClientOrFetchCatalog() async throws {
        let spec = ACPClientSpec(
            registryId: "opencode", displayName: "OpenCode",
            launch: .binary(path: "/nonexistent/opencode", args: ["acp"], env: [:])
        )
        let methods = try await ACPService().authMethods(spec: spec, cwd: "/nonexistent")
        XCTAssertEqual(methods.map(\.id), ["rxcode-opencode-account", "rxcode-opencode-api-key", "opencode-login"])
        guard case .terminal(_, let accountArgs, _) = methods[0].kind else {
            return XCTFail("Account sign-in should be the default")
        }
        XCTAssertEqual(accountArgs, ["auth", "login", "opencode"])
        guard case .envVar(let variables, let link) = methods[1].kind else {
            return XCTFail("Direct API-key entry should remain optional")
        }
        XCTAssertEqual(variables.map(\.name), ["OPENCODE_API_KEY"])
        XCTAssertTrue(variables[0].secret)
        XCTAssertEqual(link, "https://opencode.ai/auth")
        guard case .terminal(_, let args, _) = methods[2].kind else {
            return XCTFail("Other providers should retain terminal sign-in")
        }
        XCTAssertEqual(args, ["auth", "login"])
        XCTAssertNil(ACPService.openCodeAuthMethods(for: ACPClientSpec(
            displayName: "Other ACP", launch: .binary(path: "/usr/bin/other", args: [], env: [:])
        )))
    }

    func testOpenCodeTerminalFallbackUsesInstalledPackage() {
        XCTAssertEqual(ACPService.terminalLoginCommand(
            executable: "/usr/bin/env", launchArgs: ["npx", "-y", "opencode-ai@1.19.3", "acp"],
            extraArgs: [], command: "opencode", args: ["auth", "login"]
        ), ["/usr/bin/env", "npx", "-y", "opencode-ai@1.19.3", "auth", "login"])
    }

    @MainActor
    func testOpenCodeSignInDisplaysSecureKeyFieldWithoutRunningClient() async throws {
        let appState = AppState(persistence: MockAppStatePersistence(), startBackgroundServices: false)
        let spec = ACPClientSpec(
            registryId: "opencode", displayName: "OpenCode",
            launch: .binary(path: "/nonexistent/opencode", args: ["acp"], env: [:]), authMethodId: "rxcode-opencode-api-key"
        )
        appState.acpClients = [spec]
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 420, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let hostingView = NSHostingView(rootView: ACPSignInSheet(client: spec, isSignedIn: false)
            .environment(appState))
        window.contentView = hostingView
        defer { window.close() }
        func secureField(in view: NSView) -> NSSecureTextField? {
            if let field = view as? NSSecureTextField { return field }
            return view.subviews.lazy.compactMap { secureField(in: $0) }.first
        }
        for _ in 0..<40 {
            hostingView.layoutSubtreeIfNeeded()
            if secureField(in: hostingView) != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let field = try XCTUnwrap(secureField(in: hostingView))
        XCTAssertTrue(field.isEditable)
        XCTAssertEqual(field.stringValue, "")
    }
}
