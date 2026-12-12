import RxCodeCore
import SwiftUI

/// Only a successful inline view from the turn that wrote this version belongs in the document.
public struct PlanExplanation: Identifiable, Equatable, Sendable {
    public let id: String
    public let title: String?
    public let spec: JSONUISpec

    public init?(_ call: ToolCall) {
        guard !call.isError, JSONUITool.matches(call) else { return nil }
        let payload = JSONUITool.payload(from: call.input)
        guard payload.presentation == .inline, let spec = payload.spec, spec.issues.isEmpty else { return nil }
        id = call.id
        title = payload.title
        self.spec = spec
    }
}

public struct PlanExplanationCard: View {
    private let explanation: PlanExplanation
    @State private var expanded = true

    public init(_ explanation: PlanExplanation) {
        self.explanation = explanation
    }

    public var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            JSONUIRenderer(spec: explanation.spec)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 10)
        } label: {
            Label(explanation.title ?? String(localized: "Plan overview", bundle: .module),
                  systemImage: "rectangle.3.group")
                .font(.headline)
                .foregroundStyle(ClaudeTheme.textPrimary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .tint(ClaudeTheme.accent)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(ClaudeTheme.surfacePrimary, in: .rect(cornerRadius: ClaudeTheme.cornerRadiusMedium))
        .overlay {
            RoundedRectangle(cornerRadius: ClaudeTheme.cornerRadiusMedium)
                .strokeBorder(ClaudeTheme.border, lineWidth: BubbleStyle.borderWidth)
        }
        .accessibilityIdentifier("plan-explanation-\(explanation.id)")
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: expanded)
        #endif
    }
}
