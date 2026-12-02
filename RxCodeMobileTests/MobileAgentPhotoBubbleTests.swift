import RxCodeChatKit
import RxCodeCore
import SwiftUI
import Vision
import XCTest
@testable import RxCodeMobile

@MainActor
final class MobileAgentPhotoBubbleTests: XCTestCase {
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
        func collection(in view: UIView) -> UICollectionView? {
            if let list = view as? UICollectionView { return list }
            return view.subviews.lazy.compactMap { collection(in: $0) }.first
        }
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
