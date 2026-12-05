import Foundation
import ImageIO
import UniformTypeIdentifiers

/// A standalone Markdown image request can appear in a plan or in the
/// replacement side of a reviewer's suggestion. Code samples stay literal.
nonisolated enum CodingPlanImages {
    static func resolve(
        _ response: String, generate: (String) async throws -> URL
    ) async throws -> String {
        guard response.contains("](generate-image)") else { return response }
        var lines = response.components(separatedBy: "\n")
        var fence: Substring?
        var suggestion = false
        var replacement = false
        var generated: [String: URL] = [:]
        for index in lines.indices {
            let sourceLine = lines[index]
            guard !sourceLine.hasPrefix("    "), !sourceLine.hasPrefix("\t") else { continue }
            let line = sourceLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = fence {
                if line.count >= open.count, line.allSatisfy({ $0 == open.first }) {
                    fence = nil
                    suggestion = false
                    replacement = false
                    continue
                }
                if suggestion, line == "---" { replacement = true }
                guard suggestion && replacement else { continue }
            } else if let marker = line.first, marker == "`" || marker == "~" {
                let run = line.prefix { $0 == marker }
                if run.count >= 3 {
                    fence = run
                    suggestion = line == "```suggestion"
                    continue
                }
            }
            guard let match = line.wholeMatch(of: #/!\[([^\[\]]+)\]\(generate-image\)/#) else { continue }
            let prompt = String(match.1)
            try Task.checkCancellation()
            let url: URL
            if let existing = generated[prompt] { url = existing }
            else {
                url = try await generate(prompt)
                generated[prompt] = url
            }
            if let destination = sourceLine.range(of: "(generate-image)", options: .backwards) {
                lines[index].replaceSubrange(destination, with: "(\(url.absoluteString))")
            }
        }
        return lines.joined(separator: "\n")
    }

    static func directory(for planID: UUID) -> URL {
        URL.applicationSupportDirectory.appending(path: "RxCode/PlanImages/\(planID.uuidString)", directoryHint: .isDirectory)
    }

    /// Save a stable, bounded illustration independent of the provider's output directory.
    @concurrent static func save(path: String, planID: UUID) async throws -> URL {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 1440] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw PlanningTurnError(message: "The image provider returned an unreadable plan image.")
        }
        return try write(image, planID: planID)
    }

    @concurrent static func splitSheet(path: String, planID: UUID) async throws -> [URL] {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                       kCGImageSourceCreateThumbnailWithTransform: true,
                       kCGImageSourceThumbnailMaxPixelSize: 2880] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let sheet = CGImageSourceCreateThumbnailAtIndex(source, 0, options),
              sheet.width >= 2, sheet.height >= 2 else {
            throw PlanningTurnError(message: "The provider returned an unreadable storyboard sheet.")
        }
        return try panels(of: sheet).map { try write($0, planID: planID) }
    }

    static func panels(of sheet: CGImage) throws -> [CGImage] {
        let width = sheet.width / 2
        let height = sheet.height / 2
        return try (0..<4).map { index in
            let x = index.isMultiple(of: 2) ? 0 : width
            let y = index < 2 ? 0 : height
            let bounds = CGRect(x: x, y: y, width: x == 0 ? width : sheet.width - x,
                                height: y == 0 ? height : sheet.height - y)
            guard let panel = sheet.cropping(to: bounds) else { throw CocoaError(.fileReadCorruptFile) }
            return panel
        }
    }

    private static func write(_ image: CGImage, planID: UUID) throws -> URL {
        let data = NSMutableData()
        guard let output = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(output, image, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
        guard CGImageDestinationFinalize(output) else { throw CocoaError(.fileWriteUnknown) }
        try Task.checkCancellation()
        let directory = directory(for: planID)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: "\(UUID().uuidString).jpg")
        try (data as Data).write(to: url, options: .atomic)
        return url
    }
}
