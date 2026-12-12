import RxCodeChatKit
import RxCodeCore
import SwiftUI
import TipKit

private extension Color {
    static func thinkingAccent(index: Int?, count: Int) -> Color {
        guard let index else { return .secondary }
        let fraction = Double(index) / Double(max(1, count - 1))
        return Color.blue.mix(with: .indigo, by: min(1, fraction * 2))
            .mix(with: .purple, by: max(0, fraction - 0.5))
    }
}

struct ChatModelControls: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState

    private var modelSelection: (provider: AgentProvider, model: String) {
        appState.effectiveModelSelection(in: windowState)
    }

    private var effortSelection: Binding<String?> {
        Binding(
            get: { appState.effectiveSessionEffort(in: windowState) },
            set: { appState.setSessionEffort($0, in: windowState) }
        )
    }

    @State private var isPresented = false
    @State private var choosingModel = false

    var body: some View {
        let (provider, model) = modelSelection
        let acpClientReady = provider != .acp
            || appState.acpSelectionParts(for: model).map { parts in
                appState.acpClients.contains { $0.id == parts.clientId && $0.enabled }
            } ?? false
        let title = appState.modelDisplayLabel(model, provider: provider)
        let levels = appState.reasoningLevels(for: provider, model: model)
        let speed = appState.fastModeDefaults[provider]?[model].map { initial in
            Binding<Bool>(
                get: { appState.fastModeOverride(provider: provider, model: model, in: windowState) ?? initial },
                set: { appState.setFastMode($0, provider: provider, model: model, in: windowState) }
            )
        }
        let fast = speed?.wrappedValue == true
        let hasControls = !levels.isEmpty || speed != nil
        let effortID = effortSelection.wrappedValue
        let selected = levels.first { $0.id == effortID }
        let settingsLevel = levels.first { appState.selectedEffort != "auto" && $0.id == appState.selectedEffort }
        let selectedIndex = levels.firstIndex { $0.id == (selected?.id ?? settingsLevel?.id) }
        let fallback = appState.defaultEffortTitle(for: provider, model: model)
        let effort = selected?.displayName ?? fallback
        let summary = [provider.displayNameText, title, levels.isEmpty ? nil : effort, fast ? String(localized: "Fast") : nil]
            .compactMap { $0 }.joined(separator: " · ")

        Button {
            choosingModel = !hasControls
            isPresented = true
        } label: {
            HStack(spacing: 5) {
                if fast { Image(systemName: "bolt.fill").foregroundStyle(.orange) }
                Text(verbatim: title)
                    .truncationMode(.middle)
                if !levels.isEmpty {
                    Text(selected?.displayName ?? settingsLevel?.displayName ?? String(localized: "Default"))
                        .foregroundStyle(Color.thinkingAccent(index: selectedIndex, count: levels.count))
                        .layoutPriority(1)
                }
            }
        }
        .buttonStyle(ComposerPillButtonStyle(isActive: isPresented))
        .help(summary)
        .accessibilityLabel(levels.isEmpty ? "Model" : "Model and thinking level")
        .accessibilityValue(summary)
        .accessibilityIdentifier("provider-model-menu")
        .popover(isPresented: $isPresented, arrowEdge: .top) {
            if choosingModel || !hasControls {
                modelList(provider: provider, model: model, canGoBack: hasControls)
            } else {
                ThinkingLevelPicker(
                    modelTitle: title, levels: levels, selection: effortSelection, speed: speed,
                    defaultTitle: fallback, settingsEffort: settingsLevel?.id,
                    chooseModel: { choosingModel = true }
                )
            }
        }
        .popoverTip(RxCodeTips.AgentSelectionTip(), arrowEdge: .top)
        .task(id: "\(AgentModel.key(for: model, provider: provider))|\(acpClientReady)") {
            await appState.loadReasoningLevels(for: provider, model: model,
                                               cwd: windowState.selectedProject?.path ?? NSHomeDirectory())
            guard !Task.isCancelled else { return }
            appState.reconcileSessionEffort(in: windowState, provider: provider)
        }
    }

    private func modelList(provider: AgentProvider, model: String, canGoBack: Bool) -> some View {
        let sections = appState.availableAgentModelSections(in: windowState).map {
            AgentModelSection(id: $0.id, title: $0.title, provider: $0.provider, iconURL: $0.iconURL, models: $0.models)
        }
        return ComposerModelList(
            sections: sections, selectedKey: AgentModel.key(for: model, provider: provider),
            goBack: canGoBack ? { choosingModel = false } : nil
        ) { choice in
            appState.setSessionModel(choice.id, provider: choice.provider, in: windowState)
            choosingModel = false
            if choice.id == AppState.antigravitySetupSentinelID ||
                (appState.reasoningLevels(for: choice.provider, model: choice.id).isEmpty &&
                 appState.fastModeDefaults[choice.provider]?[choice.id] == nil) {
                isPresented = false
            }
        }
    }
}

