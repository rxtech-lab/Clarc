import Foundation

/// Target platform chosen once when first creating a plan's design in Design Studio.
public enum DesignPlatform: String, Codable, CaseIterable, Identifiable, Sendable {
    case iOS
    case macOS
    case web

    public var id: Self { self }

    public var displayName: String {
        switch self {
        case .iOS: "iOS"
        case .macOS: "macOS"
        case .web: "Web"
        }
    }

    public var createButtonTitle: String {
        switch self {
        case .iOS: "Create iOS Design"
        case .macOS: "Create macOS Design"
        case .web: "Create Web Design"
        }
    }

    public var subtitle: String {
        switch self {
        case .iOS: "SwiftUI mobile canvas with iOS Simulator preview."
        case .macOS: "Mac-sized SwiftUI desktop canvas."
        case .web: "Runnable Next.js website previewed in the built-in browser."
        }
    }

    public var systemImage: String {
        switch self {
        case .iOS: "iphone"
        case .macOS: "macbook"
        case .web: "globe"
        }
    }

    public var isNative: Bool { self != .web }
}

/// How the user requested first-time design creation so retries preserve the same mode.
public enum DesignCreationMode: String, Codable, Equatable, Identifiable, Sendable {
    case draftWithAgent
    case startFromScratch

    public var id: String { rawValue }
}

/// Named route inside a Web design version.
public struct WebDesignRoute: Codable, Equatable, Hashable, Identifiable, Sendable {
    public var id: String { path }
    public let name: String
    public let path: String

    public init(name: String, path: String) {
        self.name = name
        self.path = Self.normalizePath(path)
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let name = try container.decode(String.self, forKey: .name)
        let rawPath = try container.decode(String.self, forKey: .path)
        self.init(name: name, path: rawPath)
    }

    public static func normalizePath(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "/" { return "/" }
        let withoutHash = trimmed.split(separator: "#", maxSplits: 1).first.map(String.init) ?? trimmed
        let withoutQuery = withoutHash.split(separator: "?", maxSplits: 1).first.map(String.init) ?? withoutHash
        var result = withoutQuery.hasPrefix("/") ? withoutQuery : "/" + withoutQuery
        while result.count > 1 && result.hasSuffix("/") { result.removeLast() }
        return result.isEmpty ? "/" : result
    }
}

/// Distinct build and verification stages for Web design candidates.
public enum WebDesignBuildStage: String, Codable, Equatable, Sendable {
    case runtimeDiscovery = "Runtime discovery"
    case dependencyInstall = "Dependency installation"
    case typecheck = "Type check"
    case build = "Build"
    case serverStart = "Preview server"
    case routeVerification = "Route verification"
    case renderVerification = "Page loading"
    case publishing = "Saving version"
}

/// Structured metadata persisted for each immutable Web design version.
public struct WebDesignVersionMetadata: Codable, Equatable, Sendable {
    public var title: String
    public var entryRoute: String
    public var routes: [WebDesignRoute]
    /// Absolute path to the immutable source folder (excluding node_modules and .next).
    public var sourceFolderPath: String
    /// Absolute path to the saved PNG snapshot captured from the verified entry page.
    public var snapshotPath: String?
    /// Relative POSIX path -> lowercase hex SHA-256 digest of every stored source file.
    public var fileFingerprints: [String: String]
    /// Locked package versions parsed from `package-lock.json` (and manifest fallback).
    public var dependencyVersions: [String: String]
    /// Node.js verification version recorded by older RxCode releases.
    public var verifiedNodeVersion: String
    /// Bun verification version, absent in designs published before Bun support.
    public var verifiedBunVersion: String?
    /// Stable `data-rxcode-id` identifiers discovered per normalized route path.
    public var routeElementIDs: [String: [String]]
    /// Human-readable labels for known stable element identifiers.
    public var elementLabels: [String: String]

    public init(
        title: String,
        entryRoute: String,
        routes: [WebDesignRoute],
        sourceFolderPath: String,
        snapshotPath: String?,
        fileFingerprints: [String: String],
        dependencyVersions: [String: String],
        verifiedNodeVersion: String = "",
        verifiedBunVersion: String? = nil,
        routeElementIDs: [String: [String]] = [:],
        elementLabels: [String: String] = [:]
    ) {
        self.title = title
        self.entryRoute = WebDesignRoute.normalizePath(entryRoute)
        self.routes = routes
        self.sourceFolderPath = sourceFolderPath
        self.snapshotPath = snapshotPath
        self.fileFingerprints = fileFingerprints
        self.dependencyVersions = dependencyVersions
        self.verifiedNodeVersion = verifiedNodeVersion
        self.verifiedBunVersion = verifiedBunVersion
        self.routeElementIDs = routeElementIDs
        self.elementLabels = elementLabels
    }

    public func route(for path: String) -> WebDesignRoute? {
        let normalized = WebDesignRoute.normalizePath(path)
        return routes.first { $0.path == normalized }
    }

    public func route(containingElementID elementID: String) -> String? {
        for route in routes {
            if routeElementIDs[route.path]?.contains(elementID) == true { return route.path }
        }
        return routeElementIDs.first(where: { $0.value.contains(elementID) })?.key
    }

    public func containsElement(_ elementID: String, onRoute routePath: String? = nil) -> Bool {
        if elementID.hasPrefix("page:") {
            let path = WebDesignRoute.normalizePath(String(elementID.dropFirst("page:".count)))
            return route(for: path) != nil
        }
        if let routePath {
            let normalized = WebDesignRoute.normalizePath(routePath)
            if routeElementIDs[normalized]?.contains(elementID) == true { return true }
        }
        return route(containingElementID: elementID) != nil
    }

    /// Carry forward Web comments across revisions while preserving their original version and page metadata.
    public static func carryForward(comments: [DesignComment], to metadata: Self) -> [DesignComment] {
        comments.map { original in
            var comment = original
            if original.nodeID.hasPrefix("page:") {
                let path = WebDesignRoute.normalizePath(String(original.nodeID.dropFirst("page:".count)))
                if let route = metadata.route(for: path) {
                    comment.screenID = route.path
                    comment.nodeLabel = route.name
                    if comment.status == .orphaned { comment.status = .open }
                } else {
                    comment.status = .orphaned
                }
            } else if let matchingRoute = metadata.route(containingElementID: original.nodeID) {
                comment.screenID = matchingRoute
                if let updatedLabel = metadata.elementLabels[original.nodeID], !updatedLabel.isEmpty {
                    comment.nodeLabel = updatedLabel
                }
                if comment.status == .orphaned { comment.status = .open }
            } else {
                comment.status = .orphaned
            }
            return comment
        }
    }
}
