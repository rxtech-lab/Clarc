import Foundation
import RxCodeCore

enum XcodeDesignPreview {
    // The first JIT link for a large macOS app can take several minutes.
    nonisolated static let renderTimeoutSeconds = 14 * 60

    nonisolated static func render(file: URL, project: URL, index: Int, workspaceID: String = "", scheme: String = "") async throws -> Data {
        let connection = MCPAppConnection(detail: .init(name: "Xcode", scope: .project, transport: .stdio, url: nil,
            command: "/usr/bin/xcrun", args: ["mcpbridge"], env: [:], projectPath: project.path),
            timeoutSeconds: renderTimeoutSeconds + 30)
        let schema: [JSONValue]
        do { schema = try await connection.nativeToolDescriptors() }
        catch { throw IDEToolError.handlerFailed("Open the project in Xcode and allow external agents in Xcode Settings → Intelligence. \(error.localizedDescription)") }
        return try await render(file: file, project: project, index: index, workspaceID: workspaceID, scheme: scheme,
                                schema: schema, callNativeTool: connection.callNativeTool)
    }

    nonisolated static func render(file: URL, project: URL, index: Int, workspaceID: String, scheme: String,
                                   schema: [JSONValue], callNativeTool: (String, [String: JSONValue]) async throws -> JSONValue) async throws -> Data {
        guard let renderer = schema.first(where: { $0["name"]?.stringValue == "RenderPreview" }),
              let properties = renderer["inputSchema"]?["properties"]?.objectValue else {
            throw IDEToolError.handlerFailed("Xcode did not advertise RenderPreview. Check external agent access in Xcode Settings → Intelligence.")
        }
        let root = project.standardizedFileURL.resolvingSymlinksInPath().path
        let path = file.standardizedFileURL.resolvingSymlinksInPath().path
        guard file.pathExtension.lowercased() == "swift", path.hasPrefix(root + "/"), index >= 0 else {
            throw IDEToolError.invalidArguments("Choose a Swift source file in the selected project and a nonnegative preview index.")
        }
        let workspace = workspaceFile(for: file, in: project)
        var args: [String: JSONValue] = [:]
        if let workspaceKey = ["tabIdentifier", "workspaceIdentifier"].first(where: { properties[$0] != nil }) {
            if !workspaceID.isEmpty { args[workspaceKey] = .string(workspaceID) }
            else if workspaceKey == "workspaceIdentifier",
                    schema.contains(where: { $0["name"]?.stringValue == "XcodeOpenWorkspace" }),
                    let workspace {
                let opened = try await callNativeTool("XcodeOpenWorkspace", ["path": .string(workspace.path)])
                if opened["isError"]?.boolValue == true { throw IDEToolError.handlerFailed(textBlocks(opened).joined(separator: "\n")) }
                guard let id = matchingWorkspace(in: opened, root: workspace.path) else {
                    throw IDEToolError.handlerFailed("Xcode opened the project without returning its workspace identifier.")
                }
                args[workspaceKey] = .string(id)
            }
            else {
                let listTool = schema.contains { $0["name"]?.stringValue == "XcodeListWorkspaces" } ? "XcodeListWorkspaces" : "XcodeListWindows"
                let listing = try await callNativeTool(listTool, [:])
                if listing["isError"]?.boolValue == true { throw IDEToolError.handlerFailed(textBlocks(listing).joined(separator: "\n")) }
                guard let id = matchingWorkspace(in: listing, root: root) else {
                    throw IDEToolError.handlerFailed("Open this project in Xcode or enter its workspace tab identifier in the preview sheet.")
                }
                args[workspaceKey] = .string(id)
            }
        }
        guard let pathKey = ["sourceFilePath", "filePath", "path"].first(where: { properties[$0] != nil }) else {
            throw IDEToolError.handlerFailed("This version of RenderPreview does not advertise a source path.")
        }
        let sourceRoot = workspace?.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath().path ?? root
        guard path.hasPrefix(sourceRoot + "/") else {
            throw IDEToolError.invalidArguments("The Swift source is outside the selected Xcode workspace.")
        }
        let context = args
        let available = Set(schema.compactMap { $0["name"]?.stringValue })
        func call(_ tool: String, _ fields: [String: JSONValue] = [:]) async throws -> JSONValue {
            try await callNativeTool(tool, context.merging(fields) { _, field in field })
        }
        var sourcePath = String(path.dropFirst(sourceRoot.count + 1))
        if available.contains("XcodeRead") {
            let read = try await call("XcodeRead", ["filePath": .string(path), "limit": .number(1)])
            if let resolved = payload(read)?["filePath"]?.stringValue { sourcePath = resolved }
        }
        args[pathKey] = .string(sourcePath)
        if properties["timeout"] != nil { args["timeout"] = .number(Double(renderTimeoutSeconds)) }
        if properties["previewDefinitionIndexInFile"] != nil { args["previewDefinitionIndexInFile"] = .number(Double(index)) }

        func switchScheme(_ name: String) async throws {
            guard available.contains("XcodeSwitchScheme") else {
                throw IDEToolError.handlerFailed("Select the scheme '\(name)' in Xcode, then render the preview again.")
            }
            let result = try await call("XcodeSwitchScheme", ["schemeName": .string(name)])
            if result["isError"]?.boolValue == true { throw IDEToolError.handlerFailed(diagnostic(result)) }
        }

        let requested = scheme.trimmingCharacters(in: .whitespacesAndNewlines)
        if !requested.isEmpty { try await switchScheme(requested) }
        var output = try await callNativeTool("RenderPreview", args)
        if requested.isEmpty, diagnostic(output).localizedCaseInsensitiveContains("Active scheme does not build this file") {
            let required = ["XcodeListSchemes", "GetFileCompilerFlags", "XcodeSwitchScheme"]
            guard required.allSatisfy(available.contains) else {
                throw IDEToolError.handlerFailed("Select a scheme in Xcode that builds \(file.lastPathComponent), then render the preview again.")
            }
            let listing = try await call("XcodeListSchemes")
            if listing["isError"]?.boolValue == true { throw IDEToolError.handlerFailed(diagnostic(listing)) }
            let schemes = payload(listing)?["schemes"]?.arrayValue ?? []
            var candidates: [String] = []
            for entry in schemes where entry["isActive"]?.boolValue == false {
                guard let name = entry["name"]?.stringValue,
                      schemes.filter({ $0["name"]?.stringValue == name }).count == 1 else { continue }
                // Default schemes share their target's name. Verify source membership before switching.
                let flags = try await call("GetFileCompilerFlags", ["filePath": .string(sourcePath), "targetName": .string(name)])
                if flags["isError"]?.boolValue != true, payload(flags)?["compilerFlags"]?.stringValue != nil {
                    candidates.append(name)
                }
                if candidates.count > 1 { break }
            }
            guard candidates.count == 1, let candidate = candidates.first else {
                let names = schemes.compactMap { ($0["disambiguatedName"] ?? $0["name"])?.stringValue }
                let choices = names.isEmpty ? "" : " Available schemes: " + names.joined(separator: ", ") + "."
                throw IDEToolError.handlerFailed("Choose a scheme that builds \(file.lastPathComponent) in the preview sheet or pass its name as scheme." + choices)
            }
            try await switchScheme(candidate)
            output = try await callNativeTool("RenderPreview", args)
        }
        if output["isError"]?.boolValue != true, let data = try snapshot(in: output) { return data }
        throw IDEToolError.handlerFailed(diagnostic(output))
    }

