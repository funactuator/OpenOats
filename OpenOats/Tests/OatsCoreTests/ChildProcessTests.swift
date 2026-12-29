import Foundation
import OatsCore
import Testing

@Suite struct ChildProcessTests {
    private func shell(_ script: String) -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        return process
    }

    @Test func aChildThatFinishesIsLeftAlone() async {
        #expect(await shell("exit 0").runToEnd(atMost: 20))
    }

    @Test func aChildThatHangsIsEnded() async {
        let start = Date()
        #expect(await !shell("exec sleep 30").runToEnd(atMost: 0.3))
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func aChildThatDoesNotListenIsKilled() async {
        let start = Date()
        #expect(await !shell("trap '' TERM; while :; do sleep 0.1; done").runToEnd(atMost: 0.3, grace: 0.3))
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func aChildThatCannotRunReturns() async {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/nowhere/oats")
        #expect(await !process.runToEnd(atMost: 1))
    }

    @Test func theCleanUpGetsMoreTimeForALongerCall() {
        #expect(CleanAudio.timeLimit(for: 0) == 600)
        #expect(CleanAudio.timeLimit(for: 3600) == 600 + 3 * 3600)
    }
}
