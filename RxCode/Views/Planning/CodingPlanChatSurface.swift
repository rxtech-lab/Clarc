import RxCodeChatKit
import RxCodeCore
import SwiftUI

struct CodingPlanVisibleKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

struct CodingPlanChatSurface<Chat: View>: View {
    private struct ImplementationSnapshot: Equatable {
        let sessionID: String
        let data: Data?
    }

    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var window
    let chat: Chat
    @State private var implementationRoom: CodingPlanRoom?
    @State private var implementationSessionID: String?
    @State private var showingReview = false
    @State private var viewingPlan = false
    @State private var fullPlan: CodingPlan.Version?

    private func implementationMessage(for room: CodingPlanRoom?) -> ImplementationPlanMessage? {
        guard let plan = room?.plan, let approved = plan.approvedVersionID,
              let index = plan.versions.firstIndex(where: { $0.id == approved }) else { return nil }
        let version = plan.versions[index]
        return ImplementationPlanMessage(prompt: CodingPlan.implementationPrompt(for: version), versionNumber: index + 1) {
            fullPlan = version
        }
    }

    var body: some View {
        let sessionID = window.currentSessionId
        let thread = sessionID.flatMap { appState.threadStore.fetch(id: $0) }
        let implementation = thread.flatMap { thread in
            thread.implementationPlanID.map { _ in
                ImplementationSnapshot(sessionID: thread.id, data: thread.readableCodingPlanData)
            }
        }
        let isPlan = thread?.threadLabel == ChatSession.codingPlanLabel ||
            (thread == nil && sessionID != nil && appState.allSessionSummaries.contains {
                $0.id == sessionID && $0.threadLabel == ChatSession.codingPlanLabel
            })
        // Resolve the source against the current selection, including when SwiftData
        // supplies its snapshot after this surface first appears.
        let sourceRoom: CodingPlanRoom? = sessionID.flatMap { id in
            guard implementation == nil, let planID = UUID(uuidString: id),
                  isPlan || thread?.readableCodingPlanData != nil, let room = appState.codingPlanRoom(for: id),
                  room.plan.id == planID else { return nil }
            return room
        }
        let room = implementation != nil && implementationSessionID == sessionID ? implementationRoom : nil
        let showsImplementationPlan = room != nil && viewingPlan

        Group {
            if let sourceRoom {
                CodingPlanWorkspace(room: sourceRoom, returnToChat: nil).id(sourceRoom.plan.id)
            } else if isPlan && implementation == nil {
                ContentUnavailableView(
                    "Plan Unavailable", systemImage: "doc.text",
                    description: Text("The saved plan could not be loaded.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityIdentifier("coding-plan-unavailable")
            } else if let room, showsImplementationPlan {
                CodingPlanWorkspace(room: room) { viewingPlan = false }
                    .id(room.plan.id)
            } else {
                VStack(spacing: 0) {
                    if room != nil {
                        HStack {
                            Label("Implementation", systemImage: "hammer").font(.subheadline.weight(.semibold))
                            Spacer()
                            if room?.plan.implementationReview != nil {
                                Button("Review", systemImage: "checklist") { showingReview = true }
                                    .accessibilityIdentifier("implementation-review")
                            }
                            Button("View Plan", systemImage: "doc.text") { viewingPlan = true }
                                .accessibilityIdentifier("implementation-view-plan")
                        }
                        .padding(.horizontal, 16).padding(.vertical, 8)
                        Divider()
                    }
                    chat
                        .environment(\.implementationPlanMessage, implementationMessage(for: room))
                }
            }
        }
        .onChange(of: window.currentSessionId, initial: true) { old, new in
            // Retain the chosen pane when the implementation's placeholder
            // takes on the provider's permanent session ID.
            if old.map(appState.resolveCurrentSessionId) != new {
                viewingPlan = false
                fullPlan = nil
                showingReview = false
            }
        }
        .onChange(of: implementation, initial: true) { _, snapshot in
            implementationSessionID = snapshot?.sessionID
            implementationRoom = implementationSessionID.flatMap { appState.codingPlanRoom(for: $0) }
        }
        .sheet(isPresented: $showingReview) {
            NavigationStack {
                ScrollView {
                    if let review = room?.plan.implementationReview {
                        MarkdownContentView(text: ([review.status] + review.responses.map(\.markdown)).joined(separator: "\n\n"))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(22)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Implementation Review")
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showingReview = false }
                    }
                }
            }
            .frame(minWidth: 500, idealWidth: 660, minHeight: 400, idealHeight: 560, maxHeight: .infinity)
        }
        .environment(\.offersCodingPlan, true)
        .preference(key: CodingPlanVisibleKey.self, value: sourceRoom != nil || showsImplementationPlan)
        .sheet(item: Bindable(window).chatCreationIntent) { intent in
            ChatCreationSheet(intent: intent)
        }
        .sheet(item: $fullPlan) { version in
            NavigationStack {
                ScrollView {
                    MarkdownContentView(text: version.portableMarkdown)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(22)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .navigationTitle("Approved Plan")
                .navigationSubtitle(version.title)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { fullPlan = nil }
                    }
                }
            }
            .frame(minWidth: 500, idealWidth: 660, minHeight: 400, idealHeight: 560, maxHeight: .infinity)
            .accessibilityIdentifier("implementation-full-plan-sheet")
        }
    }
}
