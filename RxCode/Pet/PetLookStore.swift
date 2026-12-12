import AppKit
import Foundation
import ImageIO
import Observation
import RxCodeCore
import RxAgentManagement

/// A data-only appearance plugin. Packs never execute code.
nonisolated struct PetLook: Codable, Identifiable, Equatable, Sendable {
    var version = 1
    var id: String
    var name: String
    var hue: Double = 0
    var saturation: Double = 1
    var accessory: String = "none"
    var columns: Int = 6
    var rows: Int = 8
    var customPoses: [String]?
    /// Nil uses the bundled robot; imported packs use an app-owned atlas.
    var atlasPath: String?
    var atlasPaths: [String]?
    var sheetCount: Int?
    var preset: String?
    /// Coordinates relative to one cell, in the range 0...1.
    var mouth: PetAnimationManifest.Mouth?
    var hasSpeechFrames: Bool?
    var live2D: Bool?

    var live2DFolder: URL? {
        guard live2D == true, let atlasPath else { return nil }
        return URL(fileURLWithPath: atlasPath).deletingLastPathComponent().appendingPathComponent("Live2D")
    }

    static let accessories = ["none", "star", "heart", "crown"]
    static let builtins: [PetLook] = [
        .init(id: "rxcode-buddy", name: "Robot", sheetCount: 4, preset: "robot", hasSpeechFrames: true),
        .init(id: "dog-buddy", name: "Dog", sheetCount: 4, preset: "dog", hasSpeechFrames: true),
        .init(id: "cat-buddy", name: "Cat", sheetCount: 4, preset: "cat", hasSpeechFrames: true),
        .init(id: "round-buddy", name: "Puff", sheetCount: 4, preset: "puff", hasSpeechFrames: true)
    ]

    func validated() throws -> Self {
        guard version == 1, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              name.count <= 80, hue.isFinite, (0...360).contains(hue),
              saturation.isFinite, (0...2).contains(saturation),
              Self.accessories.contains(accessory), (1...24).contains(columns), rows == 8 + (customPoses?.count ?? 0),
              AvatarDesign.validExtras(customPoses ?? []),
              (1...4).contains(sheetCount ?? 1),
              preset == nil || ["robot", "dog", "cat", "puff"].contains(preset ?? "") else {
            throw IDEToolError.invalidArguments("Invalid look. Use version 1, a name up to 80 characters, hue 0–360, saturation 0–2, a supported accessory, 1–24 columns and 8 standard rows followed by up to 8 named custom poses.")
        }
        if let mouth {
            guard [mouth.x, mouth.y, mouth.width, mouth.height].allSatisfy(\.isFinite),
                  mouth.x >= 0, mouth.y >= 0, mouth.width > 0, mouth.height > 0,
                  mouth.x + mouth.width <= 1, mouth.y + mouth.height <= 1 else {
                throw IDEToolError.invalidArguments("Mouth coordinates must fit within a normalized sprite cell.")
            }
        }
        return self
    }

    var character: PetCharacter {
        var result = preset.map(PetCharacter.preset) ?? PetCharacter.rxcodeBuddy
        if let atlasPath {
            result = PetCharacter(id: id, displayName: name,
                spriteSheetURL: URL(fileURLWithPath: atlasPath), expressionsURL: nil,
                animationManifestURL: nil, frameColumns: columns, frameRows: rows,
                overlaysExpressions: false)
            if hasSpeechFrames == true {
                let sheets = atlasPaths ?? [atlasPath]
                result.closedMouthSheetURLs = sheets.map { URL(fileURLWithPath: String($0.dropLast(4)) + "-closed.png") }
                result.openMouthSheetURLs = sheets.map { URL(fileURLWithPath: String($0.dropLast(4)) + "-open.png") }
            }
        }
        result.additionalSpriteSheetURLs = (atlasPaths ?? []).dropFirst().map { URL(fileURLWithPath: $0) }
            + (atlasPath == nil ? result.additionalSpriteSheetURLs : [])
        if (sheetCount ?? 1) > 1 { result.spriteFrameDuration = 0.08 }
        result.speechMouth = mouth
        result.displayName = name
        result.lookHue = hue
        result.lookSaturation = saturation
        result.lookAccessory = accessory
        return result
    }
}

