import Foundation
@testable import RxCode

@MainActor
final class ManualHookClock: AgentHookClock {
    private(set) var now: Duration = .zero
    private var timers: [UUID: (deadline: Duration, action: @MainActor () -> Void)] = [:]
    var pendingTimers: Int { timers.count }

    func schedule(at deadline: Duration, _ action: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let id = UUID()
        timers[id] = (deadline, action)
        return { [weak self] in self?.timers[id] = nil }
    }

    func advance(by duration: Duration) {
        let end = now + duration
        while let next = timers.filter({ $0.value.deadline <= end }).min(by: { $0.value.deadline < $1.value.deadline }) {
            now = max(now, next.value.deadline)
            timers[next.key] = nil
            next.value.action()
        }
        now = end
    }
}
