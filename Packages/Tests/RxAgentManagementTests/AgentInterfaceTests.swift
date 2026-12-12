import RxAgentManagement
import Testing

@MainActor
struct AgentInterfaceTests {
    let avatar = AgentAvatarSource(key: .init(provider: "fixture", account: "me", id: "id"),
                                   revision: "1", fallback: .initials("A")) { _ in nil }

    @Test func providerParityAndDispatch() {
        var calls: [AgentCapacity] = []
        var ops = AgentOperations()
        for action in AgentCapacity.allCases { ops.register(action) { calls.append(action) } }
        let ids = AgentCapacity.allCases.map(\.rawValue).reversed() + ["future", "memory"]
        let local = LocalAgent(name: "A", avatar: avatar, capacities: ids, operations: ops)
        let cloud = CloudAgent(name: "A", avatar: avatar, capacities: ids, operations: ops)
        for section in AgentSection.allCases {
            #expect(local.actions(in: section) == cloud.actions(in: section))
        }
        #expect(cloud.actions(in: .workspace).filter { $0 == .memory }.count == 1)
        for action in AgentCapacity.allCases { cloud.perform(action) }
        #expect(calls == AgentCapacity.allCases)
    }

    @Test func legacyEmptyAndUnavailable() {
        var calls = 0
        var ops = AgentOperations()
        ops.register(.editAgent) { calls += 1 }
        ops.register(.remoteDesktop) { calls += 1 }
        ops.register(.voiceChat, enabled: false) { calls += 1 }
        func make(_ ids: [String]?) -> CloudAgent {
            CloudAgent(name: "A", avatar: avatar, capacities: ids, operations: ops)
        }
        make(nil).editAgent()
        make(nil).openRemoteDesktop()
        make([]).editAgent()
        let future = make(["voiceChat", "remoteDesktop", "memory"])
        #expect(!future.supports(.memory))
        #expect(future.supports(.voiceChat) && !future.enabled(.voiceChat))
        future.startVoiceChat()
        #expect(calls == 1)
        future.openRemoteDesktop()
        #expect(calls == 2)
    }
}
