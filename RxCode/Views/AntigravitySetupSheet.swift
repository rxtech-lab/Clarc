import AppKit
import RxAgentClients
import RxCodeCore
import SwiftUI

/// Guided setup and Google sign-in sheet for Google Antigravity.
/// Opened from New Thread when Antigravity needs installation or sign-in,
/// as well as from Onboarding and Agents Settings.
struct AntigravitySetupSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openSettings) private var openSettings

    /// Optional window to automatically select Google Antigravity in once setup completes.
    var targetWindow: WindowState? = nil
    var onCompleted: (() -> Void)? = nil

    @State private var isChecking = false
    @State private var isInstalling = false
    @State private var installProgress: AntigravityProgress?
    @State private var isSigningIn = false
    @State private var statusBanner: String?
    @State private var errorMessage: String?
    @State private var terminalLogin: InteractiveTerminalState?
    @State private var showGuidedFallback = false

    private var installation: AntigravityInstallation? { appState.antigravityInstallation }
    private var accountStatus: AntigravityAccountStatus { appState.antigravityAccountStatus }
    private var isReady: Bool { appState.antigravityInstalled && appState.antigravitySignedIn }
    private var isBusy: Bool { isChecking || isInstalling || isSigningIn }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        headerSection
                        installationCard
                        accountCard
                        if showGuidedFallback {
                            guidedCLICard
                        }
                    }
                    .padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                Divider()

                footerBar
                    .padding(.horizontal, 20)
                    .padding(.vertical, 14)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .navigationTitle("Google Antigravity")
        }
        .frame(minWidth: 500, idealWidth: 540, minHeight: 480, idealHeight: 540)
        .frame(maxHeight: .infinity)
        .background(ClaudeTheme.background)
        .overlay(alignment: .bottom) {
            if isBusy || statusBanner != nil {
                HStack(spacing: 8) {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    }
                    Text(activeOverlayMessage)
                        .font(.system(size: ClaudeTheme.size(12)))
                    if let fraction = installProgress?.fraction, isInstalling {
                        ProgressView(value: fraction)
                            .frame(width: 90)
                    }
                    if !isBusy, statusBanner != nil {
                        Button("Dismiss") { statusBanner = nil }
                            .buttonStyle(.borderless)
                            .font(.system(size: ClaudeTheme.size(11), weight: .semibold))
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(.bottom, 64)
            }
        }
        .alert("Google Antigravity Setup", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("Retry") {
                errorMessage = nil
                if !appState.antigravityInstalled {
                    startInstall()
                } else {
                    startSignIn(noBrowser: false)
                }
            }
            Button("Dismiss", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .sheet(item: $terminalLogin) { state in
            ACPTerminalSignInSheet(state: state) {
                terminalLogin = nil
                finishSignInVerification()
            }
        }
        .interactiveDismissDisabled(isInstalling || isSigningIn)
        .task {
            await refreshStatus()
        }
    }

    private var activeOverlayMessage: String {
        if isInstalling {
            return installProgress?.message ?? "Installing Google Antigravity…"
        }
        if isSigningIn {
            return "Completing Google sign-in and loading models…"
        }
        if isChecking {
            return "Checking Google Antigravity status…"
        }
        return statusBanner ?? ""
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Set up Google Antigravity")
                .font(.system(size: ClaudeTheme.size(16), weight: .semibold))
                .foregroundStyle(ClaudeTheme.textPrimary)
            Text("Install Google's official Antigravity CLI and sign in with your Google account to choose reported models and thinking levels in New Thread.")
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var installationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: appState.antigravityInstalled ? "checkmark.circle.fill" : "arrow.down.circle")
                    .foregroundStyle(appState.antigravityInstalled ? ClaudeTheme.statusSuccess : ClaudeTheme.accent)
                    .font(.system(size: ClaudeTheme.size(15)))
                Text("1. Antigravity CLI")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                if let installation {
                    Text(installation.kind == .officialCLI ? "Official CLI" : "Catalog")
                        .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(ClaudeTheme.surfaceSecondary, in: Capsule())
                        .foregroundStyle(.secondary)
                    if let version = installation.version {
                        Text("v\(version)")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
                if !appState.antigravityInstalled {
                    Button("Install CLI") { startInstall() }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(isBusy)
                } else if installation?.kind == .catalogBinary {
                    Button("Install Official CLI") { startInstall() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isBusy)
                }
            }

            if let installation {
                Text(installation.executablePath)
                    .font(.system(size: ClaudeTheme.size(11), design: .monospaced))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            } else {
                Text("Google's official `agy` CLI was not found on this Mac. Install it directly here or run the official installer command in Terminal.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)

                copyableCommandRow(AntigravityRuntime.manualInstallShellCommand)
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
    }

    private var accountCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: accountStatusIcon)
                    .foregroundStyle(accountStatusColor)
                    .font(.system(size: ClaudeTheme.size(15)))
                Text("2. Google Account")
                    .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
                Spacer()
                if appState.antigravityInstalled {
                    Button(accountStatus.isSignedInWithGoogle ? "Re-sign In" : "Sign in with Google") {
                        startSignIn(noBrowser: false)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }

            Text(accountStatusSummary)
                .font(.system(size: ClaudeTheme.size(12)))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if accountStatus.state == .environmentCredentialsOnly {
                Text("Environment credentials (\(accountStatus.detectedEnvironmentVariables.joined(separator: ", "))) were detected in your shell, but Google Antigravity is not signed in with Google OAuth. Sign in with Google to use your Antigravity account and reported models.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.statusWarning)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !appState.antigravityInstalled {
                Text("Install the Antigravity CLI first, then sign in with Google.")
                    .font(.system(size: ClaudeTheme.size(11)))
                    .foregroundStyle(ClaudeTheme.textSecondary)
            }

            if appState.antigravityInstalled {
                HStack(spacing: 12) {
                    if installation?.kind == .officialCLI {
                        Button("Sign in without auto-opening browser…") {
                            startSignIn(noBrowser: true)
                        }
                        .buttonStyle(.link)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .disabled(isBusy)
                    }
                    Button(showGuidedFallback ? "Hide CLI commands" : "Show CLI commands") {
                        showGuidedFallback.toggle()
                    }
                    .buttonStyle(.link)
                    .font(.system(size: ClaudeTheme.size(11)))
                }
            }
        }
        .padding(14)
        .background(ClaudeTheme.surfacePrimary, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
    }

    private var guidedCLICard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Guided CLI Commands")
                .font(.system(size: ClaudeTheme.size(12), weight: .semibold))
            Text("If your browser or organization requires manual sign-in, run these in Terminal and click Check Again:")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(ClaudeTheme.textSecondary)
            copyableCommandRow(AntigravityRuntime.manualSignInShellCommand)
            copyableCommandRow("agy login --status")
        }
        .padding(14)
        .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var footerBar: some View {
        HStack(spacing: 10) {
            Button("Agents Settings…") {
                openSettings()
                dismiss()
            }
            .buttonStyle(.link)
            .font(.system(size: ClaudeTheme.size(12)))

            Button("Check Again") {
                Task { await refreshStatus() }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(isBusy)

            Spacer()

            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)

            if isReady {
                Button(targetWindow != nil ? "Use Google Antigravity" : "Done") {
                    Task {
                        isSigningIn = true
                        _ = await appState.completeAntigravitySignIn(in: targetWindow)
                        isSigningIn = false
                        onCompleted?()
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isBusy)
            }
        }
    }

    private func copyableCommandRow(_ command: String) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: command)
                .font(.system(size: ClaudeTheme.size(11), design: .monospaced))
                .foregroundStyle(ClaudeTheme.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(ClaudeTheme.codeBackground, in: RoundedRectangle(cornerRadius: 6))
                .textSelection(.enabled)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
                statusBanner = "Copied command to clipboard."
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 28, height: 28)
            }
            .buttonStyle(.plain)
            .foregroundStyle(ClaudeTheme.textSecondary)
            .background(ClaudeTheme.surfaceSecondary, in: RoundedRectangle(cornerRadius: 6))
            .help("Copy command")
        }
    }

    private var accountStatusIcon: String {
        switch accountStatus.state {
        case .googleOAuth: return "checkmark.circle.fill"
        case .environmentCredentialsOnly: return "exclamationmark.triangle.fill"
        case .signedOut, .unknown: return "person.crop.circle.badge.exclamationmark"
        }
    }

    private var accountStatusColor: Color {
        switch accountStatus.state {
        case .googleOAuth: return ClaudeTheme.statusSuccess
        case .environmentCredentialsOnly: return ClaudeTheme.statusWarning
        case .signedOut, .unknown: return ClaudeTheme.textSecondary
        }
    }

    private var accountStatusSummary: String {
        switch accountStatus.state {
        case .googleOAuth:
            if let email = accountStatus.accountEmail {
                let label = accountStatus.accountLabel.map { " (\($0))" } ?? ""
                return "Signed in as \(email)\(label)."
            }
            return "Signed in with Google."
        case .environmentCredentialsOnly:
            return "Not signed in with Google OAuth (environment credentials detected)."
        case .signedOut, .unknown:
            return "Not signed in to Google Antigravity."
        }
    }

    // MARK: - Actions

    private func refreshStatus() async {
        isChecking = true
        defer { isChecking = false }
        await appState.refreshAntigravityInstallation()
    }

    private func startInstall() {
        isInstalling = true
        installProgress = nil
        errorMessage = nil
        statusBanner = nil
        Task {
            defer {
                isInstalling = false
                installProgress = nil
            }
            do {
                let installed = try await appState.installAntigravityOfficialCLI { progress in
                    Task { @MainActor in
                        installProgress = progress
                    }
                }
                statusBanner = "Installed Google Antigravity \(installed.version ?? "")."
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func startSignIn(noBrowser: Bool) {
        errorMessage = nil
        statusBanner = nil
        if installation?.kind == .officialCLI {
            Task {
                do {
                    terminalLogin = try await appState.antigravityTerminalSignInState(noBrowser: noBrowser)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        } else if let catalog = appState.catalogAntigravityClient {
            isSigningIn = true
            Task {
                defer { isSigningIn = false }
                do {
                    try await appState.authenticateACPClient(id: catalog.id, methodId: "oauth-personal")
                    let ok = await appState.completeAntigravitySignIn(in: targetWindow)
                    if ok {
                        statusBanner = "Signed in to Google Antigravity."
                        onCompleted?()
                        if targetWindow != nil { dismiss() }
                    } else {
                        errorMessage = "Sign-in finished, but RxCode could not verify Google account credentials. Retry or check status."
                    }
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    private func finishSignInVerification() {
        isSigningIn = true
        Task {
            defer { isSigningIn = false }
            let ok = await appState.completeAntigravitySignIn(in: targetWindow)
            if ok {
                statusBanner = "Signed in to Google Antigravity."
                onCompleted?()
                if targetWindow != nil { dismiss() }
            } else {
                errorMessage = "Google Antigravity still reports signed out. Complete sign-in in the browser and click Check Again."
            }
        }
    }
}
