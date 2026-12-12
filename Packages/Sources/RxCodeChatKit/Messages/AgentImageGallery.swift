import RxCodeCore
import SwiftUI

// MARK: - Gallery

/// Every photo of a message in a grid; a photo opens on its own page, and on
/// the phone those pages swipe from one photo to the next.
struct AgentImageGalleryRequest: Identifiable {
    let id = UUID()
    /// The photo to open on its own page, or `nil` for the grid.
    let detail: Int?
}

struct AgentImageGallery: View {
    @Environment(\.dismiss) private var dismiss
    let images: [AttachmentInfo]
    let title: String
    let imageContent: (Int, AgentImageDisplay) -> AgentImageContent
    @State private var path: [Int]

    init(images: [AttachmentInfo], title: String,
         imageContent: @escaping (Int, AgentImageDisplay) -> AgentImageContent, detail: Int? = nil) {
        self.images = images
        self.title = title
        self.imageContent = imageContent
        _path = State(initialValue: detail.map { [$0] } ?? [])
    }

    #if os(macOS)
    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 4)]
    #else
    private let columns = [GridItem(.adaptive(minimum: 100), spacing: 2)]
    #endif

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                LazyVGrid(columns: columns, spacing: columnSpacing) {
                    ForEach(images.indices, id: \.self) { index in
                        Button {
                            path.append(index)
                        } label: {
                            Color.clear
                                .aspectRatio(1, contentMode: .fit)
                                .overlay {
                                    imageContent(index, .thumbnail)
                                }
                                .clipped()
                                .contentShape(.rect)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Image \(index + 1) of \(images.count)", bundle: .module))
                        .accessibilityIdentifier("agent-image-gallery-cell")
                    }
                }
            }
            .navigationTitle(title)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationDestination(for: Int.self) { index in
                AgentImageDetail(images: images, start: index, showsGalleryBackButton: true,
                                 onClose: { dismiss() }, imageContent: imageContent)
            }
            .toolbar { closeToolbar }
        }
        .sensoryFeedback(.selection, trigger: path)
        #if os(macOS)
        .frame(minWidth: 640, idealWidth: 760, maxWidth: .infinity, minHeight: 520, idealHeight: 640, maxHeight: .infinity)
        #endif
    }

    private var closeToolbar: some ToolbarContent {
        ToolbarItem(placement: .confirmationAction) {
            Button(String(localized: "Done", bundle: .module)) { dismiss() }
        }
    }

    private var columnSpacing: CGFloat {
        #if os(macOS)
        4
        #else
        2
        #endif
    }
}

/// One photo at full size. Swipe (or use the arrows on the Mac) for the others.
struct AgentImageDetail: View {
    @Environment(\.dismiss) private var dismiss
    let images: [AttachmentInfo]
    let showsGalleryBackButton: Bool
    let onClose: () -> Void
    let imageContent: (Int, AgentImageDisplay) -> AgentImageContent
    @State private var index: Int

    init(images: [AttachmentInfo], start: Int, showsGalleryBackButton: Bool = false, onClose: @escaping () -> Void,
         imageContent: @escaping (Int, AgentImageDisplay) -> AgentImageContent) {
        self.images = images
        self.showsGalleryBackButton = showsGalleryBackButton
        self.onClose = onClose
        self.imageContent = imageContent
        _index = State(initialValue: start)
    }

    var body: some View {
        #if os(iOS)
        // Overlay the controls so they reserve no space in the photo viewport.
        ZStack {
            Color.black
            pages
        }
        .ignoresSafeArea(.container, edges: .vertical)
        .overlay(alignment: .top) { photoControls }
        .toolbar(.hidden, for: .navigationBar)
        .environment(\.colorScheme, .dark)
        .sensoryFeedback(.selection, trigger: index)
        #else
        pages.navigationTitle(detailTitle)
            .sensoryFeedback(.selection, trigger: index)
        #endif
    }

    private var detailTitle: Text {
        images.count == 1 ? Text(verbatim: images[0].name) : Text("\(index + 1) of \(images.count)", bundle: .module)
    }

    #if os(iOS)
    private var photoControls: some View {
        HStack(spacing: 8) {
            Group {
                if showsGalleryBackButton {
                    Button {
                        dismiss()
                    } label: {
                        Label(String(localized: "Back", bundle: .module), systemImage: "chevron.left")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("agent-photo-gallery-back")
                }
            }
            .frame(minWidth: 72, alignment: .leading)
            Spacer(minLength: 0)
            detailTitle
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .glassEffect(in: .capsule)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            Button(String(localized: "Done", bundle: .module), action: onClose)
                .buttonStyle(.glass)
                .frame(minWidth: 72, alignment: .trailing)
        }
        .controlSize(.large)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
    #endif

    @ViewBuilder private var pages: some View {
        #if os(iOS)
        GeometryReader { viewport in
            ScrollView(.horizontal) {
                LazyHStack(spacing: 0) {
                    ForEach(images.indices, id: \.self) { page in
                        imageContent(page, .detail)
                            .frame(width: viewport.size.width, height: viewport.size.height)
                            .clipped()
                    }
                }
                .scrollTargetLayout()
            }
            .scrollIndicators(.hidden)
            .scrollTargetBehavior(.paging)
            .scrollPosition(id: Binding<Int?>(get: { index }, set: { page in
                if let page { index = page }
            }), anchor: .leading)
        }
        #else
        imageContent(index, .detail)
            .id(index)
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(String(localized: "Previous", bundle: .module), systemImage: "chevron.left") { index -= 1 }
                        .disabled(index == 0)
                        .keyboardShortcut(.leftArrow, modifiers: [])
                    Button(String(localized: "Next", bundle: .module), systemImage: "chevron.right") { index += 1 }
                        .disabled(index >= images.count - 1)
                        .keyboardShortcut(.rightArrow, modifiers: [])
                }
            }
        #endif
    }
}