private struct ComposerModelList: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorSchemeContrast) private var contrast
    let sections: [AgentModelSection]
    let selectedKey: String
    let goBack: (() -> Void)?
    let select: (AgentModel) -> Void
    @State private var highlight: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                if let goBack {
                    Button("Back", systemImage: "chevron.left", action: goBack)
                        .labelStyle(.iconOnly)
                        .buttonStyle(.plain)
                }
                Text("Select model").font(.headline)
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(sections) { section in
                            if section.id != sections.first?.id {
                                Rectangle()
                                    .fill(Color.primary.opacity(contrast == .increased ? 0.55 : 0.32))
                                    .frame(height: 1)
                                    .padding(.horizontal, 10)
                                    .padding(.top, 8)
                                    .accessibilityHidden(true)
                            }
                            HStack {
                                if let url = section.iconURL { ACPIconView(url: url, size: 14) }
                                Text(section.title).font(.subheadline.weight(.semibold))
                                Spacer()
                                if section.provider == .flowcy, appState.isSignedIn {
                                    Button("Reload Flowcy Models", systemImage: "arrow.clockwise") {
                                        Task { await appState.refreshFlowcyModels() }
                                    }
                                    .labelStyle(.iconOnly)
                                    .buttonStyle(.plain)
                                    .disabled(appState.flowcyModelRequestID != nil)
                                    .help(appState.flowcyModelError ?? "Refresh the model list from Flowcy.")
                                }
                            }
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.top, 8)

                            ForEach(section.models, id: \.key) { model in
                                modelRow(model).id(model.key)
                            }
                        }
                    }
                }
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onAppear {
                    focused = true
                    proxy.scrollTo(selectedKey, anchor: .center)
                }
                .onKeyPress(keys: [.upArrow, .downArrow, .return]) { key in
                    let models = sections.flatMap(\.models)
                    guard !models.isEmpty else { return .ignored }
                    let index = models.firstIndex { $0.key == (highlight ?? selectedKey) } ?? 0
                    if key.key == .return {
                        select(models[index])
                    } else {
                        let step = key.key == .upArrow ? -1 : 1
                        let next = models[(index + step + models.count) % models.count].key
                        highlight = next
                        proxy.scrollTo(next)
                    }
                    return .handled
                }
            }
        }
        .padding(8)
        .frame(width: 278, height: 350)
    }

    private func modelRow(_ model: AgentModel) -> some View {
        Button { select(model) } label: {
            HStack {
                Text(model.displayName).lineLimit(1).truncationMode(.middle)
                Spacer()
                if selectedKey == model.key {
                    Image(systemName: "checkmark").fontWeight(.medium)
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 28)
            .background(.primary.opacity(highlight == model.key ? 0.09 : 0), in: .rect(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { inside in
            if inside { highlight = model.key }
            else if highlight == model.key { highlight = nil }
        }
        .help(model.description.isEmpty ? model.displayName : model.description)
        .accessibilityAddTraits(selectedKey == model.key ? .isSelected : [])
        .accessibilityIdentifier("composer-model-\(model.key)")
    }
}

private struct ThinkingLevelPicker: View {
    let modelTitle: String
    let levels: [ReasoningLevel]
    @Binding var selection: String?
    let speed: Binding<Bool>?
    let defaultTitle: String
    let settingsEffort: String?
    let chooseModel: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @GestureState private var preview: Int?
    @FocusState private var sliderFocused: Bool

    private var currentIndex: Int? {
        levels.firstIndex { $0.id == (selection ?? settingsEffort) }
    }

    private var tint: Color { .thinkingAccent(index: preview ?? currentIndex, count: levels.count) }

    private var displayedLevel: ReasoningLevel? {
        if let preview, levels.indices.contains(preview) { return levels[preview] }
        return levels.first { $0.id == selection }
    }

    private var title: String { displayedLevel?.displayName ?? defaultTitle }

    var body: some View {
        VStack(spacing: 10) {
            VStack(spacing: 2) {
                Text(levels.isEmpty ? String(localized: "Fast mode") : title)
                    .font(.headline)
                    .foregroundStyle(tint)
                    .lineLimit(1)
                    .padding(.horizontal, 28)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        if let speed {
                            Button {
                                speed.wrappedValue.toggle()
                            } label: {
                                Image(systemName: speed.wrappedValue ? "bolt.fill" : "bolt")
                                    .foregroundStyle(speed.wrappedValue ? Color.orange : Color.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .help(speed.wrappedValue ? "Turn off Fast mode" : "Turn on Fast mode (may use more credits)")
                            .accessibilityLabel("Fast mode")
                            .accessibilityValue(speed.wrappedValue ? "On" : "Off")
                            .accessibilityIdentifier("composer-fast-mode")
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if !levels.isEmpty {
                            Button("Reset thinking level", systemImage: "arrow.counterclockwise") { selection = nil }
                                .disabled(selection == nil)
                                .help("Reset to \(defaultTitle)")
                                .accessibilityIdentifier("composer-effort-reset")
                        }
                    }
                    .labelStyle(.iconOnly)
                Button(action: chooseModel) {
                    HStack(spacing: 4) {
                        Text(modelTitle).lineLimit(1).truncationMode(.middle)
                        Image(systemName: "chevron.right").font(.caption2.weight(.semibold))
                    }
                    .contentShape(Rectangle())
                }
                .help("Select model")
                .accessibilityIdentifier("composer-choose-model")
            }
            .foregroundStyle(.secondary)
            .buttonStyle(.plain)

            if levels.count > 1 {
                slider
            } else if let only = levels.first {
                Button("Use \(only.displayName)") { selection = only.id }
                    .disabled(selection == only.id)
            }
        }
        .padding(14)
        .frame(width: 278)
    }

    // Preview while dragging. Only the final stop writes a project preference.
    private var slider: some View {
        let last = levels.count - 1
        let active = preview ?? currentIndex
        let index = active ?? last / 2
        let thumb: CGFloat = 26
        return GeometryReader { geometry in
            let travel = max(1, geometry.size.width - thumb)
            let offset = travel * CGFloat(index) / CGFloat(last)
            let stop = { (x: CGFloat) in
                min(last, max(0, Int(((x - thumb / 2) / travel * CGFloat(last)).rounded())))
            }
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.14))
                if let active {
                    Group {
                        if active == last {
                            MaximumThinkingTrack()
                        } else {
                            tint
                        }
                    }
                    .frame(width: offset + thumb)
                    .clipShape(Capsule())
                }
                ForEach(levels.indices, id: \.self) { i in
                    Circle()
                        .fill(i < (active ?? 0) ? Color.white.opacity(0.65) : Color.secondary.opacity(0.6))
                        .frame(width: 4)
                        .offset(x: (thumb - 4) / 2 + travel * CGFloat(i) / CGFloat(last))
                }
                Circle()
                    .fill(.white)
                    .overlay {
                        if sliderFocused {
                            Circle().stroke(tint.opacity(0.65), lineWidth: 2)
                        }
                    }
                    .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                    .frame(width: thumb, height: thumb)
                    .offset(x: offset)
            }
            .frame(height: thumb)
            .animation(reduceMotion ? nil : .snappy(duration: 0.16 + 0.1 * Double(index) / Double(last)), value: active)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0)
                .updating($preview) { value, state, _ in state = stop(value.location.x) }
                .onEnded { value in
                    sliderFocused = true
                    selection = levels[stop(value.location.x)].id
                })
        }
        .frame(height: thumb)
        .focusable()
        .focusEffectDisabled()
        .focused($sliderFocused)
        .onAppear { sliderFocused = true }
        .onKeyPress(keys: [.leftArrow, .rightArrow]) { key in
            let next = min(last, max(0, index + (key.key == .leftArrow ? -1 : 1)))
            selection = levels[next].id
            return .handled
        }
        .help(displayedLevel?.levelDescription ?? title)
        .accessibilityRepresentation {
            Slider(value: Binding(
                get: { Double(index) },
                set: { selection = levels[min(last, max(0, Int($0.rounded())))].id }
            ), in: 0...Double(last), step: 1) { Text("Thinking level") }
            .accessibilityValue(title)
            .accessibilityIdentifier("composer-effort-slider")
        }
    }
}

