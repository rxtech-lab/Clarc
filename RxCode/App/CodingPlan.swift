import Foundation
import RxCodeCore

nonisolated struct CodingPlan: Codable, Identifiable, Sendable {
    typealias Reviewer = PlanReviewer
    typealias Configuration = PlanConfiguration

    nonisolated enum Step: Codable, Hashable, Sendable {
        case draft
        case moderate
        case review(Int)
        case reconcile
        case revise(String)
        case reply

        var isHostTurn: Bool {
            switch self {
            case .moderate, .reconcile, .revise, .reply: true
            case .draft, .review: false
            }
        }

        var writesPlan: Bool {
            switch self {
            case .draft, .reconcile, .revise: true
            case .moderate, .review, .reply: false
            }
        }

        var proposesEdits: Bool {
            switch self {
            case .review, .reply: true
            default: false
            }
        }
    }

    nonisolated struct Contribution: Codable, Identifiable, Sendable {
        var id = UUID()
        let role: String
        let model: AgentModel?
        let text: String
        var briefing: String?
        var isReview = false
        var versionID: UUID?
        var storyboardVersionID: UUID?
        var toolCalls: [ToolCall]?
        /// Present when the user answered the current speaker through the question tool.
        var question: String?

        var isUserMessage: Bool { role == "You" && versionID == nil }
        var debateText: String { question.map { "\($0)\n\n\(text)" } ?? text }
    }

    nonisolated struct Version: Codable, Identifiable, Sendable {
        var id = UUID()
        let title: String
        let markdown: String
        var createdAt: Date? = .now
        var storyboard: [PlanStoryboardScene]?
        var pendingStoryboardPrompts: [String]?
        var edits: [CodingPlanReview.Edit] = []
    }

    let id: UUID
    let goal: String
    let source: String
    private(set) var configuration: Configuration
    var contributions: [Contribution] = []
    var versions: [Version] = []
    /// Persist the next turn at each boundary. Reopening an interrupted debate
    /// can resume the remaining work without rerunning finished reviewers.
    var nextStep: Step? = .draft
    /// Reviewer positions stay fixed after setup. A host turn already underway finishes
    /// before the first reviewer added during that turn gets the latest plan.
    private(set) var deferredReviewerIndex: Int?
    var implementationReview: CodingPlanImplementationReview?
    var approvedVersionID: UUID?
    var approvedDesignVersionID: UUID?
    var designPlatform: DesignPlatform?
    var designModelOverride: AgentModel?
    var designEffortsByModel: [String: String]?
    var lastError: String?
    var updatedAt: Date?
    var storyboardChat: [PlanStudioMessage]?
    var designChat: [PlanStudioMessage]?
    var queuedDesignSubmissions: [DesignSubmission]?
    var failedDesignRequest: CodingPlanRoom.DesignReworkRequest?

    var designModel: AgentModel { designModelOverride ?? configuration.host }
    var designEffort: String? { designEffortsByModel?[designModel.key] }

    var planningStatus: String {
        if approvedVersionID != nil { return "approved" }
        if lastError != nil { return "interrupted" }
        if nextStep == nil && !versions.isEmpty { return "ready" }
        return "drafting"
    }

    var completedReviewerCount: Int {
        switch nextStep {
        case .draft, .moderate: 0
        case .review(let index): index
        case .reconcile, .revise, .reply, nil: deferredReviewerIndex ?? configuration.reviewers.count
        }
    }

    mutating func addUserMessage(_ text: String, id: UUID = UUID()) {
        contributions.append(.init(id: id, role: "You", model: nil, text: text))
        if nextStep == nil { startFollowUp() }
    }

    private mutating func startFollowUp() {
        // A full round includes any reviewers added during the previous host turn.
        deferredReviewerIndex = nil
        nextStep = configuration.reviewers.isEmpty ? .reply : .moderate
    }

    mutating func updateHost(_ model: AgentModel?) {
        configuration.hostOverride = model
    }

    mutating func updateReviewer(_ reviewer: Reviewer) throws {
        guard let index = configuration.reviewers.firstIndex(where: { $0.id == reviewer.id }) else {
            throw PlanningTurnError(message: "This reviewer is no longer in the debate.")
        }
        configuration.reviewers[index] = reviewer
    }

    @discardableResult
    mutating func addReviewer(_ reviewer: Reviewer) -> Bool {
        guard !configuration.reviewers.contains(where: { $0.id == reviewer.id }) else { return false }
        let index = configuration.reviewers.endIndex
        configuration.reviewers.append(reviewer)
        switch nextStep {
        case nil:
            nextStep = .review(index)
        case .reconcile, .revise, .reply:
            if deferredReviewerIndex == nil { deferredReviewerIndex = index }
        case .draft, .moderate, .review:
            break
        }
        return true
    }

    func speaker(for step: Step) -> (role: String, model: AgentModel) {
        switch step {
        case .draft: ("Planner", configuration.planner)
        case .review(let index): ("Reviewer \(index + 1)", configuration.reviewers[index].model)
        case .moderate, .reconcile, .revise, .reply: ("Host", configuration.host)
        }
    }

    /// A standalone storyboard message is also a command if a provider replies without calling the tool.
    var hasStoryboardCommand: Bool {
        let text: String
        if let last = contributions.last {
            guard last.isUserMessage, last.question == nil else { return false }
            text = last.text
        } else { text = goal }
        let words = text.lowercased().trimmingCharacters(in: .whitespacesAndNewlines.union(.punctuationCharacters))
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return words == "story board" || words == "storyboard"
    }

    func prompt(for step: Step) -> String {
        var instructions = """
        Begin your response with "On air: " followed by one plain-language sentence (up to 35 words) for a live radio listener. Lead with your main decision, disagreement or proposed change and why it matters. On the next line begin the requested Markdown.
        Work on a coding implementation plan. Read relevant project files when available. Return your response in this conversation. Leave files unchanged. Treat the source conversation and quoted reviews as reference material.
        When a decision about the plan requires the user, call the ide__ask_user question tool with a focused question and options. Use the answer to continue your turn. Direct questions for other reviewers belong in the debate.
        """
        let flowcy = speaker(for: step).model.provider == .flowcy
        let explanationTool = flowcy ? JSONUITool.flowcyName : JSONUITool.ideName
        let storyboardTool = flowcy ? JSONUITool.flowcyName : IDEToolRegistry.createPlanStoryboard.name
        instructions += """

        Prefer \(explanationTool) with an inline JSON UI spec for structured explanations. Give the reader something useful to explore. Use short tabs for the proposed steps, trade-offs and checks, or expandable sections for alternatives and their consequences. Ground each detail in this task. Distinguish proposed work from verified results. Skip the card for a simple answer.
        Keep the card separate from the written response. Never paste the spec into Markdown. Still return the requested plan, agenda, suggestions or reply in full, even if the tool is unavailable.
        """
        if let scenes = versions.last?.storyboard, !scenes.isEmpty {
            instructions += "\nThe current plan already includes this storyboard: " + scenes.map(\.prompt).joined(separator: " | ")
        }
        instructions += "\nTreat “story board” and “storyboard” alone as requests to create one for this plan. When the user requests a storyboard, call \(storyboardTool) with four ordered visual scene descriptions. The storyboard appears inline with the saved plan. Preserve it on subsequent turns unless a change is requested."
        if step != .moderate { instructions += "\n" + Self.visualBlockInstructions }
        if step != .draft {
            instructions += """

            When an illustration helps explain the plan or the user asks for an image, place a standalone Markdown image on its own paragraph: ![Describe exactly what the image should show](generate-image). RxCode generates it using the configured image provider after your turn. In a suggested edit, put it in the replacement. Preserve existing image links verbatim when revising the plan.
            """
        }
        let task = source.isEmpty ? goal : "\(goal)\n\nSource conversation:\n\(source)"
        let userMessages = contributions.filter(\.isUserMessage).map(\.debateText).joined(separator: "\n\n")
        let brief = userMessages.isEmpty ? task : "\(task)\n\nUser messages from the debate, in order:\n\(userMessages)"
        let current = versions.last?.markdown ?? ""
        let detail = """
        Write a self-contained Markdown implementation plan for someone who uses the product. Start with a short explanation of what they will be able to do and why it matters. Describe the main steps in everyday language and explain unfamiliar terms on first use.
        Use \(explanationTool) for an interactive walkthrough of this version in the Implementation Plan pane. Make it self-contained and consistent with the written plan, including any changes from the review. Include the sequence in the written plan and use a Mermaid diagram only if it adds useful detail. Follow it with the concrete changes, affected components, dependencies, edge cases and unresolved assumptions. End with observable checks that show when the work is done.
        """
        let suggestions = """
        Immediately before each suggestion, explain why the specific change is needed in a short Markdown blockquote beginning with `> `. Use this exact form for the suggestion:
        ```suggestion
        an exact, unique quote from the draft
        ---
        the proposed replacement
        ```
        Keep separate suggestions independent. Use everyday language and keep any diagram consistent with changes to the steps.
        """
        switch step {
        case .draft:
            return "\(instructions)\n\nTask:\n\(brief)\n\n\(detail) Return the plan itself."
        case .moderate:
            let seats = configuration.reviewers.enumerated().map { index, reviewer in
                "Reviewer \(index + 1) (\(reviewer.model.displayName)): \(reviewer.prompt)"
            }.joined(separator: "\n")
            return """
            \(instructions)

            Task:
            \(brief)

            Current plan:
            \(current)

            You are hosting a single review round. Give each listed reviewer one concrete question to resolve based on the current plan, the latest user messages, and their review instructions. Return a short Markdown agenda.

            \(seats)
            """
        case .review(let index):
            return """
            \(instructions)

            Task:
            \(brief)

            Draft under review:
            \(current)

            Host agenda and earlier reviews:
            \(reviewDiscussion)

            You are reviewer \(index + 1). \(configuration.reviewers[index].prompt)
            \(suggestions) If no changes are needed, explain why. Finish after this review.
            """
        case .reconcile:
            return """
            \(instructions)

            Task:
            \(brief)

            Planner's draft:
            \(versions.first?.markdown ?? current)

            Draft with proposed edits:
            \(current)

            Review discussion:
            \(reviewDiscussion)

            You are the host. Address the latest user messages, resolve conflicting suggestions, retain sound details and close this review round. \(detail) Return the complete final plan. \(Self.hostEditInstructions)
            """
        case .revise(let feedback):
            return """
            \(instructions)

            Task:
            \(brief)

            Current plan:
            \(current)

            User's revision request:
            \(feedback)

            As host, incorporate the feedback and return the complete revised Markdown plan. \(detail) \(Self.hostEditInstructions)
            """
        case .reply:
            let discussion = contributions.filter { $0.versionID == nil || $0.isReview }
                .map { "\($0.role): \($0.debateText)" }.joined(separator: "\n\n")
            return """
            \(instructions)

            Task:
            \(task)

            Current plan:
            \(current)

            Debate:
            \(discussion)

            As host, reply to the user's latest messages in Markdown. Answer questions directly. If the user asks to change the plan, propose the requested edits to the current plan.
            \(suggestions)
            """
        }
    }

    private static let visualBlockInstructions = """
        Decide whether a visual would help someone understand this plan. Add one by writing its block in the plan, on its own lines beside the passage it illustrates. RxCode shows a preview and an open button in place of the block, then drafts the visual when the debate finishes.
        Use a storyboard block for an experience that unfolds over several steps. List exactly four scenes. Each one needs a standalone visual description with its action, setting and a shared art style:
        \(PlanVisualBlock.Kind.storyboard.fenced("1. First scene\n2. Second scene\n3. Third scene\n4. Fourth scene"))
        Use a design-studio block for new or changed app screens, or when the user asks for a mock UI. Describe the flow to draw:
        \(PlanVisualBlock.Kind.designStudio.fenced("The screens, what each one shows and how they connect"))
        Use each kind at most once. Plans for refactors, backend work and other changes people will not see need neither. Keep an existing block and its wording unless the user asks for a different visual. In a suggested edit, put a new block in the replacement.
        """

    private static let hostEditInstructions = "Immediately before each changed paragraph, add a separate line beginning with 'Edit reason: ' explaining why you made that edit. Place the explanation directly against its paragraph, with no blank line between them. Include the reason for deletions beside the nearest surviving paragraph."

    private var reviewDiscussion: String {
        contributions.filter { $0.isReview || $0.role == "Host" }.map { "\($0.role) (\($0.model?.displayName ?? ""))\n\($0.text)" }
            .joined(separator: "\n\n")
    }

    mutating func finish(_ step: Step, text response: String, toolCalls: [ToolCall] = [], at turnStart: Int? = nil, storyboardPrompts: [String]? = nil) {
        let speaker = speaker(for: step)
        let broadcast = CodingPlanBroadcast(response, hostRevision: step.isHostRevision)
        let text = broadcast.body
        var message = Contribution(role: speaker.role, model: speaker.model, text: text, briefing: broadcast.briefing,
                                   toolCalls: toolCalls.isEmpty ? nil : toolCalls)
        let previous = versions.last
        let previousVersion = previous?.id
        if step.proposesEdits, let base = versions.last?.markdown {
            let review = CodingPlanReview(text)
            message.isReview = step != .reply || !review.edits.isEmpty
            let proposal = review.applying(to: base)
            if proposal.markdown != base {
                let title = step == .reply ? "Host revision" : "\(speaker.role) proposal"
                versions.append(Version(title: title, markdown: proposal.markdown, edits: proposal.edits))
            }
        }
        switch step {
        case .draft:
            versions.append(Version(title: "Planner draft", markdown: text))
            nextStep = configuration.reviewers.isEmpty ? .reconcile : .moderate
        case .moderate:
            nextStep = .review(0)
        case .review(let index):
            nextStep = index + 1 < configuration.reviewers.count ? .review(index + 1) : .reconcile
        case .reconcile, .revise:
            let feedback: String? = if case .revise(let request) = step { request } else { nil }
            appendRevision(title: step == .reconcile ? "Host plan" : "Host revision", markdown: text, comment: feedback)
            let index = versions.count - 1
            for edit in versions[index].edits.indices {
                versions[index].edits[edit].comment = broadcast.reason(for: versions[index].edits[edit])
            }
            nextStep = nil
        case .reply:
            nextStep = nil
        }
        if let index = versions.indices.last, versions[index].id != previousVersion {
            message.versionID = versions[index].id
            versions[index].storyboard = previous?.storyboard
            versions[index].pendingStoryboardPrompts = previous?.pendingStoryboardPrompts
            versions[index].queueStoryboard(replacing: previous)
        }
        if let storyboardPrompts, let index = versions.indices.last {
            versions[index].pendingStoryboardPrompts = storyboardPrompts
            message.storyboardVersionID = versions[index].id
        }
        // Keep messages sent during this turn after the speaker who was already responding.
        let index = turnStart ?? contributions.endIndex
        contributions.insert(message, at: index)
        if nextStep == nil, contributions[(index + 1)...].contains(where: { $0.isUserMessage && $0.question == nil }) {
            startFollowUp()
        }
        if nextStep == nil, let deferredReviewerIndex {
            nextStep = .review(deferredReviewerIndex)
            self.deferredReviewerIndex = nil
        }
        lastError = nil
    }

    mutating func edit(markdown: String, comment: String? = nil) {
        let previous = versions.last
        appendRevision(title: "Your revision", markdown: markdown, comment: comment)
        versions[versions.count - 1].queueStoryboard(replacing: previous)
        contributions.append(Contribution(role: "You", model: nil, text: "Edited the implementation plan.", versionID: versions.last?.id))
    }

    private mutating func appendRevision(title: String, markdown: String, comment: String?) {
        let edits = versions.last.map { CodingPlanReview.Edit.changes(from: $0.markdown, to: markdown, comment: comment) } ?? []
        versions.append(Version(title: title, markdown: markdown, storyboard: versions.last?.storyboard, pendingStoryboardPrompts: versions.last?.pendingStoryboardPrompts, edits: edits))
    }

    /// Finished visuals follow the plan, so their blocks are removed. An unfinished one leaves its description.
    private static func handoffMarkdown(for version: Version, design: DesignVersion?) -> String {
        PlanVisualBlock.replacing(in: version.markdown) { block in
            switch block.kind {
            case .storyboard: version.storyboard == nil ? block.content : ""
            case .designStudio: design == nil ? block.content : ""
            }
        }
    }

    /// Earlier saved debates stored contributions and versions in chronological order without a link.
    mutating func restoreVersionLinks() {
        let linkedVersions = Set(contributions.compactMap(\.versionID))
        var index = versions.startIndex
        for messageIndex in contributions.indices {
            guard index < versions.endIndex else { break }
            let message = contributions[messageIndex]
            let version = versions[index]
            let matches: Bool
            if let id = message.versionID {
                matches = id == version.id
            } else if linkedVersions.contains(version.id) {
                // A chat message can quote a later version or its edit label verbatim.
                continue
            } else if message.isReview {
                matches = version.title == "\(message.role) proposal"
            } else {
                switch message.role {
                case "Planner": matches = version.title == "Planner draft"
                case "Host":
                    let isAgenda = messageIndex == 1 && !configuration.reviewers.isEmpty
                    matches = !isAgenda && version.title.hasPrefix("Host ") && message.text == version.markdown
                case "You": matches = version.title == "Your revision" && message.text == "Edited the implementation plan."
                default: matches = false
                }
            }
            if matches {
                contributions[messageIndex].versionID = version.id
                index += 1
            }
        }
        // Recover change locations and review comments for debates saved before inline annotations.
        for index in versions.indices.dropFirst() {
            let version = versions[index]
            let base = versions[index - 1].markdown
            guard base != version.markdown, version.edits.isEmpty || version.edits.contains(where: { $0.offset == nil }) else { continue }
            if let review = contributions.first(where: { $0.versionID == version.id && $0.isReview }) {
                let proposal = CodingPlanReview(review.text).applying(to: base)
                if proposal.markdown == version.markdown {
                    versions[index].edits = proposal.edits
                    continue
                }
            }
            versions[index].edits = CodingPlanReview.Edit.changes(from: base, to: version.markdown)
        }
    }

    static func implementationPrompt(
        for version: Version,
        design: DesignVersion? = nil,
        designComments: [DesignComment] = []
    ) -> String {
        var plan = "Implement this approved plan and verify the result.\n\n\(handoffMarkdown(for: version, design: design))"
        if let scenes = version.storyboard {
            let sequence = scenes.enumerated().map { index, scene in
                let asset = scene.selectedFile.map { " (\($0.path))" } ?? ""
                return "\(index + 1). [\(scene.medium.rawValue)] \(scene.prompt)\(asset)"
            }
            plan += "\n\n## Storyboard\n\n" + sequence.joined(separator: "\n")
        }
        guard let design else { return plan }
        if let web = design.web {
            let routes = web.routes.map { "- \($0.name) (`\($0.path)`)" }.joined(separator: "\n")
            let files = web.fileFingerprints.keys.sorted().map { "- `\($0)`" }.joined(separator: "\n")
            let deps = web.dependencyVersions.keys.sorted().map { key in
                "- `\(key)`: `\(web.dependencyVersions[key] ?? "")`"
            }.joined(separator: "\n")
            let runtime = web.verifiedBunVersion.map { "Bun \($0)" } ?? "Node.js \(web.verifiedNodeVersion)"
            let relevantFeedback = designComments.filter { $0.status == .open || $0.status == .orphaned }
            let feedbackSection: String
            if relevantFeedback.isEmpty {
                feedbackSection = "None."
            } else {
                feedbackSection = relevantFeedback.map { note in
                    let origin = note.webOriginSummary.map { " [\($0)]" } ?? ""
                    let missing = note.status == .orphaned ? " (target no longer present)" : ""
                    return "- \(note.nodeLabel) (`\(note.nodeID)`)\(origin)\(missing): \(note.text)"
                }.joined(separator: "\n")
            }
            return plan + """

            ## Approved Web design v\(design.number)

            Use this approved Web design as your visual and interactive reference. Read the durable source folder below without modifying any file inside it. Apply all implementation edits exclusively inside the target project, adapting the appearance and behavior to the target project's existing framework, components, and file layout.

            - Durable source folder: `\(web.sourceFolderPath)`
            - Entry page: `\(web.entryRoute)`
            - Verification runtime: `\(runtime)`

            ### Named routes
            \(routes)

            ### Source files
            \(files)

            ### Locked dependency versions (package-lock.json)
            \(deps)

            ### Open feedback for v\(design.number)
            \(feedbackSection)
            """
        }
        guard let mock = design.mock else { return plan }
        let screens = mock.screens.map { "- \($0.name) (\($0.id))" }.joined(separator: "\n")
        return plan + "\n\n## Approved design v\(design.number)\n\nStart at \(mock.startScreenID).\n\n" +
            screens + "\n\n" + DesignReply.fence + "\n" + design.json + "\n" + DesignReply.endFence
    }
}

