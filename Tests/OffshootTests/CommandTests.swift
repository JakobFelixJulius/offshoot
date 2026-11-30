import Foundation
import Testing

@testable import Offshoot

struct CommandTests {
    let shell = URL(fileURLWithPath: "/bin/sh")
    let directory = FileManager.default.temporaryDirectory

    @Test func capturesOutputErrorAndStatus() async {
        let result = await Command.run(shell, ["-c", "echo out; echo err >&2; exit 3"], in: directory)
        #expect(result.status == 3)
        #expect(result.output == "out\n")
        #expect(result.error == "err")
    }

    /// Refreshing many repositories at once runs hundreds of commands. Each one used to park a
    /// thread, which exhausted the thread pool and left the menu showing "Fetching…" for good.
    @Test(.timeLimit(.minutes(1))) func manyCommandsAtOnceAllFinish() async {
        let count = 300
        let finished = await withTaskGroup(of: Bool.self) { group in
            for index in 0..<count {
                group.addTask {
                    let result = await Command.run(self.shell, ["-c", "echo \(index); echo e >&2"], in: self.directory)
                    return result.ok && result.output == "\(index)\n" && result.error == "e"
                }
            }
            var finished = 0
            for await ok in group where ok { finished += 1 }
            return finished
        }
        #expect(finished == count)
    }

    /// A background child (an ssh connection kept alive by ControlPersist) can hold the output
    /// open long after the command itself exits.
    @Test func outputHeldOpenByChildDoesNotBlock() async {
        let start = Date.now
        let result = await Command.run(shell, ["-c", "echo done; sleep 20 &"], in: directory)
        #expect(result.ok)
        #expect(result.output == "done\n")
        #expect(Date.now.timeIntervalSince(start) < Command.outputGrace + 5)
    }

    @Test func timeoutStopsTheCommand() async {
        let start = Date.now
        let result = await Command.run(URL(fileURLWithPath: "/bin/sleep"), ["20"], in: directory, timeout: 1)
        #expect(!result.ok)
        #expect(result.message == "Timed out after 1 seconds")
        #expect(Date.now.timeIntervalSince(start) < 5)
    }

    @Test func commandIgnoringTerminateIsKilled() async {
        let start = Date.now
        let ignoresTerminate = "trap '' TERM; while :; do sleep 1; done"
        let result = await Command.run(shell, ["-c", ignoresTerminate], in: directory, timeout: 1)
        #expect(!result.ok)
        #expect(result.message == "Timed out after 1 seconds")
        #expect(Date.now.timeIntervalSince(start) < 1 + Command.killDelay + Command.outputGrace + 3)
    }

    @Test func missingExecutableFails() async {
        let result = await Command.run(URL(fileURLWithPath: "/nonexistent/tool"), [], in: directory)
        #expect(result.status == -1)
        #expect(!result.message.isEmpty)
    }
}
