import RxAgentManagement
import SwiftUI

public struct AgentAvatarView: View {
    let avatar: any AgentAvatar
    let pose: AvatarPose
    let size: CGFloat
    let tint: Color
    let animated: Bool
    let previewFrame: Int?
    let status: Color?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase
    @State private var loaded: (Key, AvatarAsset)?

    private struct Key: Hashable {
        let agent: AgentKey
        let revision: String
        let pose: AvatarPose
    }

    public init(avatar: any AgentAvatar, activity: AvatarPose = .idle, size: CGFloat,
                tint: Color = .accentColor, animated: Bool = true, status: Color? = nil, previewFrame: Int? = nil) {
        self.avatar = avatar
        self.pose = activity
        self.size = size
        self.tint = tint
        self.animated = animated
        self.previewFrame = previewFrame
        self.status = status
    }

    public var body: some View {
        let key = Key(agent: avatar.cacheKey, revision: avatar.revision, pose: pose)
        presentation(loaded?.0 == key ? loaded?.1 : nil, animates: animated, showsStatus: true)
            .task(id: key) {
                guard loaded?.0 != key else { return }
                loaded = nil
                if let asset = try? await avatar.asset(for: pose), !Task.isCancelled {
                    loaded = (key, asset)
                }
            }
    }

    /// Render the same avatar artwork as a still, including its fallback and appearance.
    public func stillImage() async -> CGImage? {
        let asset = try? await avatar.asset(for: pose)
        return ImageRenderer(content: presentation(asset, animates: false, showsStatus: false)).cgImage
    }

    private func presentation(_ asset: AvatarAsset?, animates: Bool, showsStatus: Bool) -> some View {
        ZStack {
            Circle().fill(tint.opacity(0.15))
            if let asset {
                content(asset, animates: animates)
                    .hueRotation(.degrees(avatar.appearance.hue))
                    .saturation(avatar.appearance.saturation)
            } else {
                switch avatar.fallback {
                case .symbol(let name):
                    Image(systemName: name).font(.system(size: size * 0.44, weight: .semibold))
                case .initials(let text):
                    Text(text).font(.system(size: size * 0.32, weight: .semibold))
                }
            }
        }
        .foregroundStyle(tint)
        .frame(width: size, height: size)
        .clipShape(Circle())
        .overlay(alignment: .topTrailing) {
            if let symbol = avatar.appearance.accessory {
                Image(systemName: symbol)
                    .font(.system(size: size * 0.22))
                    .foregroundStyle(symbol == "heart.fill" ? Color.pink : Color.yellow)
                    .shadow(radius: 2)
            }
        }
        .overlay(alignment: .bottomTrailing) {
            if showsStatus && avatar.generating {
                ProgressView().controlSize(.mini).padding(3).background(.regularMaterial, in: Circle())
            } else if showsStatus, let status {
                Circle().fill(status).frame(width: max(7, size * 0.24), height: max(7, size * 0.24))
                    .overlay(Circle().stroke(.background, lineWidth: 1.5))
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func content(_ asset: AvatarAsset, animates: Bool) -> some View {
        switch asset {
        case .live2D(let rig):
            Live2DPreviewView(rig: rig, playing: animates, frame: previewFrame)
        case .portrait(let image):
            Image(decorative: image, scale: 1).resizable().scaledToFill()
        case .frames(let images, let interval):
            if !images.isEmpty {
                animation(interval, count: images.count, animates: animates) { index in
                    Image(decorative: images[index], scale: 1).resizable().scaledToFit()
                }
            }
        case let .atlas(image, columns, rows, row, count, interval):
            if (1...64).contains(columns), (1...64).contains(rows) {
                animation(interval, count: min(count, row == nil ? rows * columns : columns), animates: animates) { index in
                    let y = max(0, min(rows - 1, row ?? index / columns))
                    Image(decorative: image, scale: 1).resizable()
                        .frame(width: size * CGFloat(columns), height: size * CGFloat(rows))
                        .offset(x: -size * CGFloat(index % columns), y: -size * CGFloat(y))
                        .frame(width: size, height: size, alignment: .topLeading).clipped()
                }
            }
        }
    }

    @ViewBuilder private func animation<Frame: View>(_ duration: Double, count: Int, animates: Bool,
                                                     @ViewBuilder frame: @escaping (Int) -> Frame) -> some View {
        if let previewFrame, count > 0 {
            frame(min(count - 1, max(0, previewFrame)))
        } else if animates && !reduceMotion && phase == .active && count > 1 {
            let interval = max(0.04, duration)
            TimelineView(.periodic(from: .now, by: interval)) { tick in
                frame(Int(tick.date.timeIntervalSince1970 / interval) % count)
            }
        } else {
            frame(0)
        }
    }
}

public struct Live2DPreviewView: View {
    let rig: Live2DPreview
    let playing: Bool
    let frame: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var phase

    public init(rig: Live2DPreview, playing: Bool, frame: Int? = nil) {
        self.rig = rig
        self.playing = playing
        self.frame = frame
    }

    public var body: some View {
        if playing && !reduceMotion && phase == .active {
            TimelineView(.animation(minimumInterval: 1 / 30)) { tick in
                render(tick.date.timeIntervalSinceReferenceDate)
            }
        } else {
            render(Double(frame ?? 0) / 30)
        }
    }

    private func render(_ time: Double) -> some View {
        Canvas { context, size in
            context.withCGContext { cg in
                cg.translateBy(x: 0, y: size.height)
                cg.scaleBy(x: 1, y: -1)
                rig.draw(in: cg, rect: CGRect(origin: .zero, size: size), seconds: time)
            }
        }
    }
}

public struct AgentActionList: View {
    let agent: any AgentInterface
    let sections: [AgentSection]
    let feedback: () -> Void

    public init(_ agent: any AgentInterface,
                sections: [AgentSection] = [.agent, .workspace, .resources, .conversation, .management],
                feedback: @escaping () -> Void = {}) {
        self.agent = agent
        self.sections = sections
        self.feedback = feedback
    }

    public var body: some View {
        ForEach(sections, id: \.self) { section in
            let actions = agent.actions(in: section)
            if !actions.isEmpty {
                Section {
                    ForEach(actions) { action in
                        Button(role: section == .management ? .destructive : nil) {
                            feedback()
                            agent.perform(action)
                        } label: {
                            Label(LocalizedStringKey(action.presentation.title), systemImage: action.presentation.symbol)
                        }
                        .disabled(!agent.enabled(action))
                        .accessibilityIdentifier("agent-\(action.rawValue)")
                    }
                }
            }
        }
    }
}

public struct AgentEditAvatar: View {
    let agent: any AgentInterface
    let size: CGFloat
    let pose: AvatarPose
    let tint: Color
    let status: Color?
    let animated: Bool

    public init(_ agent: any AgentInterface, size: CGFloat, pose: AvatarPose = .idle,
                tint: Color = .accentColor, status: Color? = nil, animated: Bool = true) {
        self.agent = agent
        self.size = size
        self.pose = pose
        self.tint = tint
        self.status = status
        self.animated = animated
    }

    public var body: some View {
        if agent.enabled(.editAgent) {
            Button(action: agent.editAgent) { face }
                .buttonStyle(.plain)
                .help("Edit Agent")
                .accessibilityLabel("Edit \(agent.name)")
                .accessibilityIdentifier("agent-edit-avatar-\(agent.id.id)")
        } else {
            face
        }
    }

    private var face: some View {
        AgentAvatarView(avatar: agent.avatar, activity: pose, size: size, tint: tint, animated: animated, status: status)
            .contentShape(Circle())
    }
}
