import AppKit
import AVFoundation
import Foundation
import RxAgentVoice
import RxAgentCore
import Testing
@testable import RxCode
import RxCodeCore

struct PetLookTests {
    @Test("Single-pose refinement preserves the other rows and both speech variants")
    @MainActor
    func studioCustomPose() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        func pack(_ id: String, color: NSColor) throws -> PetLook {
            let context = try #require(CGContext(data: nil, width: 4, height: 36, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 36))
            let bitmap = NSBitmapImageRep(cgImage: try #require(context.makeImage()))
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            for suffix in ["", "-closed", "-open"] {
                try png.write(to: folder.appendingPathComponent(id + suffix + ".png"))
            }
            return try PetLook(id: id, name: id, columns: 1, rows: 9, customPoses: ["custom-dance"],
                atlasPath: folder.appendingPathComponent(id + ".png").path, hasSpeechFrames: true).validated()
        }
        let base = try pack("source", color: .red)
        let revised = try pack("revision", color: .blue)
        let result = try base.replacingPose("custom-dance", with: revised)
        let atlas = try #require(PetSpriteCache.shared.atlas(for: result.character))
        for rows in [atlas.frames, atlas.openFrames, atlas.closedFrames] {
            for index in 0..<9 {
                let image = NSBitmapImageRep(cgImage: rows[index][0])
                let color = try #require(image.colorAt(x: 1, y: 1)?.usingColorSpace(.deviceRGB))
                #expect(index == 8 ? color.blueComponent > 0.9 : color.redComponent > 0.9)
            }
        }
        let frames = try #require(PetLookThumbnail.frames(result.character, animated: true))
        let sprite = try #require(PetLookThumbnail.spritePNG(frames: frames, character: result.character))
        let bitmap = try #require(NSBitmapImageRep(data: sprite))
        #expect(bitmap.pixelsHigh <= 256)
        #expect(bitmap.pixelsHigh == 3 * bitmap.pixelsWide)
        var invalid = result
        invalid.customPoses = []
        #expect(throws: (any Error).self) { try invalid.validated() }
    }

    @Test("An edited idle portrait changes and removing the look clears it")
    @MainActor
    func agentPortrait() async throws {
        let suite = "Portrait-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PetLookStore(defaults: defaults)
        var look = store.selected
        look.id = UUID().uuidString
        try store.save(look)
        func portrait() async throws -> Data {
            // Other suites can occupy the main actor while the renderer prepares the portrait.
            let deadline = ContinuousClock.now.advanced(by: .seconds(30))
            while ContinuousClock.now < deadline {
                if let png = store.thumbnail(for: look.id) { return png }
                try await Task.sleep(for: .milliseconds(10))
            }
            return try #require(store.thumbnail(for: look.id))
        }
        let first = try await portrait()
        #expect(NSBitmapImageRep(data: first)?.pixelsWide == 104)
        let sheet = try #require(store.mobileSprite(for: look.id))
        let bitmap = try #require(NSBitmapImageRep(data: sheet))
        #expect(bitmap.pixelsWide * 8 == bitmap.pixelsHigh * 3)
        look.accessory = "heart"
        try store.save(look)
        let edited = try await portrait()
        #expect(edited != first)
        #expect(try #require(store.mobileSprite(for: look.id)) != sheet)
        #expect(store.thumbnail(for: look.id) == edited)
        try store.remove(look.id)
        #expect(store.thumbnail(for: look.id) == nil)
        #expect(store.mobileSprite(for: look.id) == nil)
    }

