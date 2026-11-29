import Darwin
import os

/// Process-wide resource limit adjustments applied once at launch.
enum ProcessResourceLimits {
    private static let logger = Logger(subsystem: "com.claudework", category: "ResourceLimits")

    /// Target soft limit for open file descriptors. `OPEN_MAX` (10240) is the
    /// largest value `setrlimit(RLIMIT_NOFILE)` accepts on macOS.
    static let desiredOpenFileLimit: rlim_t = rlim_t(OPEN_MAX)

    /// Raise the soft `RLIMIT_NOFILE` limit.
    ///
    /// GUI apps inherit launchd's default soft limit of 256 descriptors. RxCode
    /// already uses ~80 at idle (sockets, listeners, watchers, caches), and each
    /// agent process, git call, MCP bridge, and network connection adds more. Once
    /// the limit is reached every `open`, `pipe`, and `socket` call fails with
    /// EMFILE: git status stops working, files can't be read, and new agent
    /// processes can't be spawned, while already-running ones keep working.
    /// Child processes inherit the raised limit, which also helps the agent CLIs.
    @discardableResult
    static func raiseOpenFileLimit(to desired: rlim_t = desiredOpenFileLimit) -> rlim_t? {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            logger.error("getrlimit(RLIMIT_NOFILE) failed errno=\(errno)")
            return nil
        }
        let target = min(desired, limit.rlim_max)
        guard limit.rlim_cur < target else { return limit.rlim_cur }
        let previous = limit.rlim_cur
        limit.rlim_cur = target
        guard setrlimit(RLIMIT_NOFILE, &limit) == 0 else {
            logger.error("setrlimit(RLIMIT_NOFILE, \(target)) failed errno=\(errno)")
            return previous
        }
        logger.info("Raised open file limit \(previous) -> \(target)")
        return target
    }
}