@MainActor @Observable
final class PetLookStore {
    private(set) var looks: [PetLook]
    @ObservationIgnored private var thumbnails: [String: Data] = [:]
    @ObservationIgnored private var thumbnailRequests: [String: UUID] = [:]

    @ObservationIgnored private var spriteSheets: [String: Data] = [:]

    func mobileSprite(for id: String?) -> Data? { id.flatMap { spriteSheets[$0] } }

    func thumbnail(for id: String?) -> Data? {
        guard let id, let look = looks.first(where: { $0.id == id }) else { return nil }
        if thumbnailRequests[id] == nil {
            let token = UUID()
            thumbnailRequests[id] = token
            let character = look.character
            let animated = !isBuiltin(id)
            Task {
                let frames = await Task.detached(priority: .utility) {
                    PetLookThumbnail.frames(character, animated: animated)
                }.value
                guard thumbnailRequests[id] == token, let frames, let idle = frames.first else { return }
                thumbnails[id] = PetLookThumbnail.png(frame: idle, character: character)
                spriteSheets[id] = PetLookThumbnail.spritePNG(frames: frames, character: character)
                NotificationCenter.default.post(name: .agentArtworkChanged, object: self)
            }
        }
        return thumbnails[id]
    }

    private func invalidateThumbnail(_ id: String) {
        thumbnails[id] = nil
        spriteSheets[id] = nil
        thumbnailRequests[id] = nil
        NotificationCenter.default.post(name: .agentArtworkChanged, object: self)
    }

    private(set) var selectedID: String
    private let defaults: UserDefaults
    private let storageDirectory: URL?
    private static let looksKey = "pet.customLooks.v1"
    private static let selectionKey = "pet.selectedLook.v1"

    init(defaults: UserDefaults = .standard, storageDirectory: URL? = nil) {
        self.defaults = defaults
        self.storageDirectory = storageDirectory
        let saved = defaults.data(forKey: Self.looksKey)
            .flatMap { try? JSONDecoder().decode([PetLook].self, from: $0) } ?? []
        var ids = Set(PetLook.builtins.map(\.id))
        let available = PetLook.builtins + saved.filter {
            (try? $0.validated()) != nil && ids.insert($0.id).inserted
        }
        looks = available
        let id = defaults.string(forKey: Self.selectionKey) ?? PetLook.builtins[0].id
        selectedID = available.contains { $0.id == id } ? id : PetLook.builtins[0].id
        Task { [weak self] in await self?.consolidateDetailedDog() }
    }

    /// The original detailed pack became the bundled Dog. Keep its selection
    /// while removing an identical imported library entry; retain source files.
    func consolidateDetailedDog() async {
        guard let dog = PetLook.builtins.first(where: { $0.id == "dog-buddy" }) else { return }
        let candidates = looks.filter {
            !isBuiltin($0.id) && ["Dog", "Detailed Dog"].contains($0.name)
                && $0.hue == dog.hue && $0.saturation == dog.saturation
                && $0.accessory == dog.accessory && $0.columns == dog.columns
                && $0.rows == dog.rows && $0.sheetCount == dog.sheetCount
                && $0.hasSpeechFrames == dog.hasSpeechFrames && $0.mouth == dog.mouth
        }
        guard !candidates.isEmpty else { return }
        func sheets(_ look: PetLook) -> [URL] {
            let character = look.character
            return (character.spriteSheetURL.map { [$0] } ?? [])
                + character.additionalSpriteSheetURLs
                + character.closedMouthSheetURLs + character.openMouthSheetURLs
        }
        let bundled = sheets(dog)
        let sources = candidates.map { ($0.id, sheets($0)) }
        let duplicates = await Task.detached {
            Set(sources.compactMap { id, urls -> String? in
                guard urls.count == 12, bundled.count == 12,
                      zip(urls, bundled).allSatisfy({ FileManager.default.contentsEqual(atPath: $0.path, andPath: $1.path) }) else { return nil }
                return id
            })
        }.value
        // A user may edit a look while the file comparison runs.
        let removable = Set(candidates.filter { duplicates.contains($0.id) && looks.contains($0) }.map(\.id))
        guard !removable.isEmpty else { return }
        let updated = looks.filter { !removable.contains($0.id) }
        guard let data = try? JSONEncoder().encode(updated.filter { !isBuiltin($0.id) }) else { return }
        defaults.set(data, forKey: Self.looksKey)
        looks = updated
        for id in removable { invalidateThumbnail(id) }
        if removable.contains(selectedID) { try? select(dog.id) }
    }

