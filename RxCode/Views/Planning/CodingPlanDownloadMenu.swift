import RxCodeChatKit
import SwiftUI
import UniformTypeIdentifiers

struct CodingPlanDownloadMenu: View {
    let markdown: String
    let versionNumber: Int?
    @State private var document: PlanDownload?
    @State private var showingExporter = false
    @State private var error: String?

    var body: some View {
        Menu {
            Button("Markdown (.md)…") { prepare(.markdown) }
            Button("PDF (.pdf)…") { prepare(.pdf) }
        } label: {
            Label("Download Plan", systemImage: "arrow.down.to.line")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .help("Download plan")
        .accessibilityIdentifier("coding-plan-download")
        .disabled(markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .fileExporter(isPresented: $showingExporter, document: document,
                      contentType: document?.type ?? .markdown, defaultFilename: document?.filename) { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .planningError($error)
    }

    private func prepare(_ type: UTType) {
        do {
            let suffix = versionNumber.map { "v\($0)" } ?? "draft"
            document = try PlanDownload(markdown: markdown, type: type, filename: "Implementation Plan - \(suffix)")
            showingExporter = true
        } catch {
            self.error = error.localizedDescription
        }
    }
}

private extension UTType {
    static let markdown = UTType(filenameExtension: "md", conformingTo: .plainText)!
}

private struct PlanDownload: FileDocument {
    static var readableContentTypes: [UTType] { [.markdown, .pdf] }
    let data: Data
    let type: UTType
    let filename: String

    @MainActor init(markdown: String, type: UTType, filename: String) throws {
        data = type == .pdf ? try MarkdownPDF.data(for: markdown) : Data(markdown.utf8)
        self.type = type
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
        type = configuration.contentType
        filename = configuration.file.preferredFilename ?? "Implementation Plan"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