    @Test("Identical detailed dogs consolidate without losing selection or customized pets")
    @MainActor
    func consolidateDetailedDog() async throws {
        let suite = "PetDogMigration-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let store = PetLookStore(defaults: defaults, storageDirectory: folder.appendingPathComponent("installed"))
        let exported = try await store.exportPack(id: "dog-buddy", to: folder)
        var duplicate = try await store.preparePack(at: exported)
        duplicate.name = "Detailed Dog"
        try store.save(duplicate)
        var tinted = duplicate
        tinted.id = UUID().uuidString
        tinted.hue = 90
        try store.save(tinted)
        var different = try #require(PetLook.builtins.first { $0.id == "cat-buddy" })
        different.id = UUID().uuidString
        different.name = "Detailed Dog"
        try store.save(different)
        try store.select(duplicate.id)
        await store.consolidateDetailedDog()
        #expect(store.selectedID == "dog-buddy")
        #expect(!store.looks.contains { $0.id == duplicate.id })
        #expect(store.looks.contains(tinted))
        #expect(store.looks.contains(different))
        #expect(FileManager.default.fileExists(atPath: try #require(duplicate.atlasPath)))
        let restored = PetLookStore(defaults: defaults)
        #expect(restored.selectedID == "dog-buddy")
        #expect(!restored.looks.contains { $0.id == duplicate.id })
    }

    @Test("Looks persist, switch live and preserve the current conversation")
    @MainActor
    func persistenceAndHotSwap() throws {
        let suite = "PetLooks-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let controller = PetController(defaults: defaults)
        controller.chatTranscript = [.init(isUser: true, text: "Make yourself pink")]
        var look = controller.looks.selected
        look.id = UUID().uuidString
        look.name = "My Pink Robot"
        look.hue = 280
        look.accessory = "heart"
        try controller.looks.save(look)
        #expect(controller.character.lookHue == 280)
        #expect(controller.character.lookAccessory == "heart")
        #expect(controller.chatTranscript.count == 1)
        let restored = PetLookStore(defaults: defaults)
        #expect(restored.selected == look)
        try restored.remove(look.id)
        #expect(restored.selectedID == "rxcode-buddy")
        #expect(throws: (any Error).self) { try restored.remove("rxcode-buddy") }
        #expect(throws: (any Error).self) { try restored.select("unknown") }
    }

    @Test("Agent customization creates variants and rejects invalid values atomically")
    @MainActor
    func agentCustomization() async throws {
        let suite = "PetLookTools-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = PetLookStore(defaults: defaults)
        _ = try await store.handle(.object(["action": .string("save"), "name": .string("Crowned"),
            "hue": .number(90), "accessory": .string("crown")]))
        #expect(store.looks.count == 5)
        #expect(store.selected.accessory == "crown")
        let selected = store.selectedID
        do {
            _ = try await store.handle(.object(["action": .string("save"), "name": .string("Invalid"), "hue": .number(361)]))
            Issue.record("Invalid hue was accepted")
        } catch { }
        #expect(store.selectedID == selected)
        #expect(store.looks.count == 5)
        #expect(IDEToolRegistry.allTools.contains { $0.name == "ide__pet_look" })
    }

    @Test("Data-only packs are copied to app storage and malformed packs are rejected")
    @MainActor
    func importPack() async throws {
        let suite = "PetLookImport-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        var manifest = PetLook(id: "rxcode-buddy", name: "Imported Robot")
        // Ignore pack-supplied IDs and paths; only atlas.png in the pack is imported.
        manifest.atlasPath = "/untrusted/path.png"
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("look.json"))
        let atlas = try #require(PetCharacter.rxcodeBuddy.spriteSheetURL)
        try FileManager.default.copyItem(at: atlas, to: folder.appendingPathComponent("atlas.png"))
        let store = PetLookStore(defaults: defaults, storageDirectory: folder.appendingPathComponent("installed"))
        try await store.importPack(at: folder)
        let imported = store.selected
        let copiedPath = try #require(imported.atlasPath)
        defer { try? FileManager.default.removeItem(at: URL(fileURLWithPath: copiedPath).deletingLastPathComponent()) }
        #expect(imported.id != manifest.id)
        #expect(copiedPath != manifest.atlasPath)
        #expect(FileManager.default.fileExists(atPath: copiedPath))
        #expect(PetSpriteCache.shared.atlas(for: imported.character) != nil)
        manifest.rows = 0
        try JSONEncoder().encode(manifest).write(to: folder.appendingPathComponent("look.json"))
        do {
            try await store.importPack(at: folder)
            Issue.record("Invalid motion grid was accepted")
        } catch { }
        #expect(store.selectedID == imported.id)
    }
}

