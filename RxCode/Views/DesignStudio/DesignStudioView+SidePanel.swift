import RxAuthSwift
import RxCodeChatKit
import RxCodeCore
import RxCodeDesignKit
import SwiftUI

extension DesignStudioView {
    @ViewBuilder var commentEditor: some View {
        if let comment, let v = room.designVersions.first(where: { $0.id == comment.versionID }),
           let screen = v.mock?.screen(containing: comment.nodeID), let node = screen.root.node(id: comment.nodeID) {
            DesignCommentPopover(node: node, notes: notes(for: v).filter { $0.nodeID == node.id }) { text in
                try app.addDesignComment(.init(planID: room.plan.id, versionID: v.id, screenID: screen.id,
                                               nodeID: node.id, nodeLabel: node.label, text: text, source: comment.source), room: room)
                self.comment = nil
                panel = .chat
            }.id(comment.nodeID)
        }
    }

    @ViewBuilder var sidePanel: some View {
        if isWebDesign {
            chat.frame(maxHeight: .infinity)
        } else {
            VStack(spacing: 0) {
                Picker("Panel", selection: $panel) {
                    Text("Chat").tag(Panel.chat)
                    Text("Element").tag(Panel.element)
                }
                .pickerStyle(.segmented).labelsHidden().padding(10)
                .accessibilityIdentifier("design-panel")
                Divider()
                switch panel {
                case .chat: chat
                case .element: inspector
                }
            }
            .frame(maxHeight: .infinity)
        }
    }

    /// Open comments for the currently displayed version go with the next refinement message.
    var queuedComments: [DesignComment] {
        guard let version = displayedVersion ?? room.designVersions.last else { return [] }
        let active = room.designRunID == nil ? [] : (room.lastDesignReworkRequest?.commentIDs ?? [])
        let submitted = active.union(room.designQueue.flatMap(\.commentIDs))
        return notes(for: version).filter { $0.status == .open && !submitted.contains($0.id) }
    }

    private var chat: some View {
        let model = room.plan.designModel
        let levels = app.reasoningLevels(for: model.provider, model: model.id)
        return PlanStudioSidebar(
            designActivity: room.designToolCalls,
            messages: room.plan.designChat ?? [],
            queued: queuedComments.map {
                let title = isWebDesign
                    ? [$0.nodeLabel, $0.webOriginSummary].compactMap { $0 }.joined(separator: " · ")
                    : $0.nodeLabel
                return .init(id: $0.id, title: title, note: $0.text)
            },
            progress: room.designProgress,
            hint: room.designVersions.isEmpty
                ? "Create the first version, then describe changes here."
                : (isWebDesign
                    ? "Select text and choose Refine from its context menu, or describe a change here."
                    : "Right-click an element or a screen to comment on it, or describe a change here."),
            placeholder: "Ask for a change…",
            isEnabled: room.canSubmitDesign,
            modelControl: .init(
                host: room.plan.configuration.host,
                selection: room.plan.designModelOverride,
                sections: app.codingModelSections,
                isEnabled: room.runID == nil && !room.isHandingOff
            ) { model in
                do { try app.setDesignModel(model, room: room) } catch { self.error = error.localizedDescription }
            },
            effortControl: levels.isEmpty ? nil : .init(
                levels: levels,
                selection: Binding(
                    get: { levels.first { $0.id == room.plan.designEffort }?.id },
                    set: { effort in
                        do { try app.setDesignEffort(effort, room: room) } catch { self.error = error.localizedDescription }
                    }
                ),
                isEnabled: room.runID == nil && !room.isHandingOff
            ),
            fileRoom: room,
            queueControl: .init(
                messages: room.designQueue.map(\.message),
                isDispatching: room.designIsSteering || room.designInterruptID != nil,
                sendNow: { app.interruptAndSendDesign($0, room: room) },
                remove: { app.removeQueuedDesign($0, room: room) }
            ),
            openItem: { id in
                guard let current = displayedVersion ?? room.designVersions.last,
                      let note = queuedComments.first(where: { $0.id == id }) else { return }
                if isWebDesign {
                    let route = current.web?.route(for: note.screenID)
                        ?? WebDesignRoute(name: note.screenID, path: note.screenID)
                    webPreview.navigate(to: route)
                } else {
                    if !activeSimulatorMode, versionID != current.id { versionID = current.id }
                    selectScreen(note.screenID)
                    Task { select(note.nodeID, in: current, source: activeSimulatorMode ? .simulator : .canvas) }
                }
            },
            removeItem: { id in
                do { try app.deleteDesignComment(id, room: room) } catch { self.error = error.localizedDescription }
            },
            stop: { app.stopDesign(room) }
        ) { message in
            app.reworkDesign(
                room: room,
                baseVersionID: displayedVersion?.id ?? requestedVersion?.id,
                commentIDs: Set(queuedComments.map(\.id)),
                message: message,
                cwd: cwd
            )
        }
        .task(id: app.rxUser?.id) {
            if app.isSignedIn { await app.refreshFlowcyModels() }
        }
        .task(id: model.key) {
            await app.loadReasoningLevels(for: model.provider, model: model.id, cwd: cwd.isEmpty ? NSHomeDirectory() : cwd)
        }
    }

    @ViewBuilder private var inspector: some View {
        if let selectedNodeID, let mock = inspected?.mock, let s = mock.screen(containing: selectedNodeID), let n = s.root.node(id: selectedNodeID) {
            Form {
                Section("Element") {
                    LabeledContent("Kind", value: n.kind.name)
                    LabeledContent("ID", value: n.id).accessibilityIdentifier("design-selected-node")
                    LabeledContent("Screen", value: s.name)
                }
                if !n.props.isEmpty {
                    Section("Properties") {
                        ForEach(n.props.keys.sorted(), id: \.self) { key in
                            LabeledContent(key, value: n.props[key]?.stringValue ?? n.props[key]?.description ?? "")
                        }
                    }
                }
            }.formStyle(.grouped).textSelection(.enabled)
        } else {
            ContentUnavailableView("Select an element", systemImage: "cursorarrow.click")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}
