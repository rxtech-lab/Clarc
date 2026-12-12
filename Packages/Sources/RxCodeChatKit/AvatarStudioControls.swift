import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers
#if os(iOS)
import PhotosUI
#endif

public struct AvatarReferences: View {
    @Binding var images: [Data]
    @State private var picking = false
    @State private var loading = false
    @State private var error: String?
    #if os(iOS)
    @State private var photos: [PhotosPickerItem] = []
    #endif

    public init(images: Binding<[Data]>) { _images = images }

    public var body: some View {
        Section("Reference Images") {
            if !images.isEmpty {
                HStack {
                    ForEach(images.indices, id: \.self) { index in
                        AvatarDesignImage(data: images[index])
                            .frame(width: 54, height: 54)
                            .overlay(alignment: .topTrailing) {
                                Button("Remove reference \(index + 1)", systemImage: "xmark.circle.fill") {
                                    images.remove(at: index)
                                }
                                .symbolRenderingMode(.multicolor)
                                .labelStyle(.iconOnly)
                                .buttonStyle(.borderless)
                            }
                    }
                }
            }
            if images.count < 4 {
                HStack {
                    Button("Choose Files…", systemImage: "folder") { picking = true }
                    #if os(iOS)
                    Spacer()
                    PhotosPicker(selection: $photos, maxSelectionCount: 4 - images.count, matching: .images) {
                        Label("Photos", systemImage: "photo")
                    }
                    .onChange(of: photos) {
                        guard !photos.isEmpty else { return }
                        load {
                            defer { photos = [] }
                            var result: [Data] = []
                            for item in photos {
                                guard let data = try await item.loadTransferable(type: Data.self) else {
                                    throw CocoaError(.fileReadCorruptFile)
                                }
                                result.append(try await Task.detached { try AvatarDesign.thumbnail(data) }.value)
                            }
                            return result
                        }
                    }
                    #endif
                }
                .buttonStyle(.borderless)
            }
        }
        .disabled(loading)
        .overlay { if loading { ProgressView("Preparing images…").padding().background(.regularMaterial, in: .capsule) } }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.image], allowsMultipleSelection: true) { selection in
            load {
                let urls = try selection.get()
                guard urls.count + images.count <= 4 else { throw CocoaError(.fileReadTooLarge) }
                return try await Task.detached {
                    try urls.map { url in
                        let scoped = url.startAccessingSecurityScopedResource()
                        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                        return try AvatarDesign.thumbnail(Data(contentsOf: url, options: .mappedIfSafe))
                    }
                }.value
            }
        }
        .alert("Unable to Add References", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
        .sensoryFeedback(.selection, trigger: images.count)
    }

    private func load(_ read: @escaping @MainActor () async throws -> [Data]) {
        loading = true
        Task {
            defer { loading = false }
            do { images += try await read() }
            catch { self.error = "Choose up to four readable images. " + error.localizedDescription }
        }
    }
}

public struct AvatarDesignImage: View {
    let data: Data
    public init(data: Data) { self.data = data }
    public var body: some View {
        #if os(macOS)
        if let image = NSImage(data: data) { Image(nsImage: image).resizable().scaledToFit() }
        #else
        if let image = UIImage(data: data) { Image(uiImage: image).resizable().scaledToFit() }
        #endif
    }
}

public struct AvatarDesignReview: View {
    let design: AvatarDesign
    let approve: () -> Void
    let edit: () -> Void
    let localBuild: Bool
    let retryBuild: Bool

    public init(_ design: AvatarDesign, localBuild: Bool = false, retryBuild: Bool = false,
                approve: @escaping () -> Void, edit: @escaping () -> Void) {
        self.design = design
        self.localBuild = localBuild
        self.retryBuild = retryBuild
        self.approve = approve
        self.edit = edit
    }

    public var body: some View {
        let live = design.format == "live2d"
        Section {
            if !design.prompt.isEmpty { Text(design.prompt) }
            if live {
                Label("Both eyes open, mouth closed", systemImage: "eye")
                Label("Full silhouette with clear margins", systemImage: "viewfinder")
                if localBuild {
                    Text("Your selected agent reviews the artwork on your Mac and directs the image model to repair individual layers. Your chosen providers may process images remotely.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    Text("Flowcy Cloud will use this image to separate the face, hair and body, then build the Live2D model with eight motions.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            } else {
                Text(design.poses.map(AvatarDesign.title).joined(separator: ", ")).foregroundStyle(.secondary)
            }
            Button(retryBuild ? "Retry Live2D Build" : live ? "Approve & Build Live2D" : "Confirm & Generate Poses",
                   systemImage: retryBuild ? "arrow.clockwise" : "checkmark", action: approve)
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .accessibilityIdentifier("avatar-approve")
            Button("Edit Design", systemImage: "pencil", action: edit)
        } header: {
            Text(live ? "Review the front view" : "Review Design")
        }
    }
}

public struct AddAvatarPose: View {
    let existing: [String]
    let add: (String) -> Void
    @State private var showing = false
    @State private var name = ""

    public init(existing: [String], add: @escaping (String) -> Void) {
        self.existing = existing
        self.add = add
    }

    private var id: String? {
        guard let id = AvatarDesign.customID(name), !existing.contains(id) else { return nil }
        return id
    }

    public var body: some View {
        Button("Add Pose", systemImage: "plus") { name = ""; showing = true }
            .disabled(existing.count >= 8)
            .sensoryFeedback(.selection, trigger: showing)
            .sheet(isPresented: $showing) {
                NavigationStack {
                    Form {
                        Section {
                            TextField("Pose name", text: $name, prompt: Text("Playing guitar"))
                        } footer: {
                            Text("Describe a new action in up to 32 letters, numbers, spaces or hyphens. Each name must be unique.")
                        }
                    }
                    .formStyle(.grouped)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .navigationTitle("Add Pose")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) { Button("Cancel") { showing = false } }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Add") { if let id { add(id); showing = false } }.disabled(id == nil)
                        }
                    }
                }
                #if os(macOS)
                .frame(minWidth: 420, minHeight: 240, maxHeight: .infinity)
                #endif
            }
    }
}

