import Foundation
import ImageIO
import RxCodeCore
import UniformTypeIdentifiers

/// Supplies a small starting point even when the selected planner has no filesystem tools.
nonisolated enum WebDesignWorkspace {
    private static let imageExtensions: Set<String> = ["png", "jpeg", "jpg", "webp", "gif", "svg", "avif"]

    static func websiteContext(cwd: String) -> String {
        guard cwd.hasPrefix("/") else { return "" }
        let root = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath()
        let entries = ["src/app/page.tsx", "app/page.tsx", "src/App.tsx", "src/App.jsx",
                       "src/App.vue", "src/pages/index.astro", "pages/index.tsx", "index.html"]
        let styles = ["src/app/globals.css", "app/globals.css", "src/index.css", "src/App.css", "style.css"]
        for directory in ["website", "apps/web", "web", "frontend", "client", ""] {
            let site = root.appendingPathComponent(directory)
            let paths = (entries + styles).compactMap { name -> (String, URL)? in
                let url = site.appendingPathComponent(name).resolvingSymlinksInPath()
                guard url.path.hasPrefix(root.path + "/"),
                      (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return nil }
                return (name, url)
            }
            guard paths.contains(where: { entries.contains($0.0) }) else { continue }
            var excerpts = paths.compactMap { name, url -> String? in
                guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
                defer { try? handle.close() }
                guard let bytes = try? handle.read(upToCount: 12_000) else { return nil }
                let relative = [directory, name].filter { !$0.isEmpty }.joined(separator: "/")
                return "--- \(relative) (excerpt) ---\n" + String(decoding: bytes, as: UTF8.self)
            }
            let publicFolder = site.appendingPathComponent("public").resolvingSymlinksInPath()
            if publicFolder.path.hasPrefix(root.path + "/"),
               let files = FileManager.default.enumerator(at: publicFolder, includingPropertiesForKeys: [.isRegularFileKey],
                                                         options: [.skipsHiddenFiles]) {
                var images: [String] = []
                for case let file as URL in files where imageExtensions.contains(file.pathExtension.lowercased()) {
                    guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { continue }
                    images.append(String(file.path.dropFirst(root.path.count + 1)))
                    if images.count == 200 { break }
                }
                if !images.isEmpty {
                    excerpts.append("Available project images:\n" + images.sorted().joined(separator: "\n"))
                }
            }
            return excerpts.joined(separator: "\n")
        }
        return ""
    }

    static func projectImage(_ path: String, cwd: String) throws -> URL {
        let root = URL(fileURLWithPath: cwd).standardizedFileURL.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(path).standardizedFileURL.resolvingSymlinksInPath()
        guard cwd.hasPrefix("/"), !path.hasPrefix("/"), !path.split(separator: "/").contains(".."),
              url.path.hasPrefix(root.path + "/"),
              imageExtensions.contains(url.pathExtension.lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
            throw DesignFormatError("Cannot import project image '\(path)'.")
        }
        return url
    }

    static func generatedPNG(at url: URL) throws -> Data {
        let data = NSMutableData()
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              let output = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            throw DesignFormatError("The image tool returned an unreadable image.")
        }
        CGImageDestinationAddImage(output, image, nil)
        guard CGImageDestinationFinalize(output) else { throw DesignFormatError("Could not save generated PNG.") }
        return data as Data
    }
}
