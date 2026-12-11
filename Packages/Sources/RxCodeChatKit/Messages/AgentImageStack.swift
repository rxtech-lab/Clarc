import ImageIO
import RxCodeCore
import SwiftUI

// MARK: - Display

/// How a host draws one photo of an agent conversation. ChatKit decides the
/// frame; hosts that load photos themselves, like the phone, read this from
/// the environment of the view they return for a photo.
public enum AgentImageDisplay: Equatable, Sendable {
    /// The host's own sizing, outside agent conversations.
    case automatic
    /// A card of exactly this size in the conversation. Tapping opens the photo.
    case card(CGSize)
    /// A passive preview that fills its frame. The gallery or stack handles gestures.
    case thumbnail
    /// The whole photo, fitted to the screen, in the gallery's detail page.
    case detail
}

extension EnvironmentValues {
    @Entry public var agentImageDisplay: AgentImageDisplay = .automatic
    /// The upright pixel size of a photo the host keeps on device, for photos
    /// whose message didn't record one.
    @Entry public var agentImagePixelSize: (@MainActor (ChatMessage, AttachmentInfo) -> CGSize?)? = nil
}

nonisolated enum AgentImageMetrics {
    #if os(macOS)
    static let longSide: CGFloat = 400
    static let shortSide: CGFloat = 300
    /// Gap between cards in the Mac carousel.
    static let carouselSpacing: CGFloat = 10
    #else
    static let longSide: CGFloat = 240
    static let shortSide: CGFloat = 180
    #endif
    static let cornerRadius: CGFloat = 20
    /// Room the cards behind the top card take around it.
    static let stackInset: CGFloat = 12
    static let swipeThreshold: CGFloat = 60

    /// Every horizontal photo has one size and every vertical photo another,
    /// so a row's height is known before its photos load.
    static func cardSize(_ orientation: ImageOrientation) -> CGSize {
        switch orientation {
        case .landscape: CGSize(width: longSide, height: shortSide)
        case .portrait: CGSize(width: shortSide, height: longSide)
        }
    }

    static func stackSize(_ orientations: [ImageOrientation]) -> CGSize {
        let sizes = orientations.map(cardSize)
        let width = sizes.map(\.width).max() ?? longSide
        let height = sizes.map(\.height).max() ?? shortSide
        return CGSize(width: width + stackInset * 2, height: height + stackInset * 2)
    }
}

extension AttachmentInfo {
    /// The card orientation: the recorded size, then the size the host or this
    /// device knows, then horizontal.
    @MainActor
    func cardOrientation(in message: ChatMessage, hostPixelSize: ((ChatMessage, AttachmentInfo) -> CGSize?)?) -> ImageOrientation {
        if let imageOrientation { return imageOrientation }
        if let pixels = hostPixelSize?(message, self) { return ImageOrientation(pixels: pixels) }
        if let pixels = AgentLocalImageLoader.pixelSize(at: path) { return ImageOrientation(pixels: pixels) }
        return .landscape
    }
}

// MARK: - Photo

/// One photo, drawn by the host when it loads photos itself, otherwise from
/// the file on this device.
struct AgentImageContent: View {
    let attachment: AttachmentInfo
    let display: AgentImageDisplay
    let imagePreview: ((String) -> AnyView)?

    var body: some View {
        // Web images load the same way everywhere; host previews are for files.
        if let imagePreview, !MarkdownImageStacks.isRemote(attachment.path) {
            imagePreview(attachment.path)
                .environment(\.agentImageDisplay, display)
        } else {
            AgentLocalImage(path: attachment.path, name: attachment.name, display: display)
        }
    }
}

