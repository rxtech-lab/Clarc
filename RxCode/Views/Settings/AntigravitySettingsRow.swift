import RxAgentClients
import RxCodeCore
import SwiftUI

/// First-class Google Antigravity row in Agents Settings (and the Install Client catalog sheet).
/// Consolidates the official `agy` CLI and legacy catalog `antigravity-acp` installations under
/// one row, displaying installed version, path, Google account status (distinguishing Google OAuth
/// vs environment credentials), update with active-turn drain, sign-in, and sign-out.
struct AntigravitySettingsRow: View {
    @Environment(AppState.self) private var appState

    let catalog: Bool
    var onUninstallCLI: ((String) -> Void)? = nil

    @State private var showSetupSheet = false
    @State private var confirmSignOut = false
    @State private var isUpdating = false
    @State private var updateProgress: AntigravityProgress?
    @State private var isSigningOut = false
    @State private var isCheckingUpdates = false
    @State private var showsManualUpdateCheck = false
    @State private var updateCheckFailed = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    private var installation: AntigravityInstallation? { appState.antigravityInstallation }
    private var accountStatus: AntigravityAccountStatus { appState.antigravityAccountStatus }
    private var currentVersion: String? { installation?.version }

    private var availableUpdate: String? {
        guard installation?.kind == .officialCLI,
              let latest = appState.antigravityLatestVersion,
              AgentRuntimeVersion.isUpdate(latest, for: currentVersion)
        else { return nil }
        return latest
    }