/// Keep the approval tied to the image that actually loaded, even across polling and sheet dismissal.
@Observable public final class CloudAvatarPreview {
    public private(set) var review: AvatarDesign?
    public private(set) var anchor: Data?
    private var loadedKey: String?
    public private(set) var editingID: String?

    public init() {}

    public func edit(revising: Bool = true) {
        editingID = revising ? review?.id : nil
        review = nil
    }

    public func update(_ snapshot: CloudAvatarStatus, api: CloudAgentClient) async throws {
        let run = snapshot.review
        let key = run?.storageKey ?? snapshot.activeGeneration?.approvedKey
        guard let key, run == nil || run?.id != editingID else {
            loadedKey = nil
            anchor = nil
            review = nil
            return
        }
        guard loadedKey != key || review?.id != run?.id else { return }
        review = nil
        let bytes = try await api.avatarPreview(agentId: snapshot.agent.id, key: key)
        let image = try await Task.detached { try AvatarDesign.thumbnail(bytes) }.value
        try Task.checkCancellation()
        loadedKey = key
        anchor = run == nil ? image : nil
        if let run {
            review = AvatarDesign(id: run.id, image: image, prompt: run.refinement ?? run.prompt ?? "",
                                  poses: run.designPlan ?? [], format: run.format)
        }
    }
}

public struct AvatarRefineButton: View {
    let pose: String
    let canRefinePose: Bool
    let submit: (String, Bool) -> Void
    @State private var presented = false
    @State private var single = false
    @State private var prompt = ""

    public init(pose: String, canRefinePose: Bool, submit: @escaping (String, Bool) -> Void) {
        self.pose = pose
        self.canRefinePose = canRefinePose
        self.submit = submit
    }

    public var body: some View {
        Button("Refine Avatar", systemImage: "apple.intelligence") {
            single = canRefinePose
            prompt = ""
            presented = true
        }
        .labelStyle(.iconOnly)
        .help("Refine a pose or the overall design")
        .accessibilityIdentifier("avatar-refine")
        .sensoryFeedback(.selection, trigger: presented)
        .popover(isPresented: $presented) {
            VStack(alignment: .leading, spacing: 14) {
                Text("Refine Avatar").font(.headline)
                Picker("Scope", selection: $single) {
                    if canRefinePose { Text("\(pose) only").tag(true) }
                    Text("Overall design").tag(false)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                TextField("Describe your changes", text: $prompt, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...6)
                HStack {
                    Button("Cancel") { presented = false }
                    Spacer()
                    Button("Preview Changes") {
                        presented = false
                        submit(prompt.trimmingCharacters(in: .whitespacesAndNewlines), single)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .labelStyle(.titleAndIcon)
            .buttonStyle(.automatic)
            .controlSize(.regular)
            .padding(18)
            .frame(width: 320)
            .presentationCompactAdaptation(.popover)
        }
    }
}

public struct Live2DStudioGuide: View {
    let ready: Bool
    let localBuild: Bool
    public init(ready: Bool, localBuild: Bool = false) {
        self.ready = ready
        self.localBuild = localBuild
    }

    public var body: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 4) {
                    Text(ready ? "Live2D model" : "Create a Live2D avatar").font(.headline)
                    Text(ready ? "Cubism model · 11 layers · 8 motions" : localBuild
                         ? "Approve a front view, then let your selected agent refine the layers. Preview eight motions before publishing."
                         : "Review a front view first. Once you approve, Flowcy Cloud separates the layers and builds eight motions.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "square.3.layers.3d").font(.title2).foregroundStyle(.tint)
            }
        }
    }
}

public struct Live2DExportButton: View {
    let model: Live2DAvatar
    let api: CloudAgentClient
    let agentID: String
    @State private var loading = false
    @State private var document: ModelDocument?
    @State private var exporting = false
    @State private var error: String?

    public init(model: Live2DAvatar, api: CloudAgentClient, agentID: String) {
        self.model = model
        self.api = api
        self.agentID = agentID
    }

    public var body: some View {
        Button("Export Live2D Model…", systemImage: "square.and.arrow.up") {
            loading = true
            Task {
                defer { loading = false }
                do {
                    document = ModelDocument(data: try await model.archive(api: api, agentID: agentID))
                    exporting = true
                } catch { self.error = error.localizedDescription }
            }
        }
        .disabled(loading)
        .overlay { if loading { ProgressView("Downloading…").padding().background(.regularMaterial, in: .capsule) } }
        .sensoryFeedback(.selection, trigger: loading)
        .fileExporter(isPresented: $exporting, document: document, contentType: .zip, defaultFilename: "avatar.zip") { result in
            document = nil
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .alert("Unable to Export Live2D", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") {}
        } message: { Text(error ?? "") }
    }

    nonisolated private struct ModelDocument: FileDocument {
        static let readableContentTypes: [UTType] = [.zip]
        var data: Data
        init(data: Data) { self.data = data }
        init(configuration: ReadConfiguration) throws { throw CocoaError(.fileReadUnsupportedScheme) }
        func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
            FileWrapper(regularFileWithContents: data)
        }
    }
}