/// Decodes photos stored on this device off the main actor.
nonisolated enum AgentLocalImageLoader {
    private final class Box: @unchecked Sendable {
        let image: CGImage
        init(_ image: CGImage) { self.image = image }
    }

    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    private final class SizeBox {
        let size: CGSize
        init(_ size: CGSize) { self.size = size }
    }

    nonisolated(unsafe) private static let sizes: NSCache<NSString, SizeBox> = {
        let cache = NSCache<NSString, SizeBox>()
        cache.countLimit = 2048
        return cache
    }()

    static func exists(_ path: String) -> Bool {
        !path.isEmpty && !MarkdownImageStacks.isRemote(path) && FileManager.default.fileExists(atPath: path)
    }

    static func pixelSize(at path: String) -> CGSize? {
        if let known = sizes.object(forKey: path as NSString) { return known.size }
        guard exists(path), let size = ImagePixelSize.read(at: URL(fileURLWithPath: path)) else { return nil }
        sizes.setObject(SizeBox(size), forKey: path as NSString)
        return size
    }

    static func cached(_ path: String, maxPixels: Int) -> CGImage? {
        cache.object(forKey: "\(maxPixels)|\(path)" as NSString)?.image
    }

    static func load(_ path: String, maxPixels: Int) async -> CGImage? {
        if let cached = cached(path, maxPixels: maxPixels) { return cached }
        var remoteData: Data?
        if MarkdownImageStacks.isRemote(path) {
            guard let url = URL(string: path),
                  let (data, response) = try? await URLSession.shared.data(from: url),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true else { return nil }
            remoteData = data
        }
        let box = await Task.detached(priority: .userInitiated) { [remoteData] () -> Box? in
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                            kCGImageSourceCreateThumbnailWithTransform: true,
                                            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
                                            kCGImageSourceShouldCacheImmediately: true]
            let source = remoteData.map { CGImageSourceCreateWithData($0 as CFData, nil) }
                ?? CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil)
            guard let source,
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
            return Box(image)
        }.value
        guard let box else { return nil }
        cache.setObject(box, forKey: "\(maxPixels)|\(path)" as NSString, cost: box.image.bytesPerRow * box.image.height)
        return box.image
    }
}

/// A photo read from a file on this device.
struct AgentLocalImage: View {
    let path: String
    let name: String
    let display: AgentImageDisplay
    @State private var image: CGImage?
    @State private var failed = false

    private var maxPixels: Int { display == .detail ? 3000 : 720 }

    var body: some View {
        let current = image ?? AgentLocalImageLoader.cached(path, maxPixels: maxPixels)
        Group {
            switch display {
            case .card(let size):
                photo(current, fill: true)
                    .frame(width: size.width, height: size.height)
                    .clipShape(.rect(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous))
            case .thumbnail, .automatic:
                photo(current, fill: true)
            case .detail:
                photo(current, fill: false)
            }
        }
        .accessibilityLabel(Text(verbatim: name))
        .task(id: "\(maxPixels)|\(path)") {
            guard current == nil else { return }
            let loaded = await AgentLocalImageLoader.load(path, maxPixels: maxPixels)
            guard !Task.isCancelled else { return }
            image = loaded
            failed = loaded == nil
        }
    }

    @ViewBuilder
    private func photo(_ image: CGImage?, fill: Bool) -> some View {
        if let image {
            if fill {
                Color.clear
                    .overlay { Image(decorative: image, scale: 1).resizable().scaledToFill() }
                    .clipped()
            } else {
                Image(decorative: image, scale: 1).resizable().scaledToFit()
            }
        } else {
            AgentImagePlaceholder(failed: failed)
        }
    }
}

struct AgentImagePlaceholder: View {
    var failed = false

