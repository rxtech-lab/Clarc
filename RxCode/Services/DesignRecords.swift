import Foundation
import RxCodeCore
import SwiftData

nonisolated struct DesignVersion: Identifiable, Sendable {
    let id: UUID
    let planID: UUID
    let number: Int
    let createdAt: Date
    let platform: DesignPlatform
    let mock: DesignMock?
    let data: Data
    let web: WebDesignVersionMetadata?

    init(
        id: UUID,
        planID: UUID,
        number: Int,
        createdAt: Date,
        platform: DesignPlatform = .iOS,
        mock: DesignMock?,
        data: Data,
        web: WebDesignVersionMetadata? = nil
    ) {
        self.id = id
        self.planID = planID
        self.number = number
        self.createdAt = createdAt
        self.platform = platform
        self.mock = mock
        self.data = data
        self.web = web
    }

    var title: String { web?.title ?? mock?.title ?? String(localized: "Untitled Design") }
    var isWeb: Bool { platform == .web || web != nil }
    var json: String { String(decoding: data, as: UTF8.self) }
}

@Model final class DesignVersionRecord {
    @Attribute(.unique) var id: UUID
    var planID: UUID
    var number: Int
    var title: String
    var mockData: Data
    var createdAt: Date
    /// Nil for legacy native rows saved prior to platform selection.
    var platformRaw: String? = nil
    /// Present for Web design versions; stores encoded `WebDesignVersionMetadata`.
    var webMetadataData: Data? = nil

    init(_ version: DesignVersion) {
        id = version.id
        planID = version.planID
        number = version.number
        title = version.title
        mockData = version.data
        createdAt = version.createdAt
        platformRaw = version.platform.rawValue
        webMetadataData = version.web.flatMap { try? JSONEncoder().encode($0) }
    }

    func version() throws -> DesignVersion {
        let resolvedPlatform = platformRaw.flatMap(DesignPlatform.init(rawValue:)) ?? .iOS
        if let webMetadataData {
            let web = try JSONDecoder().decode(WebDesignVersionMetadata.self, from: webMetadataData)
            return .init(
                id: id,
                planID: planID,
                number: number,
                createdAt: createdAt,
                platform: .web,
                mock: nil,
                data: webMetadataData,
                web: web
            )
        }
        return .init(
            id: id,
            planID: planID,
            number: number,
            createdAt: createdAt,
            platform: resolvedPlatform,
            mock: try DesignMock.load(mockData),
            data: mockData,
            web: nil
        )
    }

    var decodedWebMetadata: WebDesignVersionMetadata? {
        webMetadataData.flatMap { try? JSONDecoder().decode(WebDesignVersionMetadata.self, from: $0) }
    }
}

@Model final class DesignCommentRecord {
    @Attribute(.unique) var id: UUID
    var planID: UUID
    /// The version the author actually saw, including comments from a lagging simulator or Web preview.
    var versionID: UUID
    var screenID: String
    var nodeID: String
    var nodeLabel: String
    var text: String
    var source: String = "canvas"
    var status: String = "open"
    var originVersionNumber: Int? = nil
    var originPagePath: String? = nil
    var originPageName: String? = nil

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
        originVersionNumber = comment.originVersionNumber
        originPagePath = comment.originPagePath
        originPageName = comment.originPageName
    }

    var comment: DesignComment {
        .init(
            id: id,
            planID: planID,
            versionID: versionID,
            screenID: screenID,
            nodeID: nodeID,
            nodeLabel: nodeLabel,
            text: text,
            source: .init(rawValue: source) ?? .canvas,
            status: .init(rawValue: status) ?? .open,
            originVersionNumber: originVersionNumber,
            originPagePath: originPagePath,
            originPageName: originPageName
        )
    }
}