    nonisolated private static func payload(_ result: JSONValue) -> JSONValue? {
        result["structuredContent"] ?? textBlocks(result).compactMap {
            try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8))
        }.first
    }

    nonisolated static func diagnostic(_ result: JSONValue) -> String {
        let body = payload(result)
        if let data = body?["data"]?.stringValue { return data }
        if let errors = body?["errors"]?.arrayValue?.compactMap({ $0["message"]?.stringValue }), !errors.isEmpty {
            return errors.joined(separator: "\n")
        }
        return textBlocks(result).first ?? "Xcode returned no preview screenshot."
    }

    nonisolated static func workspaceFile(for source: URL, in root: URL) -> URL? {
        let root = root.standardizedFileURL.resolvingSymlinksInPath()
        var folder = source.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        while folder.path == root.path || folder.path.hasPrefix(root.path + "/") {
            let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])) ?? []
            for ext in ["xcworkspace", "xcodeproj"] {
                let candidates = items.filter { $0.pathExtension == ext }
                if candidates.count == 1 { return candidates[0] }
                if candidates.count > 1 { return nil }
            }
            if folder.path == root.path { break }
            folder.deleteLastPathComponent()
        }
        return nil
    }

    nonisolated static func matchingWorkspace(in result: JSONValue, root: String) -> String? {
        let canonicalRoot = URL(fileURLWithPath: root).standardizedFileURL.resolvingSymlinksInPath().path
        var matches = Set<String>()
        func walk(_ value: JSONValue) {
            if let object = value.objectValue {
                if let path = object["workspacePath"]?.stringValue,
                   let id = (object["tabIdentifier"] ?? object["workspaceIdentifier"])?.stringValue {
                    let canonical = URL(fileURLWithPath: path).standardizedFileURL.resolvingSymlinksInPath().path
                    if canonical == canonicalRoot || canonical.hasPrefix(canonicalRoot + "/") { matches.insert(id) }
                }
                object.values.forEach(walk)
            } else if let list = value.arrayValue { list.forEach(walk) }
            else if let text = value.stringValue {
                if let decoded = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)), decoded.objectValue != nil || decoded.arrayValue != nil { walk(decoded) }
                for line in text.components(separatedBy: .newlines) where line.contains(root + "/") {
                    if let range = line.range(of: #"(?:tabIdentifier|workspaceIdentifier)\s*[:=]\s*[\w.-]+"#, options: .regularExpression),
                       let id = line[range].split(whereSeparator: { ":=".contains($0) }).last {
                        matches.insert(id.trimmingCharacters(in: .whitespaces))
                    }
                }
            }
        }
        walk(result)
        return matches.count == 1 ? matches.first : nil
    }

    nonisolated private static func textBlocks(_ result: JSONValue) -> [String] {
        result["content"]?.arrayValue?.compactMap { $0["text"]?.stringValue } ?? []
    }

    nonisolated static func snapshot(in output: JSONValue) throws -> Data? {
        if let image = output["content"]?.arrayValue?.first(where: { $0["type"]?.stringValue == "image" }),
           let base64 = image["data"]?.stringValue { return Data(base64Encoded: base64) }
        func file(_ value: JSONValue) -> URL? {
            if let object = value.objectValue {
                for key in ["previewSnapshotPath", "snapshotPath", "imagePath", "filePath", "path"] {
                    if let path = object[key]?.stringValue, path.hasPrefix("/") {
                        let url = URL(fileURLWithPath: path)
                        if ["png", "jpeg", "jpg", "heic"].contains(url.pathExtension.lowercased()) { return url }
                    }
                }
                return object.values.compactMap(file).first
            }
            return value.arrayValue?.compactMap(file).first
        }
        let values = [output] + textBlocks(output).compactMap { try? JSONDecoder().decode(JSONValue.self, from: Data($0.utf8)) }
        if let url = values.compactMap(file).first { return try Data(contentsOf: url) }
        return nil
    }
}
