import AppKit
import CryptoKit
import OSLog
import RxCodeCore

@MainActor @Observable
final class WorkspaceDesignSession {
    let browser: WorkspaceBrowser
    let devices = DesignTargetService()
    weak var window: WindowState?
    var revealBrowser: (() -> WorkspaceBrowser)?
    @ObservationIgnored private let defaults: WorkspaceDefaults?
    @ObservationIgnored private let inspectorDefaults: WorkspaceDefaults?
    @ObservationIgnored private var inspectorBrowserSession: (id: UUID, browser: WorkspaceBrowser)?
    @ObservationIgnored private var activePreview: (threadID: String?, projectID: UUID?, preview: WorkspacePreviewSession)?
    private var presentedChatID: UUID?

    init(window: WindowState? = nil, defaults: WorkspaceDefaults? = nil, browserSheetID: UUID? = nil) {
        self.window = window
        self.defaults = defaults
        inspectorDefaults = browserSheetID == nil ? defaults : nil
        let sheetKey = browserSheetID.flatMap { defaults?.key("browserSheetSession.\($0.uuidString)") }
        browser = WorkspaceBrowser(sessionKey: sheetKey)
    }

    var inspectorBrowser: WorkspaceBrowser {
        guard let window, let inspectorDefaults else { return browser }
        let layout = window.inspectorLayout
        if let session = inspectorBrowserSession, session.id == layout.browserID { return session.browser }
        func sessionKey(for id: UUID) -> String { inspectorDefaults.key("inspectorBrowserSession.\(id.uuidString)") }
        let browser = WorkspaceBrowser(
            sessionKey: sessionKey(for: layout.browserID),
            previousSessionKeys: layout.previousBrowserIDs.map(sessionKey(for:))
        )
        inspectorBrowserSession = (layout.browserID, browser)
        return browser
    }

    var openThreadID: String? {
        guard presentedChatID != nil, window?.generalRoute?.hostsChat != false else { return nil }
        return window?.currentSessionId
    }

    func setChatPresented(_ presented: Bool, id: UUID) {
        if presented {
            presentedChatID = id
        } else if presentedChatID == id {
            presentedChatID = nil
        }
    }

    var preview: WorkspacePreviewSession {
        let threadID = openThreadID
        let projectID = window?.selectedProject?.id
        if let activePreview, activePreview.threadID == threadID, activePreview.projectID == projectID {
            return activePreview.preview
        }
        let preview = WorkspacePreviewSession.thread(threadID, defaults: defaults, devices: devices)
        activePreview = (threadID, projectID, preview)
        return preview
    }

    func preview(for threadID: String) -> WorkspacePreviewSession {
        if openThreadID == threadID { return preview }
        return WorkspacePreviewSession.thread(threadID, defaults: defaults, devices: devices)
    }
}

@MainActor @Observable
final class WorkspacePreviewSession {
    nonisolated enum Source: Codable, Equatable, Sendable {
        case target(DesignTarget)
        case swift(file: URL, root: URL, index: Int, workspace: String, scheme: String = "")
        case document(URL)
        var title: String {
            switch self {
            case .target(let target): target.name
            case .swift(let file, _, _, _, _), .document(let file): file.lastPathComponent
            }
        }
    }

    nonisolated struct PreviewEntry: Codable, Identifiable, Equatable, Sendable {
        let id: UUID
        let source: Source

        func imageURL(beside index: URL) -> URL {
            index.deletingLastPathComponent().appending(path: id.uuidString + ".image")
        }
    }