    private var isBusy: Bool { isUpdating || isSigningOut || showsManualUpdateCheck }
    private var managementDisabled: Bool {
        isBusy || appState.antigravityUninstallInProgress || appState.antigravityUpdateInProgress
    }

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: appState.antigravityInstalled ? "checkmark.circle.fill" : "xmark.circle.fill")
                .foregroundStyle(appState.antigravityInstalled ? ClaudeTheme.statusSuccess : ClaudeTheme.statusError)
                .font(.system(size: ClaudeTheme.size(14)))
                .frame(width: 18, height: 18)
                .padding(.top, 2)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text("Google Antigravity")
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))

                    Text(appState.antigravityInstalled ? "Installed" : "Not found")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .foregroundStyle(appState.antigravityInstalled ? ClaudeTheme.statusSuccess : ClaudeTheme.statusError)

                    if let installation {
                        Text(installation.kind == .officialCLI ? "Official CLI" : "Catalog")
                            .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(ClaudeTheme.surfaceSecondary, in: Capsule())
                            .foregroundStyle(.secondary)
                    }

                    if let version = currentVersion, !version.isEmpty {
                        Text("v\(version)")
                            .font(.system(size: ClaudeTheme.size(11)))
                            .foregroundStyle(.secondary)
                    }

                    accountStatusBadge
                }

                Text(installation?.executablePath ?? "No executable detected")
                    .font(.system(size: ClaudeTheme.size(11), design: .monospaced))
                    .foregroundStyle(installation == nil ? ClaudeTheme.textSecondary : ClaudeTheme.textPrimary)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)

                if appState.antigravityInstalled {
                    Text(accountDetailLine)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(accountStatus.state == .environmentCredentialsOnly ? ClaudeTheme.statusWarning : .secondary)
                        .lineLimit(2)
                }

                if appState.antigravityOfficialInstallation != nil,
                   let catalogInstall = appState.antigravityCatalogInstallation {
                    Text("Legacy catalog installation (\(catalogInstall.version ?? "installed")) preserved for existing threads.")
                        .font(.system(size: ClaudeTheme.size(10)))
                        .foregroundStyle(.secondary)
                }

                if appState.antigravityInstalled, let availableUpdate {
                    Text("Update available: v\(availableUpdate)")
                        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                        .foregroundStyle(ClaudeTheme.statusSuccess)
                } else if appState.antigravityInstalled, installation?.kind == .officialCLI, updateCheckFailed {
                    Text("Could not check for updates. Retry from Manage.")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(.secondary)
                }
            }

            Spacer(minLength: 0)

            if isBusy {
                ProgressView().controlSize(.small)
            }

            if catalog {
                Button(appState.antigravityInstalled ? "Configure…" : "Install…") {
                    showSetupSheet = true
                }
                .controlSize(.small)
                .disabled(managementDisabled)
            } else {
                managementMenu
            }
        }
        .padding(10)
        .background(ClaudeTheme.surfacePrimary)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(ClaudeTheme.border, lineWidth: 1)
        )
        .overlay(alignment: .bottom) {
            if isBusy || statusMessage != nil {
                HStack(spacing: 8) {
                    if isBusy { ProgressView().controlSize(.small) }
                    Text(overlayText)
                    if !isBusy, statusMessage != nil {
                        Button("Dismiss") { statusMessage = nil }
                            .buttonStyle(.borderless)
                    }
                }
                .font(.callout)
                .padding(10)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                .padding(6)
            }
        }
        .sheet(isPresented: $showSetupSheet) {
            AntigravitySetupSheet()
                .environment(appState)
        }
        .alert("Sign out of Google Antigravity?", isPresented: $confirmSignOut) {
            Button("Cancel", role: .cancel) {}
            Button("Sign Out", role: .destructive) { performSignOut() }
        } message: {
            Text("This clears your Google Antigravity credentials on this Mac and retires idle Antigravity sessions.")
        }
        .alert("Google Antigravity", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .task(id: currentVersion) {
            guard !catalog, installation?.kind == .officialCLI else { return }
            await checkForUpdates(forceRefresh: false)
        }
    }

    @ViewBuilder
    private var accountStatusBadge: some View {
        if appState.antigravityInstalled {
            switch accountStatus.state {
            case .googleOAuth:
                Text("Signed In")
                    .font(.system(size: ClaudeTheme.size(11), weight: .medium))
                    .foregroundStyle(ClaudeTheme.statusSuccess)
            case .environmentCredentialsOnly:
                Text("Env Credentials")
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                    .foregroundStyle(ClaudeTheme.statusWarning)
            case .signedOut, .unknown:
                Text("Signed Out")
                    .font(.system(size: ClaudeTheme.size(10), weight: .medium))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var accountDetailLine: String {
        switch accountStatus.state {
        case .googleOAuth:
            if let email = accountStatus.accountEmail {
                let label = accountStatus.accountLabel ?? "Google OAuth"
                return "Google account: \(email) (\(label))"
            }
            return "Signed in with Google OAuth"
        case .environmentCredentialsOnly:
            return "Environment credentials (\(accountStatus.detectedEnvironmentVariables.joined(separator: ", "))) — not signed in with Google OAuth"
        case .signedOut, .unknown:
            return "Not signed in to Google Antigravity"
        }
    }

    private var overlayText: String {
        if isUpdating { return updateProgress?.message ?? "Updating Google Antigravity…" }
        if isSigningOut { return "Signing out of Google Antigravity…" }
        if showsManualUpdateCheck { return "Checking for Antigravity CLI updates…" }
        return statusMessage ?? ""
    }

    private var managementMenu: some View {
        Menu("Manage…") {
            if installation?.kind == .officialCLI {
                if let availableUpdate {
                    Button("Update to v\(availableUpdate)…") { performUpdate() }
                } else {
                    Button("Update CLI…") { performUpdate() }
                }
                Button(isCheckingUpdates ? "Checking for Updates…" : "Check for Updates") {
                    Task { await checkForUpdates(forceRefresh: true) }
                }
                .disabled(isCheckingUpdates)
            } else {
                Button("Install Official CLI (`agy`) for Future Threads…") {
                    showSetupSheet = true
                }
            }

            Divider()

            Button(accountStatus.isSignedInWithGoogle ? "Re-sign In with Google…" : "Sign In with Google…") {
                showSetupSheet = true
            }
            if accountStatus.isSignedInWithGoogle {
                Button("Sign Out…", role: .destructive) {
                    confirmSignOut = true
                }
            }

            Divider()

            if let primary = appState.primaryAntigravityClient {
                Button("Refresh Models") {
                    Task {
                        statusMessage = "Refreshing models…"
                        await appState.refreshACPClientModels(id: primary.id)
                        statusMessage = "Models refreshed."
                    }
                }
            }

            if let path = appState.uninstallableAntigravityCLIPath, let onUninstallCLI {
                Divider()
                Button("Uninstall CLI…", role: .destructive) { onUninstallCLI(path) }
            }
        }
        .fixedSize()
        .controlSize(.small)
        .disabled(managementDisabled)
    }

    private func checkForUpdates(forceRefresh: Bool) async {
        guard !isCheckingUpdates else { return }
        isCheckingUpdates = true
        showsManualUpdateCheck = forceRefresh
        updateCheckFailed = false
        if forceRefresh { statusMessage = nil }
        defer {
            isCheckingUpdates = false
            showsManualUpdateCheck = false
        }
        do {
            let latest = try await appState.checkAntigravityLatestVersion(forceRefresh: forceRefresh)
            if forceRefresh {
                statusMessage = AppState.isAntigravityCLIUpToDate(installed: currentVersion, latest: latest)
                    ? "Antigravity CLI is up to date."
                    : "Latest Antigravity CLI release is v\(latest)."
            }
        } catch is CancellationError {
            return
        } catch {
            updateCheckFailed = true
            if forceRefresh { errorMessage = error.localizedDescription }
        }
    }

    private func performUpdate() {
        isUpdating = true
        updateProgress = nil
        statusMessage = nil
        errorMessage = nil
        Task {
            defer {
                isUpdating = false
                updateProgress = nil
            }
            do {
                let updated = try await appState.updateAntigravityOfficialCLI { progress in
                    Task { @MainActor in
                        updateProgress = progress
                    }
                }
                if let updated {
                    statusMessage = updated.version.map { "Antigravity CLI updated to v\($0)." } ?? "Antigravity CLI updated."
                } else {
                    statusMessage = "Antigravity CLI is up to date."
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func performSignOut() {
        isSigningOut = true
        statusMessage = nil
        errorMessage = nil
        Task {
            defer { isSigningOut = false }
            do {
                try await appState.signOutAntigravity()
                statusMessage = "Signed out of Google Antigravity."
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}
