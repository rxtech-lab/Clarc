import Foundation
import Testing
@testable import RxCodeCore

@Suite struct DesignMockTests {
    private func mock(_ root: DesignMock.Node) -> DesignMock {
        .init(title: "Library", startScreenID: "home", screens: [.init(id: "home", name: "Home", root: root)])
    }

    @Test func unknownKindsRoundTripWithAWarnedPlaceholder() throws {
        let json = #"{"schemaVersion":1,"title":"Library","startScreenID":"home","initialState":{},"screens":[{"id":"home","name":"Home","root":{"id":"map","kind":"MapView"}}]}"#
        let result = try DesignMock.load(Data(json.utf8))
        #expect(result.screens.first?.root.kind == .unsupported("MapView"))
        #expect(result.validate().map(\.severity) == [.warning])
        #expect(try DesignMock.load(JSONEncoder().encode(result)) == result)
    }

    @Test func brokenReferencesAndDuplicateIDsBlockPublication() {
        let child = DesignMock.Node(id: "same", kind: .button, actions: [.navigate("missing"), .toggleState("absent")])
        let issues = mock(.init(id: "same", kind: .vstack, children: [child])).validate()
        #expect(issues.filter { $0.severity == .error }.count == 3)
    }

    @Test func boundedInputBeforeNodeDecode() throws {
        #expect(throws: DesignFormatError.self) { try DesignMock.preflight(Data(repeating: 32, count: 8193), byteLimit: 8192) }
        var root = DesignMock.Node(id: "leaf", kind: .text)
        for index in 1...16 { root = .init(id: "level-\(index)", kind: .vstack, children: [root]) }
        let deep = try JSONEncoder().encode(mock(root))
        #expect(throws: DesignFormatError.self) { try DesignMock.load(deep) }
        let wide = mock(.init(id: "list", kind: .list, children: (1...64).map { .init(id: "\($0)", kind: .text) }))
        #expect(throws: DesignFormatError.self) { try DesignMock.load(JSONEncoder().encode(wide)) }
        var full = wide
        full.screens = (1...13).map { .init(id: "\($0)", name: "\($0)", root: .init(id: "r\($0)", kind: .text)) }
        #expect(throws: DesignFormatError.self) { try DesignMock.load(JSONEncoder().encode(full)) }
    }

    @Test func commentsFollowStableElementsAndKeepTheirOrigin() {
        let version = UUID()
        let notes = ["toggle", "removed"].map {
            DesignComment(planID: UUID(), versionID: version, screenID: "old", nodeID: $0, nodeLabel: "Old name", text: "Change", source: .simulator)
        }
        let carried = DesignMock.carryForward(comments: notes, to: mock(.init(id: "toggle", kind: .toggle, props: ["label": "New name"])))
        #expect(carried.map(\.status) == [.open, .orphaned])
        #expect(carried[0].screenID == "home")
        #expect(carried[0].nodeLabel == "New name")
        #expect(carried.allSatisfy { $0.versionID == version })
    }
}