    nonisolated private struct PreviewHistory: Codable, Equatable, Sendable {
        var entries: [PreviewEntry] = []
        var selectedID: UUID?

        static func read(from url: URL) throws -> Self {
            guard FileManager.default.fileExists(atPath: url.path) else { return Self() }
            return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: url))
        }

        func write(to url: URL) throws {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try PropertyListEncoder().encode(self).write(to: url, options: .atomic)
        }
    }

    private var history = PreviewHistory()
    var savedPreviews: [PreviewEntry] { history.entries }
    @ObservationIgnored private var historyLoaded = false
    @ObservationIgnored private var indexURL: URL?
    private let devices: DesignTargetService

    // Keep writes and thread ID changes in the same order as the UI actions.
    private static let previewIO = DispatchQueue(label: "app.rxlab.rxcode.preview-persistence", qos: .utility)
    private static let threadPreviews = NSMapTable<NSURL, WorkspacePreviewSession>.strongToWeakObjects()

    private init(indexURL: URL?, devices: DesignTargetService) {
        self.indexURL = indexURL
        self.devices = devices
    }

    static func thread(_ threadID: String?, defaults: WorkspaceDefaults?, devices: DesignTargetService) -> WorkspacePreviewSession {
        guard let threadID, let defaults else { return WorkspacePreviewSession(indexURL: nil, devices: devices) }
        let url = indexURL(for: threadID, defaults: defaults)
        if let preview = threadPreviews.object(forKey: url as NSURL) { return preview }
        let preview = WorkspacePreviewSession(indexURL: url, devices: devices)
        threadPreviews.setObject(preview, forKey: url as NSURL)
        return preview
    }

    static func indexURL(for threadID: String, defaults: WorkspaceDefaults) -> URL {
        let name = SHA256.hash(data: Data(threadID.utf8)).map { String(format: "%02x", $0) }.joined()
        return AppSupport.workspaceScopedURL(id: defaults.workspaceID)
            .appending(path: "Previews/Threads", directoryHint: .isDirectory)
            .appending(path: name + ".plist")
    }

    static func redirectThread(from oldID: String, to newID: String, defaults: WorkspaceDefaults) {
        let oldURL = indexURL(for: oldID, defaults: defaults)
        let newURL = indexURL(for: newID, defaults: defaults)
        guard oldURL != newURL else { return }
        if let preview = threadPreviews.object(forKey: oldURL as NSURL) {
            preview.indexURL = newURL
            threadPreviews.removeObject(forKey: oldURL as NSURL)
            threadPreviews.setObject(preview, forKey: newURL as NSURL)
        }
        previewIO.async {
            let manager = FileManager.default
            guard manager.fileExists(atPath: oldURL.path), !manager.fileExists(atPath: newURL.path) else { return }
            do { try manager.moveItem(at: oldURL, to: newURL) }
            catch {
                Logger(subsystem: "app.rxlab.flowcy.code", category: "Preview").error("Could not move preview history: \(error.localizedDescription)")
            }
        }
    }

    private(set) var source: Source?
    private(set) var image: NSImage?
    private(set) var loading = false
    var error: String?
    private var loadID = UUID()

    private func loadHistoryIfNeeded() async {
        guard !historyLoaded, let url = indexURL else { return }
        let saved: PreviewHistory = await withCheckedContinuation { continuation in
            Self.previewIO.async {
                do {
                    continuation.resume(returning: try PreviewHistory.read(from: url))
                } catch {
                    Logger(subsystem: "app.rxlab.flowcy.code", category: "Preview").error("Could not load preview history: \(error.localizedDescription)")
                    continuation.resume(returning: PreviewHistory())
                }
            }
        }
        guard !historyLoaded else { return }
        historyLoaded = true
        history = saved
        source = nil
        image = nil
        error = nil
    }

    func restorePreviewIfNeeded() async {
        guard !loading else { return }
        let id = loadID
        await loadHistoryIfNeeded()
        guard !Task.isCancelled, loadID == id, source == nil,
              let entry = history.entries.first(where: { $0.id == history.selectedID }) else { return }
        await open(entry.source, useSavedImage: true)
    }

    private func persistHistory() {
        guard let url = indexURL else { return }
        let snapshot = history
        Self.previewIO.async {
            do { try snapshot.write(to: url) }
            catch {
                Logger(subsystem: "app.rxlab.flowcy.code", category: "Preview").error("Could not save preview history: \(error.localizedDescription)")
            }
        }
    }

    private func savedImage(for entry: PreviewEntry) async -> NSImage? {
        guard let index = indexURL else { return nil }
        let data: Data? = await withCheckedContinuation { continuation in
            Self.previewIO.async {
                continuation.resume(returning: try? Data(contentsOf: entry.imageURL(beside: index)))
            }
        }
        return data.flatMap(Self.previewImage)
    }

    private func saveImage(_ data: Data, for entry: PreviewEntry) {
        guard let index = indexURL else { return }
        Self.previewIO.async {
            do { try data.write(to: entry.imageURL(beside: index), options: .atomic) }
            catch {
                Logger(subsystem: "app.rxlab.flowcy.code", category: "Preview").error("Could not save preview image: \(error.localizedDescription)")
            }
        }
    }

    private static func previewImage(_ data: Data) -> NSImage? {
        guard let bitmap = NSBitmapImageRep(data: data), let cgImage = bitmap.cgImage else { return nil }
        return NSImage(cgImage: cgImage, size: CGSize(width: bitmap.pixelsWide, height: bitmap.pixelsHigh))
    }

    func open(_ source: Source, useSavedImage: Bool = false) async {
        let id = UUID()
        loadID = id
        loading = true
        defer { if loadID == id { loading = false } }
        await loadHistoryIfNeeded()
        guard !Task.isCancelled, loadID == id else { return }
        let entry = history.entries.first { $0.source == source } ?? PreviewEntry(id: UUID(), source: source)
        if indexURL != nil && (history.entries.first != entry || history.selectedID != entry.id) {
            history.entries.removeAll { $0.id == entry.id }
            history.entries.insert(entry, at: 0)
            history.selectedID = entry.id
            persistHistory()
        }
        self.source = source
        image = nil
        error = nil
        do {
            if case .document = source { return }
            if useSavedImage {
                let cached = await savedImage(for: entry)
                guard loadID == id else { return }
                if let cached {
                    image = cached
                    return
                }
            }
            let data: Data
            switch source {
            case .target(let target): data = try await devices.capture(target)
            case .swift(let file, let root, let index, let workspace, let scheme):
                data = try await XcodeDesignPreview.render(file: file, project: root, index: index, workspaceID: workspace, scheme: scheme)
            case .document: return
            }
            guard loadID == id else { return }
            guard let preview = Self.previewImage(data) else { throw IDEToolError.handlerFailed("The preview returned an unreadable image.") }
            image = preview
            saveImage(data, for: entry)
        } catch { if loadID == id { self.error = error.localizedDescription } }
    }

    func reset() {
        history.selectedID = nil
        persistHistory()
        loadID = UUID()
        source = nil
        image = nil
        error = nil
        loading = false
    }

    func selection(point: CGPoint, size: CGSize, source: Source, image: NSImage) async throws -> DesignSelection {
        guard size.width > 0, size.height > 0 else { throw IDEToolError.handlerFailed("The preview is empty.") }
        let fraction = CGPoint(x: point.x / size.width, y: point.y / size.height)
        let location = "From top left: \(Int(fraction.x * 100))% across, \(Int(fraction.y * 100))% down. Screenshot \(Int(image.size.width)) × \(Int(image.size.height))."
        let details: String
        switch source {
        case .target(let target):
            let element = try? await devices.inspect(target, at: fraction, pixels: image.size)
            details = "\(target.id)\n\(target.name)\n\(String((element ?? "Selected screenshot region").prefix(2600)))"
        case .swift(let file, _, let index, _, _): details = "SwiftUI preview #\(index + 1)\n\(file.path)"
        case .document(let file): details = file.path
        }
        return DesignSelection(title: source.title, context: "\(details)\n\(location)", image: image, point: point)
    }
}
