import Foundation
import XCTest
import RxCodeCore
@testable import RxCode

/// Auto review for ACP agents without their own auto mode: low-risk actions are
/// approved, risky ones reach the permission sheet with the reviewer's reason.
@MainActor
final class PermissionAutoReviewTests: XCTestCase {
    private static let quotedSearch = #"rg -n "JSONUITool|JSONUISpec|JSONUIInteraction|JSONUIInteractiveHost|JSONUIControl|show_ui|openJSONUIDialog" Packages/Sources/RxCodeChatKit/JSONUIView.swift /tmp/project/Packages/RxCode/RxCodeMobile/ 2>/dev/null"#
    private static let mobileViewsSearch = #"rg -n "MobileSettingsView|mobileVoiceCallPresentation|overlay|allowsHitTesting|disabled\(" RxCodeMobile/Views/Flowcy RxCodeMobile/Views/MobileAgentHubView.swift RxCodeMobile/Views/MobileChatView.swift RxCodeMobile/Views/MobileVoiceCallView.swift"#

    // MARK: - Rules and reviewers

    func testReadOnlyKindsAndCommandsSkipTheReviewer() {
        XCTAssertEqual(PermissionReviewRules.readOnlyReview(for: request(kind: "read"))?.risk, .low)
        XCTAssertEqual(PermissionReviewRules.readOnlyReview(for: request(kind: "execute", input: ["command": .string("ls -la")]))?.risk, .low)
        XCTAssertEqual(PermissionReviewRules.readOnlyReview(for: request(kind: "execute", input: ["command": .array([.string("git"), .string("status")])]))?.risk, .low)
        XCTAssertNil(PermissionReviewRules.readOnlyReview(for: request(kind: "execute", input: ["command": .string("rm -rf build")])))
        XCTAssertNil(PermissionReviewRules.readOnlyReview(for: request(kind: "edit")))
    }

