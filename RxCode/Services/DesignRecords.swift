import Foundation
import RxCodeCore
import SwiftData

nonisolated struct DesignVersion: Identifiable, Sendable {
    let id: UUID
    let planID: UUID
    let number: Int
    let createdAt: Date
    let mock: DesignMock
    let data: Data
    var json: String { String(decoding: data, as: UTF8.self) }
}

@Model final class DesignVersionRecord {
    @Attribute(.unique) var id: UUID
    var planID: UUID
    var number: Int
    var title: String
    var mockData: Data
    var createdAt: Date

    init(_ version: DesignVersion) {
        id = version.id
        planID = version.planID
        number = version.number
        title = version.mock.title
        mockData = version.data
        createdAt = version.createdAt
    }

    func version() throws -> DesignVersion {
        .init(id: id, planID: planID, number: number, createdAt: createdAt, mock: try DesignMock.load(mockData), data: mockData)
    }
}

@Model final class DesignCommentRecord {
    @Attribute(.unique) var id: UUID
    var planID: UUID
    /// The version the author actually saw, including comments from a lagging simulator.
    var versionID: UUID
    var screenID: String
    var nodeID: String
    var nodeLabel: String
    var text: String
    var source: String = "canvas"
    var status: String = "open"

    init(_ comment: DesignComment) {
        id = comment.id
        planID = comment.planID
        versionID = comment.versionID
        screenID = comment.screenID
        nodeID = comment.nodeID
        nodeLabel = comment.nodeLabel
        text = comment.text
        source = comment.source.rawValue
        status = comment.status.rawValue
    }

    var comment: DesignComment {
        .init(id: id, planID: planID, versionID: versionID, screenID: screenID, nodeID: nodeID, nodeLabel: nodeLabel,
              text: text, source: .init(rawValue: source) ?? .canvas, status: .init(rawValue: status) ?? .open)
    }
}

