import Foundation
import RxCodeCore
import SwiftData
import XCTest

final class ChatThreadExternalDataTests: XCTestCase {
    func testMissingExternalCodingPlanCanBeReadAlongsideHealthyPlan() throws {
        let files = FileManager.default
        let directory = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: directory) }
        let config = ModelConfiguration(url: directory.appendingPathComponent("threads.store"))
        let project = UUID()
        let largePlan = Data(repeating: 65, count: 2 * 1024 * 1024)
        let healthyPlan = Data("{}".utf8)
        try autoreleasepool {
            let container = try ModelContainer(for: ChatThread.self, configurations: config)
            let context = ModelContext(container)
            for (id, data) in [("damaged", largePlan), ("healthy", healthyPlan)] {
                let row = ChatThread(id: id, projectId: project)
                row.codingPlanData = data
                context.insert(row)
            }
            try context.save()
        }

        let urls = try XCTUnwrap(files.enumerator(at: directory, includingPropertiesForKeys: nil))
        let externalFile = try XCTUnwrap(urls.compactMap { $0 as? URL }.first {
            $0.deletingLastPathComponent().lastPathComponent == "_EXTERNAL_DATA" &&
                (try? Data(contentsOf: $0)) == largePlan
        })
        try files.removeItem(at: externalFile)

        let reopened = try ModelContainer(for: ChatThread.self, configurations: config)
        let context = ModelContext(reopened)
        let rows = try context.fetch(FetchDescriptor<ChatThread>(predicate: #Predicate { $0.codingPlanData != nil }))
        let damaged = try XCTUnwrap(rows.first { $0.id == "damaged" })
        XCTAssertNil(damaged.readableCodingPlanData)
        let healthy = try XCTUnwrap(rows.first { $0.id == "healthy" })
        XCTAssertEqual(healthy.readableCodingPlanData, healthyPlan)
    }
}
