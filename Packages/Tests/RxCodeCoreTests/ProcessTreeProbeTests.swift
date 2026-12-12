#if os(macOS)
import Foundation
import Testing
@testable import RxCodeCore

/// Regression: Claude stream descendant tracking used to spawn `ps -Ao pid,ppid`
/// and wait for it to exit before reading its pipe. On machines with ~5k+
/// processes the output exceeded the 64 KB pipe buffer, so `ps` and RxCode
/// waited on each other forever, parking one concurrency thread per stream.
/// The process table is now read in-process through libproc.
struct ProcessTreeProbeTests {
    @Test func childrenMapIncludesSpawnedChild() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["5"]
        try child.run()
        defer { child.terminate() }

        let map = ProcessTreeProbe.buildProcessChildrenMap()
        #expect(map[getpid()]?.contains(child.processIdentifier) == true)
    }
}
#endif