    var body: some View {
        Rectangle()
            .fill(AgentBubblePalette.incoming)
            .overlay {
                if failed {
                    Image(systemName: "photo.badge.exclamationmark")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .accessibilityHidden(true)
    }
}

// MARK: - Single photo

/// One photo as a card in its orientation's fixed size. Hosts that load photos
/// themselves open it on tap; otherwise it opens in a sheet.
struct AgentSinglePhoto: View {
    @Environment(\.agentImagePixelSize) private var hostPixelSize
    let message: ChatMessage
    let attachment: AttachmentInfo
    let imagePreview: ((String) -> AnyView)?
    @State private var showsDetail = false

    var body: some View {
        let size = AgentImageMetrics.cardSize(attachment.cardOrientation(in: message, hostPixelSize: hostPixelSize))
        let card = AgentImageContent(attachment: attachment, display: .card(size), imagePreview: imagePreview)
            .frame(width: size.width, height: size.height)
            .clipShape(.rect(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous))
        if imagePreview == nil {
            Button { showsDetail = true } label: { card }
                .buttonStyle(.plain)
                .sheet(isPresented: $showsDetail) {
                    NavigationStack {
                        AgentImageDetail(images: [attachment], start: 0, onClose: { showsDetail = false }) { _, display in
                            AgentImageContent(attachment: attachment, display: display, imagePreview: nil)
                        }
                            #if os(macOS)
                            .toolbar {
                                ToolbarItem(placement: .confirmationAction) {
                                    Button(String(localized: "Done", bundle: .module)) { showsDetail = false }
                                }
                            }
                            #endif
                    }
                    #if os(macOS)
                    .frame(minWidth: 640, idealWidth: 760, maxWidth: .infinity, minHeight: 520, idealHeight: 640, maxHeight: .infinity)
                    #endif
                }
        } else {
            card
        }
    }
}

// MARK: - Stack

/// Keep the original message for phone downloads, sizing and photo reactions.
nonisolated struct AgentConversationPhoto: Equatable, Sendable {
    let message: ChatMessage
    let attachment: AttachmentInfo

    var quote: String? {
        message.localChatImagePaths.firstIndex(of: attachment.path).map { message.imageQuote(at: $0) }
    }
}

/// Several photos from a reply as a stack of cards, like an album in
/// Messages: swipe left for the next photo and right for the previous one.
/// The count below opens every photo in a grid.
struct AgentImageStack: View {
    @Environment(\.agentImagePixelSize) private var hostPixelSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let images: [AgentConversationPhoto]
    let isOutgoing: Bool
    let reactions: [String: AgentBubbleReactions]
    let actions: AgentConversationActions?
    let imagePreview: ((ChatMessage, String) -> AnyView)?

    @State private var index = 0
    @State private var dragOffset: CGFloat = 0
    @State private var gallery: AgentImageGalleryRequest?

    var body: some View {
        let orientations = images.map { $0.attachment.cardOrientation(in: $0.message, hostPixelSize: hostPixelSize) }
        VStack(alignment: isOutgoing ? .trailing : .leading, spacing: 2) {
            interactiveDeck(orientations)
            Button {
                gallery = AgentImageGalleryRequest(detail: nil)
            } label: {
                Label {
                    Text("\(index + 1) of \(images.count) images", bundle: .module)
                        .monospacedDigit()
                } icon: {
                    Image(systemName: "square.grid.2x2")
                }
                .font(.system(size: ClaudeTheme.messageSize(11), weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, labelInset)
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Shows all images", bundle: .module))
            .accessibilityIdentifier("agent-image-stack-count")
        }
        .padding(isOutgoing ? .trailing : .leading, AgentBubbleMetrics.tailWidth - labelInset)
        .sensoryFeedback(.selection, trigger: index)
        .sensoryFeedback(.impact(weight: .light), trigger: gallery?.id) { _, shown in shown != nil }
        .sheet(item: $gallery) { request in
            AgentImageGallery(images: images.map(\.attachment), title: String(localized: "\(images.count) Images", bundle: .module),
                              imageContent: imageContent, detail: request.detail)
        }
        .onChange(of: images.count) { index = min(index, max(0, images.count - 1)) }
    }

    /// The deck leaves room for the cards fanning out behind the top one; the
    /// Mac carousel lines its cards up with the text.
    private var labelInset: CGFloat {
        #if os(macOS)
        0
        #else
        AgentImageMetrics.stackInset
        #endif
    }

    @ViewBuilder
    private func interactiveDeck(_ orientations: [ImageOrientation]) -> some View {
        if images.indices.contains(index) {
            let photo = images[index]
            let quote = photo.quote
            let deletion = photo.message.isStreaming ? nil : AgentMessageDeletion(
                messageID: photo.message.id, bubbleID: agentAttachmentBubbleID(photo.attachment.path)
            )
            AgentBubbleInteraction(text: quote ?? "", isImage: true, ownMessageID: isOutgoing ? photo.message.id : nil,
                                   reactions: quote.flatMap { reactions[$0] } ?? .init(),
                                   actions: quote == nil ? nil : actions, deletion: deletion) {
                photos(orientations)
            }
            .accessibilityIdentifier("agent-image-stack")
        } else {
            photos(orientations)
                .accessibilityIdentifier("agent-image-stack")
        }
    }

    /// A carousel on the Mac, where trackpads scroll sideways; a swipeable
    /// stack of cards on the phone.
    @ViewBuilder
    private func photos(_ orientations: [ImageOrientation]) -> some View {
        #if os(macOS)
        AgentImageCarousel(orientations: orientations, imageContent: imageContent, index: $index) { opened in
            gallery = AgentImageGalleryRequest(detail: opened)
        }
        #else
        deck(orientations)
        #endif
    }

    private func imageContent(_ index: Int, _ display: AgentImageDisplay) -> AgentImageContent {
        let image = images[index]
        return AgentImageContent(attachment: image.attachment, display: display,
                                 imagePreview: imagePreview.map { preview in { preview(image.message, $0) } })
    }

    private func deck(_ orientations: [ImageOrientation]) -> some View {
        let frame = AgentImageMetrics.stackSize(orientations)
        // The previous card waits off to the side; two cards wait behind the top one.
        let current = min(index, images.count - 1)
        let window = max(0, current - 1)...min(images.count - 1, current + 2)
        return ZStack {
            ForEach(Array(window), id: \.self) { cardIndex in
                card(cardIndex, orientation: orientations[cardIndex])
            }
        }
        .frame(width: frame.width, height: frame.height)
        .contentShape(.rect)
        // Keep the transcript's scroll gesture, but give a drag precedence over
        // opening the photo, even when the drag is too short to change cards.
        .simultaneousGesture(swipe.exclusively(before: TapGesture().onEnded { openCurrentImage() }))
        .animation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.2), value: index)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(Text("Image \(index + 1) of \(images.count)", bundle: .module))
        .accessibilityHint(Text("Opens the image", bundle: .module))
        .accessibilityAction { openCurrentImage() }
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(by: 1)
            case .decrement: move(by: -1)
            @unknown default: break
            }
        }
    }

