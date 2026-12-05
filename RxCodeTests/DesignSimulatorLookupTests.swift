import Foundation
import RxCodeCore
import RxCodeDesignKit
import SwiftUI
import XCTest
@testable import RxCode

@MainActor final class DesignSimulatorLookupTests: XCTestCase {
    private func fixture(_ name: String) throws -> Data {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(forResource: name, withExtension: "json"))
        return try Data(contentsOf: url)
    }

    func testSimulatorLaunchUsesSelectedXcodeAndDevice() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let contents = root.appending(path: "Xcode Beta.app/Contents")
        let developer = contents.appending(path: "Developer")
        let simulator = developer.appending(path: "Applications/Simulator.app")
        let hub = contents.appending(path: "Applications/DeviceHub.app")
        let id = UUID().uuidString

        XCTAssertThrowsError(try DesignSimulatorSession.openArguments(for: id, developerDirectory: developer))
        try FileManager.default.createDirectory(at: simulator, withIntermediateDirectories: true)
        XCTAssertEqual(try DesignSimulatorSession.openArguments(for: id, developerDirectory: developer),
                       ["-a", simulator.path, "--args", "-CurrentDeviceUDID", id])
        try FileManager.default.createDirectory(at: hub, withIntermediateDirectories: true)
        XCTAssertEqual(try DesignSimulatorSession.openArguments(for: id, developerDirectory: developer),
                       ["-a", hub.path, "devices://device/open?id=\(id)"])
    }

    func testInnermostTaggedElementAndSystemOverlays() throws {
        let tree = try JSONDecoder().decode(JSONValue.self, from: fixture("design-maestro-hierarchy"))
        func hit(_ x: Double, _ y: Double) -> String? { MaestroDesignDriver.designNodeID(in: tree, at: CGPoint(x: x/400, y: y/800)) }
        XCTAssertEqual(hit(36, 83), "favorites")
        XCTAssertEqual(hit(67, 100), "favorites")
        XCTAssertEqual(hit(180, 250), "section")
        XCTAssertNil(hit(20, 20))
        XCTAssertNil(hit(50, 600))
        let taggedButton: JSONValue = ["attributes": ["bounds": "[0,0][50,50]", "type": "Button",
                                                     "resource-id": "design-node-keyboard-settings"]]
        XCTAssertEqual(MaestroDesignDriver.designNodeID(in: taggedButton, at: .init(x: 0.5, y: 0.5)), "keyboard-settings")
    }

    func testDeviceInventoryAndPlayerAcknowledgmentWithoutAnInputDriver() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let data = root.appending(path: "Data", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        let player = root.appending(path: "Bundled.app", directoryHint: .isDirectory)
        let signature = player.appending(path: "_CodeSignature", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: signature, withIntermediateDirectories: true)
        // The simulated installed copy needs a build fingerprint even when Xcode disables signing.
        let info = ["CFBundleExecutable": "Player", "CFBundleVersion": "1",
                    "CFBundleIdentifier": DesignPlayerRequest.bundleID, "CFBundlePackageType": "APPL"]
        try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
            .write(to: player.appending(path: "Info.plist"))
        try Data("executable fixture".utf8).write(to: player.appending(path: "Player"))
        try Data("resource seal fixture".utf8).write(to: signature.appending(path: "CodeResources"))
        let installed = root.appending(path: "Installed.app", directoryHint: .isDirectory)
        try FileManager.default.copyItem(at: player, to: installed)
        actor Simctl {
            var commands: [String] = []
            var acknowledges = true
            func sendStaleAck() { acknowledges = false }
            func run(_ args: [String], data: URL, installed: URL) throws -> Data {
                commands.append(args[0])
                switch args[0] {
                case "list":
                    if args[1] == "runtimes" { return Data(#"{"runtimes":[{"identifier":"test.iOS-26","version":"26.0","isAvailable":true}]}"#.utf8) }
                    return Data(#"{"devices":{"test.iOS-26":[{"udid":"off","name":"iPad","deviceTypeIdentifier":"test.iPad-Air","state":"Shutdown","isAvailable":true},{"udid":"on","name":"Phone","deviceTypeIdentifier":"test.iPhone-17","state":"Booted","isAvailable":true},{"udid":"duo","name":"Fold","deviceTypeIdentifier":"test.iPhone-Duo","state":"Booted","isAvailable":true}]}}"#.utf8)
                case "get_app_container": return Data((args.last == "app" ? installed.path : data.path).utf8)
                case "openurl":
                    let url = try XCTUnwrap(args.last.flatMap(URL.init(string:)))
                    let request = try XCTUnwrap(DesignPlayerRequest(url: url))
                    let documents = data.appending(path: "Documents")
                    _ = try DesignMock.load(Data(contentsOf: request.designFile(in: documents)))
                    let ack = acknowledges ? request : .init(plan: request.plan, version: UUID(), request: request.request)
                    try JSONEncoder().encode(ack).write(to: request.acknowledgment(in: documents), options: .atomic)
                    return Data()
                default: throw DesignFormatError("Unexpected simctl command \(args[0])")
                }
            }
        }
        let cli = Simctl()
        let simulator = DesignSimulatorSession(player: player, acknowledgmentTimeout: .milliseconds(240)) { args, _ in
            try await cli.run(args, data: data, installed: installed)
        }
        let devices = try await simulator.devices()
        XCTAssertEqual(devices.map(\.id), ["on", "off"])
        let json = try fixture("sample.rxdesign")
        let v = DesignVersion(id: UUID(), planID: UUID(), number: 2, createdAt: .now, mock: try DesignMock.load(json), data: json)
        let loaded = try await simulator.load(v, on: devices[0]) { _ in }
        XCTAssertEqual(loaded.request.version, v.id)
        await cli.sendStaleAck()
        do {
            _ = try await simulator.load(v, on: devices[0]) { _ in }
            XCTFail("A stale acknowledgement was accepted.")
        } catch { XCTAssertTrue(error.localizedDescription.contains("did not confirm")) }
        let commands = await cli.commands
        XCTAssertFalse(commands.contains("boot") || commands.contains("install") || commands.contains("build"))
    }

    func testOlderSimulatorCommentKeepsConfirmedOriginWhileFollowingNewVersion() throws {
        let store = ThreadStore.inMemory()
        let id = UUID(), s = ChatSession(id: id.uuidString, projectId: UUID(), title: "Test", messages: [])
        store.upsert(s.summary)
        try store.saveCodingPlan(.init(id: id, goal: "Test", source: "", configuration: .init(planner: .init(provider: .codex, id: "fixture", displayName: "Fixture"), reviewers: [])))
        var mock = try DesignMock.load(fixture("sample.rxdesign"))
        let old = try store.saveDesignVersion(mock, planID: id)
        mock.screens[0].root.children.removeLast()
        try store.saveDesignVersion(mock, planID: id)
        for node in ["favorites", "preferences"] {
            try store.saveDesignComment(.init(planID: id, versionID: old.id, screenID: "home", nodeID: node, nodeLabel: "", text: "Adjust", source: .simulator))
        }
        let comments = try store.designComments(planID: id)
        XCTAssertEqual(comments.first { $0.nodeID == "favorites" }?.status, .open)
        XCTAssertEqual(comments.first { $0.nodeID == "preferences" }?.status, .orphaned)
        XCTAssertEqual(Set(comments.map(\.versionID)), [old.id])
    }

    func testQuickDeviceFramesInLightAndDarkAppearance() throws {
        var mock = try DesignMock.load(fixture("sample.rxdesign"))
        let tabs = DesignMock.Node(id: "tabs", kind: .tabView, props: ["tabs": [
            ["screenID": "home", "title": "Library", "symbol": "books.vertical"],
            ["screenID": "book", "title": "Chapters", "symbol": "list.bullet"]
        ]])
        mock.screens.append(.init(id: "tabs", name: "Tabs", root: tabs))
        let split = DesignMock.Node(id: "split", kind: .navigationSplitView, children: [
            .init(id: "sidebar", kind: .text, props: ["text": "Reading list"]),
            .init(id: "detail", kind: .text, props: ["text": "Selected book"])
        ])
        mock.screens.append(.init(id: "split", name: "Split", root: split))
        let runtime = DesignRuntime(mock)
        func capture(_ device: DesignDevice, _ color: ColorScheme, _ name: String) throws {
            let canvas = DesignQuickCanvas(runtime: runtime, device: device, rotated: false, appearance: color,
                                          interaction: .interact, selectedID: nil, commenting: .constant(nil), select: { _ in }) { _ in EmptyView() }
            let size = NSSize(width: 850, height: 620)
            let host = NSHostingView(rootView: canvas.frame(width: size.width, height: size.height))
            let window = NSWindow(contentRect: .init(origin: .zero, size: size), styleMask: .borderless, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = host
            defer { window.close() }
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let png = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            XCTAssertGreaterThan(png.count, 6000, "The device preview must contain rendered content.")
            let attachment = XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
            attachment.name = "\(device.name)-\(color == .dark ? "dark" : "light")-\(name)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
        for scheme in [ColorScheme.light, .dark] {
            for device in DesignDevice.allCases {
                runtime.show("tabs")
                try capture(device, scheme, "tabs")
            }
            runtime.show("split")
            try capture(.foldable, scheme, "split")
            runtime.show("book")
            try capture(.iPad, scheme, "sections")
            for detent in [DesignMock.Detent.medium, .large] {
                runtime.run([.presentSheet("settings", detent: detent)])
                try capture(.iPhone, scheme, detent.rawValue)
            }
        }
    }

    func testPlayerAcknowledgesHotReloadWithoutInstallingAgain() async throws {
        guard let udid = ProcessInfo.processInfo.environment["RXCODE_TEST_SIM_UDID"], !udid.isEmpty else {
            throw XCTSkip("RXCODE_TEST_SIM_UDID is unset.")
        }
        actor Commands {
            var args: [[String]] = []
            func run(_ args: [String], _ timeout: Int) async throws -> Data {
                self.args.append(args)
                return try await DesignCommand.run("/usr/bin/xcrun", ["simctl"] + args, timeout: timeout)
            }
            func reset() { args = [] }
        }
        let commands = Commands()
        let simulator = DesignSimulatorSession(run: { try await commands.run($0, $1) })
        let inventory = try await simulator.devices()
        let device = try XCTUnwrap(inventory.first { $0.id == udid && $0.booted && $0.supported }, "Select a booted, supported iPhone or iPad.")
        let planID = UUID()
        var mock = try DesignMock.load(fixture("sample.rxdesign"))
        func version(_ n: Int, data: Data? = nil) throws -> DesignVersion {
            try .init(id: UUID(), planID: planID, number: n, createdAt: .now, mock: mock, data: data ?? JSONEncoder().encode(mock))
        }
        let v1 = try version(1)
        let first = try await simulator.load(v1, on: device) { _ in }
        XCTAssertEqual(first.request.version, v1.id)
        await commands.reset()
        mock.screens[0].root.children[2].props["label"] = "Review chapters"
        mock.screens[0].root.children[2].actions = [.presentSheet("book", detent: .large)]
        let v2 = try version(2)
        let second = try await simulator.load(v2, on: device) { _ in }
        XCTAssertEqual(second.request.version, v2.id)
        let display = try await simulator.display(second)
        XCTAssertEqual(display.loaded, second.request)
        let calls = await commands.args
        XCTAssertFalse(calls.contains { ["install", "build"].contains($0.first) })
        do {
            _ = try await simulator.load(version(3, data: Data("broken".utf8)), on: device) { _ in }
            XCTFail("A malformed design must never receive an acknowledgement")
        } catch {
            let prior = try await simulator.display(second)
            XCTAssertEqual(prior.loaded, second.request)
        }
        guard let path = DesignCommand.binary("maestro", additional: [NSHomeDirectory() + "/.maestro/bin"]) else {
            throw XCTSkip("The version handshake passed. Interactive element checks require Maestro.")
        }
        // Reload the valid version to dismiss the player's validation diagnostic.
        let reloaded = try await simulator.load(v2, on: device) { _ in }
        let driver = MaestroDesignDriver(executable: path, device: udid)
        let tree = try await driver.hierarchy()
        func bounds(ofID id: String, in node: JSONValue) -> CGRect? {
            if node["attributes"]?["resource-id"]?.stringValue == "design-node-" + id {
                return MaestroDesignDriver.bounds(node["attributes"]?["bounds"]?.stringValue)
            }
            for child in node["children"]?.arrayValue ?? [] {
                if let rect = bounds(ofID: id, in: child) { return rect }
            }
            return nil
        }
        let displaySize = try MaestroDesignDriver.hit(tree, fraction: .init(x: 1, y: 1)).point
        let toggle = try XCTUnwrap(bounds(ofID: "favorites", in: tree))
        let fraction = CGPoint(x: toggle.midX/displaySize.x, y: toggle.midY/displaySize.y)
        XCTAssertEqual(MaestroDesignDriver.designNodeID(in: tree, at: fraction), "favorites")
        try await driver.tap(fraction)
        XCTAssertTrue(tree.description.contains("Review chapters"))
        let button = try XCTUnwrap(bounds(ofID: "preferences", in: tree))
        try await driver.tap(.init(x: button.midX/displaySize.x, y: button.midY/displaySize.y))
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        var after = try await simulator.display(reloaded)
        while after.screenID != "book", ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(150))
            after = try await simulator.display(reloaded)
        }
        XCTAssertEqual(after.screenID, "book")
    }
}

