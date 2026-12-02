import Foundation
import os
import RxCodeCore

extension AppState {
    func runProfiles(for projectId: UUID) -> [RunProfile] {
        runProfilesByProject[projectId] ?? []
    }

    /// Load this project's run profiles from disk if we haven't already.
    /// No-op if already loaded.
    func ensureRunProfilesLoaded(for projectId: UUID) async {
        if runProfilesByProject[projectId] != nil { return }
        let loaded = await persistence.loadRunProfiles(projectId: projectId)
        runProfilesByProject[projectId] = loaded
    }

    /// Replace the in-memory list and persist atomically.
    func setRunProfiles(_ profiles: [RunProfile], for projectId: UUID) {
        runProfilesByProject[projectId] = profiles
        logger.info("[MobileSync] desktop run profiles changed project=\(projectId.uuidString, privacy: .public) count=\(profiles.count, privacy: .public)")
        scheduleMobileSnapshotBroadcast()
        Task { [persistence] in
            do {
                try await persistence.saveRunProfiles(profiles, projectId: projectId)
                logger.info("[MobileSync] persisted run profiles project=\(projectId.uuidString, privacy: .public) count=\(profiles.count, privacy: .public)")
            } catch {
                logger.error("Failed to save run profiles: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}