    private func card(_ cardIndex: Int, orientation: ImageOrientation) -> some View {
        let position = cardIndex - index
        let size = AgentImageMetrics.cardSize(orientation)
        // Cards behind fan out alternately to either side, like a loose pile.
        let side: CGFloat = cardIndex.isMultiple(of: 2) ? 1 : -1
        let offset: CGFloat
        let rotation: Double
        let scale: CGFloat
        switch position {
        case ..<0:
            offset = -(size.width + 40)
            rotation = -8
            scale = 1
        case 0:
            offset = dragOffset
            rotation = Double(dragOffset / 24)
            scale = 1
        default:
            offset = side * 5 * CGFloat(position)
            rotation = Double(side) * 3.5 * Double(position)
            scale = 1 - 0.04 * CGFloat(position)
        }
        // Let the deck own taps instead of installing the host's photo button.
        return imageContent(cardIndex, .thumbnail)
            .frame(width: size.width, height: size.height)
            .clipShape(.rect(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
            }
            .shadow(color: .black.opacity(position == 0 ? 0.12 : 0.08), radius: 3, y: 1)
            .scaleEffect(scale)
            .rotationEffect(.degrees(rotation))
            .offset(x: offset)
            .opacity(position < 0 ? 0 : 1)
            .zIndex(Double(-position))
            // Only the top card takes taps; the ones behind are decoration.
            .allowsHitTesting(position == 0)
            .accessibilityHidden(position != 0)
    }

    private func openCurrentImage() {
        gallery = AgentImageGalleryRequest(detail: min(index, images.count - 1))
    }

    private var swipe: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { value in
                // Leave vertical scrolling to the list.
                guard abs(value.translation.width) > abs(value.translation.height) * 1.4 else {
                    if dragOffset != 0 { settle() }
                    return
                }
                let width = value.translation.width
                let canMove = width < 0 ? index < images.count - 1 : index > 0
                dragOffset = canMove ? width : width * 0.25
            }
            .onEnded { value in
                let width = value.predictedEndTranslation.width
                if width <= -AgentImageMetrics.swipeThreshold, dragOffset < 0 {
                    move(by: 1)
                } else if width >= AgentImageMetrics.swipeThreshold, dragOffset > 0 {
                    move(by: -1)
                }
                settle()
            }
    }

    private func move(by step: Int) {
        let target = min(max(0, index + step), images.count - 1)
        guard target != index else { return }
        index = target
    }

    private func settle() {
        withAnimation(reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.35, bounce: 0.25)) { dragOffset = 0 }
    }
}

// MARK: - Carousel