    var selected: PetLook { looks.first { $0.id == selectedID } ?? PetLook.builtins[0] }
    func isBuiltin(_ id: String) -> Bool { PetLook.builtins.contains { $0.id == id } }

    func select(_ id: String) throws {
        guard looks.contains(where: { $0.id == id }) else { throw IDEToolError.invalidArguments("Unknown pet look ID.") }
        selectedID = id
        defaults.set(id, forKey: Self.selectionKey)
    }

    func save(_ look: PetLook, selectForDesktop: Bool = true) throws {
        let look = try look.validated()
        guard !isBuiltin(look.id) else { throw IDEToolError.invalidArguments("Duplicate a built-in look before editing it.") }
        var updated = looks
        if let index = updated.firstIndex(where: { $0.id == look.id }) { updated[index] = look }
        else { updated.append(look) }
        let data = try JSONEncoder().encode(updated.filter { !isBuiltin($0.id) })
        defaults.set(data, forKey: Self.looksKey)
        looks = updated
        invalidateThumbnail(look.id)
        if selectForDesktop { try select(look.id) }
    }

    func remove(_ id: String) throws {
        guard !isBuiltin(id), looks.contains(where: { $0.id == id }) else {
            throw IDEToolError.invalidArguments("Choose a saved custom look to remove.")
        }
        let updated = looks.filter { $0.id != id }
        defaults.set(try JSONEncoder().encode(updated.filter { !isBuiltin($0.id) }), forKey: Self.looksKey)
        looks = updated
        invalidateThumbnail(id)
        if selectedID == id { try select(PetLook.builtins[0].id) }
    }

    /// Read and decode off the main actor, then publish atomically to all pet views.
    func preparePack(at folder: URL) async throws -> PetLook {
        let storageDirectory = self.storageDirectory
        let look = try await Task.detached { () throws -> PetLook in
            let manifest = folder.appendingPathComponent("look.json")
            let values = try manifest.resourceValues(forKeys: [.fileSizeKey])
            guard (values.fileSize ?? 0) <= 16_384 else { throw IDEToolError.invalidArguments("Look manifest exceeds 16 KB.") }
            var look = try JSONDecoder().decode(PetLook.self, from: Data(contentsOf: manifest)).validated()
            if look.live2D == true {
                let directory = folder.appendingPathComponent("Live2D")
                let files = try Self.readModel(at: directory)
                return try Self.materializeModel(files, name: look.name, storageDirectory: storageDirectory)
            }
            let atlases = (0..<(look.sheetCount ?? 1)).map { index in
                folder.appendingPathComponent(index == 0 ? "atlas.png" : "atlas-\(index + 1).png")
            }
            var totalPixels = 0
            var files = atlases
            func validate(_ atlas: URL, expected: (Int, Int)? = nil) throws -> (Int, Int) {
                let size = try atlas.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                guard size <= 32 * 1024 * 1024,
                      let source = CGImageSourceCreateWithURL(atlas as CFURL, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                      let width = props[kCGImagePropertyPixelWidth] as? Int,
                      let height = props[kCGImagePropertyPixelHeight] as? Int,
                      width <= 8192, height <= 8192, width >= look.columns, height >= look.rows,
                      width % look.columns == 0, height % look.rows == 0,
                      CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else {
                    throw IDEToolError.invalidArguments("Each sheet must be a valid image up to 32 MB and 8192×8192 pixels, evenly divided into its frame grid.")
                }
                if let expected, expected != (width, height) {
                    throw IDEToolError.invalidArguments("Open and closed mouth sheets must match their body sheet's dimensions and grid.")
                }
                totalPixels += width * height
                guard totalPixels <= 67_108_864 else { throw IDEToolError.invalidArguments("The pack exceeds the 64 megapixel animation budget, including speech sheets.") }
                return (width, height)
            }
            for atlas in atlases {
                let dimensions = try validate(atlas)
                if look.hasSpeechFrames == true {
                    for state in ["closed", "open"] {
                        let speech = atlas.deletingLastPathComponent().appendingPathComponent(atlas.deletingPathExtension().lastPathComponent + "-\(state).png")
                        _ = try validate(speech, expected: dimensions)
                        files.append(speech)
                    }
                }
            }
            look.id = UUID().uuidString
            let base = try storageDirectory ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true).appendingPathComponent("RxCode/PetLooks")
            let root = base.appendingPathComponent(look.id)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            var paths: [String] = []
            for atlas in files {
                let destination = root.appendingPathComponent(atlas.lastPathComponent)
                try FileManager.default.copyItem(at: atlas, to: destination)
                if atlases.contains(atlas) { paths.append(destination.path) }
            }
            look.atlasPath = paths[0]
            look.atlasPaths = paths
            look.preset = nil
            return look
        }.value
        return look
    }

