import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CodingPlanUserMessage: View {
    let text: String
    @State private var markdown = ""
    @State private var attachments: [Attachment] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !attachments.isEmpty { AttachmentPreviewStrip(attachments: attachments) }
            if !markdown.isEmpty {
                MarkdownContentView(text: markdown, style: .rxCodeChatUser, expandsHorizontally: false)
            }
        }
        .rxCodeAttachmentPreviews()
        .onChange(of: text, initial: true) { _, text in
            var chips = DescriptionAttachmentChips()
            var display = chips.display(for: text)
            attachments = chips.attachments(in: display)
            for item in attachments { display = chips.removing(item, from: display) }
            markdown = chips.markdown(for: display).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

struct CodingPlanImplementationSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State var model: AgentModel
    @State private var effort: String?
    let versionNumber: Int
    let designNumber: Int?
    let implement: (AgentModel, String?) -> Void

    init(model: AgentModel, versionNumber: Int, designNumber: Int? = nil, implement: @escaping (AgentModel, String?) -> Void) {
        _model = State(initialValue: model)
        self.versionNumber = versionNumber
        self.designNumber = designNumber
        self.implement = implement
    }

    var body: some View {
        let levels = appState.reasoningLevels(for: model.provider, model: model.id)
        NavigationStack {
            Form {
                if let designNumber { LabeledContent("Approved design", value: "v\(designNumber)") }
                PlanModelPicker(title: "Model", model: $model)
                    .accessibilityIdentifier("coding-plan-implementation-model")
                if !levels.isEmpty {
                    TaskThinkingLevelPicker(levels: levels, defaultTitle: appState.defaultEffortTitle(for: model.provider, model: model.id),
                                            effort: $effort)
                        .accessibilityIdentifier("coding-plan-implementation-effort")
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Implement version \(versionNumber)")
            .navigationSubtitle("Start a fresh chat with this plan.")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Start Implementation") { implement(model, levels.first { $0.id == effort }?.id) }
                        .accessibilityIdentifier("coding-plan-confirm-implementation")
                }
            }
        }
        .frame(minWidth: 420, idealWidth: 480, minHeight: 240, idealHeight: 280, maxHeight: .infinity)
        .task(id: model.key) {
            await appState.loadReasoningLevels(for: model.provider, model: model.id)
            guard !Task.isCancelled, let effort,
                  !appState.reasoningLevels(for: model.provider, model: model.id).contains(where: { $0.id == effort }) else { return }
            self.effort = nil
        }
    }
}

struct CodingPlanRevisionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let version: CodingPlan.Version
    let save: (String, Bool, String) throws -> Void
    @State private var askHost = false
    @State private var edited: String
    @State private var feedback = ""
    @State private var comment = ""
    @State private var error: String?

    init(version: CodingPlan.Version, save: @escaping (String, Bool, String) throws -> Void) {
        self.version = version
        self.save = save
        _edited = State(initialValue: version.markdown)
    }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Picker("Revision", selection: $askHost) {
                    Text("Edit Plan").tag(false)
                    Text("Ask Host").tag(true)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                if askHost {
                    ScrollView {
                        MarkdownDescriptionEditor(
                            text: $feedback,
                            placeholder: String(localized: "Describe the requested changes…"),
                            title: "What should the host change?",
                            identifierPrefix: "coding-plan-revision-request",
                            editorIdentifier: "coding-plan-revision-text"
                        )
                    }
                } else {
                    Text("Implementation plan").font(.headline)
                    TextEditor(text: $edited)
                        .font(.system(.body, design: .monospaced))
                        .padding(6)
                        .background(.background, in: RoundedRectangle(cornerRadius: 6))
                        .accessibilityIdentifier("coding-plan-revision-text")
                    TextField("Comment (optional)", text: $comment, axis: .vertical)
                        .lineLimit(1...4)
                        .accessibilityIdentifier("coding-plan-revision-comment")
                }
            }
            .padding(18).frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Revise Plan")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(askHost ? "Request Revision" : "Save Version") {
                        do { try save(askHost ? feedback : edited, askHost, comment); dismiss() }
                        catch { self.error = error.localizedDescription }
                    }
                    .disabled(askHost ? feedback.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                              : edited.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || edited == version.markdown)
                }
            }
        }
        .frame(minWidth: 500, idealWidth: 600, minHeight: 440, idealHeight: 560, maxHeight: .infinity)
        .planningError($error)
    }
}