struct PetLookCreationTests {
    @Test("Draft preparation preserves selection and four-sheet exports round trip")
    @MainActor
    func draftAndExport() async throws {
        let suite = "PetLookDraft-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: folder)
        }
        let pack = folder.appendingPathComponent("source")
        try FileManager.default.createDirectory(at: pack, withIntermediateDirectories: true)
        let manifest = PetLook(id: "draft", name: "Four Sheets", sheetCount: 4)
        try JSONEncoder().encode(manifest).write(to: pack.appendingPathComponent("look.json"))
        let original = try #require(PetCharacter.rxcodeBuddy.spriteSheetURL)
        for index in 0..<4 {
            let name = index == 0 ? "atlas.png" : "atlas-\(index + 1).png"
            try FileManager.default.copyItem(at: original, to: pack.appendingPathComponent(name))
        }
        let store = PetLookStore(defaults: defaults, storageDirectory: folder.appendingPathComponent("installed"))
        let selected = store.selectedID
        let draft = try await store.preparePack(at: pack)
        #expect(store.selectedID == selected)
        #expect(!store.looks.contains { $0.id == draft.id })
        #expect(draft.character.additionalSpriteSheetURLs.count == 3)
        let atlas = try #require(PetSpriteCache.shared.atlas(for: draft.character))
        #expect(atlas.frames.count == 8)
        #expect(atlas.frames.allSatisfy { $0.count == 24 })
        try store.save(draft, selectForDesktop: false)
        let restored = PetLookStore(defaults: defaults)
        #expect(restored.looks.contains(draft))
        #expect(restored.selectedID == selected)
        let exported = try await store.exportPack(id: draft.id, to: folder)
        let second = try await store.exportPack(id: draft.id, to: folder)
        #expect(exported != second)
        let portable = try JSONDecoder().decode(PetLook.self, from: Data(contentsOf: exported.appendingPathComponent("look.json")))
        #expect(portable.atlasPath == nil)
        #expect(portable.atlasPaths == nil)
        #expect(portable.preset == nil)
        #expect(portable.sheetCount == 4)
        let imported = try await store.preparePack(at: exported)
        #expect(imported.character.additionalSpriteSheetURLs.count == 3)
        #expect(store.selectedID == selected)
        try FileManager.default.removeItem(at: pack.appendingPathComponent("atlas-4.png"))
        do { _ = try await store.preparePack(at: pack); Issue.record("Missing animation sheet accepted") } catch { }
        #expect(store.selectedID == selected)
    }

    @Test("Creation replies require an absolute pack path")
    func structuredReply() {
        #expect(PetLookCreationSession.packPath(from: "```json\n{\"path\":\"/tmp/my-pet\"}\n```") == "/tmp/my-pet")
        #expect(PetLookCreationSession.packPath(from: "{\"path\":\"relative\"}") == nil)
        #expect(PetLookCreationSession.packPath(from: "No image tool available") == nil)
    }
}