#if os(macOS)
/// Photos side by side, scrolled with the trackpad or the arrows that appear
/// on hover. Each scroll settles on a whole card; clicking a card opens it.
struct AgentImageCarousel: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let orientations: [ImageOrientation]
    let imageContent: (Int, AgentImageDisplay) -> AgentImageContent
    @Binding var index: Int
    let open: (Int) -> Void

    @State private var position: Int?
    @State private var isHovering = false
    @State private var width: CGFloat = 0

    var body: some View {
        let sizes = orientations.map(AgentImageMetrics.cardSize)
        let height = sizes.map(\.height).max() ?? AgentImageMetrics.shortSide
        let contentWidth = sizes.map(\.width).reduce(0, +)
            + AgentImageMetrics.carouselSpacing * CGFloat(max(0, sizes.count - 1))
        ScrollView(.horizontal) {
            LazyHStack(alignment: .center, spacing: AgentImageMetrics.carouselSpacing) {
                ForEach(orientations.indices, id: \.self) { cardIndex in
                    card(cardIndex, size: sizes[cardIndex])
                }
            }
            .scrollTargetLayout()
        }
        .scrollIndicators(.hidden)
        .scrollTargetBehavior(.viewAligned)
        .scrollPosition(id: $position, anchor: .leading)
        // Room after the last card, so every card can reach the leading edge.
        .contentMargins(.trailing, max(0, width - (sizes.last?.width ?? 0)), for: .scrollContent)
        .frame(height: height)
        // Never wider than the photos, so a short album doesn't leave a gap.
        .frame(maxWidth: contentWidth, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .overlay(alignment: .leading) { arrow(-1) }
        .overlay(alignment: .trailing) { arrow(1) }
        .onHover { hovering in
            withAnimation(.easeOut(duration: 0.15)) { isHovering = hovering }
        }
        .onChange(of: position) { _, new in
            if let new, new != index { index = new }
        }
        .onChange(of: index) { _, new in
            guard position != new else { return }
            withAnimation(animation) { position = new }
        }
        .accessibilityElement(children: .contain)
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: move(by: 1)
            case .decrement: move(by: -1)
            @unknown default: break
            }
        }
    }

    private var animation: Animation {
        reduceMotion ? .easeOut(duration: 0.2) : .spring(duration: 0.4, bounce: 0.1)
    }

    private func card(_ cardIndex: Int, size: CGSize) -> some View {
        Button {
            open(cardIndex)
        } label: {
            imageContent(cardIndex, .card(size))
                .frame(width: size.width, height: size.height)
                .clipShape(.rect(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: AgentImageMetrics.cornerRadius, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5)
                }
                .contentShape(.rect(cornerRadius: AgentImageMetrics.cornerRadius))
        }
        .buttonStyle(.plain)
        .id(cardIndex)
        .accessibilityLabel(Text("Image \(cardIndex + 1) of \(orientations.count)", bundle: .module))
        .accessibilityHint(Text("Opens the image", bundle: .module))
        .accessibilityIdentifier("agent-image-carousel-card")
    }

    @ViewBuilder
    private func arrow(_ step: Int) -> some View {
        let enabled = step < 0 ? index > 0 : index < orientations.count - 1
        if isHovering, enabled {
            Button {
                move(by: step)
            } label: {
                Image(systemName: step < 0 ? "chevron.left" : "chevron.right")
                    .font(.system(size: 13, weight: .bold))
                    .frame(width: 30, height: 30)
            }
            .buttonStyle(.glass)
            .buttonBorderShape(.circle)
            .padding(.horizontal, 8)
            .transition(.opacity)
            .help(step < 0 ? Text("Previous image", bundle: .module) : Text("Next image", bundle: .module))
            .accessibilityIdentifier(step < 0 ? "agent-image-carousel-previous" : "agent-image-carousel-next")
        }
    }

    private func move(by step: Int) {
        let target = min(max(0, index + step), orientations.count - 1)
        guard target != index else { return }
        index = target
    }
}
#endif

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

#Preview("Image stack") {
    let colors: [Color] = [.orange, .teal, .indigo, .pink, .green]
    let images = colors.indices.map { index in
        AttachmentInfo(name: "Photo \(index + 1).png", path: "/preview/\(index).png", type: "image",
                       width: index == 1 ? 900 : 1600, height: index == 1 ? 1600 : 900)
    }
    var message = ChatMessage(role: .assistant, content: "")
    message.attachmentPaths = images
    return ScrollView {
        VStack(alignment: .leading, spacing: 16) {
            AgentConversationBubble(message: message, layout: AgentBubbleLayout()) { path in
                let index = Int((path as NSString).lastPathComponent.prefix(1)) ?? 0
                return AnyView(colors[index % colors.count].overlay { Text(verbatim: "\(index + 1)").font(.largeTitle.bold()) })
            }
            AgentConversationBubble(message: {
                var single = ChatMessage(role: .user, content: "")
                single.attachmentPaths = [images[1]]
                return single
            }(), layout: AgentBubbleLayout()) { _ in AnyView(Color.teal) }
        }
        .padding()
    }
    .frame(width: 420, height: 640)
}
