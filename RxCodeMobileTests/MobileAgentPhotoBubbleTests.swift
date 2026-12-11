import RxCodeChatKit
import RxCodeCore
import SwiftUI
import Vision
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentPhotoBubbleTests: XCTestCase {
    func testPhotoViewerStartsFittedInPortraitAndLandscape() {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 600, height: 300)).image { renderer in
            UIColor.systemBlue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
        }
        let viewer = MobileZoomableImage.ZoomScrollView(label: "Preview", allowsDoubleTapZoom: true)
        viewer.update(image: photo, onTap: nil)
        viewer.frame.size = CGSize(width: 390, height: 700)
        viewer.layoutIfNeeded()
        XCTAssertEqual(viewer.zoomScale, 1)
        XCTAssertEqual(viewer.contentSize, CGSize(width: 390, height: 195))
        XCTAssertEqual(viewer.contentInset.top, 252.5)

        viewer.frame.size = CGSize(width: 730, height: 300)
        viewer.layoutIfNeeded()
        XCTAssertEqual(viewer.zoomScale, 1)
        XCTAssertEqual(viewer.contentSize, CGSize(width: 600, height: 300))
        XCTAssertEqual(viewer.contentInset.left, 65)
    }

    private func collection(in view: UIView) -> UICollectionView? {
        if let list = view as? UICollectionView { return list }
        return view.subviews.lazy.compactMap { self.collection(in: $0) }.first
    }

    func testScrollingReusedPhotoRowsKeepsEachCaption() async throws {
        let captions = ["Fresh noodles", "Railway book", "Dinner again", "Winter garden"]
        let messages = (0..<24).map { index in
            var message = ChatMessage(role: .user, content: captions[index % captions.count])
            message.attachmentPaths = [AttachmentInfo(name: "Photo.webp", path: "/photos/Photo.webp", type: "image")]
            return message
        }
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 80)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 80))
        }
        let state = MobileAppState()
        let photos = messages.map { message in
            MobileChatImage(state: state, peer: "scroll-test", session: "scroll-test", messageID: message.id,
                            path: message.attachmentPaths[0].path, attachmentIndex: 0, usesBubbleStyle: true)
        }
        let directory = photos[0].downloadedURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try XCTUnwrap(photo.pngData())
        for image in photos { try data.write(to: image.downloadedURL) }
        defer {
            for image in photos {
                MobileChatImage.thumbnails.removeObject(forKey: image.downloadedURL as NSURL)
                try? FileManager.default.removeItem(at: image.downloadedURL)
            }
        }
        let previews = Dictionary(uniqueKeysWithValues: zip(messages.map(\.id), photos))
        let rows = ChatTranscriptListItem.items(for: messages, agentConversation: true)
        let list = ChatTranscriptList(items: rows, isStreaming: false, shouldScrollToBottom: false,
                                      isAtBottom: .constant(false), messageImages: { message, _ in AnyView(previews[message.id]) }) { _ in
            EmptyView()
        }
        let host = UIHostingController(rootView: list)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))
        let view = try XCTUnwrap(collection(in: host.view))
        // Jump far enough in each direction to reuse the same cell for different messages.
        for index in [1, 18, 3, 16, 2, 19, 1] {
            let path = IndexPath(item: index, section: 0)
            view.scrollToItem(at: path, at: .centeredVertically, animated: false)
            view.layoutIfNeeded()
            // Self-sizing cells can refine their estimated positions after the jump.
            for _ in 0..<8 where view.cellForItem(at: path) == nil {
                try await Task.sleep(for: .milliseconds(30))
                view.scrollToItem(at: path, at: .centeredVertically, animated: false)
                view.layoutIfNeeded()
            }
            let photoView = photos[index]
            for _ in 0..<50 where MobileChatImage.thumbnails.object(forKey: photoView.downloadedURL as NSURL) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            // A freshly recreated image view must already have its full dimensions before its loading task runs.
            let initialFrame = try XCTUnwrap(ImageRenderer(content: photoView).cgImage)
            XCTAssertEqual(initialFrame.height, Int(MobileAgentPhoto.size(of: try XCTUnwrap(photo.cgImage)).height))
            let cell = try XCTUnwrap(view.cellForItem(at: path))
            let snapshot = UIGraphicsImageRenderer(bounds: cell.bounds).image { _ in
                cell.drawHierarchy(in: cell.bounds, afterScreenUpdates: true)
            }
            let request = VNRecognizeTextRequest()
            try VNImageRequestHandler(cgImage: XCTUnwrap(snapshot.cgImage)).perform([request])
            let visible = request.results?.compactMap { $0.topCandidates(1).first?.string } ?? []
            XCTAssertTrue(visible.contains(messages[index].content), "Row \(index) displayed \(visible)")
        }
        let revisited = photos[1]
        MobileChatImage.thumbnails.removeObject(forKey: revisited.downloadedURL as NSURL)
        let placeholder = try XCTUnwrap(ImageRenderer(content: revisited).cgImage)
        XCTAssertEqual(placeholder.height, Int(MobileAgentPhoto.size(of: try XCTUnwrap(photo.cgImage)).height))
    }

    private func animationKeys(in layer: CALayer) -> [String] {
        (layer.animationKeys() ?? []) + (layer.sublayers ?? []).flatMap { animationKeys(in: $0) }
    }

    private func show(_ view: some View) throws -> (window: UIWindow, list: UICollectionView) {
        let host = UIHostingController(rootView: view)
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return (window, try XCTUnwrap(collection(in: host.view)))
    }

    func testScrollingToSavedPhotosDoesNotAnimateRows() async throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 400)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 400))
        }
        let data = try XCTUnwrap(photo.pngData())
        let state = MobileAppState()
        let path = "/photos/Photo.webp"
        let messages = (0..<40).map { index in
            var message = ChatMessage(role: .user, content: index.isMultiple(of: 2) ? "Message \(index)" : "")
            if !index.isMultiple(of: 2) { message.attachmentPaths = [AttachmentInfo(name: "Photo.webp", path: path, type: "image")] }
            return message
        }
        func image(_ message: ChatMessage) -> MobileChatImage {
            MobileChatImage(state: state, peer: "animation-test", session: "animation-test", messageID: message.id,
                            path: path, attachmentIndex: 0, usesBubbleStyle: true)
        }
        // Saved on disk with nothing decoded, as after a relaunch.
        for message in messages where !message.attachmentPaths.isEmpty {
            let url = image(message).downloadedURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url)
        }
        defer {
            for message in messages {
                MobileChatImage.thumbnails.removeObject(forKey: image(message).downloadedURL as NSURL)
                try? FileManager.default.removeItem(at: image(message).downloadedURL)
            }
        }
        let (window, list) = try show(
            ChatTranscriptList(items: ChatTranscriptListItem.items(for: messages, agentConversation: true),
                               isAtBottom: .constant(false), messageImages: { message, _ in AnyView(image(message)) }) { _ in EmptyView() }
                .environment(\.isAgentConversation, true)
                .environment(\.showsTranscriptMessageSlider, false))
        defer { window.isHidden = true }
        try await Task.sleep(for: .milliseconds(600))
        for step in 0..<30 {
            list.contentOffset.y += 130
            list.layoutIfNeeded()
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(16))
                for cell in list.visibleCells {
                    XCTAssertEqual(animationKeys(in: cell.layer), [], "Row animated at scroll step \(step)")
                }
            }
        }
    }

    func testDownloadedPhotoResizesItsRowInOneStep() async throws {
        struct Row: View {
            @State private var resizer = MobileRowResizer()
            @State private var isLoaded = false
            var body: some View {
                Color.red.frame(width: 100, height: isLoaded ? 240 : 47)
                    .background { MobileRowResizerAnchor(resizer: resizer) }
                    .task {
                        try? await Task.sleep(for: .milliseconds(500))
                        resizer.resizeWithoutAnimation { isLoaded = true }
                    }
            }
        }
        var message = ChatMessage(role: .user, content: "")
        message.attachmentPaths = [AttachmentInfo(name: "Photo.webp", path: "/photos/Photo.webp", type: "image")]
        let (window, list) = try show(
            ChatTranscriptList(items: ChatTranscriptListItem.items(for: [message], agentConversation: true),
                               isAtBottom: .constant(false), messageImages: { _, _ in AnyView(Row()) }) { _ in EmptyView() })
        defer { window.isHidden = true }
        var heights: [CGFloat] = []
        for _ in 0..<70 {
            try await Task.sleep(for: .milliseconds(16))
            guard let height = list.visibleCells.first?.layer.presentation()?.bounds.height else { continue }
            if heights.last != height { heights.append(height) }
        }
        XCTAssertEqual(heights.count, 2, "Row passed through \(heights)")
        XCTAssertEqual(try XCTUnwrap(heights.last) - XCTUnwrap(heights.first), 193, accuracy: 1)
    }

    func testWarmerDecodesOnlyPhotosNearTheVisibleOne() async throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 30, height: 40)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 30, height: 40))
        }
        let state = MobileAppState()
        let photos = (0..<30).map { _ in
            MobileChatImage(state: state, peer: "warm-test", session: "warm-test", messageID: UUID(),
                            path: "/photos/Photo.png", attachmentIndex: nil, usesBubbleStyle: true)
        }
        for image in photos {
            try FileManager.default.createDirectory(at: image.downloadedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try XCTUnwrap(photo.pngData()).write(to: image.downloadedURL)
        }
        defer {
            for image in photos {
                MobileChatImage.thumbnails.removeObject(forKey: image.downloadedURL as NSURL)
                try? FileManager.default.removeItem(at: image.downloadedURL)
            }
        }
        func decoded() -> [Int] {
            photos.indices.filter { MobileChatImage.thumbnails.object(forKey: photos[$0].downloadedURL as NSURL) != nil }
        }
        let warmer = MobileChatPhotoWarmer()
        warmer.update(photos)
        for _ in 0..<100 where decoded().count < 7 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(decoded(), Array(23...29))
        warmer.warm(around: photos[10].messageID)
        for _ in 0..<100 where decoded().count < 20 { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(decoded(), Array(4...16) + Array(23...29))
    }

    func testSavedPhotoReservesItsSizeBeforeDecoding() throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 500)).image { context in
            UIColor.systemRed.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 300, height: 500))
        }
        for usesBubbleStyle in [true, false] {
            let view = MobileChatImage(state: MobileAppState(), peer: "size-test", session: "size-test", messageID: UUID(),
                                       path: "/photos/Photo.png", attachmentIndex: nil, usesBubbleStyle: usesBubbleStyle)
            let url = view.downloadedURL
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try XCTUnwrap(photo.pngData()).write(to: url)
            defer {
                MobileChatImage.thumbnails.removeObject(forKey: url as NSURL)
                try? FileManager.default.removeItem(at: url)
            }
            func height() -> CGFloat {
                UIHostingController(rootView: view).sizeThatFits(in: CGSize(width: 360, height: CGFloat.greatestFiniteMagnitude)).height
            }
            // Nothing is in memory yet, as after a relaunch.
            let reserved = height()
            MobileChatImage.cacheThumbnail(photo, at: url)
            XCTAssertEqual(reserved, height(), accuracy: 0.5, "bubble style: \(usesBubbleStyle)")
        }
    }

    func testPhotoDeliveryPreservesListIdentityAndScrollClassification() throws {
        var message = ChatMessage(role: .user, content: "")
        message.attachmentPaths = [.init(name: "Photo.webp", path: "/desktop/Photo.webp", type: "image")]
        let pending = ChatTranscriptListItem.accessory(.init(id: MobileChatTranscript.pendingAttachmentAccessoryID,
                                                            kind: .custom, pendingUserMessageID: message.id))
        let delivered = try XCTUnwrap(ChatTranscriptListItem.items(for: [message], agentConversation: true).first)
        XCTAssertEqual(pending.id, delivered.id)
        XCTAssertEqual(pending.isUserMessage, delivered.isUserMessage)
        XCTAssertEqual(pending.isMessageListAccessory, delivered.isMessageListAccessory)
        XCTAssertNotNil(pending.agentLayout)
    }

    func testPhotoSendAndDeliveryKeepNativeListFromScrollingBack() async throws {
        let history = (1...32).map { ChatMessage(role: .user, content: "Earlier message \($0)") }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 96, height: 160)).image { renderer in
            UIColor.systemBlue.setFill()
            renderer.fill(CGRect(x: 0, y: 0, width: 96, height: 160))
        }
        let bitmap = try XCTUnwrap(image.cgImage)
        let file = try MobileAgentAttachmentDraft.File(name: "Photo.png", data: XCTUnwrap(image.pngData()), thumbnail: bitmap)
        var message = ChatMessage(role: .user, content: "Photo caption")
        message.attachmentPaths = [.init(name: file.name, path: file.url.path, type: "image")]

        enum Stage { case composing, uploading, delivered }
        func transcript(_ stage: Stage) -> some View {
            var rows = ChatTranscriptListItem.items(for: stage == .delivered ? history + [message] : history, agentConversation: true)
            if stage == .uploading {
                rows.append(.accessory(.init(id: MobileChatTranscript.pendingAttachmentAccessoryID, kind: .custom,
                                             pendingUserMessageID: message.id)))
            }
            return ChatTranscriptList(items: rows, isStreaming: false, shouldScrollToBottom: false,
                                      isAtBottom: .constant(true), messageImages: { _, _ in AnyView(MobileAgentPhoto(image: bitmap)) }) { _ in
                MobilePendingOutgoingMessage(messageID: message.id, files: [file], caption: message.content,
                                             progress: 0.9, phase: .uploading)
            }
            .padding(.bottom, stage == .composing ? 170 : 50)
            .environment(\.isAgentConversation, true)
            .environment(\.showsTranscriptMessageSlider, false)
        }

        let host = UIHostingController(rootView: transcript(.composing))
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = host
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(450))
        let list = try XCTUnwrap(collection(in: host.view))
        let photoRow = IndexPath(item: history.count, section: 0)
        list.scrollToItem(at: IndexPath(item: history.count - 1, section: 0), at: .bottom, animated: false)
        list.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(200))

        host.rootView = transcript(.uploading)
        var furthest = list.contentOffset.y
        for _ in 0..<36 {
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertGreaterThanOrEqual(list.contentOffset.y, furthest - 4)
            furthest = max(furthest, list.contentOffset.y)
        }
        let cell = try XCTUnwrap(list.cellForItem(at: photoRow))
        let initial = list.contentOffset.y
        XCTAssertGreaterThan(initial, 0)
        host.rootView = transcript(.delivered)
        // Allow the small loss of the upload status line while checking the
        // handoff throughout the scroll animation, including intermediate frames.
        for _ in 0..<36 {
            try await Task.sleep(for: .milliseconds(16))
            XCTAssertEqual(list.contentOffset.y, initial, accuracy: 40)
        }
        XCTAssertTrue(list.cellForItem(at: photoRow) === cell)
    }

    func testPhotoAndCaptionKeepTheirPixelsThroughPickup() throws {
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 100, height: 180)).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 100, height: 180))
        }
        let cg = try XCTUnwrap(photo.cgImage)
        let file = try MobileAgentAttachmentDraft.File(name: "Photo.png", data: XCTUnwrap(photo.pngData()), thumbnail: cg)
        let id = UUID()
        let caption = "Can you see this?"
        let pending = MobilePendingOutgoingMessage(messageID: id, files: [file], caption: caption, progress: 1, phase: .sending)
        let state = MobileAppState()
        let peer = "photo-test"
        let cache = MobileChatImage.uploadedFile(peer: peer, id: id, index: 0) as NSURL
        MobileChatImage.thumbnails.setObject(photo, forKey: cache)
        defer { MobileChatImage.thumbnails.removeObject(forKey: cache) }

        let path = "/desktop/attachments/Photo.webp"
        var message = ChatMessage(id: id, role: .user, content: caption)
        message.attachmentPaths = [AttachmentInfo(name: "Photo.webp", path: path, type: "image")]
        func synced(_ message: ChatMessage) -> some View {
            AgentConversationBubble(message: message, layout: AgentBubbleLayout(startsRun: false)) { path in
                AnyView(MobileChatImage(state: state, peer: peer, session: "test", messageID: id,
                                        path: path, attachmentIndex: 0, usesBubbleStyle: true))
            }
        }

        func render(_ view: some View) throws -> CGImage {
            let renderer = ImageRenderer(content: view.frame(width: 360).fixedSize(horizontal: false, vertical: true).background(.white))
            renderer.scale = 1
            return try XCTUnwrap(renderer.cgImage)
        }

        let bubble = try render(synced(message))
        XCTAssertGreaterThan(bubble.height, Int(MobileAgentPhoto.size(of: cg).height))
        let bounds = CGRect(x: 0, y: 0, width: bubble.width, height: bubble.height)
        let expected = UIImage(cgImage: bubble).pngData()
        var frames = [try render(pending)]
        for read in [false, true] {
            message.agentHasRead = read
            frames.append(try render(synced(message)))
        }
        for frame in frames {
            let crop = try XCTUnwrap(frame.cropping(to: bounds))
            XCTAssertTrue(UIImage(cgImage: crop).pngData() == expected, "Photo and caption changed above the receipt")
        }
    }
}
