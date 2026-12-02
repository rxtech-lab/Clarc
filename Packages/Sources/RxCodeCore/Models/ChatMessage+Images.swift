import Foundation

extension ChatMessage {
    /// Image destinations explicitly attached or linked in a completed message.
    public var localChatImagePaths: [String] {
        var paths = attachmentPaths.filter(\.isImage).map(\.path)
        let text = content
        if text.contains("[Attached image:") {
            paths += ChatSession.extractDisplayedContent(from: text).imagePaths
        }
        if role == .assistant, !isStreaming, text.contains("]("),
           let document = try? AttributedString(markdown: text) {
            for run in document.runs {
                guard let url = run.imageURL ?? run.link, url.isFileURL || url.scheme == nil,
                      url.host == nil || url.host == "",
                      AttachmentFactory.imageExtensions.contains(url.pathExtension.lowercased()) else { continue }
                paths.append(url.path)
            }
        }
        var seen = Set<String>()
        return paths.filter { !$0.isEmpty && seen.insert($0).inserted }
    }
}
