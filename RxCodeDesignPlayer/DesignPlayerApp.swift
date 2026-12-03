import SwiftUI
import RxCodeCore
import RxCodeDesignKit

@main
struct DesignPlayerApp: App {
    @State private var runtime: DesignRuntime?
    @State private var loaded: DesignPlayerRequest?
    @State private var error: String?
    @State private var incoming: DesignPlayerRequest?

    var body: some Scene {
        WindowGroup {
            Group {
                if let runtime, let loaded {
                    DesignRenderer(runtime: runtime)
                        .id(loaded.request)
                        .environment(\.designDevice, UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone)
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("design-version-\(loaded.version)")
                        .onChange(of: runtime.visibleScreenID) { _, screen in
                            guard incoming == loaded else { return }
                            do {
                                let displayed = DesignPlayerRequest.Display(loaded: loaded, screenID: screen)
                                try JSONEncoder().encode(displayed).write(to: DesignPlayerRequest.displayFile(in: .documentsDirectory), options: .atomic)
                            } catch { self.error = error.localizedDescription }
                        }
                        .onAppear {
                            guard incoming == loaded else { return }
                            do {
                                let display = DesignPlayerRequest.Display(loaded: loaded, screenID: runtime.visibleScreenID)
                                try JSONEncoder().encode(display).write(to: DesignPlayerRequest.displayFile(in: .documentsDirectory), options: .atomic)
                                try JSONEncoder().encode(loaded).write(to: loaded.acknowledgment(in: .documentsDirectory), options: .atomic)
                            }
                            catch { self.error = error.localizedDescription }
                        }
                } else {
                    ContentUnavailableView("Design Player", systemImage: "rectangle.3.group", description: Text("Open a design from RxCode."))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .overlay(alignment: .top) { if let error { Text(error).padding().background(.regularMaterial, in: .rect(cornerRadius: 12)) } }
            .onOpenURL { url in
                guard let request = DesignPlayerRequest(url: url) else { return }
                if request == loaded, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
                   let screen = items.first(where: { $0.name == "screen" })?.value {
                    runtime?.show(screen)
                } else { incoming = request }
            }
            .task(id: incoming) {
                guard let request = incoming else { return }
                do {
                    let mock = try await Task.detached {
                        try DesignMock.load(Data(contentsOf: request.designFile(in: .documentsDirectory)))
                    }.value
                    try Task.checkCancellation()
                    error = nil
                    runtime = DesignRuntime(mock)
                    loaded = request
                } catch {
                    guard !Task.isCancelled else { return }
                    self.error = error.localizedDescription
                }
            }
        }
    }
}

