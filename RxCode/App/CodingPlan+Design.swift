import Foundation
import RxCodeCore

nonisolated struct DesignOutline: Codable, Sendable {
    struct Screen: Codable, Sendable {
        let id: String
        let name: String
    }
    var title: String
    var startScreenID: String
    var screens: [Screen]
    var initialState: [String: JSONValue]
    var redrawScreenIDs: [String]?
    /// What the agent tells the user about a rework.
    var reply: String?

    init(_ mock: DesignMock) {
        title = mock.title
        startScreenID = mock.startScreenID
        screens = mock.screens.map { .init(id: $0.id, name: $0.name) }
        initialState = mock.initialState
    }

    var screenIDs: Set<String> { Set(screens.map(\.id)) }
    func check() throws {
        guard !screens.isEmpty, screens.count <= DesignMock.screenLimit, screenIDs.count == screens.count,
              screenIDs.contains(startScreenID), !screenIDs.contains(""), !(title.isEmpty),
              screens.allSatisfy({ !$0.name.isEmpty }), Set(redrawScreenIDs ?? []).isSubset(of: screenIDs) else {
            throw DesignFormatError("Provide 1–12 unique, named screens, a valid starting screen, and valid redrawScreenIDs.")
        }
    }

    var json: String { DesignReply.json(self) }
}

nonisolated enum DesignReply {
    static let endFence = String(repeating: "\u{60}", count: 3)
    static let fence = endFence + "rxdesign"

    static func checkStreamingSize(_ text: String) throws {
        let limit = DesignMock.replyByteLimit
        guard text.utf8.count > limit else { return }
        let prefix = fence + "\n"
        guard text.utf8.count <= limit + prefix.utf8.count + 8 else { throw DesignFormatError("JSON exceeds 8192 UTF-8 bytes.") }
        let normalized = text.replacingOccurrences(of: "\r\n", with: "\n")
        var payload = normalized.hasPrefix(prefix) ? normalized.dropFirst(prefix.count) : normalized[...]
        if let closing = payload.range(of: "\n" + endFence) { payload = payload[..<closing.lowerBound] }
        else {
            // Closing delimiter bytes may arrive in separate deltas.
            for tail in ["\n" + String(endFence.prefix(2)), "\n" + String(endFence.prefix(1)), "\n"] where payload.hasSuffix(tail) {
                payload = payload.dropLast(tail.count)
                break
            }
        }
        if payload.utf8.count > limit { throw DesignFormatError("JSON exceeds 8192 UTF-8 bytes.") }
    }

    static func decode<T: Decodable>(_ type: T.Type, from reply: String) throws -> T {
        let lines = reply.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).filter { !$0.isEmpty }
        guard lines.count >= 3, lines.first == fence, lines.last == endFence,
              !lines.dropFirst().dropLast().contains(where: { $0.hasPrefix(endFence) }) else {
            throw DesignFormatError("Return exactly one fenced rxdesign JSON block.")
        }
        let normalized = reply.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r\n", with: "\n")
        let data = Data(normalized.dropFirst(fence.count + 1).dropLast(endFence.count + 1).utf8)
        try DesignMock.preflight(data, byteLimit: DesignMock.replyByteLimit)
        do { return try JSONDecoder().decode(type, from: data) }
        catch let DecodingError.keyNotFound(key, context) { throw DesignFormatError("Missing '\(key.stringValue)' at \(context.codingPath.map(\.stringValue).joined(separator: ".")).") }
        catch let DecodingError.typeMismatch(_, context) { throw DesignFormatError("\(context.codingPath.map(\.stringValue).joined(separator: ".")): \(context.debugDescription)") }
    }

    static func json<T: Encodable>(_ value: T) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(value)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }
}