struct PetPresetTests {
    @Test("Idle choreography mixes poses, tail loops, and back-and-forth rocking")
    func idleChoreographyVariety() {
        let rows: [PetMotion: [TimeInterval]] = [
            .idle: Array(repeating: 0.08, count: 24), .waving: Array(repeating: 0.08, count: 24),
            .resting: Array(repeating: 0.08, count: 24), .waiting: Array(repeating: 0.08, count: 24),
        ]
        var motions = Set<PetMotion>()
        var sawReverse = false
        var sawLoopBack = false
        var previous: PetMotion?
        for index in 0..<40 as Range<UInt64> {
            let bout = PetIdleChoreographer.bout(seed: 42, index: index, sleepy: false, rows: rows, previous: previous)
            #expect(!bout.isEmpty)
            #expect(bout.first?.motion != previous)
            #expect(bout.last?.column == 0)
            #expect(bout.allSatisfy { (0..<24).contains($0.column) && $0.duration > 0 && $0.duration <= 2.5 })
            for (a, b) in zip(bout, bout.dropFirst()) {
                if b.column == a.column - 1 { sawReverse = true }
                if b.column < a.column - 1 { sawLoopBack = true }
            }
            motions.formUnion(bout.map(\.motion))
            previous = bout.last?.motion
        }
        #expect(motions == Set(rows.keys))
        #expect(sawReverse)
        #expect(sawLoopBack)
        #expect(PetIdleChoreographer.bout(seed: 1, index: 0, sleepy: true, rows: rows)
            .allSatisfy { [.resting, .idle].contains($0.motion) })
        #expect(PetIdleChoreographer.bout(seed: 1, index: 0, sleepy: false, rows: [:]).isEmpty)
    }

    @Test("Idle never freezes for every built-in look, awake or asleep")
    @MainActor
    func idleAnimationLoop() throws {
        for look in PetLook.builtins {
            let character = look.character
            #expect(Set(PetSpriteCache.shared.idleRows(for: character).keys) == Set(PetIdleChoreographer.candidateMotions))
            for sleepy in [false, true] {
                let script = PetIdleScript()
                var lastChange: TimeInterval = 0
                var lastFrame: PetIdleStep?
                var longestStill: TimeInterval = 0
                for tick in 0..<(24 * 180) {
                    let elapsed = Double(tick) / 24
                    let step = try #require(script.step(at: elapsed, key: character.id, sleepy: sleepy) {
                        PetSpriteCache.shared.idleRows(for: character)
                    })
                    if step.motion != lastFrame?.motion || step.column != lastFrame?.column {
                        longestStill = max(longestStill, elapsed - lastChange)
                        lastChange = elapsed
                        lastFrame = step
                    }
                }
                #expect(longestStill <= 4.5)
            }
        }
    }

    @Test("Every preset bundles four distinct sheets and 24 frames per pose")
    @MainActor
    func presetAssets() throws {
        #expect(PetLook.builtins.map(\.preset) == ["robot", "dog", "cat", "puff"])
        for look in PetLook.builtins {
            let character = look.character
            #expect(character.additionalSpriteSheetURLs.count == 3)
            let urls = [try #require(character.spriteSheetURL)] + character.additionalSpriteSheetURLs
            let data = try urls.map { try Data(contentsOf: $0) }
            #expect(Set(data).count == 4)
            let atlas = try #require(PetSpriteCache.shared.atlas(for: character))
            #expect(atlas.frames.count == 8)
            #expect(atlas.frames.allSatisfy { $0.count == 24 })
            for motion in PetMotion.allCases where motion != .automatic {
                #expect(PetSpriteCache.shared.frameIndex(for: character, motion: motion, at: 100) == 23)
                let duration = PetSpriteCache.shared.animationDuration(for: character, motion: motion)
                let firstDuration = try #require(atlas.manifest.frames[motion.rowIndex * 24].duration)
                #expect(PetSpriteCache.shared.frameIndex(for: character, motion: motion,
                    at: duration * 4 + firstDuration * 0.5, looping: true) == 0)
                #expect(PetSpriteCache.shared.frameIndex(for: character, motion: motion,
                    at: duration * 4 + firstDuration * 1.5, looping: true) > 0)
            }
        }
    }

    @Test("Bundled look creation skill is available in the installed app")
    func creationSkill() throws {
        let resource = Bundle.main.url(forResource: "SKILL", withExtension: "md", subdirectory: "PetLookSkill")
            ?? Bundle.main.url(forResource: "SKILL", withExtension: "md")
        #expect(resource != nil)
        #expect(try PetLookSkill.instructions().contains("name: rxcode-pet-look"))
    }
}

