import Foundation
import RxAgentSDK
import os

/// Process-wide resolver for the user's interactive login-shell `PATH`.
///
/// Every agent backend (Claude, Codex, ACP) needs the same answer: the `PATH` a
/// login shell would hand a CLI, so spawned agents find `node`, `nvm`, and
/// friends. Producing it means running `/bin/zsh -ilc`, which sources the user's
/// full profile and costs *seconds* on a machine with nvm/rbenv/gvm init — paid
/// three times over, on the launch critical path.
///
/// This actor resolves it once per process, and remembers the result in
/// `UserDefaults` so only the very first launch on a machine ever waits for the
/// shell. Later launches start from the remembered value and re-probe in the
/// background, so a changed profile is picked up without blocking anyone.
actor ShellPathResolver {
    static let shared = ShellPathResolver()

    private static let defaultsKey = "resolvedLoginShellPath"

    private let logger = Logger(subsystem: "com.claudework", category: "ShellPath")

    private var resolved: String?
    private var inFlight: Task<String?, Never>?
    private var didStartBackgroundRefresh = false
    /// Set when a probe came back empty. A shell that can't report a PATH won't
    /// start reporting one mid-session, and retrying costs a full shell startup
    /// on every agent spawn — so ask again only on an explicit `refresh()`.
    private var probeFailed = false

    /// `PATH` remembered from a previous launch, if any.
    nonisolated static var remembered: String? {
        guard let value = UserDefaults.standard.string(forKey: defaultsKey),
              !value.isEmpty
        else { return nil }
        return value
    }

    /// Best available login-shell `PATH`.
    ///
    /// Returns the remembered value immediately when there is one (refreshing it
    /// in the background); only a machine's first launch waits on the shell.
    func current() async -> String? {
        if let resolved { return resolved }
        if let remembered = Self.remembered {
            resolved = remembered
            startBackgroundRefresh()
            return remembered
        }
        guard !probeFailed else { return nil }
        return await probe()
    }

    /// Run the shell probe now, replacing the remembered value. Callers that
    /// need the freshest answer (e.g. after the user installs a CLI) use this.
    @discardableResult
    func refresh() async -> String? {
        await probe()
    }

    // MARK: - Private

    private func startBackgroundRefresh() {
        guard !didStartBackgroundRefresh else { return }
        didStartBackgroundRefresh = true
        Task.detached(priority: .utility) { [weak self] in
            await self?.refresh()
        }
    }

    /// Single-flight around the shell spawn: concurrent callers (the three
    /// backends all prewarm at launch) share one `/bin/zsh -ilc` round trip.
    private func probe() async -> String? {
        if let inFlight { return await inFlight.value }

        let task = Task<String?, Never> { await Self.readLoginShellPath() }
        inFlight = task
        let value = await task.value
        inFlight = nil

        guard let value, !value.isEmpty else {
            probeFailed = true
            logger.warning("Login shell PATH probe returned nothing; keeping the GUI PATH")
            return nil
        }
        probeFailed = false
        resolved = value
        UserDefaults.standard.set(value, forKey: Self.defaultsKey)
        logger.info("Resolved login shell PATH (entries=\(value.split(separator: ":").count))")
        return value
    }

    static func readLoginShellPath(executable: String = "/bin/zsh", timeout: Duration = .seconds(5)) async -> String? {
        // A shell profile can print a banner or leave stdout open in a background process.
        // The SDK drains the pipe up to the deadline. Cache only a fully delimited PATH.
        guard let output = try? await ShellEnvironment.shared.run(
            executable, arguments: ["-ilc", #"printf '\0%s\0' "$PATH""#], timeout: timeout
        ) else { return nil }
        let fields = output.split(separator: "\0", maxSplits: 2, omittingEmptySubsequences: false)
        guard fields.count == 3, !fields[1].isEmpty else { return nil }
        return String(fields[1])
    }
}
