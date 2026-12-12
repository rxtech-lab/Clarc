import RxCodeCore
import SwiftUI

/// Suggestions stay in the conversation so the editor keeps keyboard focus.
public struct AgentMentionMenu: View {
    let matches: [CloudMentionOption]
    let highlighted: Int?
    let onSelect: (CloudMentionOption) -> Void

    #if os(macOS)
    private let rowHeight: CGFloat = 34
    #else
    @ScaledMetric(relativeTo: .subheadline) private var rowHeight: CGFloat = 46
    #endif

    public init(matches: [CloudMentionOption], highlighted: Int? = nil,
                onSelect: @escaping (CloudMentionOption) -> Void) {
        self.matches = matches
        self.highlighted = highlighted
        self.onSelect = onSelect
    }

    public var body: some View {
        if !matches.isEmpty {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, option in
                            Button { onSelect(option) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: option.icon).accessibilityHidden(true)
                                    Text(option.label).fontWeight(.medium)
                                    Text(verbatim: option.detail)
                                        .font(.subheadline)
                                        .foregroundStyle(Color.primary.opacity(0.6))
                                    Spacer(minLength: 0)
                                }
                                .lineLimit(1)
                                .padding(.horizontal, 12)
                                .frame(height: rowHeight)
                                .contentShape(Rectangle())
                                .background(index == highlighted ? Color.accentColor.opacity(0.16) : .clear,
                                            in: .rect(cornerRadius: 8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.label)
                            .accessibilityValue(option.detail)
                            .accessibilityIdentifier("mention-" + option.id)
                            .id(index)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .onChange(of: highlighted) { _, index in
                    if let index { proxy.scrollTo(index) }
                }
            }
            .frame(maxHeight: CGFloat(min(matches.count, 5)) * rowHeight)
            .padding(5)
            .background(.background, in: .rect(cornerRadius: 13))
            .overlay { RoundedRectangle(cornerRadius: 13).strokeBorder(.secondary.opacity(0.25), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.14), radius: 10, y: 3)
            .accessibilityIdentifier("agent-mention-menu")
        }
    }
}

private extension CloudMentionOption {
    var icon: String {
        switch self {
        case .agent: "person.crop.circle"
        case .project: "cloud"
        }
    }

    var label: String {
        switch self {
        case .agent(let member): member.name
        case .project(let project): project.name
        }
    }

    var detail: String {
        switch self {
        case .agent(let member): "@" + member.mentionHandle
        case .project(let project): project.detail ?? "Flowcy"
        }
    }
}

/// Changing the active account or query cancels the previous search and hides its rows immediately.
public struct CloudMentionSearch: Hashable, Sendable {
    public let accountID: String
    public let query: String

    public init?(accountID: String?, mention: CloudAgentMention?) {
        guard let accountID, let mention else { return nil }
        self.accountID = accountID
        query = mention.token.query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public struct Results {
        private let request: CloudMentionSearch
        private let candidates: [ProjectMentionCandidate]

        public init(_ request: CloudMentionSearch, _ candidates: [ProjectMentionCandidate]) {
            self.request = request
            self.candidates = candidates
        }

        public func matches(_ current: CloudMentionSearch?) -> [ProjectMentionCandidate] {
            request == current ? candidates : []
        }
    }
}
