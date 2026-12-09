import AppKit
import RxCodeCore
import SwiftUI
import UserNotifications

/// "Notifications" pane in SettingsView. Routes each kind of notification to
/// this Mac, paired devices, both, or neither.
struct NotificationsSettingsTab: View {
    @Environment(AppState.self) private var appState
    @ObservedObject private var sync = MobileSyncService.shared

    /// Switches the settings window to the Mobile pane to pair a device.
    var onOpenMobileSettings: () -> Void = {}

    @State private var desktopAuthorization: UNAuthorizationStatus?
    @State private var showManageEmail = false

    var body: some View {
        @Bindable var appState = appState
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                ClaudeThemeDivider()
                routingSection(routing: $appState.notificationRouting)
                if appState.isSignedIn {
                    ClaudeThemeDivider()
                    emailSection
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(ClaudeTheme.background)
        .task { await refreshDesktopAuthorization() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task { await refreshDesktopAuthorization() }
        }
        .sheet(isPresented: $showManageEmail) {
            NotificationSettingsSheet()
                .environment(appState)
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Notifications")
                .font(.system(size: ClaudeTheme.size(15), weight: .semibold))
            Text("Choose which platforms each notification goes to: macOS banners on this Mac, push notifications on paired devices, both, or neither.")
                .font(.system(size: ClaudeTheme.size(11)))
                .foregroundStyle(ClaudeTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Routing

    private static let channelColumnWidth: CGFloat = 96

    private func routingSection(routing: Binding<NotificationRouting>) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                sectionTitle("Notify me when")
                Spacer(minLength: 0)
                applyToAllMenu(routing: routing)
            }
            VStack(spacing: 0) {
                routingHeader
                ForEach(NotificationEvent.allCases) { event in
                    Divider()
                    routingRow(event, routing: routing)
                }
            }
            .background(ClaudeTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border, lineWidth: 1)
            )
            ForEach(warnings(for: routing.wrappedValue), id: \.self) { warning in
                warningRow(warning)
            }
        }
    }

