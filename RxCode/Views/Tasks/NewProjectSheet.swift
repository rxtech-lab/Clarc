import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

/// Where a new project's task board lives.
enum ProjectLocation: String, CaseIterable, Identifiable {
    case local
    case cloud

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .local: return "This Mac"
        case .cloud: return "Cloud"
        }
    }

    var systemImage: String {
        switch self {
        case .local: return "laptopcomputer"
        case .cloud: return "icloud"
        }
    }
}

/// Creates a project from a folder, either local to this Mac or synced to
/// every signed-in device through Autopilot.
struct NewProjectSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var folder: URL?
    @State private var location: ProjectLocation
    @State private var showFolderPicker = false
    @State private var isCreating = false
    @State private var errorMessage: String?

    init(prefersCloud: Bool = false) {
        _location = State(initialValue: prefersCloud ? .cloud : .local)
    }

    private var canCreate: Bool {
        folder != nil && !isCreating && (location == .local || appState.isSignedIn)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("New Project")
                .font(.system(size: ClaudeTheme.size(16), weight: .semibold))

            field("Folder") {
                HStack(spacing: 8) {
                    Text(folder?.path ?? String(localized: "No folder selected"))
                        .font(.system(size: ClaudeTheme.size(12)))
                        .foregroundStyle(folder == nil ? ClaudeTheme.textTertiary : ClaudeTheme.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Choose…") { showFolderPicker = true }
                }
            }

            field("Name") {
                TextField(folder?.lastPathComponent ?? String(localized: "Project name"), text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            field("Location") {
                Picker("Location", selection: $location) {
                    ForEach(ProjectLocation.allCases) { location in
                        Label(location.title, systemImage: location.systemImage).tag(location)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .accessibilityIdentifier("new-project-location")

                Text(locationHint)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(location == .cloud && !appState.isSignedIn ? ClaudeTheme.statusError : ClaudeTheme.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.statusError)
                    .fixedSize(horizontal: false, vertical: true)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button {
                    create()
                } label: {
                    if isCreating {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Create")
                    }
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate)
                .accessibilityIdentifier("new-project-create")
            }
        }
        .padding(20)
        .frame(width: 420)
        .fileImporter(isPresented: $showFolderPicker, allowedContentTypes: [.folder], allowsMultipleSelection: false) { result in
            if case .success(let urls) = result, let url = urls.first {
                folder = url
            }
        }
    }

    private var locationHint: LocalizedStringKey {
        switch location {
        case .local:
            return "Tasks and stories stay on this Mac."
        case .cloud:
            return appState.isSignedIn
                ? "Tasks and stories sync through Flowcy to every device signed in to your account."
                : "Sign in to Flowcy in Settings to create cloud projects."
        }
    }

    private func field<Content: View>(_ title: LocalizedStringKey, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: ClaudeTheme.size(12), weight: .medium))
                .foregroundStyle(.secondary)
            content()
        }
    }

    private func create() {
        guard let folder, canCreate else { return }
        isCreating = true
        errorMessage = nil
        Task {
            defer { isCreating = false }
            do {
                let project = try await appState.createProject(
                    name: name,
                    folder: folder,
                    cloud: location == .cloud,
                    in: windowState
                )
                if let project, windowState.showingTasks {
                    windowState.taskDetailProjectId = project.id
                }
                dismiss()
            } catch {
                // The project was added locally; only the cloud link failed.
                errorMessage = String(localized: "The project was added on this Mac, but it couldn't be synced to the cloud: \(error.localizedDescription)")
            }
        }
    }
}
