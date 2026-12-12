import SwiftUI

/// A rounded bubble with an optional messaging-app tail at the bottom corner
/// on the sender's side. The body always leaves `tailWidth` free on that side.
nonisolated struct AgentBubbleShape: InsettableShape {
    var isOutgoing: Bool
    var hasTail: Bool
    var inset: CGFloat = 0

    func inset(by amount: CGFloat) -> AgentBubbleShape {
        var copy = self
        copy.inset += amount
        return copy
    }

    func path(in rect: CGRect) -> Path {
        let rect = rect.insetBy(dx: inset, dy: inset)
        // Drawn for the trailing (outgoing) side, then mirrored for incoming.
        let path = trailingPath(width: rect.width, height: rect.height)
        var transform = CGAffineTransform(translationX: rect.minX, y: rect.minY)
        if !isOutgoing {
            transform = transform.translatedBy(x: rect.width, y: 0).scaledBy(x: -1, y: 1)
        }
        return path.applying(transform)
    }

    private func trailingPath(width: CGFloat, height: CGFloat) -> Path {
        let tail = AgentBubbleMetrics.tailWidth
        let body = max(0, width - tail)
        let radius = min(AgentBubbleMetrics.cornerRadius, height / 2, body / 2)
        guard hasTail, height >= 24 else {
            return Path(roundedRect: CGRect(x: 0, y: 0, width: body, height: height), cornerRadius: radius, style: .continuous)
        }
        var p = Path()
        p.move(to: CGPoint(x: radius, y: 0))
        p.addLine(to: CGPoint(x: body - radius, y: 0))
        p.addQuadCurve(to: CGPoint(x: body, y: radius), control: CGPoint(x: body, y: 0))
        // Down the trailing edge to where the tail starts curving out.
        p.addLine(to: CGPoint(x: body, y: max(radius, height - 10)))
        p.addCurve(
            to: CGPoint(x: width, y: height),
            control1: CGPoint(x: body, y: height - 3),
            control2: CGPoint(x: width - 1, y: height)
        )
        // Back under the tail into the bottom edge.
        p.addCurve(
            to: CGPoint(x: body - 7, y: height - 3),
            control1: CGPoint(x: width - 4, y: height + 0.5),
            control2: CGPoint(x: body - 3, y: height - 1)
        )
        p.addCurve(
            to: CGPoint(x: body - radius - 4, y: height),
            control1: CGPoint(x: body - 11, y: height),
            control2: CGPoint(x: body - radius, y: height)
        )
        p.addLine(to: CGPoint(x: radius, y: height))
        p.addQuadCurve(to: CGPoint(x: 0, y: height - radius), control: CGPoint(x: 0, y: height))
        p.addLine(to: CGPoint(x: 0, y: radius))
        p.addQuadCurve(to: CGPoint(x: radius, y: 0), control: CGPoint(x: 0, y: 0))
        p.closeSubpath()
        return p
    }
}