    private var routingHeader: some View {
        HStack(spacing: 0) {
            Text("Event")
                .frame(maxWidth: .infinity, alignment: .leading)
            channelHeader("Desktop", systemImage: "desktopcomputer")
            channelHeader("Paired devices", systemImage: "iphone.gen3")
        }
        .font(.system(size: ClaudeTheme.size(11), weight: .medium))
        .foregroundStyle(ClaudeTheme.textSecondary)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private func channelHeader(_ title: LocalizedStringKey, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .labelStyle(.titleAndIcon)
            .lineLimit(1)
            .frame(width: Self.channelColumnWidth)
    }

    private func routingRow(_ event: NotificationEvent, routing: Binding<NotificationRouting>) -> some View {
        HStack(spacing: 0) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: event.systemImage)
                    .font(.system(size: ClaudeTheme.size(13)))
                    .foregroundStyle(routing.wrappedValue.isEnabled(event) ? ClaudeTheme.accent : ClaudeTheme.textSecondary)
                    .frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(event.title)
                        .font(.system(size: ClaudeTheme.size(13)))
                        .foregroundStyle(ClaudeTheme.textPrimary)
                    Text(event.detail)
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            channelToggle(.desktop, event: event, routing: routing)
            channelToggle(.pairedDevices, event: event, routing: routing)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func channelToggle(
        _ channel: NotificationChannels,
        event: NotificationEvent,
        routing: Binding<NotificationRouting>
    ) -> some View {
        let isOn = Binding(
            get: { routing.wrappedValue[event].contains(channel) },
            set: { enabled in
                if enabled {
                    routing.wrappedValue[event].insert(channel)
                } else {
                    routing.wrappedValue[event].remove(channel)
                }
            }
        )
        let channelID = channel == .desktop ? "desktop" : "paired"
        return Toggle(isOn: isOn) { EmptyView() }
            .toggleStyle(.checkbox)
            .labelsHidden()
            .frame(width: Self.channelColumnWidth)
            .accessibilityLabel(channel == .desktop ? Text("Desktop") : Text("Paired devices"))
            .accessibilityIdentifier("notify-\(event.rawValue)-\(channelID)")
    }

    private func applyToAllMenu(routing: Binding<NotificationRouting>) -> some View {
        Menu("Apply to All") {
            Button("Desktop and Paired Devices") { setAll(.all, routing: routing) }
            Button("Desktop Only") { setAll(.desktop, routing: routing) }
            Button("Paired Devices Only") { setAll(.pairedDevices, routing: routing) }
            Divider()
            Button("Turn All Off") { setAll([], routing: routing) }
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
        .accessibilityIdentifier("notification-apply-to-all")
    }

    private func setAll(_ channels: NotificationChannels, routing: Binding<NotificationRouting>) {
        var updated = routing.wrappedValue
        for event in NotificationEvent.allCases { updated[event] = channels }
        routing.wrappedValue = updated
    }

    // MARK: - Warnings

    private enum RoutingWarning: Hashable {
        case noPairedDevices
        case desktopDenied
        case desktopNotRequested
    }

    private func warnings(for routing: NotificationRouting) -> [RoutingWarning] {
        let events = NotificationEvent.allCases
        var result: [RoutingWarning] = []
        if sync.pairedDevices.isEmpty, events.contains(where: { routing[$0].contains(.pairedDevices) }) {
            result.append(.noPairedDevices)
        }
        if events.contains(where: { routing[$0].contains(.desktop) }) {
            switch desktopAuthorization {
            case .denied: result.append(.desktopDenied)
            case .notDetermined: result.append(.desktopNotRequested)
            default: break
            }
        }
        return result
    }

    @ViewBuilder
    private func warningRow(_ warning: RoutingWarning) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 6) {
                switch warning {
                case .noPairedDevices:
                    Text("No device is paired with this Mac, so notifications routed to paired devices have nowhere to go.")
                    Button("Pair a Device…", action: onOpenMobileSettings)
                        .accessibilityIdentifier("notification-pair-device")
                case .desktopDenied:
                    Text("macOS notifications are turned off for RxCode. Allow them in System Settings to see desktop banners.")
                    Button("Open System Settings…", action: openSystemNotificationSettings)
                case .desktopNotRequested:
                    Text("RxCode hasn't been allowed to show macOS notifications yet.")
                    Button("Allow Notifications…") {
                        Task {
                            _ = try? await UNUserNotificationCenter.current()
                                .requestAuthorization(options: [.alert, .sound])
                            await refreshDesktopAuthorization()
                        }
                    }
                }
            }
            .font(.system(size: ClaudeTheme.size(11)))
            .foregroundStyle(ClaudeTheme.textSecondary)
            .fixedSize(horizontal: false, vertical: true)
        }
        .controlSize(.small)
    }

    // MARK: - Email

    private var emailSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionTitle("Email")
            HStack(spacing: 12) {
                Image(systemName: "envelope.badge")
                    .font(.system(size: ClaudeTheme.size(16)))
                    .foregroundStyle(ClaudeTheme.accent)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Briefing emails")
                        .font(.system(size: ClaudeTheme.size(13), weight: .medium))
                    Text(appState.briefingNotificationSettings.isEnabled
                         ? appState.briefingNotificationSettings.defaultMode.title
                         : "Off")
                        .font(.system(size: ClaudeTheme.size(11)))
                        .foregroundStyle(ClaudeTheme.textSecondary)
                }
                Spacer(minLength: 0)
                Button("Manage") { showManageEmail = true }
                    .accessibilityIdentifier("notification-manage-email")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(ClaudeTheme.surfacePrimary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(ClaudeTheme.border, lineWidth: 1)
            )
        }
    }

    // MARK: - Helpers

    private func sectionTitle(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.system(size: ClaudeTheme.size(13), weight: .semibold))
    }

    private func refreshDesktopAuthorization() async {
        desktopAuthorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    private func openSystemNotificationSettings() {
        let bundleID = Bundle.main.bundleIdentifier ?? ""
        let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(bundleID)")
            ?? URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension")!
        NSWorkspace.shared.open(url)
    }
}

#Preview {
    NotificationsSettingsTab()
        .environment(AppState())
        .frame(width: 680, height: 720)
}