    func testAppleIntelligenceAllowsNamedProjectBuildCleanup() {
        for command in ["ls -la", "rm -rf build .build", "/bin/rm -rf -- dist"] {
            XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(
                request(kind: "execute", input: ["command": .string(command)])
            )?.risk, .low, command)
        }
        for command in ["swift test", "git status", "rm Sources/Obsolete.swift", "defaults read -g"] {
            XCTAssertNil(AppleIntelligencePermissionReviewer.preflight(
                request(kind: "execute", input: ["command": .string(command)])
            ), command)
        }
    }

    func testAppleIntelligenceReviewsACPCommandLine() {
        let action = request(kind: "execute", input: [
            "CommandLine": .string(#"find Lyrics Tests -maxdepth 3 -type f -name "*.swift" | sort"#),
            "Cwd": .string("/tmp/project"),
            "WaitMsBeforeAsync": .number(5000),
        ])
        XCTAssertNil(AppleIntelligencePermissionReviewer.preflight(action))
        XCTAssertNil(PermissionReviewRules.readOnlyReview(for: action))
    }

    func testAutoReviewRecognizesLiteralRipgrepSearches() {
        for command in [
            Self.quotedSearch, Self.mobileViewsSearch, #"rg --files -g '*.swift' 2> /dev/null || true"#,
            #"rg 'pattern|rm' "path with spaces""#, #"rg "say \"hi\"|disabled\(" Sources"#,
        ] {
            let action = request(kind: "execute", input: ["CommandLine": .string(command), "Cwd": .string("/tmp/project")])
            XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .low, command)
            XCTAssertEqual(PermissionReviewRules.readOnlyReview(for: action)?.risk, .low, command)
        }

        for command in [
            "rg pattern > /tmp/results", "rg pattern 2>/dev/null.backup", "rg pattern >> /dev/null",
            "rg pattern 2>/dev/null && touch marker", "rg pattern\ntouch marker", "rg pattern | tee results",
            #"rg "$(touch marker)" . 2>/dev/null"#, #"rg "`touch marker`" . 2>/dev/null"#,
            #"rg "disabled\(|\\$(touch marker)" Sources"#, #"rg "disabled\(" Sources > results"#,
            #"rg "--pre=sort" pattern"#, "rg --hostname-bin=ls pattern", "rg -z pattern",
        ] {
            let action = request(kind: "execute", input: ["CommandLine": .string(command)])
            XCTAssertNotEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .low, command)
            XCTAssertNil(PermissionReviewRules.readOnlyReview(for: action), command)
        }
    }

    func testAppleIntelligenceSendsLongACPCommandOnce() throws {
        let command = "python3 - <<'PY'\n" + String(repeating: "# A line in a long project-local script.\n", count: 120)
            + "print('end of script')\nPY"
        var action = request(kind: "execute", input: ["CommandLine": .string(command), "Cwd": .string("/tmp/project")])
        action.toolTitle = command
        XCTAssertGreaterThan(command.utf8.count, PermissionReviewRequest.maxInputCharacters)
        XCTAssertNil(AppleIntelligencePermissionReviewer.preflight(action))

        let prompt = try AppleIntelligencePermissionReviewer().prompt(for: action)
        let encodedAction = try XCTUnwrap(prompt.split(separator: "\n").last)
        let reviewText = try JSONDecoder().decode(String.self, from: Data(encodedAction.utf8))
        XCTAssertEqual(reviewText.components(separatedBy: command).count, 2)
        XCTAssertTrue(reviewText.contains(#""Cwd":"/tmp/project""#))
        XCTAssertTrue(reviewText.hasSuffix(command))

        action.toolInput["CommandLine"] = .string(command + "\nsudo systemsetup -settimezone UTC")
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .high)
    }

    func testAppleIntelligenceChecksACPCommandLineWorkingDirectory() {
        var action = request(kind: "execute", input: [
            "CommandLine": .string("rm -rf build"),
            "Cwd": .string("/tmp/project"),
        ])
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .low)

        action.toolInput["Cwd"] = .string("/tmp")
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .high)
    }

    func testAppleIntelligenceChecksInlinePythonWriteDestinations() {
        let cases: [(String, PermissionReview.Risk?)] = [
            (#""Tests/ExampleTests.swift""#, nil),
            (#""/tmp/outside-project/ExampleTests.swift""#, .high),
            ("input()", .high),
        ]
        for (path, risk) in cases {
            let command = """
            python3 - <<'PY'
            from pathlib import Path
            path = Path(\(path))
            path.write_text(path.read_text().replace('old', 'new'))
            print('Updated Tests/ExampleTests.swift')
            PY
            """
            let action = request(kind: "execute", input: ["CommandLine": .string(command), "Cwd": .string("/tmp/project")])
            XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, risk, path)
        }
    }

    func testAppleIntelligenceRequiresApprovalForUnsafeOrUnclearCommands() {
        for command in [
            "rm -rf /tmp/project-other/build", "rm -rf ../build", "rm -rf .", "rm -rf .git", "rm -rf build/*",
            "cd /tmp && rm -rf build", "defaults write -g Example -bool true",
            "pwd && /usr/bin/defaults -currentHost delete Example", "sudo systemsetup -settimezone UTC"
        ] {
            XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(
                request(kind: "execute", input: ["command": .string(command)])
            )?.risk, .high, command)
        }
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(
            request(kind: "execute", input: ["command": .string("rm -rf build"), "cwd": .string("/tmp")])
        )?.risk, .high)
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(request(kind: "execute"))?.risk, .high)
    }

    func testAppleIntelligenceChecksReportedPathsAndSymlinkAncestors() throws {
        let parent = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let project = parent.appending(path: "project", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        try FileManager.default.createSymbolicLink(at: project.appending(path: "build"), withDestinationURL: parent)

        var action = request(kind: "execute", input: ["command": .string("rm -rf build")])
        action.projectPath = project.path
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .high)

        action.toolKind = "edit"
        action.toolInput = [:]
        action.toolPaths = [project.appending(path: "App.swift").path]
        XCTAssertNil(AppleIntelligencePermissionReviewer.preflight(action))
        action.toolPaths.append(project.appending(path: "build/New.swift").path)
        XCTAssertEqual(AppleIntelligencePermissionReviewer.preflight(action)?.risk, .high)
    }

    func testDecisionReviewerAppliesThreshold() async throws {
        let confident = DecisionModelPermissionReviewer(displayName: "Jev", lowRiskThreshold: 0.8) { _, request in
            XCTAssertEqual(request.options.map(\.name), ["low", "high"])
            return [0.9, 0.1]
        }
        let confidentReview = try await confident.review(request(kind: "edit"))
        XCTAssertEqual(confidentReview.risk, .low)
        XCTAssertEqual(confidentReview.lowRiskProbability, 0.9)

        let unsure = DecisionModelPermissionReviewer(displayName: "Jev", lowRiskThreshold: 0.8) { _, _ in [0.6, 0.4] }
        let unsureReview = try await unsure.review(request(kind: "edit"))
        XCTAssertEqual(unsureReview.risk, .high)
        XCTAssertFalse(unsureReview.reason.isEmpty)
    }

    func testStateTextNamesTheActionAndCapsInput() {
        let long = String(repeating: "x", count: 10_000)
        let text = request(kind: "edit", input: ["content": .string(long)]).stateText
        XCTAssertTrue(text.contains("Action: Edit file"))
        XCTAssertTrue(text.contains("Action kind: edit"))
        XCTAssertTrue(text.contains("Project folder: /tmp/project"))
        XCTAssertLessThan(text.count, PermissionReviewRequest.maxInputCharacters + 200)
    }

    func testSettingsRoundTripAndTolerateUnknownData() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "PermissionAutoReviewTests-\(UUID().uuidString)"))
        XCTAssertEqual(PermissionReviewSettings.load(defaults).reviewer, .appleIntelligence)
        var settings = PermissionReviewSettings()
        settings.reviewer = .threadModel
        settings.save(defaults)
        XCTAssertEqual(PermissionReviewSettings.load(defaults), settings)
        settings.reviewer = .decisionModel(id: PermissionReviewSettings.defaultDecisionModelID)
        settings.save(defaults)
        XCTAssertEqual(PermissionReviewSettings.load(defaults), settings)
        defaults.set(Data(#"{"reviewer":{"someFutureReviewer":{}}}"#.utf8), forKey: PermissionReviewSettings.storageKey)
        XCTAssertEqual(PermissionReviewSettings.load(defaults).reviewer, .appleIntelligence)
    }

    // MARK: - ACP flow

    func testThreadModelReviewUsesTheActiveModelWithNativeAutoAvailable() async throws {
        let (service, spec, cwd) = try fixture(modes: true)
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let answered = Task {
            for await request in subscription.stream {
                await permissions.respond(toolUseId: request.id, decision: .deny)
                return request.reviewNote
            }
            return nil as String?
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto, model: "thread-model", useThreadModel: true)
        let note = await answered.value
        XCTAssertEqual(note, "Reviewed by thread-model.")
        XCTAssertTrue(output.contains("selected:reject mode:default"), output)
    }

    func testThreadModelRequiresAValidVerdict() {
        let reviewer = ThreadModelPermissionReviewer(displayName: "Model")
        XCTAssertEqual(reviewer.verdict(from: #"{"risk":"low","reason":"Routine edit."}"#).risk, .low)
        XCTAssertEqual(reviewer.verdict(from: #"{"risk":"low","reason":""}"#).risk, .high)
        XCTAssertEqual(reviewer.verdict(from: "LOW").risk, .high)
    }

    func testBypassApprovesWithoutConsultingAReviewer() async throws {
        let (service, spec, cwd) = try fixture(modes: false)
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let unexpectedPrompt = Task {
            for await request in subscription.stream {
                XCTFail("Bypass sent an approval to the user")
                await permissions.respond(toolUseId: request.id, decision: .deny)
            }
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .bypassPermissions)
        await permissions.unsubscribe(token: subscription.token)
        await unexpectedPrompt.value
        XCTAssertTrue(output.contains("selected:allow"), output)
    }

    func testSwitchingToBypassApprovesAnAlreadyPendingRequest() async throws {
        let (service, spec, cwd) = try fixture(modes: false)
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let streamId = UUID()
        let answered = Task {
            for await request in subscription.stream {
                let resolved = await service.updatePermissionMode(streamId: streamId, mode: .bypassPermissions)
                XCTAssertEqual(resolved, [request.id])
                return
            }
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .default, streamId: streamId)
        await answered.value
        XCTAssertTrue(output.contains("selected:allow"), output)
    }

    func testSDKAutoLeavesAnEscalatedApprovalPendingUntilBypass() async {
        let permission = PermissionServer()
        let turn = UUID()
        _ = await permission.beginSDKTurn(turn, mode: .auto)
        let subscription = await permission.subscribe()
        let observed = Task {
            for await request in subscription.stream {
                let approvedInAuto = await permission.updateSDKTurn(turn, mode: .auto)
                XCTAssertTrue(approvedInAuto.isEmpty)
                let approvedInBypass = await permission.updateSDKTurn(turn, mode: .bypassPermissions)
                return approvedInBypass == [request.id]
            }
            return false
        }
        let decision = await permission.requestDecision(
            toolUseId: "sdk-edit", sessionId: "sdk-session", toolName: "Edit", toolInput: [:],
            mode: .auto, sdkTurnID: turn
        )
        await permission.unsubscribe(token: subscription.token)
        let approvedBypass = await observed.value
        XCTAssertTrue(approvedBypass)
        XCTAssertEqual(decision, .allow)
    }

    func testSwitchingToAskWhileReviewIsRunningDiscardsAutoApproval() async throws {
        let (service, spec, cwd) = try fixture(modes: false)
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let streamId = UUID()
        await service.setAutoReview { _ in
            _ = await service.updatePermissionMode(streamId: streamId, mode: .default)
            return PermissionReview(risk: .low, reason: "Routine.", lowRiskProbability: 1, reviewer: "Fake")
        }
        let answered = Task {
            for await request in subscription.stream {
                await permissions.respond(toolUseId: request.id, decision: .deny)
                return
            }
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto, streamId: streamId)
        await answered.value
        XCTAssertTrue(output.contains("selected:reject"), output)
    }

    func testResumingInterruptedACPThreadRestoresAskFromNativeAuto() async throws {
        let (service, spec, cwd) = try fixture(modes: true)
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let thread = "thread-\(UUID().uuidString)"
        let streamId = UUID()
        let answered = Task {
            var interrupted = false
            for await request in subscription.stream {
                if interrupted {
                    await permissions.respond(toolUseId: request.id, decision: .deny)
                    return
                }
                interrupted = true
                await service.cancel(streamId: streamId)
            }
        }
        _ = await run(service, spec: spec, cwd: cwd, mode: .auto, streamId: streamId, thread: thread)
        let output = await run(service, spec: spec, cwd: cwd, mode: .default, thread: thread)
        await answered.value
        XCTAssertTrue(output.contains("selected:reject mode:default"), output)
    }

    func testAutoApprovesLowRiskWithoutAsking() async throws {
        let (service, spec, cwd) = try fixture(modes: false)
        let reviewed = Counter()
        await service.setAutoReview { request in
            await reviewed.increment()
            return PermissionReview(risk: .low, reason: "Routine.", lowRiskProbability: 0.95, reviewer: "Fake")
        }
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto)
        XCTAssertTrue(output.contains("selected:allow"), "\(output)")
        let count = await reviewed.value
        XCTAssertEqual(count, 1)
    }

    func testAutoApprovesEscapedRipgrepSearchWithoutShowingPermissionSheet() async throws {
        let (service, spec, cwd) = try fixture(modes: false, command: Self.mobileViewsSearch, commandKey: "CommandLine")
        await service.setAutoReview { request in
            AppleIntelligencePermissionReviewer.preflight(request)
                ?? PermissionReview(risk: .high, reason: "The search reached the reviewer.", lowRiskProbability: nil, reviewer: "Fixture")
        }
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let unexpectedPrompt = Task {
            for await request in subscription.stream {
                XCTFail("Auto asked for approval for a read-only search")
                await permissions.respond(toolUseId: request.id, decision: .deny)
            }
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto)
        await permissions.unsubscribe(token: subscription.token)
        await unexpectedPrompt.value
        XCTAssertTrue(output.contains("selected:allow"), output)
    }

    func testAutoSendsRiskyActionToTheUserWithTheReason() async throws {
        let (service, spec, cwd) = try fixture(modes: false)
        await service.setAutoReview { _ in
            PermissionReview(risk: .high, reason: "Deletes the build folder.", lowRiskProbability: 0.2, reviewer: "Fake")
        }
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let answered = Task { () -> String? in
            for await request in subscription.stream {
                await permissions.respond(toolUseId: request.id, decision: .deny)
                return request.reviewNote
            }
            return nil
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto)
        let note = await answered.value
        XCTAssertEqual(note, "Deletes the build folder.")
        XCTAssertTrue(output.contains("selected:reject"), "\(output)")
    }

    func testAutoDoesNotApplyReadOnlyShortcutAfterAppleIntelligenceAsksForApproval() async throws {
        let (service, spec, cwd) = try fixture(modes: false, command: "defaults write -g Example -bool true", title: "Bash")
        await service.setAutoReview {
            AppleIntelligencePermissionReviewer.preflight($0)
                ?? PermissionReview(risk: .low, reason: "Approved by the model.", lowRiskProbability: nil, reviewer: "Fixture")
        }
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let answered = Task {
            for await request in subscription.stream {
                await permissions.respond(toolUseId: request.id, decision: .deny)
                return request.reviewNote
            }
            return nil as String?
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto)
        await permissions.unsubscribe(token: subscription.token)
        let note = await answered.value
        XCTAssertNotNil(note)
        XCTAssertTrue(output.contains("selected:reject"), output)
    }

    func testAskModeNeverConsultsTheReviewer() async throws {
        let (service, spec, cwd) = try fixture(modes: false)
        let reviewed = Counter()
        await service.setAutoReview { _ in
            await reviewed.increment()
            return PermissionReview(risk: .low, reason: "", lowRiskProbability: 1, reviewer: "Fake")
        }
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let answered = Task {
            for await request in subscription.stream {
                await permissions.respond(toolUseId: request.id, decision: .allow)
                return
            }
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .default)
        await answered.value
        XCTAssertTrue(output.contains("selected:allow"), "\(output)")
        let count = await reviewed.value
        XCTAssertEqual(count, 0)
    }

    func testNativeAutoModeIsUsedInsteadOfTheReviewer() async throws {
        let (service, spec, cwd) = try fixture(modes: true)
        let reviewed = Counter()
        await service.setAutoReview { _ in
            await reviewed.increment()
            return PermissionReview(risk: .low, reason: "", lowRiskProbability: 1, reviewer: "Fake")
        }
        let permissions = PermissionServer()
        await service.setPermissionServer(permissions)
        let subscription = await permissions.subscribe()
        let answered = Task { () -> String? in
            for await request in subscription.stream {
                await permissions.respond(toolUseId: request.id, decision: .allow)
                return request.reviewNote
            }
            return nil
        }
        let output = await run(service, spec: spec, cwd: cwd, mode: .auto)
        let note = await answered.value
        XCTAssertTrue(output.contains("mode:auto"), "\(output)")
        XCTAssertTrue(output.contains("selected:allow"), "\(output)")
        XCTAssertNil(note)
        let count = await reviewed.value
        XCTAssertEqual(count, 0)
    }

    // MARK: - Helpers

    private actor Counter {
        private(set) var value = 0
        func increment() { value += 1 }
    }

    private func request(kind: String, input: [String: JSONValue] = [:]) -> PermissionReviewRequest {
        PermissionReviewRequest(agentName: "Agent", projectPath: "/tmp/project", toolTitle: "Edit file",
                                toolKind: kind, toolInput: input)
    }

    private func run(_ service: ACPService, spec: ACPClientSpec, cwd: URL, mode: PermissionMode, model: String? = nil,
                     useThreadModel: Bool = false, streamId: UUID = UUID(), thread: String = UUID().uuidString) async -> String {
        let stream = await service.send(
            streamId: streamId, prompt: "go", cwd: cwd.path, sessionId: nil,
            model: model, spec: spec, permissionMode: mode, clientSessionKey: thread,
            useThreadModelForAutoReview: useThreadModel
        )
        var frames: [String] = []
        for await event in stream {
            if case .unknown(let frame) = event { frames.append(frame) }
        }
        return frames.joined(separator: "\n")
    }

    /// A fake ACP agent that requests a shell command, then reports the option
    /// RxCode picked and the mode it is in as a message chunk.
    private func fixture(modes: Bool, command: String = "rm -rf build", title: String? = nil,
                         commandKey: String = "command") throws -> (ACPService, ACPClientSpec, URL) {
        let directory = FileManager.default.temporaryDirectory.appending(path: "acp-auto-review-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let script = directory.appending(path: "agent.py")
        try #"""
        import json, os, sys
        modes = sys.argv[1] == "modes"
        command, title, command_key = sys.argv[2:5]
        sid = "auto-review-session"
        pending = None
        mode = "default"

        def emit(**message):
            sys.stdout.write(json.dumps(dict(jsonrpc="2.0", **message)) + "\n")
            sys.stdout.flush()

        def chunk(text):
            emit(method="session/update", params={"sessionId": sid, "update": {
                "sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": text}}})

        for line in sys.stdin:
            request = json.loads(line)
            method, id = request.get("method"), request.get("id")
            if method == "initialize":
                emit(id=id, result=dict(protocolVersion=1, agentCapabilities={}))
            elif method == "session/new":
                result = dict(sessionId=sid)
                if modes:
                    result["modes"] = {"currentModeId": "default", "availableModes": [
                        {"id": "default", "name": "Default"}, {"id": "auto", "name": "Auto"}]}
                emit(id=id, result=result)
            elif method == "session/set_mode":
                mode = request["params"]["modeId"]
                emit(id=id, result={})
            elif method == "session/prompt":
                prompt = request["params"]["prompt"][0]["text"]
                if "Assess whether" in prompt:
                    chunk(json.dumps({"risk": "high", "reason": "Reviewed by " + os.environ.get("TEST_ACP_MODEL", "default") + "."}))
                    emit(id=id, result=dict(stopReason="end_turn"))
                    continue
                pending = id
                emit(id="permission-1", method="session/request_permission", params={
                    "sessionId": sid,
                    "toolCall": {"toolCallId": "tool-" + str(id), "title": title, "kind": "execute",
                                 "rawInput": {command_key: command, "Cwd": os.getcwd(), "WaitMsBeforeAsync": 5000}},
                    "options": [{"optionId": "allow", "kind": "allow_once", "name": "Allow"},
                                {"optionId": "reject", "kind": "reject_once", "name": "Reject"}]})
            elif method == "session/cancel" and pending is not None:
                emit(id=pending, result=dict(stopReason="cancelled"))
                pending = None
            elif id == "permission-1" and pending is not None:
                chunk("selected:" + request["result"]["outcome"].get("optionId", "cancelled") + " mode:" + mode)
                emit(id=pending, result=dict(stopReason="end_turn"))
                pending = None
        """#.write(to: script, atomically: true, encoding: .utf8)
        let spec = ACPClientSpec(
            displayName: "Auto review fixture",
            launch: .binary(path: "/usr/bin/python3",
                            args: ["-u", script.path, modes ? "modes" : "plain", command, title ?? command, commandKey], env: [:]),
            modelEnvVar: "TEST_ACP_MODEL"
        )
        return (ACPService(), spec, directory)
    }
}