nonisolated extension CodingPlan {
    static func designHandoff(planNumber: Int, designNumber: Int) -> String {
        "Implement plan v\(planNumber) with approved design v\(designNumber)."
    }

    private var designContext: String { versions.last?.markdown ?? [goal, source].joined(separator: "\n") }
    private var designReplyFormat: String {
        "Reply only with one \(DesignReply.fence) fenced JSON block, up to 8192 UTF-8 bytes. Write sample UI data. Do not edit files or use tools."
    }

    private var webDesignReplyFormat: String {
        """
        Inspect the existing website in the project working directory using read-only file tools. Follow imports from its
        entry page to find its real layout, styles, navigation and imagery. Use the existing site as the design baseline.
        Return changes only through one \(WebDesignCandidatePayload.fence) fenced JSON block. Leave the project files untouched.
        Reference an image already listed under Existing public assets directly by its URL (for example, /hero.webp).
        Use projectPath in images only when you have verified the source file exists in the project working directory.
        For example, {"path":"public/hero.webp","projectPath":"website/public/hero.webp"} imports a project image.
        For every missing visual or placeholder, request a generated image with {"path":"public/hero.png","prompt":"..."}.
        RxCode runs the image tool before building. Reference these files from the page or CSS using /hero.webp or /hero.png.
        Replace empty frames and broken image references. Preserve existing version images when appropriate.
        JSON schema:
        {"title":"Site Title","entryRoute":"/","routes":[{"name":"Home","path":"/"},{"name":"Pricing","path":"/pricing"}],"files":[{"path":"src/app/page.tsx","content":"..."}],"images":[],"deletedFiles":[],"reply":"Short summary of what changed."}
        """
    }

    var designOutlinePrompt: String {
        let targetHint: String = switch designPlatform {
        case .macOS: "Design a native macOS desktop layout suitable for a Mac window."
        case .iOS, .web, nil: "Draw a clickable mock of this plan."
        }
        return """
        \(targetHint) First return the screen outline only.
        Format: {"title":"Library","startScreenID":"home","screens":[{"id":"home","name":"Library"}],"initialState":{"enabled":false}}.
        Use at most 12 screens. Declare all shared state keys and initial values. \(designReplyFormat)

        \(designContext)
        """
    }

    func designScreenPrompt(_ screen: DesignOutline.Screen, outline: DesignOutline, feedback: String = "") -> String {
        """
        Draw only screen \(screen.id) (\(screen.name)). Outline: \(outline.json)
        Return {"id":"\(screen.id)","name":\(DesignReply.json(screen.name)),"root":{"id":"\(screen.id)-root","kind":"vstack","children":[]}}.
        Each node has a globally unique stable string id, kind, optional props object, modifiers [{name,value}], children, actions and visibleWhen {key,equals}.
        Kinds: vstack, hstack, zstack, scroll, list, section, grid, navigationStack, navigationSplitView, tabView, text, image, button, toggle, textField, picker, slider, spacer, divider, shape.
        Use props.text for text, label for controls, symbol for SF Symbols, stateKey for bound controls, options (strings) for pickers.
        Fields support plain/rounded/search, buttons plain/bordered/borderedProminent/destructive, pickers menu/segmented, via props.style.
        navigationStack uses props.navTitle, navTitleDisplayMode (large/inline), leadingToolbar/trailingToolbar arrays of {title,symbol,actions}.
        tabView uses props.tabs [{title,symbol,screenID}] targeting separate content screens. Split views have two children, sidebar and detail.
        Actions use {"type":"navigate","screenID":"..."}, {"type":"back"}, {"type":"presentSheet","screenID":"...","detent":"medium" or "large"},
        {"type":"dismiss"}, {"type":"setState","key":"...","value":...}, or {"type":"toggleState","key":"..."}.
        Modifiers include padding, background, foreground, cornerRadius, font, width, height. Limit each screen to 64 nodes and 16 levels.
        Preserve surviving element IDs. \(designReplyFormat)

        \(designContext)
        \(feedback)
        """
    }

    func designReworkPrompt(outline: DesignOutline, feedback: String) -> String {
        """
        Revise this existing screen outline for the selected feedback. Keep unaffected screens and stable IDs.
        Return the same outline shape plus redrawScreenIDs listing each screen whose layout, links or use of state must change,
        and reply, one or two plain sentences telling the user what you are changing.
        Add or remove screens only if the flow needs it. \(designReplyFormat)

        \(designContext)
        \(outline.json)
        \(feedback)
        """
    }

    var webDesignDraftPrompt: String {
        """
        Build a runnable Next.js App Router website prototype for this plan inside the RxCode Next.js starter template.
        Template rules:
        - Next.js 15 App Router with TypeScript strict mode (`src/app/...`, `src/components/...`, `public/...`).
        - Do NOT modify `package.json`, `package-lock.json`, `next.config.ts`, `tsconfig.json`, `postcss.config.mjs`, or `tailwind.config.ts`. Only emit files under `src/` and `public/`.
        - Use BOTH Tailwind utility classes (via `src/app/globals.css`) AND ordinary CSS rules in `src/app/custom.css` imported by `src/app/layout.tsx`.
        - Include realistic interactive TypeScript controls (`"use client"` components) and Next.js `<Link>` navigation between all listed routes.
        - Every route listed in `routes` MUST have a matching `src/app/.../page.tsx` that builds cleanly with `tsc --noEmit` and `next build` and returns HTTP 200 directly in a fresh Design Studio preview. If a page needs sign-in, show its signed-out or demo state at the same URL, or list a dedicated demo route.
        - Add stable `data-rxcode-id="..."` attributes on major sections, headings, controls, and cards so comments survive styling edits.
        - Use only packages already in the starter (`next`, `react`, `react-dom`, `tailwindcss`). Use inline SVG or local assets under `public/`.
        \(webDesignReplyFormat)

        \(designContext)
        """
    }

    func webDesignReworkPrompt(
        baseMetadata: WebDesignVersionMetadata,
        existingFilesSummary: String,
        feedback: String
    ) -> String {
        let routesList = baseMetadata.routes.map { "- \($0.name): \($0.path)" }.joined(separator: "\n")
        return """
        Refine the selected Web design version ("\(baseMetadata.title)") based on the user's feedback.
        Current entry route: \(baseMetadata.entryRoute)
        Current routes:
        \(routesList)

        Template rules:
        - Keep unaffected files and preserve existing `data-rxcode-id="..."` attributes across styling edits so comments stay attached.
        - Only return files under `src/` and `public/` that you are creating or updating (plus optional `deletedFiles` for removed files).
        - Keep TypeScript strict mode passing (`tsc --noEmit`) and Next.js production build passing (`next build`). Every listed route must return HTTP 200 directly in a fresh Design Studio preview. If a page needs sign-in, show its signed-out or demo state at the same URL, or list a dedicated demo route.
        - Preserve both Tailwind utility classes and ordinary CSS rules in `src/app/custom.css`.
        - Include `reply` with one or two plain sentences summarizing your changes.
        \(webDesignReplyFormat)

        Plan context:
        \(designContext)

        Existing source files from the selected version:
        \(existingFilesSummary)

        User feedback and history:
        \(feedback)
        """
    }

    static func designRetryPrompt(_ original: String, error: Error) -> String {
        original + "\n\nCorrect the previous reply. Validation failed with this error:\n" + error.localizedDescription
    }
}
