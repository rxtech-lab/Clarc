import RxCodeChatKit
import RxCodeCore
import SwiftUI

/// Shows a plan with its storyboard and design studio previews in the places the agent chose.
struct PlanDocumentView<Visual: View>: View {
    let markdown: String
    var edits: [CodingPlanReview.Edit] = []
    var reviewer: String?
    var animateEdits = false
    var addComment: ((Int, String) throws -> Void)?
    var queueComment: ((String, NSRange?, String) -> Void)?
    @ViewBuilder let visual: (PlanVisualBlock.Kind) -> Visual

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(PlanDocumentSegment.split(markdown).enumerated()), id: \.offset) { _, segment in
                switch segment {
                case .text(let range): passage(range)
                case .visual(let block): visual(block.kind)
                }
            }
        }
    }

    private func passage(_ range: NSRange) -> some View {
        let passage = PlanPassage(range: range, markdown: markdown, edits: edits)
        return TrackedPlanMarkdown(
            markdown: passage.markdown, edits: passage.edits, reviewer: reviewer, animateEdits: animateEdits,
            addComment: addComment.map { add in { index, text in try add(passage.editIndices[index], text) } },
            source: (markdown, range.location), queueComment: queueComment)
    }
}

/// One stretch of plan text with the edits that touch it, positioned relative to the passage.
nonisolated struct PlanPassage {
    let markdown: String
    private(set) var edits: [CodingPlanReview.Edit] = []
    /// Where each of `edits` sits in the version's own list.
    private(set) var editIndices: [Int] = []

    init(range: NSRange, markdown source: String, edits all: [CodingPlanReview.Edit]) {
        let source = source as NSString
        markdown = source.substring(with: range)
        for (index, edit) in all.enumerated() {
            guard let changed = edit.range, NSMaxRange(changed) <= source.length else { continue }
            let start = max(changed.location, range.location), end = min(NSMaxRange(changed), NSMaxRange(range))
            // Deletions have no length and can sit at either end of the passage.
            guard start < end || (changed.length == 0 && start == end) else { continue }
            var local = CodingPlanReview.Edit(original: edit.original, replacement: source.substring(with: NSRange(location: start, length: end - start)),
                                              offset: start - range.location)
            local.comment = edit.comment
            local.userComments = edit.userComments
            edits.append(local)
            editIndices.append(index)
        }
    }
}

/// The plan while its author is still writing it.
struct LivePlanDocumentView: View {
    let markdown: String
    let fadeNewText: Bool

    var body: some View {
        let segments = PlanDocumentSegment.split(markdown)
        VStack(alignment: .leading, spacing: 16) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                switch segment {
                case .text(let range):
                    let text = (markdown as NSString).substring(with: range)
                    let isLast = index == segments.count - 1
                    if text.contains("```mermaid") {
                        VStack(alignment: .leading, spacing: 0) {
                            MarkdownContentView(text: text)
                            if isLast { Text(verbatim: "▍").foregroundStyle(.secondary).accessibilityHidden(true) }
                        }
                    } else {
                        MarkdownContentView(text: text, showsTrailingCursor: isLast, fadeNewText: fadeNewText)
                    }
                case .visual(let block):
                    PlanVisualCard(kind: block.kind) {
                        Text("The agent drafts this when the debate finishes.").foregroundStyle(.secondary)
                    } actions: {}
                }
            }
        }
    }
}

extension PlanVisualBlock.Kind {
    var title: LocalizedStringKey {
        switch self {
        case .storyboard: "Storyboard"
        case .designStudio: "Design Studio"
        }
    }
    var symbol: String {
        switch self {
        case .storyboard: "rectangle.split.2x2"
        case .designStudio: "rectangle.3.group"
        }
    }
}

/// The frame shared by both previews.
struct PlanVisualCard<Content: View, Actions: View>: View {
    let kind: PlanVisualBlock.Kind
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { title; Spacer(minLength: 8); actions }
                VStack(alignment: .leading, spacing: 8) { title; HStack(spacing: 8) { actions } }
            }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(.quaternary).allowsHitTesting(false) }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("coding-plan-\(kind.rawValue)-card")
    }

    private var title: some View {
        Label(kind.title, systemImage: kind.symbol).font(.headline).lineLimit(1).fixedSize()
    }
}

/// Work in progress over a preview or studio.
struct PlanStudioProgress: View {
    let label: String
    var stop: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(label).lineLimit(1)
            if let stop { Button("Stop", action: stop).controlSize(.small) }
        }
        .font(.callout)
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.regularMaterial, in: .capsule)
        .padding(10)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("plan-studio-progress")
    }
}

struct StoryboardPlanCard: View {
    @Environment(AppState.self) private var appState
    let room: CodingPlanRoom
    let version: CodingPlan.Version
    let cwd: String
    let editable: Bool
    /// Opens the studio, optionally on one scene or on a comment for it.
    let open: (_ scene: UUID?, _ refining: Bool) -> Void

    private var isWorking: Bool { room.storyboardProgress != nil }

    var body: some View {
        PlanVisualCard(kind: .storyboard) {
            if let scenes = version.storyboard {
                PlanStoryboardGrid(scenes: scenes, refine: editable ? { open($0, true) } : nil) { open($0, false) }
                    .accessibilityIdentifier("coding-plan-inline-storyboard")
            } else {
                placeholder.frame(maxWidth: .infinity, minHeight: 64, alignment: .leading)
            }
        } actions: {
            if editable, !isWorking, version.storyboard == nil, room.runID == nil {
                Button(room.storyboardError == nil ? "Draft with Agent" : "Try Again") {
                    appState.draftStoryboard(room: room, versionID: version.id, cwd: cwd)
                }
                .accessibilityIdentifier("coding-plan-draft-storyboard")
            }
            Button("Open Storyboard") { open(nil, false) }
                .accessibilityIdentifier("coding-plan-storyboard-open")
        }
        .overlay(alignment: .bottom) {
            if let progress = room.storyboardProgress {
                PlanStudioProgress(label: progress, stop: room.storyboardTask.map { task in { task.cancel() } })
            }
        }
    }

    @ViewBuilder private var placeholder: some View {
        if isWorking {
            Color.clear
        } else if let error = room.storyboardError {
            Label(error, systemImage: "exclamationmark.triangle").textSelection(.enabled)
                .accessibilityIdentifier("coding-plan-storyboard-error")
        } else if version.pendingStoryboardPrompts != nil, room.plan.nextStep != nil {
            Text("The agent drafts this when the debate finishes.").foregroundStyle(.secondary)
        } else {
            Text("This storyboard is empty. Ask the agent for a draft, or open it and describe your own scenes.").foregroundStyle(.secondary)
        }
    }
}
