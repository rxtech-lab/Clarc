import RxCodeCore
import SwiftUI

struct CloudAgentSchedulesView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var schedules: [CloudAgentScheduleRecord] = []
    @State private var loaded = false
    @State private var newSchedule = false
    @State private var selected: CloudAgentScheduleRecord?

    let agent: CloudAgentContact
    let api: CloudAgentClient

    var body: some View {
        CloudProfileSheet(title: "Schedules", action: action) {
            Group {
                if !loaded {
                    ProgressView()
                } else if schedules.isEmpty {
                    ContentUnavailableView("No schedules", systemImage: "calendar")
                } else {
                    List(schedules, id: \.id) { schedule in
                        Button {
                            selected = schedule
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                LabeledContent(schedule.title, value: schedule.enabled ? "Enabled" : "Disabled")
                                if let next = schedule.nextRunAt.flatMap(cloudScheduleDate), schedule.enabled {
                                    Text("Next run \(next.formatted(date: .abbreviated, time: .shortened))")
                                        .foregroundStyle(.secondary)
                                }
                                if let error = schedule.lastError { Text(error).foregroundStyle(.secondary) }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem {
                    Button("New Schedule", systemImage: "plus") { newSchedule = true }
                }
            }
        }
        .task { await load() }
        .sheet(isPresented: $newSchedule) {
            CloudScheduleEditor(agentID: agent.id, api: api, record: nil, onSaved: load)
        }
        .sheet(item: $selected) { record in
            CloudScheduleEditor(agentID: agent.id, api: api, record: record, onSaved: load)
        }
    }

    private func load() async {
        do { schedules = try await api.schedules(agentId: agent.id) }
        catch { if !Task.isCancelled { action.error = error.localizedDescription } }
        loaded = true
    }
}

private struct CloudScheduleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var action = CloudProfileAction()
    @State private var title: String
    @State private var prompt: String
    @State private var kind: String
    @State private var runAt: Date
    @State private var cron: String
    @State private var timeZone: String
    @State private var enabled: Bool
    @State private var confirmsDeletion = false

    let agentID: String
    let api: CloudAgentClient
    let record: CloudAgentScheduleRecord?
    let onSaved: () async -> Void

    init(agentID: String, api: CloudAgentClient, record: CloudAgentScheduleRecord?, onSaved: @escaping () async -> Void) {
        self.agentID = agentID
        self.api = api
        self.record = record
        self.onSaved = onSaved
        _title = State(initialValue: record?.title ?? "")
        _prompt = State(initialValue: record?.prompt ?? "")
        _kind = State(initialValue: record?.kind ?? "once")
        _runAt = State(initialValue: record?.nextRunAt.flatMap(cloudScheduleDate) ?? .now.addingTimeInterval(3600))
        _cron = State(initialValue: record?.cron ?? "")
        _timeZone = State(initialValue: record?.timeZone ?? TimeZone.current.identifier)
        _enabled = State(initialValue: record?.enabled ?? true)
    }

    var body: some View {
        CloudProfileSheet(title: record == nil ? "New Schedule" : "Edit Schedule", action: action) {
            Form {
                TextField("Title", text: $title)
                TextField("Prompt", text: $prompt, axis: .vertical).lineLimit(4...12)
                Picker("Repeat", selection: $kind) {
                    Text("Once").tag("once")
                    Text("Recurring (cron)").tag("cron")
                }
                .disabled(record != nil)
                if kind == "once" {
                    DatePicker("Run at", selection: $runAt)
                } else {
                    TextField("Cron expression", text: $cron, prompt: Text("0 9 * * 1-5"))
                    TextField("Time zone", text: $timeZone, prompt: Text("America/Los_Angeles"))
                }
                if record != nil {
                    Toggle("Enabled", isOn: $enabled)
                    Button("Delete Schedule…", role: .destructive) { confirmsDeletion = true }
                }
            }
            .formStyle(.grouped)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(cloudOptional(title) == nil || cloudOptional(prompt) == nil || (kind == "cron" && cloudOptional(cron) == nil))
                }
            }
        }
        .confirmationDialog("Delete this schedule?", isPresented: $confirmsDeletion) {
            Button("Delete Schedule", role: .destructive) {
                guard let record else { return }
                action.perform("Deleting schedule…") {
                    try await api.deleteSchedule(scheduleId: record.id)
                    await onSaved()
                    dismiss()
                }
            }
        }
    }

    private func save() {
        action.perform("Saving schedule…") {
            let runDate = kind == "once" ? runAt.ISO8601Format() : nil
            let expression = kind == "cron" ? cloudOptional(cron) : nil
            let zone = cloudOptional(timeZone) ?? "UTC"
            if let record {
                let previousDate = record.nextRunAt.flatMap(cloudScheduleDate)
                _ = try await api.updateSchedule(
                    scheduleId: record.id, title: title, prompt: prompt,
                    cron: expression == record.cron ? nil : expression,
                    runAt: previousDate == runAt ? nil : runDate,
                    timeZone: zone == record.timeZone ? nil : zone,
                    enabled: enabled == record.enabled ? nil : enabled
                )
            } else {
                _ = try await api.createSchedule(
                    agentId: agentID, title: title, prompt: prompt, kind: kind,
                    cron: expression, runAt: runDate, timeZone: zone
                )
            }
            await onSaved()
            dismiss()
        }
    }
}

private func cloudScheduleDate(_ value: String) -> Date? {
    let fractional = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    return (try? fractional.parse(value)) ?? (try? Date.ISO8601FormatStyle().parse(value))
}
