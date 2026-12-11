import SwiftUI
import AuthenticationServices
import RxCodeCore

@MainActor
private final class MCPOAuthBrowser: NSObject, ASWebAuthenticationPresentationContextProviding {
    private var session: ASWebAuthenticationSession?
    private var continuation: CheckedContinuation<URL, Error>?

    func makeSession(url: URL, callbackScheme: String?,
                     completion: @escaping ASWebAuthenticationSession.CompletionHandler) -> ASWebAuthenticationSession {
        let session = ASWebAuthenticationSession(url: url, callbackURLScheme: callbackScheme, completionHandler: completion)
        session.presentationContextProvider = self
        session.prefersEphemeralWebBrowserSession = true
        return session
    }

    func retryWithHTTP() {
        session?.cancel()
        finish(.failure(MCPOAuthService.AuthError.invalid("Retrying with an HTTP callback.")))
    }

    func authenticate(url: URL) async throws -> URL {
        try Task.checkCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                let session = makeSession(url: url, callbackScheme: "rxcode") { [weak self] url, error in
                    Task { @MainActor in
                        if let url { self?.finish(.success(url)) }
                        else { self?.finish(.failure(error ?? CancellationError())) }
                    }
                }
                self.session = session
                if !session.start() {
                    finish(.failure(MCPOAuthService.AuthError.invalid("Could not open the sign-in browser.")))
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.session?.cancel()
                self?.finish(.failure(CancellationError()))
            }
        }
    }

    private func finish(_ result: Result<URL, Error>) {
        let pending = continuation
        continuation = nil
        session = nil
        pending?.resume(with: result)
    }

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        NSApp.keyWindow ?? NSApp.windows.first ?? ASPresentationAnchor()
    }
}

struct MCPOAuthSheet: View {
    let server: MCPServerInfo
    let showAuthLater: Bool
    let onComplete: () async -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(AppState.self) private var appState
    @State private var clientID = ""
    @State private var browser = MCPOAuthBrowser()
    @State private var operation: Task<Void, Never>?
    @State private var error: String?
    @State private var status: String?
    @State private var confirmSignOut = false
    @State private var canRetryWithHTTP = false
    init(server: MCPServerInfo, showAuthLater: Bool = false, onComplete: @escaping () async -> Void) {
        self.server = server
        self.showAuthLater = showAuthLater
        self.onComplete = onComplete
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text("MCP Authentication").font(.headline)
            Text(verbatim: server.name).font(.title3)
            Text(verbatim: server.endpoint).foregroundStyle(.secondary).textSelection(.enabled)
            TextField("OAuth client ID (optional)", text: $clientID)
                .textFieldStyle(.roundedBorder)
                .disabled(operation != nil)
            Text(server.marketplace?.oauth?.mode == "static"
                 ? "Enter the client ID registered with this provider."
                 : "Leave blank to register automatically when the server supports it.")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            HStack {
                Button("Sign Out…", role: .destructive) { confirmSignOut = true }.disabled(operation != nil)
                Spacer()
                Button(showAuthLater ? "Authenticate Later" : "Close") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Sign In", systemImage: "person.crop.circle.badge.checkmark") { signIn() }
                    .buttonStyle(.borderedProminent).disabled(operation != nil)
            }
        }
        .padding(24).frame(width: 480, height: 300)
        .overlay {
            if let status {
                VStack(spacing: 16) {
                    ProgressView(status)
                    if canRetryWithHTTP {
                        Button("Retry with HTTP Callback") { browser.retryWithHTTP() }
                    }
                    Button("Cancel", role: .cancel) { operation?.cancel() }
                }
                .padding(24).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .alert("MCP Authentication", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })) {
            Button("OK", role: .cancel) { error = nil }
        } message: { Text(verbatim: error ?? "") }
        .confirmationDialog("Remove saved credentials for this server?", isPresented: $confirmSignOut) {
            Button("Sign Out", role: .destructive) {
                operation = Task {
                    status = "Signing out…"
                    defer { status = nil; operation = nil }
                    do {
                        let account = try await serverAccount()
                        try await appState.mcp.oauth.signOut(account)
                        await appState.ideMCPServer.notifyToolsChanged()
                        await onComplete()
                        dismiss()
                    } catch { self.error = error.localizedDescription }
                }
            }
        }
        .task { clientID = server.marketplace?.oauth?.clientId ?? "" }
        .interactiveDismissDisabled(operation != nil)
        .onDisappear { operation?.cancel() }
    }

    private func serverAccount() async throws -> MCPOAuthService.Account {
        guard let url = URL(string: server.endpoint) else { throw MCPOAuthService.AuthError.invalid("Invalid MCP server URL.") }
        return try await appState.mcp.oauthAccount(name: server.name, resource: url)
    }

    private func signIn() {
        operation = Task {
            status = "Signing in…"
            defer { status = nil; operation = nil; canRetryWithHTTP = false }
            do {
                let account = try await serverAccount()
                let (authorization, callback) = try await authorize(account: account)
                try Task.checkCancellation()
                NSApp.activate(ignoringOtherApps: true)
                status = "Finishing sign-in…"
                try await appState.mcp.oauth.complete(authorization, callback: callback)
                await appState.ideMCPServer.notifyToolsChanged()
                await onComplete()
                dismiss()
            } catch is CancellationError {
            } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            } catch { self.error = error.localizedDescription }
        }
    }

    private func authorize(account: MCPOAuthService.Account) async throws -> (MCPOAuthService.Authorization, URL) {
        do {
            let authorization = try await appState.mcp.oauth.begin(for: account, clientID: clientID, configuration: server.marketplace?.oauth)
            try Task.checkCancellation()
            canRetryWithHTTP = true
            defer { canRetryWithHTTP = false }
            let callback = try await browser.authenticate(url: authorization.url)
            _ = try MCPOAuthService.callbackCode(authorization, callback: callback)
            return (authorization, callback)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as ASWebAuthenticationSessionError where error.code == .canceledLogin {
            throw CancellationError()
        } catch MCPOAuthService.AuthError.denied {
            throw MCPOAuthService.AuthError.denied
        } catch {
            try Task.checkCancellation()
            status = "Signing in with HTTP callback…"
            let receiver = MCPOAuthCallbackServer()
            defer { receiver.stop() }
            let redirect = try await receiver.start()
            let authorization = try await appState.mcp.oauth.begin(
                for: account, clientID: clientID, redirectURI: redirect.absoluteString, configuration: server.marketplace?.oauth
            )
            try Task.checkCancellation()
            // The loopback listener receives the redirect. Keep this browser session private as well.
            let session = browser.makeSession(url: authorization.url, callbackScheme: nil) { _, error in
                Task { @MainActor in receiver.stop(error: error ?? CancellationError()) }
            }
            defer { session.cancel() }
            let callback = try await receiver.wait(for: authorization) { session.start() }
            return (authorization, callback)
        }
    }
}
