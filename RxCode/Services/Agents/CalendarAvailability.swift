import EventKit
import Foundation
import RxCodeCore
import os

/// Whether the user can take a call now. Carries no event details.
enum CallAvailability: Equatable, Sendable {
    case free
    /// In a meeting, until then if the calendar says.
    case busy(until: Date?)
    /// No calendar access, or the calendar couldn't be read.
    case unknown
}

/// Reads availability at the moment a call is authorized.
@MainActor
protocol CalendarAvailabilityChecking: AnyObject {
    func current(at date: Date) async -> CallAvailability
}

/// One calendar entry, reduced to what decides availability.
nonisolated struct CalendarBusyEntry: Sendable {
    var start: Date
    var end: Date
    var isAllDay = false
    var isMarkedFree = false
    var isCanceled = false
    var isDeclined = false

    var blocksCalls: Bool { !isAllDay && !isMarkedFree && !isCanceled && !isDeclined }

    /// Busy when a blocking entry covers `date`. Entries that follow without a gap
    /// extend the busy period.
    static func availability(of entries: [CalendarBusyEntry], at date: Date) -> CallAvailability {
        let blocking = entries.filter { $0.blocksCalls && $0.end > date }.sorted { $0.start < $1.start }
        var end: Date?
        for entry in blocking {
            guard entry.start <= (end ?? date) else { break }
            end = max(end ?? entry.end, entry.end)
        }
        return end.map { .busy(until: $0) } ?? .free
    }
}

/// Calendars synced to this Mac.
@MainActor
@Observable
final class MacCalendarAvailability: CalendarAvailabilityChecking {
    static let shared = MacCalendarAvailability()

    private(set) var status = EKEventStore.authorizationStatus(for: .event)
    @ObservationIgnored private var store = EKEventStore()

    var hasAccess: Bool { status == .fullAccess }

    func refreshStatus() { status = EKEventStore.authorizationStatus(for: .event) }

    /// Asks macOS once. After a refusal only System Settings can change it.
    func requestAccess() async {
        refreshStatus()
        guard status == .notDetermined, !AppSupport.isTestProcess else { return }
        _ = try? await store.requestFullAccessToEvents()
        // A store made before access was granted keeps returning nothing.
        store = EKEventStore()
        refreshStatus()
    }

    func current(at date: Date) async -> CallAvailability {
        refreshStatus()
        guard hasAccess, !AppSupport.isTestProcess else { return .unknown }
        guard !store.calendars(for: .event).isEmpty else { return .unknown }
        return await Self.read(at: date)
    }

    /// Its own store, so a calendar changed a moment ago is read fresh and the
    /// lookup stays off the main thread.
    @concurrent
    private static func read(at date: Date) async -> CallAvailability {
        let store = EKEventStore()
        // Wide enough for an event that started yesterday and meetings back to back.
        let predicate = store.predicateForEvents(withStart: date.addingTimeInterval(-60), end: date.addingTimeInterval(24 * 3600), calendars: nil)
        return CalendarBusyEntry.availability(of: store.events(matching: predicate).map { event in
            CalendarBusyEntry(
                start: event.startDate, end: event.endDate, isAllDay: event.isAllDay, isMarkedFree: event.availability == .free,
                isCanceled: event.status == .canceled,
                isDeclined: event.attendees?.first { $0.isCurrentUser }?.participantStatus == .declined
            )
        }, at: date)
    }
}
