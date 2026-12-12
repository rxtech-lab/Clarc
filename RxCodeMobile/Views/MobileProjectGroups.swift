import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeSync
import SwiftUI

struct MobileProjectGroups: View {
    @EnvironmentObject private var state: MobileAppState
    let projectID: UUID
    let creating: Bool
    @State private var cloud: [ProjectGroup] = []
    @State private var contacts: [GroupMember] = []

    private var api: CloudAgentClient {
        let account = RxAuthService.shared.user?.id
        return CloudAgentClient { @MainActor refresh in
            guard let account, RxAuthService.shared.user?.id == account else { return nil }
            let token = await RxAuthService.shared.accessToken(forceRefresh: refresh)
            return RxAuthService.shared.user?.id == account ? token : nil
        }
    }

    var body: some View {
        let hub = state.agentHub
        let local = hub.agents.map { GroupMember(id: $0.id.uuidString, name: $0.profile.displayName, cloud: false) }
        ProjectGroupView(projectID: projectID, projects: state.projects, members: local + contacts,
                         groups: (hub.projectGroups ?? []) + cloud, creating: creating) { command in
            let mixed = command.cloud && command.action == .create && command.members?.contains(where: { !$0.cloud }) == true
            if !command.cloud || mixed {
                guard hub.projectGroups != nil else { throw GroupFailure("Update RxCode on the paired Mac to use groups.") }
                var request = AgentRequestPayload(operation: .projectGroup)
                request.groupCommand = command
                _ = try await state.performAgentRequest(request)
                if mixed, let fresh = try? await api.projectGroups() { cloud = fresh }
            } else {
                let result = try await api.projectCommand(command)
                cloud.removeAll { $0.id == command.groupID }
                cloud.append(result.group)
            }
        }
        .task(id: RxAuthService.shared.user?.id) {
            cloud = []
            contacts = []
            let client = api
            guard RxAuthService.shared.user != nil else { return }
            contacts = (try? await client.contacts().contacts.filter { $0.status == "active" }.map {
                GroupMember(id: $0.id, name: $0.name, cloud: true)
            }) ?? []
            for await fresh in client.groupSnapshots() {
                guard !Task.isCancelled else { break }
                cloud = fresh.map { group in cloud.first { $0.id == group.id && $0.revision > group.revision } ?? group }
            }
        }
    }
}