    func importPack(at folder: URL) async throws {
        let look = try await preparePack(at: folder)
        try save(look)
    }

    /// Write a portable pack to a fresh folder; never overwrite user files.
    func exportPack(id: String, to parent: URL? = nil) async throws -> URL {
        guard var look = looks.first(where: { $0.id == id }), let atlas = look.character.spriteSheetURL else {
            throw IDEToolError.invalidArguments("The look or its sprite atlas is unavailable.")
        }
        let character = look.character
        let atlases = [atlas] + character.additionalSpriteSheetURLs
        let hasSpeech = character.closedMouthSheetURLs.count == atlases.count && character.openMouthSheetURLs.count == atlases.count
        look.hasSpeechFrames = hasSpeech
        let modelFolder = look.live2DFolder
        look.atlasPath = nil
        look.atlasPaths = nil
        look.preset = nil
        look.sheetCount = atlases.count
        let portable = look
        return try await Task.detached {
            let desktop = try parent ?? FileManager.default.url(for: .desktopDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true)
            let name = portable.name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) ? String($0) : "-" }.joined()
            let folder = desktop.appendingPathComponent("Pet-\(name)-\(UUID().uuidString.prefix(8))")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            do {
                for (index, atlas) in atlases.enumerated() {
                    let filename = index == 0 ? "atlas.png" : "atlas-\(index + 1).png"
                    try FileManager.default.copyItem(at: atlas, to: folder.appendingPathComponent(filename))
                    if hasSpeech {
                        let stem = String(filename.dropLast(4))
                        try FileManager.default.copyItem(at: character.closedMouthSheetURLs[index], to: folder.appendingPathComponent(stem + "-closed.png"))
                        try FileManager.default.copyItem(at: character.openMouthSheetURLs[index], to: folder.appendingPathComponent(stem + "-open.png"))
                    }
                }
                if let modelFolder {
                    let files = try Self.readModel(at: modelFolder)
                    try Self.writeModel(files, to: folder.appendingPathComponent("Live2D"))
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                try encoder.encode(portable).write(to: folder.appendingPathComponent("look.json"), options: .atomic)
            } catch {
                try? FileManager.default.removeItem(at: folder)
                throw error
            }
            return folder
        }.value
    }

    func handle(_ args: JSONValue) async throws -> JSONValue {
        var exportedPath: String?
        switch args["action"]?.stringValue {
        case "guide":
            return .object(["skill": .string(try PetLookSkill.instructions())])
        case "export":
            exportedPath = try await exportPack(id: args["id"]?.stringValue ?? selectedID).path
        case "list": break
        case "set":
            guard let id = args["id"]?.stringValue else { throw IDEToolError.invalidArguments("id is required.") }
            try select(id)
        case "save":
            let source = args["id"]?.stringValue ?? selectedID
            guard var look = looks.first(where: { $0.id == source }), let name = args["name"]?.stringValue else {
                throw IDEToolError.invalidArguments("Provide a name and an existing source look ID.")
            }
            // Agent customization creates a new variant, preserving the source.
            look.id = UUID().uuidString
            look.name = name
            if let value = args["hue"] { guard let n = value.numberValue else { throw IDEToolError.invalidArguments("hue must be a number.") }; look.hue = n }
            if let value = args["saturation"] { guard let n = value.numberValue else { throw IDEToolError.invalidArguments("saturation must be a number.") }; look.saturation = n }
            if let value = args["accessory"] {
                guard let accessory = value.stringValue else { throw IDEToolError.invalidArguments("accessory must be a string.") }
                look.accessory = accessory
            }
            try save(look)
        case "import":
            guard let path = args["path"]?.stringValue, path.hasPrefix("/") else { throw IDEToolError.invalidArguments("An absolute pack folder path is required.") }
            try await importPack(at: URL(fileURLWithPath: path))
        default: throw IDEToolError.invalidArguments("Use guide, list, set, save, import or export.")
        }
        var result: [String: JSONValue] = ["selected_id": .string(selectedID), "looks": .array(looks.map {
            .object(["id": .string($0.id), "name": .string($0.name), "hue": .number($0.hue),
                     "saturation": .number($0.saturation), "accessory": .string($0.accessory)])
        })]
        if let exportedPath { result["exported_path"] = .string(exportedPath) }
        return .object(result)
    }
}

