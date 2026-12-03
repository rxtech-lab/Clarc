import Testing
import RxCodeCore
@testable import RxCodeDesignKit

@MainActor @Test func navigationSheetsAndSharedState() {
    let screens = ["home", "detail", "edit"].map { DesignMock.Screen(id: $0, name: $0, root: .init(id: $0, kind: .text)) }
    let runtime = DesignRuntime(.init(title: "Sample", startScreenID: "home", screens: screens, initialState: ["enabled": false, "name": ""]))
    runtime.run([.navigate("detail"), .presentSheet("edit", detent: .medium)])
    #expect(runtime.visibleScreenID == "edit")
    #expect(runtime.sheet?.detent == .medium)
    runtime.run([.setState("name", "Changed"), .toggleState("enabled"), .dismiss])
    #expect(runtime.visibleScreenID == "detail")
    #expect(runtime.state == ["enabled": true, "name": "Changed"])
    runtime.run([.back, .back])
    #expect(runtime.visibleScreenID == "home")
    runtime.run([.presentSheet("detail", detent: .large), .navigate("edit"), .back])
    #expect(runtime.sheet?.detent == .large)
    #expect(runtime.visibleScreenID == "detail")
}

