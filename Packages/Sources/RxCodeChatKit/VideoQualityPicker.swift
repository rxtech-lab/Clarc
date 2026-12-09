import SwiftUI
import RxCodeCore
import RxCodeExtensionSDK

/// Video-only controls; editing happens in a dedicated sheet with a cancellable draft.
struct VideoQualityPicker: View {
    @Environment(ChatBridge.self) private var bridge
    @AppStorage(VideoGenerationSettings.storageKey) private var saved = ""
    @AppStorage(StudioModelConfig.storageKey) private var configurations = ""
    @State private var rules: VideoModelRules?
    @State private var checkpointFrameRate: Int?
    @State private var error: String?
    @State private var showError = false
    @State private var editor: Editor?

    private struct Request: Equatable {
        let modelID: String?
        let installedAt: Date?
        let settings: VideoGenerationSettings
        let config: StudioModelConfig?
    }

    private struct Editor: Identifiable {
        let id: String
        let rules: VideoModelRules
        let settings: VideoGenerationSettings
        let config: StudioModelConfig
        let checkpointFrameRate: Int?
    }

    var body: some View {
        let modelID = bridge.studioModelID
        let settings = VideoGenerationSettings.decode(saved)
        let config = modelID.flatMap { StudioModelConfig.decodeAll(configurations)[$0] }
        let request = Request(modelID: modelID, installedAt: bridge.videoModelDownloadedAt, settings: settings, config: config)
        let frames = try? rules?.effectiveValue(.frames, settings: settings, modelValues: config?.values ?? [:])
        Menu {
            Button("Video Settings…") {
                if let modelID, let rules {
                    editor = Editor(id: modelID, rules: rules, settings: settings,
                                    config: rules.studioConfig(modelID: modelID, previous: config),
                                    checkpointFrameRate: checkpointFrameRate)
                } else if error != nil {
                    showError = true
                }
            }
            .disabled(rules == nil && error == nil)
        } label: {
            if let frames {
                Label("\(frames) frames", systemImage: "slider.horizontal.3")
            } else {
                Label("Video Settings", systemImage: error == nil ? "slider.horizontal.3" : "exclamationmark.triangle")
            }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .help("Video quality and generation settings")
        .accessibilityIdentifier("video-quality-picker")
        .task(id: request) {
            if editor?.id != modelID { editor = nil }
            rules = nil
            error = nil
            do {
                let resolved = try await bridge.resolveVideoRules?(settings, config)
                let frameRate = resolved?.target == .wan ? await bridge.readVideoCheckpointFrameRate?() : nil
                guard !Task.isCancelled else { return }
                rules = resolved
                checkpointFrameRate = frameRate
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
        .sheet(item: $editor) { editor in
            VideoQualitySettingsSheet(settings: editor.settings, config: editor.config, rules: editor.rules,
                                      checkpointFrameRate: editor.checkpointFrameRate) { settings, config in
                saved = settings.encoded
                StudioModelConfig.save(config)
            }
        }
        .alert("Video Settings Unavailable", isPresented: $showError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }
}

private struct VideoQualitySettingsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var settings: VideoGenerationSettings
    @State var config: StudioModelConfig
    let rules: VideoModelRules
    let checkpointFrameRate: Int?
    let save: (VideoGenerationSettings, StudioModelConfig) -> Void

    private let orderedKeys: [StudioParameterKey] = [.width, .height, .frames, .fps, .steps, .seed]
    private var effectiveFrames: Int? { try? rules.effectiveValue(.frames, settings: settings, modelValues: config.values) }

    private var frameRateError: String? {
        do {
            _ = try rules.effectiveValue(.fps, settings: settings, modelValues: config.values)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Quality") {
                    Picker("Preset", selection: Binding(get: { settings.quality }, set: { settings.select($0) })) {
                        ForEach(VideoGenerationSettings.Quality.allCases, id: \.self) { quality in
                            Text(quality.title).tag(quality)
                        }
                    }
                    Picker("Settings Mode", selection: $config.mode) {
                        ForEach(StudioModelConfig.Mode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(mode)
                        }
                    }
                    if config.mode == .auto {
                        Text("Auto can choose values for unset controls when you generate.")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Section("Generation") {
                    ForEach(orderedKeys, id: \.self) { key in
                        if let control = rules.control(key) { controlRow(key, rule: control) }
                    }
                    if let effectiveFrames {
                        LabeledContent("Effective Frame Count", value: effectiveFrames.formatted())
                            .accessibilityIdentifier("video-effective-frames")
                    }
                    if rules.requiresStartImage {
                        Label("Start image required", systemImage: "photo")
                    }
                    if let frameRateError {
                        Text(frameRateError).foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle("Video Settings")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save(settings, config); dismiss() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(frameRateError != nil)
                }
            }
        }
        .frame(minWidth: 540, idealWidth: 570, maxWidth: .infinity,
               minHeight: 480, idealHeight: 590, maxHeight: .infinity)
    }

    @ViewBuilder
    private func controlRow(_ key: StudioParameterKey, rule: ModelAdapterControl) -> some View {
        let title: LocalizedStringKey = switch key {
        case .width: "Width (px)"
        case .height: "Height (px)"
        case .frames: "Frames"
        case .fps: "Frame Rate (fps)"
        case .steps: "Sampling Steps"
        case .seed: "Seed (−1 for random)"
        default: LocalizedStringKey(key.rawValue)
        }
        let savedValue = config.values[key]?.number.flatMap { Int(exactly: $0) } ?? settings.explicitValue(for: key)
        if rule.availability == .adjustable, let minimum = rule.minimum, let maximum = rule.maximum,
           let step = rule.increment, let defaultValue = rule.defaultValue {
            let effective = (try? rules.effectiveValue(key, settings: settings, modelValues: config.values)) ?? defaultValue
            let value = Binding(get: { key == .fps || key == .seed ? savedValue ?? effective : effective }, set: { value in
                config.values[key] = .number(Double(value))
                settings.select(.custom)
            })
            if key == .fps || key == .seed {
                TextField(title, value: value, format: .number)
                    .accessibilityIdentifier("video-setting-\(key.rawValue)")
            } else {
                Stepper(value: value, in: minimum...maximum, step: step) {
                    LabeledContent(title, value: effective.formatted())
                }
                .accessibilityIdentifier("video-setting-\(key.rawValue)")
            }
            if key == .frames, let savedValue, savedValue != effective {
                Text("The saved value of \(savedValue) frames resolves to \(effective) for this model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else {
            LabeledContent(title) {
                if key == .fps, let checkpointFrameRate {
                    Text("\(checkpointFrameRate) fps (checkpoint)")
                } else {
                    Text(rule.availability == .fixed ? "Set by the checkpoint" : "Unsupported")
                }
            }
            .accessibilityIdentifier("video-fixed-\(key.rawValue)")
            if let reason = rule.reason {
                Text(reason)
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let savedValue {
                Text("The saved value of \(savedValue) is ignored for this model.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
