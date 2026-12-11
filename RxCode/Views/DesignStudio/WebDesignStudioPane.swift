import AppKit
import RxCodeChatKit
import RxCodeCore
import RxCodeDesignKit
import SwiftUI
import WebKit

/// Left sidebar for Web designs: named website pages synchronized with live navigation, plus version feedback.
struct WebDesignPagesSidebar: View {
    let version: DesignVersion?
    let currentPath: String
    let comments: [DesignComment]
    let onSelectPage: (WebDesignRoute) -> Void
    let onCommentPage: (WebDesignRoute) -> Void

    private var routes: [WebDesignRoute] { version?.web?.routes ?? [] }
    private var normalizedCurrentPath: String { WebDesignRoute.normalizePath(currentPath) }

    var body: some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 0) {
                Text("Pages")
                    .font(.headline)
                    .padding(12)
                if routes.isEmpty {
                    ContentUnavailableView("No pages", systemImage: "globe")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(routes) { route in
                        let isSelected = normalizedCurrentPath == route.path
                        Button {
                            onSelectPage(route)
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: route.path == version?.web?.entryRoute ? "house" : "doc.text")
                                    .foregroundStyle(isSelected ? Color.accentColor : .secondary)
                                    .frame(width: 16)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(route.name)
                                        .lineLimit(1)
                                    Text(route.path)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                                let count = comments.filter {
                                    WebDesignRoute.normalizePath($0.screenID) == route.path && ($0.status == .open || $0.status == .orphaned)
                                }.count
                                if count > 0 {
                                    Text(count.formatted())
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.tint)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("design-web-page-\(route.path)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .listRowBackground(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        .contextMenu {
                            Button("Comment on Page…", systemImage: "text.bubble") {
                                onCommentPage(route)
                            }
                        }
                    }
                    .listStyle(.sidebar)
                }
            }
            .frame(minHeight: 140, idealHeight: 240)

            VStack(alignment: .leading, spacing: 0) {
                Text("Feedback")
                    .font(.headline)
                    .padding(12)
                if comments.isEmpty {
                    ContentUnavailableView("No comments yet", systemImage: "text.bubble")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List(comments) { note in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 6) {
                                Text(note.nodeLabel)
                                    .font(.caption.weight(.semibold))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                if note.status == .orphaned {
                                    Text("Target no longer present")
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .accessibilityIdentifier("design-web-comment-missing-\(note.id.uuidString)")
                                } else if note.status == .sent {
                                    Text("Sent")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let origin = note.webOriginSummary {
                                Text(origin)
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Text(note.text)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(3)
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                        .accessibilityIdentifier("design-web-comment-\(note.id.uuidString)")
                    }
                    .listStyle(.sidebar)
                }
            }
            .frame(minHeight: 120, maxHeight: .infinity)
        }
    }
}

/// Center Web browser pane: Back, Forward, Reload, current page path, and live `WKWebView`.
struct WebDesignBrowserPane: View {
    @Bindable var controller: WebDesignPreviewController
    let interaction: DesignInteraction
    let notesForElement: (WebPickedElement) -> [DesignComment]
    let onAddComment: (WebPickedElement, String) throws -> Void

