import Foundation
import RxCodeCore

/// One build per approved front view. Retry reads the already accepted PNGs
/// and only sends missing or explicitly rejected pieces to the image provider.
@MainActor
struct Live2DRefinement {
    typealias Directions = [String: String]
    let directory: URL
    let design: Data
    let generate: (String, String) async throws -> Data
    let inspect: (String, [Data]) async throws -> Directions
    let progress: (Int, String) -> Void

    var prepare: (String, Data) async throws -> Data = { layer, bytes in
        try await Task.detached { try Live2DArtwork.prepare(bytes, layer: layer) }.value
    }
    var previews: ([String: Data], Data) async throws -> [Data] = { layers, design in
        try await Task.detached {
            try [Live2DArtwork.compose(layers, design: design), Live2DArtwork.expressionPreview(layers)]
        }.value
    }

    private static let parts = [
        "backHair": "Rear hair and rear head shell. Complete hidden contours behind face and neck.",
        "body": "Arms, clothing, hands, feet and torso. Extend the neck behind the jaw. Exclude the head.",
        "face": "Face base with ears, filling the whole forehead and skin behind the features. Remove hair, eyes, brows and mouth.",
        "eyeWhites": "Both white sclera shapes. Fill behind the irises, with no outlines, pupils or lashes.",
        "irises": "Both irises with pupils and highlights. Reconstruct the complete circles underneath the lids.",
        "lashes": "Both eye outlines and lashes. Keep both eye interiors empty.",
        "closedEyes": "Two gently curved closed eyelid strokes in place of the open eyes. No skin or irises.",
        "brows": "Two eyebrows with original line weight. Extend behind the fringe.",
        "mouth": "Neutral closed mouth line. No surrounding skin.",
        "openMouth": "Open mouth patch for speech, including outline, dark interior and tongue. No surrounding skin.",
        "frontHair": "Only the forehead fringe and front headwear. Leave gaps between strands. Exclude the face and long rear hair."
    ]

    static func directions(from reply: String) throws -> Directions {
        struct Review: Decodable {
            let visible: Bool
            let layers: Directions
        }
        guard let first = reply.firstIndex(of: "{"), let last = reply.lastIndex(of: "}"), first < last,
              let review = try? JSONDecoder().decode(Review.self, from: Data(reply[first...last].utf8)),
              review.visible, review.layers.allSatisfy({ layer, note in
                  Live2DAvatar.layers.contains(layer) && !note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && note.count <= 600
              }) else {
            throw IDEToolError.handlerFailed("The designer could not review the artwork. Choose a vision-capable designer and retry.")
        }
        return review.layers
    }

    private func prompt(_ layer: String, direction: String?) throws -> String {
        guard let part = Self.parts[layer] else { throw IDEToolError.invalidArguments("Unknown Live2D layer.") }
        return """
        Extract one Live2D layer (\(layer)) from this approved portrait. \(part)
        Keep the exact 1536 × 2048 canvas, position, size, color and line style. No recentering, cropping, labels, shadows or guides.
        Everything outside this part must be transparent in the PNG. If alpha is unavailable, use solid #00FF00 or #FF00FF, whichever is absent in the part.
        \(direction ?? "")
        """
    }

    func build() async throws -> [String: Data] {
        let directory = directory, design = design
        let planURL = directory.appendingPathComponent("directions.json")
        var textures = try await Task.detached {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var cached = [String: Data]()
            for layer in Live2DAvatar.layers {
                let file = directory.appendingPathComponent(layer + ".png")
                if FileManager.default.fileExists(atPath: file.path) {
                    cached[layer] = try Data(contentsOf: file, options: .mappedIfSafe)
                }
            }
            return cached
        }.value
        let total = Live2DAvatar.layers.count
        try Task.checkCancellation()
        var notes: Directions
        if FileManager.default.fileExists(atPath: planURL.path) {
            notes = try JSONDecoder().decode(Directions.self, from: Data(contentsOf: planURL))
        } else {
            progress(textures.count, "Inspecting the approved portrait…")
            notes = try await inspect("Inspect the approved portrait. Give short, character-specific isolation tips for difficult layers only.", [])
            try JSONEncoder().encode(notes).write(to: planURL, options: .atomic)
        }

        var repaired = Set<String>()
        while true {
            try Task.checkCancellation()
            for layer in Live2DAvatar.layers where textures[layer] == nil {
                let count = textures.count
                while textures[layer] == nil {
                    try Task.checkCancellation()
                    progress(count, "Drawing \(layer) · \(count)/\(total) saved")
                    let raw = try await generate(layer, prompt(layer, direction: notes[layer]))
                    try Task.checkCancellation()
                    do {
                        let prepared = try await prepare(layer, raw)
                        let file = directory.appendingPathComponent(layer + ".png")
                        try await Task.detached { try prepared.write(to: file, options: .atomic) }.value
                        textures[layer] = prepared
                        progress(textures.count, "Saved \(textures.count)/\(total) layers")
                    } catch let issue as Live2DArtwork.Issue {
                        guard repaired.insert(layer).inserted else { throw issue }
                        progress(count, "Checking \(layer) · \(count)/\(total) saved")
                        let sample = issue.preview ?? raw
                        let feedback = try await inspect("The second image is the rejected \(layer) layer. Diagnose this issue and give a correction only for \(layer). \(issue.message)", [sample])
                        notes[layer] = feedback[layer] ?? issue.message
                        try JSONEncoder().encode(notes).write(to: planURL, options: .atomic)
                    }
                }
            }

            try Task.checkCancellation()
            progress(total, "Reviewing the portrait, blink and speech…")
            let corrections: Directions
            do {
                let images = try await previews(textures, design)
                corrections = try await inspect("""
                    Compare the approved portrait with the neutral assembly and then the closed-eyes, speaking assembly.
                    Ignore background changes. Check identity, seams, doubled features, gaze, blink and speech alignment.
                    Return corrections for defective layers only. If the assemblies match, return an empty layers object.
                    """, images)
            } catch let issue as Live2DArtwork.Issue {
                let feedback = try await inspect("Diagnose the assembly issue. \(issue.message) Identify only the defective layers among \(issue.layers.joined(separator: ", ")).", issue.preview.map { [$0] } ?? [])
                // A head mismatch can have several possible causes. Preserve the
                // other candidates when the reviewer can isolate the defect.
                let selected = feedback.filter { issue.layers.contains($0.key) }
                corrections = selected.isEmpty
                    ? Dictionary(uniqueKeysWithValues: issue.layers.map { ($0, issue.message) })
                    : selected
            }
            try Task.checkCancellation()
            if corrections.isEmpty { return textures }
            let targets = Live2DAvatar.layers.filter { corrections[$0] != nil }
            guard !targets.isEmpty else { throw IDEToolError.handlerFailed("The assembly could not be verified.") }
            notes.merge(corrections) { _, latest in latest }
            try JSONEncoder().encode(notes).write(to: planURL, options: .atomic)
            for layer in targets {
                try FileManager.default.removeItem(at: directory.appendingPathComponent(layer + ".png"))
                textures.removeValue(forKey: layer)
            }
            progress(textures.count, "Repairing \(targets.joined(separator: ", "))…")
            // Do not repeatedly charge for the same rejected layer without user review.
            if !repaired.isDisjoint(with: targets) {
                throw IDEToolError.handlerFailed("Retry \(targets.joined(separator: ", ")). \(textures.count) of \(total) layers saved.")
            }
            repaired.formUnion(targets)
        }
    }
}
