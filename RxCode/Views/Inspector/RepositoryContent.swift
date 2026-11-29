import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct RepositoryContent<Content: View>: View {
    @Environment(AppState.self) private var appState
    @Environment(WindowState.self) private var windowState
    @Environment(RepositoryStatus.self) private var repository
    @ViewBuilder let content: (GitWorkingTree) -> Content

    var body: some View {
        if let path = appState.sourceControlPath(in: windowState) {
            Group {
                switch path == repository.path ? repository.state : .loading {
                case .loading:
                    ProgressView("Checking repository…").controlSize(.small)
                case .unavailable(let reason):
                    RepositoryUnavailableView(path: path, reason: reason)
                case .notRepository:
                    GitSetupView(path: path)
                case .ready(let tree):
                    content(tree)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .id(path)
        } else {
            InspectorEmptyState(title: "No project selected", message: "Select a project to use source control.")
        }
    }
}

struct RepositoryUnavailableView: View {
    let path: String
    let reason: String
    @Environment(RepositoryStatus.self) private var repository
    @State private var choosingFolder = false
    @State private var selectionError: String?

    var body: some View {
        ContentUnavailableView {
            Label("Repository unavailable", systemImage: "exclamationmark.triangle")
        } description: {
            Text(verbatim: "\(path)\n\(reason)").textSelection(.enabled)
        } actions: {
            Button("Retry") { Task { await repository.refresh(at: path) } }
            Button("Choose Folder…") { choosingFolder = true }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .fileImporter(isPresented: $choosingFolder, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url): Task { selectionError = await repository.reopen(url, for: path) }
            case .failure(let error):
                if (error as NSError).code != NSUserCancelledError { selectionError = error.localizedDescription }
            }
        }
        .fileDialogDefaultDirectory(URL(fileURLWithPath: path).deletingLastPathComponent())
        .alert("Couldn’t reopen the project folder", isPresented: Binding(get: { selectionError != nil }, set: { if !$0 { selectionError = nil } })) {
            Button("OK") { selectionError = nil }
        } message: { Text(selectionError ?? "") }
    }
}

private struct GitSetupView: View {
    let path: String
    @Environment(RepositoryStatus.self) private var repository
    @State private var initializing = false
    @State private var error: String?

    var body: some View {
        ContentUnavailableView {
            Label("No Git repository", systemImage: "arrow.triangle.branch")
        } description: {
            Text(path).textSelection(.enabled)
        } actions: {
            Button("Initialize Git") {
                initializing = true
                Task {
                    error = await repository.initialize(at: path)
                    initializing = false
                }
            }
            .disabled(initializing)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay { if initializing { ProgressView("Initializing…").padding().background(.regularMaterial, in: .rect(cornerRadius: 10)) } }
        .alert("Couldn’t initialize Git", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK") { error = nil }
        } message: { Text(error ?? "") }
    }
}
