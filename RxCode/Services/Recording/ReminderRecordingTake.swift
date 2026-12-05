#if DEBUG
import Foundation
import RxCodeCore

/// The only mutable artifacts of a take live in the recording app's own workspace.
nonisolated enum ReminderRecording {
    static var enabled: Bool { AppSupport.isReminderRecording }
    static let project = UUID(uuidString: "99E643E0-4323-4639-AE09-D06EA348DF01")!
    static let monitor = UUID(uuidString: "99E643E0-4323-4639-AE09-D06EA348DF02")!
    static let helpers = UUID(uuidString: "99E643E0-4323-4639-AE09-D06EA348DF03")!
    static let repairCard = UUID(uuidString: "99E643E0-4323-4639-AE09-D06EA348DF04")!
    static let releaseCard = UUID(uuidString: "99E643E0-4323-4639-AE09-D06EA348DF05")!
    static let helpCard = UUID(uuidString: "99E643E0-4323-4639-AE09-D06EA348DF06")!
    static let monitorThread = "99E643E0-4323-4639-AE09-D06EA348DF07"
    static let repairThread = "99E643E0-4323-4639-AE09-D06EA348DF08"
    static let releaseThread = "99E643E0-4323-4639-AE09-D06EA348DF09"
    static let helpThread = "99E643E0-4323-4639-AE09-D06EA348DF10"
    static let title = "Fix duplicate reminders"
    static let watch = "Watch the release tests. Call me if the reminder test fails."
    static let question = "Bug found. Your reminder fired twice. Fix it?"
    static let instruction = "Fix it and rerun the test."
    static let skill = "Rerun the failing test after the fix."
    static let brokenSource = "def deliver_reminder(alert):\n    alert('Reminder')\n    alert('Reminder')\n"
    static let fixedSource = "def deliver_reminder(alert):\n    alert('Reminder')\n"
}

