import EventKit
import RxAgentVoice
import SwiftUI
import RxCodeCore
import RxCodeSync

struct AgentCallButton: View {
    let target: DesktopThreadCall.Target
    @Environment(AppState.self) private var app
    private let call = DesktopThreadCall.shared

    private var hasCall: Bool {
        call.target != nil || PetController.shared.hasVoiceSession || MobileSyncService.shared.voiceCalls.active != nil
    }

    var body: some View {
        Button {
            if PetController.shared.hasVoiceSession {
                // Pet calls have no call window; their controls live in the companion.
                PetController.shared.openCompanionWindow()
            } else if hasCall {
                DesktopCallWindowPresenter.shared.show()
            } else {
                Task {
                    guard !hasCall else { DesktopCallWindowPresenter.shared.show(); return }
                    let audio = PetController.shared.makeLocalCallAudio(for: .localPipeline)
                    await call.start(target, app: app, audio: audio) {
                        PetController.shared.voiceCallFailure = nil
                        DesktopCallWindowPresenter.shared.show()
                    }
                }
            }
        } label: {
            Label(hasCall ? "Current Call" : "Call", systemImage: hasCall ? "phone.fill" : "phone")
        }
        .help(hasCall ? "Show the current call" : "Call this agent")
        .accessibilityIdentifier("agent-voice-call")
    }
}

struct ConversationCallButton: View {
    let target: VoiceCallTarget
    let hasCall: Bool
    /// Labels the button as ending the call, for calls without a call window.
    var endsCall = false
    let action: () -> Void
    @ObservedObject private var sync = MobileSyncService.shared
    @State private var settings: Settings?

    private struct Settings: Identifiable {
        let target: VoiceCallTarget
        let phones: [PairedDevice]
        var id: VoiceCallConversation { target.conversation }
    }

    private var phones: [PairedDevice] {
        sync.pairedDevices.filter {
            ($0.voiceCalls?.supports(.agent) == true && sync.voiceCalls.capabilities.supports(.agent)) ||
            sync.voiceCalls.hasPermission(for: target.conversation, on: $0)
        }
    }

    @ViewBuilder private var label: some View {
        if endsCall { Label("End Call", systemImage: "phone.down.fill") }
        else { Label(hasCall ? "Current Call" : "Call", systemImage: hasCall ? "phone.fill" : "phone") }
    }

    var body: some View {
        Group {
            if phones.isEmpty { Button(action: action) { label } }
            else {
                Menu {
                    Button("Incoming Call Settings…") { settings = Settings(target: target, phones: phones) }
                } label: { label } primaryAction: { action() }
            }
        }
        .sheet(item: $settings) { selection in
            IncomingCallSettings(target: selection.target, phones: selection.phones)
        }
    }
}

private struct IncomingCallSettings: View {
    let target: VoiceCallTarget
    let phones: [PairedDevice]
    @Environment(\.dismiss) private var dismiss
    @State private var selected: Set<String>

    init(target: VoiceCallTarget, phones: [PairedDevice]) {
        self.target = target
        self.phones = phones
        _selected = State(initialValue: Set(phones.filter {
            MobileSyncService.shared.voiceCalls.hasPermission(for: target.conversation, on: $0)
        }.map(\.pubkeyHex)))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    ForEach(phones) { phone in
                        Toggle(phone.displayName, isOn: Binding(get: { selected.contains(phone.id) }, set: { allowed in
                            if allowed { selected.insert(phone.id) } else { selected.remove(phone.id) }
                        }))
                    }
                } header: { Text(target.title) } footer: {
                    Text("Allow this conversation to call the selected phones.")
                }
                CallCalendarAvailabilitySection()
            }
            .formStyle(.grouped)
            .navigationTitle("Incoming Calls")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        for phone in phones {
                            let allowed = selected.contains(phone.id)
                            if allowed != MobileSyncService.shared.voiceCalls.hasPermission(for: target.conversation, on: phone) {
                                MobileSyncService.shared.voiceCalls.setPermission(allowed, for: target.conversation, on: phone)
                            }
                        }
                        dismiss()
                    }
                }
            }
        }
        .frame(minWidth: 380, idealWidth: 440, minHeight: 300, idealHeight: 400, maxHeight: .infinity)
    }
}

struct CallCalendarAvailabilitySection: View {
    var body: some View {
        Section("Calendar Availability") {
            if MacCalendarAvailability.shared.hasAccess {
                Text("Agents check your calendar before calling.")
            } else {
                Text("Agents send a message when calendar availability is unknown.")
                if MacCalendarAvailability.shared.status == .notDetermined {
                    Button("Allow Calendar Access…") { Task { await MacCalendarAvailability.shared.requestAccess() } }
                } else {
                    Link("Open Calendar Settings…", destination: URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars")!)
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in MacCalendarAvailability.shared.refreshStatus() }
    }
}