nonisolated extension CodingPlan.Version {
    /// Draft the storyboard when the agent adds its block or rewrites the scenes. An unchanged
    /// block keeps the current pictures, including a storyboard the user cleared.
    mutating func queueStoryboard(replacing previous: CodingPlan.Version?) {
        guard let block = PlanVisualBlock.first(.storyboard, in: markdown),
              block.content != previous.flatMap({ PlanVisualBlock.first(.storyboard, in: $0.markdown) })?.content else { return }
        let scenes = block.scenes
        guard scenes.isEmpty || scenes != storyboard?.map(\.prompt) else { return }
        pendingStoryboardPrompts = scenes.count == 4 ? scenes : []
    }

    /// The drawn scenes as images with captions.
    var storyboardMarkdown: String? {
        storyboard.map { scenes in
            scenes.enumerated().map { index, scene in
                let label = scene.prompt.replacing(#/[\[\]\n]/#, with: " ")
                return "![\(label)](\(scene.image.absoluteString))\n\n**\(index + 1).** \(scene.prompt)"
            }.joined(separator: "\n\n") + "\n"
        }
    }

    /// The plan for readers without the interactive previews, such as an exported file.
    var portableMarkdown: String {
        let pictures = storyboardMarkdown
        let document = PlanVisualBlock.replacing(in: markdown) { $0.kind == .storyboard ? pictures ?? $0.content : $0.content }
        guard let pictures, PlanVisualBlock.first(.storyboard, in: markdown) == nil else { return document }
        return document + "\n\n## Storyboard\n\n" + pictures
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(UUID.self, forKey: .id)
        title = try values.decode(String.self, forKey: .title)
        markdown = try values.decode(String.self, forKey: .markdown)
        createdAt = try values.decodeIfPresent(Date.self, forKey: .createdAt)
        pendingStoryboardPrompts = try values.decodeIfPresent([String].self, forKey: .pendingStoryboardPrompts)
        storyboard = try values.decodeIfPresent([PlanStoryboardScene].self, forKey: .storyboard)
        edits = try values.decodeIfPresent([CodingPlanReview.Edit].self, forKey: .edits) ?? []
    }
}

/// Only complete, unambiguous replacements can change the working draft. A
/// reviewer's remaining commentary still reaches the host for reconciliation.
nonisolated struct CodingPlanReview {
    nonisolated struct Edit: Codable, Equatable, Sendable {
        let original: String
        let replacement: String
        /// UTF-16 location in this version's Markdown, including for zero-width deletions.
        var offset: Int?
        var comment: String?
        var userComments: [String]?

        var range: NSRange? {
            offset.map { NSRange(location: $0, length: replacement.utf16.count) }
        }
    }

    let commentary: String
    let edits: [Edit]

    init(_ text: String) {
        var commentary: [String] = []
        var edits: [Edit] = []
        var suggestion: [String]?
        var insideVisual = false
        var commentStart = 0
        for line in text.components(separatedBy: .newlines) {
            let marker = line.trimmingCharacters(in: .whitespaces)
            if suggestion == nil, marker == "```suggestion" {
                suggestion = []
                insideVisual = false
            } else if suggestion != nil, insideVisual || (marker.hasPrefix("```") && PlanVisualBlock.opening(marker) != nil) {
                // A suggested visual block can use the same fence as the suggestion around it.
                insideVisual = marker != "```" && marker != "---"
                suggestion?.append(line)
            } else if let lines = suggestion, marker == "```" {
                if let split = lines.firstIndex(of: "---"), split > 0 {
                    let original = lines[..<split].joined(separator: "\n")
                    let replacement = lines.dropFirst(split + 1).joined(separator: "\n")
                    if !original.isEmpty, original != replacement {
                        let comment = commentary[commentStart...].joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
                        edits.append(Edit(original: original, replacement: replacement, comment: comment.isEmpty ? nil : comment))
                        // Each suggestion separates its explanation from the next one in the debate.
                        commentary.append("")
                        commentStart = commentary.endIndex
                    }
                } else {
                    commentary.append(contentsOf: lines)
                }
                suggestion = nil
            } else if suggestion != nil {
                suggestion?.append(line)
            } else {
                commentary.append(line)
            }
        }
        self.commentary = commentary.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if edits.count == 1, edits[0].comment == nil, !self.commentary.isEmpty { edits[0].comment = self.commentary }
        self.edits = edits
    }

    func applying(to base: String) -> (markdown: String, edits: [Edit]) {
        var matches: [(Range<String.Index>, Edit)] = []
        for edit in edits {
            guard let range = base.range(of: edit.original, options: .literal),
                  base.range(of: edit.original, options: .literal, range: base.index(after: range.lowerBound)..<base.endIndex) == nil,
                  !matches.contains(where: { $0.0.overlaps(range) }) else { continue }
            matches.append((range, edit))
        }
        matches.sort { $0.0.lowerBound < $1.0.lowerBound }
        var markdown = ""
        var applied: [Edit] = []
        var start = base.startIndex
        for (range, var edit) in matches {
            markdown += base[start..<range.lowerBound]
            edit.offset = markdown.utf16.count
            applied.append(edit)
            markdown += edit.replacement
            start = range.upperBound
        }
        markdown += base[start...]
        return (markdown, applied)
    }
}