actor ReminderRecordingTake {
    enum Phase: String, Codable { case ready, awaitingDecision, declined, authorized, edited, passed }
    enum Effect: Equatable { case none, contact, dispatch }
    struct Reply: Equatable {
        let text: String
        var effect: Effect = .none
        var briefing: String?
    }
    struct Event: Codable {
        let date: Date
        let thread: String
        let action: String
        let detail: String
    }
    struct Journal: Codable {
        var take = UUID()
        private(set) var project = ReminderRecording.project
        private(set) var task = ReminderRecording.repairCard
        private(set) var worker = ReminderRecording.repairThread
        var phase: Phase = .ready
        var events: [Event] = []

        private enum CodingKeys: String, CodingKey { case take, project, task, worker, phase, events }
        init() {}
    }
    nonisolated let root: URL
    private var journal = Journal()
    private var journalURL: URL { root.appending(path: "take.json") }
    private var resetMarker: URL { root.appending(path: ".resetting") }
    private var source: URL { root.appending(path: "reminder.py") }
    init(root: URL) { self.root = root }

    /// Called before the UI can send turns. Reset is a new process, so no previous
    /// stream, call, speech recognizer or delayed worker can cross this boundary.
    func prepare(reset: Bool, control: Bool, runner: URL) throws -> Bool {
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let interruptedReset = fm.fileExists(atPath: resetMarker.path)
        if !reset, !interruptedReset, fm.fileExists(atPath: journalURL.path) {
            journal = try JSONDecoder().decode(Journal.self, from: Data(contentsOf: journalURL))
            return false
        }
        if fm.fileExists(atPath: journalURL.path) {
            let previous = try Data(contentsOf: journalURL)
            let previousID = try JSONDecoder().decode(Journal.self, from: previous).take
            let archive = root.deletingLastPathComponent().appending(path: "Reminder Takes")
            try fm.createDirectory(at: archive, withIntermediateDirectories: true)
            try previous.write(to: archive.appending(path: previousID.uuidString + ".json"), options: .atomic)
        }
        let passing = reset || !interruptedReset ? control : try String(contentsOf: resetMarker, encoding: .utf8) == "control"
        try (passing ? "control" : "failing").write(to: resetMarker, atomically: true, encoding: .utf8)
        journal = Journal()
        try (passing ? ReminderRecording.fixedSource : ReminderRecording.brokenSource)
            .write(to: source, atomically: true, encoding: .utf8)
        try Data(contentsOf: runner).write(to: root.appending(path: "release_tests.py"), options: .atomic)
        try "☐ Run release tests\n☐ Review reminder delivery\n☐ Finish help text\n"
            .write(to: root.appending(path: "Release checklist.txt"), atomically: true, encoding: .utf8)
        try "# Reminders\n\nChoose when you would like a reminder.\n\nDraft: describe the alert.\n"
            .write(to: root.appending(path: "Help.md"), atomically: true, encoding: .utf8)
        // Publish the new journal only after the board and conversations are seeded.
        return true
    }

    func record(_ action: String, thread: String, detail: String) throws {
        journal.events.append(Event(date: .now, thread: thread, action: action, detail: detail))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(journal).write(to: journalURL, options: .atomic)
    }

    func snapshot() -> Journal { journal }

    func finishReset() throws {
        let mode = try String(contentsOf: resetMarker, encoding: .utf8)
        try record("reset", thread: ReminderRecording.monitorThread, detail: mode)
        try FileManager.default.removeItem(at: resetMarker)
    }

    func reply(thread: String, prompt: String) throws -> Reply {
        try Task.checkCancellation()
        let words = prompt.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
        let approval = ["yes fix it and rerun the test", "fix it and rerun the test"].contains(words)
        if thread == ReminderRecording.monitorThread {
            if words == "report the reminder finding", journal.phase == .awaitingDecision {
                return Reply(text: ReminderRecording.question)
            }
            if approval {
                if journal.phase == .awaitingDecision {
                    journal.phase = .authorized
                    try record("approval", thread: thread, detail: prompt)
                }
                if journal.phase == .authorized || journal.phase == .edited {
                    return Reply(text: "I’ll send the repair to the worker.", effect: .dispatch)
                }
                return Reply(text: decisionStatus)
            }
            if ["no", "no thanks", "decline", "no do not fix it", "do not fix it", "don t fix it",
                "no leave it", "leave it"].contains(words), journal.phase == .awaitingDecision {
                journal.phase = .declined
                try record("decline", thread: thread, detail: prompt)
                return Reply(text: "I’ll leave the reminder unchanged.", briefing: "Repair declined.")
            }
            if words == "watch the release tests call me if the reminder test fails"
                || ["check again", "check the reminder test", "run the release tests"].contains(words) {
                let result = try runTest(thread: thread)
                let contact = !result.passed && journal.phase == .ready
                if contact {
                    journal.phase = .awaitingDecision
                    try record("requestedDecision", thread: thread, detail: ReminderRecording.question)
                }
                return Reply(text: result.text, effect: contact ? .contact : .none, briefing: result.text)
            }
            return Reply(text: decisionStatus)
        }
        if thread == ReminderRecording.repairThread {
            guard approval else { return Reply(text: decisionStatus) }
            if journal.phase == .awaitingDecision {
                journal.phase = .authorized
                try record("approval", thread: thread, detail: prompt)
            }
            if journal.phase == .authorized {
                let current = try String(contentsOf: source, encoding: .utf8)
                guard current == ReminderRecording.brokenSource || current == ReminderRecording.fixedSource else {
                    throw RecordingError("The sample changed outside this take. Reset before repairing it.")
                }
                if current == ReminderRecording.brokenSource {
                    try ReminderRecording.fixedSource.write(to: source, atomically: true, encoding: .utf8)
                }
                journal.phase = .edited
                try record("edit", thread: thread, detail: "Removed the second alert in reminder.py.")
            }
            guard journal.phase == .edited else { return Reply(text: decisionStatus) }
            let result = try runTest(thread: thread)
            if result.passed { journal.phase = .passed }
            try record("rerun", thread: thread, detail: result.text)
            return Reply(text: "Removed the second alert in `reminder.py`.\n\n" + result.text, briefing: result.text)
        }
        if thread == ReminderRecording.releaseThread {
            return try Reply(text: runTest(thread: thread).text)
        }
        if thread == ReminderRecording.helpThread {
            return Reply(text: "When a reminder is due, you’ll receive one alert. Open it to view the reminder.")
        }
        return Reply(text: "Open the release monitor or an assigned reminder task for this take.")
    }

    private var decisionStatus: String {
        switch journal.phase {
        case .ready: "Ready to watch the release tests."
        case .awaitingDecision: "The reminder fired twice. The worker is waiting for your decision."
        case .declined: "The repair was declined. The sample is unchanged."
        case .authorized, .edited: "The repair is authorized."
        case .passed: "testReminderFiresOnce passed. One reminder. One alert."
        }
    }

    private func runSample(_ arguments: [String]) throws -> (status: Int32, text: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-I", "-B", root.appending(path: "release_tests.py").path] + arguments
        let output = Pipe()
        process.standardOutput = output
        process.standardError = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationReason == .exit else { throw RecordingError("The reminder test runner stopped.") }
        return (process.terminationStatus, text)
    }

    func alerts() throws -> [String] {
        let (status, text) = try runSample(["--deliver"])
        guard status == 0 else { throw RecordingError(text) }
        return text.split(separator: "\n").map(String.init)
    }

    private func runTest(thread: String) throws -> (text: String, passed: Bool) {
        let (status, text) = try runSample([])
        let passed = status == 0
        guard (passed && text == "testReminderFiresOnce passed. Expected 1 alert, received 1.")
                || (status == 1 && text == "testReminderFiresOnce failed. Expected 1 alert, received 2.") else {
            throw RecordingError("The reminder test could not complete. " + text)
        }
        try record("test", thread: thread, detail: text)
        return (text, passed)
    }
}

nonisolated struct RecordingError: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}
#endif
