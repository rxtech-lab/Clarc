import Foundation
import Testing
import RxCodeCore
@testable import RxCodeSync

@Suite("Mobile sync payloads")
struct PayloadTests {
    @Test("Read receipts preserve message, revision, and bubble identity over sync")
    func assistantRepliesRead() throws {
        let messageID = UUID()
        let first = AssistantReplyReceipt(messageID: messageID, text: "Reply", bubbleIndex: 0)
        let repeated = AssistantReplyReceipt(messageID: messageID, text: "Reply", bubbleIndex: 1)
        let revision = AssistantReplyReceipt(messageID: messageID, text: "Reply with more text", bubbleIndex: 0)
        #expect(first != repeated)
        #expect(first != revision)
        #expect(first != AssistantReplyReceipt(messageID: UUID(), text: "Reply", bubbleIndex: 0))
        let encoded = try JSONEncoder().encode(Payload.assistantRepliesRead(.init(receipts: [first, repeated, revision])))
        guard case .assistantRepliesRead(let payload) = try JSONDecoder().decode(Payload.self, from: encoded) else {
            Issue.record("Expected assistant reply read receipts")
            return
        }
        #expect(payload.receipts == [first, repeated, revision])
    }

    @Test("Snapshot carries plan and implementation state separately and tolerates older senders")
    func codingPlanBriefingSync() throws {
        let activity = CodingPlanActivity(
            id: UUID(), threadID: "draft", projectID: UUID(), title: "Extension support", goal: "Load extensions",
            branch: nil, createdAt: .now, updatedAt: .now, planningStatus: "ready",
            implementationStatus: "unimplemented", implementationEvidence: "No implementation started",
            implementationThreadID: nil, currentVersionID: UUID(), currentVersionTitle: "Final design",
            approvedVersionID: nil, versionCount: 3, featureExcerpt: "- Discover installed extensions"
        )
        let data = try JSONEncoder().encode(SnapshotPayload(projects: [], sessions: [], briefingPlans: [activity]))
        let snapshot = try JSONDecoder().decode(SnapshotPayload.self, from: data)
        #expect(snapshot.briefingPlans == [activity])
        let legacy = try JSONDecoder().decode(SnapshotPayload.self, from: Data(#"{"projects":[],"sessions":[]}"#.utf8))
        #expect(legacy.briefingPlans == nil)
    }

    @Test("file edit notifications preserve detected script diffs and decode older updates")
    func detectedFileEditsSync() throws {
        var tool = ToolCall(id: "script", name: "exec_command", input: ["cmd": .string("python3 patch.py")], result: "")
        let changes = [DetectedShellFileChange(
            path: "/repo/item.swift", kind: .deleted, addedLines: 0, removedLines: 1,
            diff: "@@ -1 +0,0 @@\n-let item = 1", isAmbiguous: true
        )]
        tool.setDetectedShellFileChanges(changes)
        let payload = Payload.sessionUpdate(SessionUpdatePayload(
            sessionID: "session", kind: .messageUpdated,
            message: ChatMessage(role: .assistant, blocks: [.toolCall(tool)]),
            fileEditsChanged: true
        ))
        let decoded = try JSONDecoder().decode(Payload.self, from: JSONEncoder().encode(payload))
        guard case .sessionUpdate(let update) = decoded else {
            Issue.record("Expected session update")
            return
        }
        #expect(update.fileEditsChanged == true)
        #expect(update.message?.blocks.first?.toolCall?.detectedShellFileChanges == changes)

        let legacy = try JSONDecoder().decode(SessionUpdatePayload.self, from: Data(
            #"{"sessionID":"session","kind":"statusChanged"}"#.utf8
        ))
        #expect(legacy.fileEditsChanged == nil)
    }

    @Test("paired account identity supports older hosts and preserves assignment defaults")
    func accountAssigneeIdentity() throws {
        let legacy = try JSONDecoder().decode(AutopilotAccountStatus.self, from: Data(#"{"isSignedIn":true,"name":"Member"}"#.utf8))
        #expect(legacy.userID == nil)
        let account = AutopilotAccountStatus(isSignedIn: true, userID: "member", name: "Member")
        let restored = try JSONDecoder().decode(AutopilotAccountStatus.self, from: JSONEncoder().encode(account))
        #expect(restored.userID == "member")
    }

    @Test("document briefings and on-demand content round trip")
    func documentBriefingSyncRoundTrip() throws {
        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let document = MobileBriefingDocument(
            id: id, title: "Release notes", format: "markdown", projectId: nil,
            createdAt: .now, updatedAt: .now
        )
        let snapshot = Payload.snapshot(SnapshotPayload(
            projects: [], sessions: [], briefingDocuments: [document]
        ))
        let decodedSnapshot = try JSONDecoder().decode(Payload.self, from: JSONEncoder().encode(snapshot))
        guard case .snapshot(let value) = decodedSnapshot else {
            Issue.record("Expected snapshot")
            return
        }
        #expect(value.briefingDocuments?.first?.id == id)

        let requestID = UUID()
        let result = Payload.briefingContentResult(BriefingContentResultPayload(
            clientRequestID: requestID, briefingID: id, ok: true,
            content: "# Release notes", assets: [MobileBriefingAsset(path: "images/chart.png", byteCount: 42)]
        ))
        let decodedResult = try JSONDecoder().decode(Payload.self, from: JSONEncoder().encode(result))
        guard case .briefingContentResult(let value) = decodedResult else {
            Issue.record("Expected briefing content result")
            return
        }
        #expect(value.clientRequestID == requestID)
        #expect(value.content == "# Release notes")
        #expect(value.assets?.first?.path == "images/chart.png")

        let chunk = Payload.briefingContentResult(BriefingContentResultPayload(
            clientRequestID: requestID, briefingID: id, assetPath: "images/chart.png",
            ok: true, assetBase64: "AQID", assetOffset: 512, assetTotalBytes: 1_024
        ))
        let decodedChunk = try JSONDecoder().decode(Payload.self, from: JSONEncoder().encode(chunk))
        guard case .briefingContentResult(let file) = decodedChunk else {
            Issue.record("Expected briefing file chunk")
            return
        }
        #expect(file.assetOffset == 512)
        #expect(file.assetTotalBytes == 1_024)
    }

    @Test("thread changes carry optional full-file diff")
    func threadChangesCarryFullFileDiff() throws {
        let payload = Payload.threadChangesResult(
            ThreadChangesResultPayload(
                clientRequestID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                sessionID: "thread-1",
                ok: true,
                turnEdits: [
                    SyncFileEdit(
                        path: "/tmp/example.swift",
                        name: "example.swift",
                        containsWrite: false,
                        hunks: [SyncEditHunk(oldString: "old", newString: "new")],
                        fullFileDiff: "--- before\n+++ after\n@@ full file @@\n-old\n+new"
                    )
                ],
                uncommitted: []
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .threadChangesResult(let result) = decoded else {
            Issue.record("Expected thread changes result payload")
            return
        }

        #expect(result.turnEdits.first?.fullFileDiff?.contains("@@ full file @@") == true)
    }

    @Test("thread changes decode when full-file diff is absent")
    func threadChangesDecodeWithoutFullFileDiff() throws {
        let json = """
        {
          "path": "/tmp/example.swift",
          "name": "example.swift",
          "containsWrite": false,
          "hunks": [
            { "oldString": "old", "newString": "new" }
          ]
        }
        """.data(using: .utf8)!

        let decoded = try JSONDecoder().decode(SyncFileEdit.self, from: json)

        #expect(decoded.fullFileDiff == nil)
        #expect(decoded.hunks.first?.newString == "new")
    }

    @Test("pair request carries APNs environment")
    func pairRequestCarriesAPNsEnvironment() throws {
        let payload = Payload.pairRequest(
            PairRequestPayload(
                mobilePubkeyHex: String(repeating: "a", count: 64),
                displayName: "iPhone",
                platform: "iOS",
                appVersion: "1.2.3",
                apnsEnvironment: "sandbox"
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .pairRequest(let request) = decoded else {
            Issue.record("Expected pair request payload")
            return
        }

        #expect(request.apnsEnvironment == "sandbox")
    }

    @Test("push token carries provider and token")
    func pushTokenCarriesProviderAndToken() throws {
        let payload = Payload.pushToken(
            PushTokenPayload(provider: "fcm", token: "fcm-token")
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .pushToken(let token) = decoded else {
            Issue.record("Expected push token payload")
            return
        }

        #expect(token.provider == "fcm")
        #expect(token.token == "fcm-token")
        #expect(token.environment == nil)
    }

    @Test("snapshot carries briefing and settings data")
    func snapshotCarriesBriefingAndSettingsData() throws {
        let projectId = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let levelsByModel: [String: [ReasoningLevel]] = [
            "codex:gpt-5.4": .levels(["low", "high"]),
            "acp:example::default": []
        ]
        let settings = MobileSettingsSnapshot(
            selectedAgentProvider: .codex,
            selectedModel: "gpt-5.4",
            selectedACPClientId: "",
            selectedEffort: "high",
            permissionMode: .acceptEdits,
            summarizationProvider: "selectedClient",
            summarizationProviderDisplayName: "Thread Model",
            openAISummarizationEndpoint: "https://api.openai.com/v1",
            openAISummarizationModel: "",
            notificationsEnabled: true,
            focusMode: false,
            autoArchiveEnabled: true,
            archiveRetentionDays: 7,
            autoPreviewSettings: AttachmentAutoPreviewSettings(),
            availableEfforts: ["auto", "low", "medium", "high"],
            reasoningLevelsByModel: levelsByModel
        )
        let payload = Payload.snapshot(
            SnapshotPayload(
                projects: [],
                sessions: [],
                branchBriefings: [
                    MobileBranchBriefing(
                        projectId: projectId,
                        branch: "main",
                        briefing: "Current work summary",
                        updatedAt: Date(timeIntervalSince1970: 10),
                        createdAt: Date(timeIntervalSince1970: 5)
                    )
                ],
                threadSummaries: [
                    MobileThreadSummary(
                        sessionId: "thread-1",
                        projectId: projectId,
                        branch: "main",
                        title: "Fix sync",
                        summary: "Added mobile sync fields",
                        updatedAt: Date(timeIntervalSince1970: 11)
                    )
                ],
                ciStatuses: [
                    MobileProjectCIStatus(
                        projectId: projectId,
                        status: ProjectCIStatus(
                            owner: "rxlab",
                            repo: "rxcode",
                            branch: "main",
                            found: true,
                            overallState: .failure,
                            lastUpdated: "2026-05-31T00:00:00Z",
                            headSha: "abc123",
                            prNumber: 42,
                            prState: "open",
                            prUrl: "https://github.com/rxlab/rxcode/pull/42",
                            workflows: [],
                            failing: [
                                CIFailingWorkflow(
                                    workflowName: "Tests",
                                    htmlUrl: "https://github.com/rxlab/rxcode/actions/runs/1"
                                )
                            ]
                        )
                    )
                ],
                settings: settings
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .snapshot(let snapshot) = decoded else {
            Issue.record("Expected snapshot payload")
            return
        }

        #expect(snapshot.branchBriefings?.first?.briefing == "Current work summary")
        #expect(snapshot.branchBriefings?.first?.createdAt == Date(timeIntervalSince1970: 5))
        #expect(snapshot.threadSummaries?.first?.title == "Fix sync")
        #expect(snapshot.ciStatuses?.first?.status.overallState == .failure)
        #expect(snapshot.ciStatuses?.first?.status.prNumber == 42)
        #expect(snapshot.settings?.selectedAgentProvider == .codex)
        #expect(snapshot.settings?.permissionMode == .acceptEdits)
        #expect(snapshot.settings?.reasoningLevelsByModel == levelsByModel)

        var legacySettings = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any])
        legacySettings.removeValue(forKey: "reasoningLevelsByModel")
        let legacy = try JSONDecoder().decode(MobileSettingsSnapshot.self, from: JSONSerialization.data(withJSONObject: legacySettings))
        #expect(legacy.reasoningLevelsByModel == nil)
        #expect(legacy.selectedEffort == "high")
    }

    @Test("session summary carries todo items")
    func sessionSummaryCarriesTodoItems() throws {
        let projectId = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let todos = [
            TodoItem(id: 0, content: "Inspect Codex plan", activeForm: "Inspecting Codex plan", status: .completed),
            TodoItem(id: 1, content: "Sync mobile list", activeForm: "Syncing mobile list", status: .inProgress)
        ]
        let payload = Payload.snapshot(
            SnapshotPayload(
                projects: [],
                sessions: [
                    SessionSummary(
                        id: "thread-1",
                        projectId: projectId,
                        title: "Fix Codex todo sync",
                        updatedAt: Date(timeIntervalSince1970: 12),
                        isPinned: false,
                        isArchived: false,
                        progress: SessionProgressSnapshot(done: 1, total: 2, inProgress: true),
                        todos: todos
                    )
                ]
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .snapshot(let snapshot) = decoded else {
            Issue.record("Expected snapshot payload")
            return
        }

        #expect(snapshot.sessions.first?.todos == todos)
        #expect(snapshot.sessions.first?.progress?.total == 2)
    }

    @Test("snapshot carries agent usage")
    func snapshotCarriesAgentUsage() throws {
        let payload = Payload.snapshot(
            SnapshotPayload(
                projects: [],
                sessions: [],
                usage: MobileUsageSnapshot(
                    claudeCode: RateLimitUsage(
                        fiveHourPercent: 42,
                        sevenDayPercent: 13,
                        fiveHourResetsAt: Date(timeIntervalSince1970: 100),
                        sevenDayResetsAt: Date(timeIntervalSince1970: 200)
                    ),
                    codex: RateLimitUsage(
                        fiveHourPercent: 7,
                        sevenDayPercent: 55,
                        fiveHourResetsAt: nil,
                        sevenDayResetsAt: Date(timeIntervalSince1970: 300)
                    )
                )
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .snapshot(let snapshot) = decoded else {
            Issue.record("Expected snapshot payload")
            return
        }

        #expect(snapshot.usage?.hasAnyUsage == true)
        #expect(snapshot.usage?.claudeCode?.fiveHourPercent == 42)
        #expect(snapshot.usage?.claudeCode?.sevenDayResetsAt == Date(timeIntervalSince1970: 200))
        #expect(snapshot.usage?.codex?.sevenDayPercent == 55)
        #expect(snapshot.usage?.codex?.sevenDayResetsAt == Date(timeIntervalSince1970: 300))
    }

    @Test("snapshot without usage decodes to nil")
    func snapshotWithoutUsageDecodesToNil() throws {
        let payload = Payload.snapshot(SnapshotPayload(projects: [], sessions: []))
        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .snapshot(let snapshot) = decoded else {
            Issue.record("Expected snapshot payload")
            return
        }
        #expect(snapshot.usage == nil)
        #expect(snapshot.hostMetrics == nil)
    }

    @Test("snapshot carries host metrics")
    func snapshotCarriesHostMetrics() throws {
        let payload = Payload.snapshot(
            SnapshotPayload(
                projects: [],
                sessions: [],
                hostMetrics: HostMetricsSnapshot(
                    cpuUsagePercent: 37.5,
                    memoryUsedBytes: 8_000_000_000,
                    memoryTotalBytes: 16_000_000_000,
                    thermalState: .fair,
                    sampledAt: Date(timeIntervalSince1970: 500)
                )
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .snapshot(let snapshot) = decoded else {
            Issue.record("Expected snapshot payload")
            return
        }

        #expect(snapshot.hostMetrics?.cpuUsagePercent == 37.5)
        #expect(snapshot.hostMetrics?.memoryUsedBytes == 8_000_000_000)
        #expect(snapshot.hostMetrics?.thermalState == .fair)
        #expect(snapshot.hostMetrics?.memoryUsedPercent == 50)
    }

    @Test("host metrics tolerates an unknown thermal state")
    func hostMetricsToleratesUnknownThermalState() throws {
        // Simulate a newer desktop sending a thermal state this build predates.
        let json = """
        {"cpuUsagePercent":10,"memoryUsedBytes":1,"memoryTotalBytes":2,\
        "thermalState":"meltdown","sampledAt":0}
        """
        let decoded = try JSONDecoder().decode(HostMetricsSnapshot.self, from: Data(json.utf8))
        #expect(decoded.thermalState == .unknown)
    }

    @Test("settings update round trips")
    func settingsUpdateRoundTrips() throws {
        let payload = Payload.settingsUpdate(
            MobileSettingsUpdatePayload(
                selectedEffort: "medium",
                permissionMode: .auto,
                focusMode: true
            )
        )

        let data = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .settingsUpdate(let update) = decoded else {
            Issue.record("Expected settings update payload")
            return
        }

        #expect(update.selectedEffort == "medium")
        #expect(update.permissionMode == .auto)
        #expect(update.focusMode == true)
    }

    @Test("remote folder picker payloads round trip")
    func remoteFolderPickerPayloadsRoundTrip() throws {
        let requestID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let request = Payload.folderTreeRequest(
            FolderTreeRequestPayload(
                clientRequestID: requestID,
                path: "/Users/test/Desktop",
                depth: 1
            )
        )

        let requestData = try JSONEncoder().encode(request)
        let decodedRequest = try JSONDecoder().decode(Payload.self, from: requestData)
        guard case .folderTreeRequest(let folderRequest) = decodedRequest else {
            Issue.record("Expected folder tree request")
            return
        }
        #expect(folderRequest.clientRequestID == requestID)
        #expect(folderRequest.path == "/Users/test/Desktop")
        #expect(folderRequest.depth == 1)

        let result = Payload.folderTreeResult(
            FolderTreeResultPayload(
                clientRequestID: requestID,
                requestedPath: "/Users/test/Desktop",
                ok: true,
                root: RemoteFolderNode(
                    name: "Desktop",
                    path: "/Users/test/Desktop",
                    children: [
                        RemoteFolderNode(name: "RxCode", path: "/Users/test/Desktop/RxCode")
                    ]
                )
            )
        )

        let resultData = try JSONEncoder().encode(result)
        let decodedResult = try JSONDecoder().decode(Payload.self, from: resultData)
        guard case .folderTreeResult(let folderResult) = decodedResult else {
            Issue.record("Expected folder tree result")
            return
        }
        #expect(folderResult.ok)
        #expect(folderResult.root?.children.first?.name == "RxCode")
    }

    @Test("mobile create project payloads round trip")
    func mobileCreateProjectPayloadsRoundTrip() throws {
        let requestID = UUID(uuidString: "BBBBBBBB-CCCC-DDDD-EEEE-FFFFFFFFFFFF")!
        let projectID = UUID(uuidString: "CCCCCCCC-DDDD-EEEE-FFFF-000000000000")!
        let request = Payload.createProjectRequest(
            CreateProjectRequestPayload(
                clientRequestID: requestID,
                path: "/Users/test/Desktop/RxCode"
            )
        )

        let requestData = try JSONEncoder().encode(request)
        let decodedRequest = try JSONDecoder().decode(Payload.self, from: requestData)
        guard case .createProjectRequest(let createRequest) = decodedRequest else {
            Issue.record("Expected create project request")
            return
        }
        #expect(createRequest.clientRequestID == requestID)
        #expect(createRequest.path == "/Users/test/Desktop/RxCode")

        let result = Payload.createProjectResult(
            CreateProjectResultPayload(
                clientRequestID: requestID,
                ok: true,
                project: Project(
                    id: projectID,
                    name: "RxCode",
                    path: "/Users/test/Desktop/RxCode"
                )
            )
        )

        let resultData = try JSONEncoder().encode(result)
        let decodedResult = try JSONDecoder().decode(Payload.self, from: resultData)
        guard case .createProjectResult(let createResult) = decodedResult else {
            Issue.record("Expected create project result")
            return
        }
        #expect(createResult.ok)
        #expect(createResult.project?.id == projectID)
        #expect(createResult.project?.name == "RxCode")
    }

    @Test("mobile delete project payloads round trip")
    func mobileDeleteProjectPayloadsRoundTrip() throws {
        let requestID = UUID(uuidString: "DDDDDDDD-EEEE-FFFF-0000-111111111111")!
        let projectID = UUID(uuidString: "EEEEEEEE-FFFF-0000-1111-222222222222")!
        let request = Payload.deleteProjectRequest(
            DeleteProjectRequestPayload(clientRequestID: requestID, projectID: projectID)
        )

        let requestData = try JSONEncoder().encode(request)
        let decodedRequest = try JSONDecoder().decode(Payload.self, from: requestData)
        guard case .deleteProjectRequest(let deleteRequest) = decodedRequest else {
            Issue.record("Expected delete project request")
            return
        }
        #expect(deleteRequest.clientRequestID == requestID)
        #expect(deleteRequest.projectID == projectID)

        let result = Payload.deleteProjectResult(
            DeleteProjectResultPayload(
                clientRequestID: requestID,
                projectID: projectID,
                ok: true
            )
        )

        let resultData = try JSONEncoder().encode(result)
        let decodedResult = try JSONDecoder().decode(Payload.self, from: resultData)
        guard case .deleteProjectResult(let deleteResult) = decodedResult else {
            Issue.record("Expected delete project result")
            return
        }
        #expect(deleteResult.ok)
        #expect(deleteResult.projectID == projectID)
        #expect(deleteResult.errorMessage == nil)
    }

    @Test("autopilot request payload round trips with an encoded body")
    func autopilotRequestRoundTrips() throws {
        let requestID = UUID(uuidString: "AAAAAAAA-1111-2222-3333-444444444444")!
        let innerBody = try JSONEncoder().encode(AutopilotSecretsEnvRefBody(repo: "octocat/hello", envId: "env-123"))
        let request = Payload.autopilotRequest(
            AutopilotRequestPayload(
                clientRequestID: requestID,
                domain: .secrets,
                operation: .secretsGetBundle,
                body: innerBody
            )
        )

        let data = try JSONEncoder().encode(request)
        let decoded = try JSONDecoder().decode(Payload.self, from: data)
        guard case .autopilotRequest(let req) = decoded else {
            Issue.record("Expected autopilot request")
            return
        }
        #expect(req.clientRequestID == requestID)
        #expect(req.domain == AutopilotDomain.secrets.rawValue)
        #expect(req.operation == AutopilotOp.secretsGetBundle.rawValue)
        let innerDecoded = try JSONDecoder().decode(AutopilotSecretsEnvRefBody.self, from: #require(req.body))
        #expect(innerDecoded.repo == "octocat/hello")
        #expect(innerDecoded.envId == "env-123")
    }

    @Test("autopilot result payload round trips and preserves failure detail")
    func autopilotResultRoundTrips() throws {
        let requestID = UUID(uuidString: "BBBBBBBB-5555-6666-7777-888888888888")!
        let workflows = MobileReleaseWorkflowList(items: [
            MobileReleaseWorkflow(
                id: "wf-1",
                workflowPath: ".github/workflows/release.yml",
                workflowName: "Release",
                isSelected: true,
                isReleaseWorkflow: true,
                hasWorkflowDispatch: true,
                inputs: nil
            )
        ])
        let okResult = Payload.autopilotResult(
            AutopilotResultPayload(
                clientRequestID: requestID,
                domain: AutopilotDomain.release.rawValue,
                operation: AutopilotOp.releaseListWorkflows.rawValue,
                ok: true,
                body: try JSONEncoder().encode(workflows)
            )
        )
        let okData = try JSONEncoder().encode(okResult)
        guard case .autopilotResult(let decodedOK) = try JSONDecoder().decode(Payload.self, from: okData) else {
            Issue.record("Expected autopilot result")
            return
        }
        #expect(decodedOK.ok)
        let decodedWorkflows = try JSONDecoder().decode(MobileReleaseWorkflowList.self, from: #require(decodedOK.body))
        #expect(decodedWorkflows.items.first?.displayName == "Release")

        let failure = Payload.autopilotResult(
            AutopilotResultPayload(
                clientRequestID: requestID,
                domain: AutopilotDomain.docs.rawValue,
                operation: AutopilotOp.docsList.rawValue,
                ok: false,
                errorMessage: "Not signed in."
            )
        )
        let failureData = try JSONEncoder().encode(failure)
        guard case .autopilotResult(let decodedFailure) = try JSONDecoder().decode(Payload.self, from: failureData) else {
            Issue.record("Expected autopilot result")
            return
        }
        #expect(!decodedFailure.ok)
        #expect(decodedFailure.errorMessage == "Not signed in.")
        #expect(decodedFailure.body == nil)
    }
}