extension PetLook {
    /// Only the newly prepared pack is writable. Keep every other row from the source,
    /// including the matching speech variants, even if the designer redrew the whole atlas.
    nonisolated func replacingPose(_ pose: String, with generated: PetLook) throws -> PetLook {
        let names = ["idle", "working", "thinking", "resting", "wave", "walking", "happy", "surprised"] + (customPoses ?? [])
        let invalid = IDEToolError.invalidArguments("The revised pose must match the original animation grid and speech sheets.")
        guard let index = names.firstIndex(of: pose), columns == generated.columns, rows == generated.rows,
              generated.id != id, let source = character.spriteSheetURL,
              let destination = generated.character.spriteSheetURL, generated.atlasPath != nil else { throw invalid }
        let original = character
        let replacement = generated.character
        let base = [source] + original.additionalSpriteSheetURLs
        let output = [destination] + replacement.additionalSpriteSheetURLs
        guard base.count == output.count else { throw invalid }
        let inputs = base + (original.closedMouthSheetURLs.isEmpty ? base : original.closedMouthSheetURLs)
            + (original.openMouthSheetURLs.isEmpty ? base : original.openMouthSheetURLs)
        let outputs = output + replacement.closedMouthSheetURLs + replacement.openMouthSheetURLs
        guard inputs.count == outputs.count, Set(inputs).isDisjoint(with: outputs) else { throw invalid }
        func read(_ url: URL) throws -> CGImage {
            guard let file = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(file, 0, nil) else { throw invalid }
            return image
        }
        for (input, output) in zip(inputs, outputs) {
            try autoreleasepool {
                let old = try read(input)
                let new = try read(output)
                let h = old.height / rows
                guard old.width == new.width, old.height == new.height,
                      let strip = new.cropping(to: CGRect(x: 0, y: index * h, width: old.width, height: h)),
                      let canvas = CGContext(data: nil, width: old.width, height: old.height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { throw invalid }
                canvas.setBlendMode(.copy)
                canvas.draw(old, in: CGRect(x: 0, y: 0, width: old.width, height: old.height))
                canvas.draw(strip, in: CGRect(x: 0, y: (rows - index - 1) * h, width: old.width, height: h))
                guard let merged = canvas.makeImage(),
                      let png = NSBitmapImageRep(cgImage: merged).representation(using: .png, properties: [:]) else {
                    throw invalid
                }
                try png.write(to: output, options: .atomic)
            }
        }
        var result = generated
        result.hue = hue
        result.saturation = saturation
        result.accessory = accessory
        return result
    }
}

extension PetLookStore {
    func prepareLive2D(_ files: [String: Data]) async throws -> PetLook {
        let directory = storageDirectory
        return try await Task.detached {
            try Self.materializeModel(files, name: "Live2D", storageDirectory: directory)
        }.value
    }

    /// Keep the Cubism manifest, moc and motions intact. Oversized rigs use smaller
    /// textures for the phone so a single encrypted attachment still fits.
    nonisolated static func mobileModel(at folder: URL, limit: Int) throws -> Data {
        var files = try readModel(at: folder)
        if files.values.reduce(0, { $0 + $1.count }) > limit - 4096 {
            for name in Live2DAvatar.layers {
                let path = "textures/\(name).png"
                guard let data = files[path],
                      let png = NSBitmapImageRep(cgImage: try Live2DAvatar.previewTexture(data, pixels: 768))
                        .representation(using: .png, properties: [:]) else { throw CocoaError(.fileReadCorruptFile) }
                files[path] = png
            }
        }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return try encoder.encode(files)
    }

