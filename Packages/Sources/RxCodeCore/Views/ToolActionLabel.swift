import SwiftUI

/// Displays an action immediately, then refines external tool names on device.
public struct ToolActionLabel<Content: View>: View {
    private let identifier: String
    private let systemLabel: String?
    private let command: String?
    private let content: (String) -> Content
    @State private var generated: (key: String, label: String)?

    public init(_ identifier: String, @ViewBuilder content: @escaping (String) -> Content) {
        self.identifier = identifier
        self.systemLabel = ToolActionName.systemLabel(for: identifier)
        self.command = nil
        self.content = content
    }

    public init(_ call: ToolCall, @ViewBuilder content: @escaping (String) -> Content) {
        identifier = call.actionNameIdentifier
        command = call.activityShellCommand
        systemLabel = call.namedTodoActionLabel
            ?? ComputerUsePresentation.actionLabel(name: call.name, input: call.input)
            ?? ToolActionName.systemLabel(for: call)
        self.content = content
    }

    public var body: some View {
        if let command {
            let key = "command " + command
            content(label(for: key) ?? ToolActionName.commandFallbackLabel(for: command))
                .task(id: key) {
                    guard let label = await ToolNameHumanizer.shared.label(forCommand: command),
                          !Task.isCancelled else { return }
                    generated = (key, label)
                }
        } else if let label = systemLabel {
            content(label)
        } else {
            content(label(for: identifier) ?? ToolActionName.fallbackLabel(for: identifier))
                .task(id: identifier) {
                    guard let label = await ToolNameHumanizer.shared.label(for: identifier),
                          !Task.isCancelled else { return }
                    generated = (identifier, label)
                }
        }
    }

    private func label(for key: String) -> String? {
        generated?.key == key ? generated?.label : nil
    }
}

extension ToolActionLabel where Content == Text {
    public init(_ identifier: String) {
        self.init(identifier) { Text(verbatim: $0) }
    }

    public init(_ call: ToolCall) {
        self.init(call) { Text(verbatim: $0) }
    }
}