    var body: some View {
        VStack(spacing: 0) {
            browserBar
            Divider()
            ZStack {
                if let webView = controller.activeWebView {
                    WebDesignWebViewHost(
                        webView: webView,
                        selectOnPrimaryClick: interaction == .select,
                        onPickPoint: { point, refineSelection in
                            controller.pickElement(at: point, in: webView, refineSelection: refineSelection)
                        }
                    )
                    .id(ObjectIdentifier(webView))
                    .accessibilityIdentifier("design-web-view")
                } else if let status = controller.loadingStatus {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text(status)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "Preparing Web Preview",
                        systemImage: "globe",
                        description: Text("The website will appear here once it finishes building and rendering.")
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay { refinementAnchor }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var refinementAnchor: some View {
        GeometryReader { geometry in
            let viewport = CGRect(origin: .zero, size: geometry.size)
            let bounds = controller.pickedElement?.anchorRect?.intersection(viewport)
            let anchor = bounds.flatMap { $0.isEmpty ? nil : $0 }
                ?? CGRect(x: viewport.midX, y: viewport.midY, width: 1, height: 1)
            Color.clear
                .frame(width: anchor.width, height: anchor.height)
                .popover(item: $controller.pickedElement, attachmentAnchor: .point(.top), arrowEdge: .top) { picked in
                    WebDesignCommentPopover(
                        picked: picked,
                        versionNumber: controller.displayedVersion?.number ?? 1,
                        notes: notesForElement(picked)
                    ) { text in
                        try onAddComment(picked, text)
                        controller.pickedElement = nil
                    }
                }
                .position(x: anchor.midX, y: anchor.midY)
                .allowsHitTesting(false)
        }
    }

    private var browserBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Button {
                    controller.goBack()
                } label: {
                    Image(systemName: "chevron.left")
                }
                .disabled(!controller.canGoBack)
                .help("Back")
                .accessibilityIdentifier("design-web-back")

                Button {
                    controller.goForward()
                } label: {
                    Image(systemName: "chevron.right")
                }
                .disabled(!controller.canGoForward)
                .help("Forward")
                .accessibilityIdentifier("design-web-forward")

                Button {
                    controller.reload()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(controller.activeWebView == nil)
                .help("Reload")
                .accessibilityIdentifier("design-web-reload")
            }
            .buttonStyle(.borderless)
            .controlSize(.regular)

            HStack(spacing: 6) {
                Image(systemName: "globe")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(controller.currentPath)
                    .font(.callout.monospaced())
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .accessibilityIdentifier("design-web-path")
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.bar)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("design-web-bar")
    }
}

/// Hosts an existing `WKWebView` instance while optionally intercepting primary clicks in Select mode or right-clicks for comments.
private struct WebDesignWebViewHost: NSViewRepresentable {
    let webView: WKWebView
    let selectOnPrimaryClick: Bool
    let onPickPoint: (CGPoint, Bool) -> Void

    func makeNSView(context: Context) -> ContainerView {
        let container = ContainerView()
        container.embed(webView)
        container.selectOnPrimaryClick = selectOnPrimaryClick
        container.onPickPoint = onPickPoint
        return container
    }

    func updateNSView(_ container: ContainerView, context: Context) {
        container.embed(webView)
        container.selectOnPrimaryClick = selectOnPrimaryClick
        container.onPickPoint = onPickPoint
    }

    final class ContainerView: NSView {
        private weak var hostedWebView: WKWebView?
        private let overlay = InteractionOverlayView()

        var selectOnPrimaryClick: Bool {
            get { overlay.selectOnPrimaryClick }
            set { overlay.selectOnPrimaryClick = newValue }
        }

        var onPickPoint: ((CGPoint, Bool) -> Void)? {
            get { overlay.onPickPoint }
            set { overlay.onPickPoint = newValue }
        }

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            overlay.autoresizingMask = [.width, .height]
            overlay.frame = bounds
            addSubview(overlay)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func embed(_ webView: WKWebView) {
            if hostedWebView !== webView {
                hostedWebView?.removeFromSuperview()
                webView.frame = bounds
                webView.autoresizingMask = [.width, .height]
                addSubview(webView, positioned: .below, relativeTo: overlay)
                hostedWebView = webView
            }
            overlay.targetWebView = webView
        }
    }

    final class InteractionOverlayView: NSView {
        weak var targetWebView: WKWebView?
        var selectOnPrimaryClick = false
        var onPickPoint: ((CGPoint, Bool) -> Void)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent, event.window === window else { return nil }
            let local = convert(point, from: superview)
            guard bounds.contains(local) else { return nil }
            let isRightClick = event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control))
            if isRightClick { return self }
            if selectOnPrimaryClick && event.type == .leftMouseDown { return self }
            return nil
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                rightMouseDown(with: event)
            } else {
                forwardPick(for: event)
            }
        }

        private var contextPoint: CGPoint?

        override func rightMouseDown(with event: NSEvent) {
            if let menu = menu(for: event) { NSMenu.popUpContextMenu(menu, with: event, for: self) }
        }

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let webView = targetWebView else { return nil }
            contextPoint = webView.convert(event.locationInWindow, from: nil)
            let menu = NSMenu()
            let refine = menu.addItem(withTitle: String(localized: "Refine…"), action: #selector(refineSelection), keyEquivalent: "")
            refine.target = self
            return menu
        }

        @objc private func refineSelection() {
            if let contextPoint { onPickPoint?(contextPoint, true) }
        }

        private func forwardPick(for event: NSEvent) {
            guard let webView = targetWebView else { return }
            let pointInWebView = webView.convert(event.locationInWindow, from: nil)
            onPickPoint?(pointInWebView, false)
        }

        override func isAccessibilityElement() -> Bool { false }
    }
}

/// Comment popover tailored for a picked Web element or Web page, recording version and page origin.
struct WebDesignCommentPopover: View {
    let picked: WebPickedElement
    let versionNumber: Int
    let notes: [DesignComment]
    let save: (String) throws -> Void
    @State private var draft = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(picked.selectedText ?? picked.elementLabel)
                    .font(.headline)
                    .lineLimit(2)
                Text("v\(versionNumber) · \(picked.pageName) (\(picked.pagePath))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !notes.isEmpty {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(notes) { note in
                            VStack(alignment: .leading, spacing: 3) {
                                MarkdownContentView(text: note.text)
                                HStack(spacing: 6) {
                                    if let origin = note.webOriginSummary {
                                        Text(origin).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    if note.status == .sent {
                                        Text("Sent").font(.caption2).foregroundStyle(.secondary)
                                    } else if note.status == .orphaned {
                                        Text("Target no longer present").font(.caption2).foregroundStyle(.orange)
                                    }
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 160)
            }
            TextField("Add a comment", text: $draft, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
                .accessibilityIdentifier("design-comment-text")
            HStack {
                Spacer()
                Button("Add to Chat") {
                    do { try save(draft) } catch { self.error = error.localizedDescription }
                }
                .buttonStyle(.borderedProminent)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("design-save-comment")
            }
        }
        .padding(14)
        .frame(width: 320)
        .planningError($error)
    }
}