    nonisolated static func readModel(at folder: URL) throws -> [String: Data] {
        var files = [String: Data]()
        var limit = 128 * 1024 * 1024
        for path in Live2DAvatar.files {
            let file = folder.appendingPathComponent(path)
            let values = try file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
            guard values.isRegularFile == true, let size = values.fileSize, size <= limit,
                  file.standardizedFileURL == file.resolvingSymlinksInPath().standardizedFileURL else {
                throw CocoaError(.fileReadCorruptFile)
            }
            limit -= size
            files[path] = try Data(contentsOf: file, options: .mappedIfSafe)
        }
        try Live2DAvatar.validate(files)
        return files
    }

    nonisolated private static func writeModel(_ files: [String: Data], to folder: URL) throws {
        for subfolder in ["textures", "motions"] {
            try FileManager.default.createDirectory(at: folder.appendingPathComponent(subfolder), withIntermediateDirectories: true)
        }
        for path in Live2DAvatar.files {
            guard let data = files[path] else { throw CocoaError(.fileReadCorruptFile) }
            try data.write(to: folder.appendingPathComponent(path), options: .withoutOverwriting)
        }
    }

    nonisolated static func previewModel(at folder: URL, pose: String) throws -> Live2DPreview {
        guard AvatarDesign.presets.contains(pose) else { throw CocoaError(.fileReadCorruptFile) }
        let images = try Dictionary(uniqueKeysWithValues: Live2DAvatar.layers.map { name in
            let data = try Data(contentsOf: folder.appendingPathComponent("textures/\(name).png"), options: .mappedIfSafe)
            return (name, try Live2DAvatar.previewTexture(data))
        })
        let motion = try Data(contentsOf: folder.appendingPathComponent("motions/\(pose).motion3.json"))
        return try Live2DPreview(layers: images, motion: motion)
    }

    /// The original Cubism files are authoritative. Keep a compact contact sheet for desktop
    /// pet surfaces and paired devices that expect the legacy 3-column thumbnail protocol.
    nonisolated private static func materializeModel(_ files: [String: Data], name: String, storageDirectory: URL?) throws -> PetLook {
        try Live2DAvatar.validate(files)
        let images = try Dictionary(uniqueKeysWithValues: Live2DAvatar.layers.map { name in
            guard let bytes = files["textures/\(name).png"] else { throw CocoaError(.fileReadCorruptFile) }
            return (name, try Live2DAvatar.previewTexture(bytes))
        })
        let poses = ["idle", "working", "thinking", "resting", "wave", "walking", "happy", "surprised"]
        let cell = 256
        guard let canvas = CGContext(data: nil, width: cell * 3, height: cell * poses.count, bitsPerComponent: 8,
                                      bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { throw CocoaError(.fileWriteUnknown) }
        for (row, pose) in poses.enumerated() {
            guard let motion = files["motions/\(pose).motion3.json"] else { throw CocoaError(.fileReadCorruptFile) }
            let rig = try Live2DPreview(layers: images, motion: motion)
            for (column, seconds) in [0.0, 1.0, 2.4].enumerated() {
                let frame = CGRect(x: cell * column, y: cell * (poses.count - row - 1), width: cell, height: cell)
                canvas.saveGState()
                canvas.clip(to: frame)
                rig.draw(in: canvas, rect: frame, seconds: seconds)
                canvas.restoreGState()
            }
        }
        guard let image = canvas.makeImage(),
              let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        else { throw CocoaError(.fileWriteUnknown) }
        let id = UUID().uuidString
        let base = try storageDirectory ?? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true).appendingPathComponent("RxCode/PetLooks")
        let folder = base.appendingPathComponent(id)
        try writeModel(files, to: folder.appendingPathComponent("Live2D"))
        let atlas = folder.appendingPathComponent("atlas.png")
        try png.write(to: atlas, options: .withoutOverwriting)
        return PetLook(id: id, name: name, columns: 3, atlasPath: atlas.path, live2D: true)
    }
}