/// Only the highest stop runs a timeline. All other stops use a solid tint.
private struct MaximumThinkingTrack: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30, paused: reduceMotion)) { context in
            let time = reduceMotion ? 0 : context.date.timeIntervalSinceReferenceDate
            let crest = 0.52 + 0.22 * sin(time * 1.5)
            LinearGradient(stops: [
                .init(color: .blue, location: 0),
                .init(color: .indigo, location: crest - 0.20),
                .init(color: Color(red: 0.68, green: 0.47, blue: 1), location: crest),
                .init(color: Color(red: 0.50, green: 0.32, blue: 1), location: 1)
            ], startPoint: .leading, endPoint: .trailing)
            .overlay {
                Canvas { context, size in
                    for i in 0..<16 {
                        let phase = Double(i) * 2.4
                        let x = size.width * (Double(i) + 0.5 + 0.3 * sin(time + phase)) / 16
                        let y = size.height * (0.5 + 0.28 * cos(phase + time * 0.7))
                        let radius = 0.9 + 0.4 * sin(time * 2 + phase)
                        let dot = CGRect(x: x - radius, y: y - radius, width: radius * 2, height: radius * 2)
                        context.fill(Path(ellipseIn: dot), with: .color(.white.opacity(0.55)))
                    }
                }
            }
        }
    }
}