struct PetSpeechFrameTests {
    @Test("Every pet pose has aligned transparent open and closed artwork")
    @MainActor
    func everyPetSpeechPairs() throws {
        for look in PetLook.builtins {
            let character = look.character
            #expect(character.closedMouthSheetURLs.count == 4)
            #expect(character.openMouthSheetURLs.count == 4)
            let atlas = try #require(PetSpriteCache.shared.atlas(for: character))
            for row in 0..<8 {
                #expect(atlas.closedFrames[row].count == 24)
                #expect(atlas.openFrames[row].count == 24)
                for col in 0..<24 {
                    let closed = try pixels(atlas.closedFrames[row][col])
                    let open = try pixels(atlas.openFrames[row][col])
                    #expect(closed != open)
                    #expect(closed[3] == 0 && open[3] == 0)
                    let spec = atlas.manifest.frames[row * 24 + col]
                    let mouth = try #require(spec.mouth)
                    let changedRegion = CGRect(x: mouth.x - 3, y: mouth.y - 6,
                        width: mouth.width + 6, height: max(17, mouth.height + 12))
                    let frameWidth = atlas.closedFrames[row][col].width
                    for offset in stride(from: 0, to: closed.count, by: 4) where closed[offset..<(offset + 4)] != open[offset..<(offset + 4)] {
                        let pixel = offset / 4
                        #expect(changedRegion.contains(CGPoint(x: pixel % frameWidth, y: pixel / frameWidth)))
                    }
                }
            }
        }
    }

    @Test("Speech pairs survive pack export, import and missing-pair rejection")
    @MainActor
    func speechPackRoundTrip() async throws {
        let suite = "SpeechPairs-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { defaults.removePersistentDomain(forName: suite); try? FileManager.default.removeItem(at: root) }
        let store = PetLookStore(defaults: defaults, storageDirectory: root.appendingPathComponent("installed"))
        let exported = try await store.exportPack(id: "rxcode-buddy", to: root)
        let draft = try await store.preparePack(at: exported)
        #expect(draft.hasSpeechFrames == true)
        #expect(draft.character.closedMouthSheetURLs.count == 4)
        #expect(draft.character.openMouthSheetURLs.count == 4)
        let source = try #require(PetSpriteCache.shared.atlas(for: .rxcodeBuddy))
        let imported = try #require(PetSpriteCache.shared.atlas(for: draft.character))
        for row in 0..<8 {
            for col in 0..<24 {
                #expect(try pixels(source.closedFrames[row][col]) == pixels(imported.closedFrames[row][col]))
                #expect(try pixels(source.openFrames[row][col]) == pixels(imported.openFrames[row][col]))
            }
        }
        try FileManager.default.removeItem(at: exported.appendingPathComponent("atlas-3-open.png"))
        do { _ = try await store.preparePack(at: exported); Issue.record("A missing speech sheet was accepted") } catch { }
        #expect(store.selectedID == "rxcode-buddy")
    }

    @Test("Quiet gaps, future audio and muted speech select the closed frame")
    func mouthFollowsPlayback() {
        let envelope = PetSpeechEnvelope()
        envelope.setEnabled(true)
        envelope.append([.init(time: 10, level: 0.8), .init(time: 10.02, level: 0)])
        #expect(!envelope.isMouthOpen(at: 9.99))
        #expect(envelope.isMouthOpen(at: 10.01))
        #expect(envelope.isMouthOpen(at: 10.04))
        #expect(envelope.isMouthOpen(at: 10.07))
        #expect(!envelope.isMouthOpen(at: 10.20))
        envelope.setEnabled(false)
        #expect(!envelope.isMouthOpen(at: 10.01))
    }

    private func pixels(_ image: CGImage) throws -> Data {
        let context = try #require(CGContext(data: nil, width: image.width, height: image.height,
            bitsPerComponent: 8, bytesPerRow: image.width * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let bytes = try #require(context.data)
        return Data(bytes: bytes, count: context.bytesPerRow * image.height)
    }
}

