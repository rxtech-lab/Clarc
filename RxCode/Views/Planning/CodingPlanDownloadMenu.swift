import RxCodeChatKit
import RxCodeCore
import SwiftUI
import UniformTypeIdentifiers

struct CodingPlanDownloadMenu: View {
    let planID: UUID
    let markdown: String
    let versionNumber: Int?
    @State private var document: PlanDownload?
    @State private var showingExporter = false
    @State private var error: String?
    @State private var preparing = false

    var body: some View {
        Menu {
            Button("Markdown (.md)…") { prepare(.markdown) }
            Button("PDF (.pdf)…") { prepare(.pdf) }
        } label: {
            Label("Download Plan", systemImage: "arrow.down.to.line")
        }
        .labelStyle(.iconOnly)
        .fixedSize()
        .overlay { if preparing { ProgressView().controlSize(.small) } }
        .help("Download plan")
        .accessibilityIdentifier("coding-plan-download")
        .disabled(preparing || markdown.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        .fileExporter(isPresented: $showingExporter, document: document,
                      contentType: document?.type ?? .markdown, defaultFilename: document?.filename) { result in
            if case .failure(let failure) = result { error = failure.localizedDescription }
        }
        .planningError($error)
    }

    private func prepare(_ type: UTType) {
        preparing = true
        Task {
            defer { preparing = false }
            do {
                let images = try await Self.imageData(in: markdown, planID: planID)
                let suffix = versionNumber.map { "v\($0)" } ?? "draft"
                document = try PlanDownload(markdown: markdown, images: images, type: type, filename: "Implementation Plan - \(suffix)")
                showingExporter = true
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    @concurrent private static func imageData(in markdown: String, planID: UUID) async throws -> [URL: Data] {
        var images: [URL: Data] = [:]
        for reference in PlanImageReference.images(in: markdown, planID: planID) {
            let file = CodingPlanImages.directory(for: planID).appending(path: "\(reference.id.uuidString).jpg")
            images[reference.url] = try Data(contentsOf: file)
        }
        return images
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

    @MainActor init(markdown: String, images: [URL: Data], type: UTType, filename: String) throws {
        if type == .pdf {
            data = try MarkdownPDF.data(for: markdown, images: images)
        } else {
            let portable = images.reduce(markdown) { text, image in
                text.replacingOccurrences(of: "](\(image.key.absoluteString))", with: "](data:image/jpeg;base64,\(image.value.base64EncodedString()))")
            }
            data = Data(portable.utf8)
        }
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
