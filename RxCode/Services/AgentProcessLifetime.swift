import Darwin
@preconcurrency import Dispatch
import Foundation

/// The stdio transports cannot reconnect after RxCode exits. Keep an independent
/// reader on a private pipe so even SIGKILL of the app stops the old agent.
nonisolated enum AgentProcessLifetime {
    static func run(_ process: Process) throws {
        try process.run()
        do {
            try watch(child: process.processIdentifier)
        } catch {
            if process.isRunning { process.terminate() }
            throw error
        }
    }

    @discardableResult
    static func watch(child pid: pid_t) throws -> Process? {
        guard pid > 1, pid != getpid() else { throw POSIXError(.EINVAL) }
        var child = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &child, size) == size else {
            // A short-lived probe may already have exited and been reaped.
            if kill(pid, 0) == -1, errno == ESRCH { return nil }
            throw POSIXError(.ESRCH)
        }
        guard child.pbi_ppid == UInt32(getpid()) else { throw POSIXError(.ECHILD) }

        let lifetime = Pipe()
        let writer = lifetime.fileHandleForWriting
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else { throw POSIXError(.EIO) }
        let watcher = Process()
        watcher.executableURL = URL(fileURLWithPath: "/bin/sh")
        watcher.environment = ["LC_ALL": "C", "TZ": "UTC", "PATH": "/usr/bin:/bin"]
        watcher.standardInput = lifetime
        watcher.standardOutput = FileHandle.nullDevice
        watcher.standardError = FileHandle.nullDevice
        // An agent may be a launcher (e.g. npx). Signal its group only if it
        // leads that group. Check the start time again to reject a reused PID.
        watcher.arguments = ["-c", """
        child=$1
        group=$2
        read -r _ && exit 0
        started=$(/bin/date -r "$3" '+%a %b %e %T %Y') || exit 0
        current=$(/bin/ps -p "$child" -o pgid=,lstart=) || exit 0
        # Normalize padding in the process group and day of month.
        set -- $group $started
        identity="$*"
        set -- $current
        [ "$*" = "$identity" ] || exit 0
        if [ "$group" = "$child" ]; then
            kill -KILL -- "-$child"
        else
            kill -KILL "$child"
        fi
        """, "rxcode-agent-watch", String(pid), String(child.pbi_pgid), String(child.pbi_start_tvsec)]

        // Follow the process, not a single turn. Codex and ACP can pool it.
        // Disarm on normal exit without replacing the provider's termination handler.
        let exit = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
        exit.setEventHandler {
            try? writer.write(contentsOf: Data([0x0A]))
            try? writer.close()
        }
        watcher.terminationHandler = { _ in exit.cancel() }
        exit.activate()
        do {
            try watcher.run()
        } catch {
            exit.cancel()
            throw error
        }
        return watcher
    }
}