extension PetLookTests {
    @MainActor
    @Test("A local Live2D retry preserves finished layers and asks the designer to repair only rejected artwork")
    func resumeLocalLive2D() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var draws = [String]()
        var inspected = [Int]()
        var saved = 0
        let preview = Data("neutral".utf8)
        let blink = Data("blink".utf8)
        let build = Live2DRefinement(directory: folder, design: Data(), generate: { layer, prompt in
            draws.append(layer)
            if layer == "frontHair" {
                if draws.filter({ $0 == layer }).count > 1 {
                    #expect(prompt.contains("Remove torso"))
                }
                return Data("bad".utf8)
            }
            return Data(layer.utf8)
        }, inspect: { _, images in
            inspected.append(images.count)
            if images.count == 1 {
                #expect(images == [Data("bad".utf8)])
                return ["frontHair": "Remove torso"]
            }
            return [:]
        }, progress: { count, _ in saved = count }, prepare: { layer, bytes in
            if bytes == Data("bad".utf8) { throw Live2DArtwork.Issue([layer], "Misplaced fringe") }
            return bytes
        }, previews: { _, _ in [preview, blink] })
        await #expect(throws: Live2DArtwork.Issue.self) { try await build.build() }
        #expect(saved == 10)
        #expect(inspected == [0, 1])
        #expect(draws == Live2DAvatar.layers + ["frontHair"])

        draws = []
        let retry = Live2DRefinement(directory: folder, design: Data(), generate: { layer, prompt in
            draws.append(layer)
            #expect(prompt.contains(layer == "frontHair" ? "Remove torso" : "Lift mouth"))
            return Data(layer.utf8)
        }, inspect: { _, images in
            #expect(images == [preview, blink])
            inspected.append(images.count)
            return draws.count == 1 ? ["mouth": "Lift mouth"] : [:]
        }, progress: { count, _ in saved = count }, prepare: { _, bytes in bytes }, previews: build.previews)
        let files = try await retry.build()
        #expect(draws == ["frontHair", "mouth"])
        #expect(inspected == [0, 1, 2, 2])
        #expect(Set(files.keys) == Set(Live2DAvatar.layers))
        #expect(saved == 11)
    }

    @MainActor
    @Test("A failed final review resumes with all corrected artwork intact")
    func resumeFinalLive2DReview() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var draws = [String]()
        var saved = 0
        var reviews = 0
        let preview = Data("preview".utf8)
        let build = Live2DRefinement(directory: folder, design: Data(), generate: { layer, prompt in
            draws.append(layer)
            if draws.count > Live2DAvatar.layers.count {
                #expect(prompt.contains("Shorten the fringe"))
            }
            return Data(layer.utf8)
        }, inspect: { _, images in
            if images.isEmpty { return [:] }
            if images.count == 1 {
                #expect(images == [preview])
                return ["frontHair": "Shorten the fringe", "body": "Ignore unrelated feedback"]
            }
            reviews += 1
            if reviews == 1 { throw URLError(.timedOut) }
            return [:]
        }, progress: { count, _ in saved = count }, prepare: { _, bytes in bytes }, previews: { _, _ in
            if draws.count == Live2DAvatar.layers.count {
                throw Live2DArtwork.Issue(["backHair", "face", "frontHair"], "Head mismatch", preview: preview)
            }
            return [preview, preview]
        })
        await #expect(throws: URLError.self) { try await build.build() }
        #expect(saved == Live2DAvatar.layers.count)
        let files = try await build.build()
        #expect(Set(files.keys) == Set(Live2DAvatar.layers))
        #expect(draws == Live2DAvatar.layers + ["frontHair"])
        #expect(reviews == 2)
    }

    @MainActor
    @Test("Only a visual review with recognized layer names can drive image changes")
    func localLive2DReview() throws {
        let approved = try Live2DRefinement.directions(from: #"{"visible":true,"layers":{}}"#)
        #expect(approved.isEmpty)
        for response in [#"{"visible":false,"layers":{}}"#, #"{"visible":true,"layers":{"../other":"replace"}}"#, "ok"] {
            #expect(throws: IDEToolError.self) { try Live2DRefinement.directions(from: response) }
        }
    }
}
