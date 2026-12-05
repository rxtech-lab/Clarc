import Foundation

enum WorkspaceExtension {
    static func runTest(_ input: String) -> String {
        switch input.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "testReminderFiresOnce passed. Expected 1 alert, received 1.":
            return "Reminder review · One alert delivered."
        case "testReminderFiresOnce failed. Expected 1 alert, received 2.":
            return "Reminder review · Duplicate alert. Review the repair thread."
        default:
            return "Paste the output of testReminderFiresOnce to review this release."
        }
    }
}
