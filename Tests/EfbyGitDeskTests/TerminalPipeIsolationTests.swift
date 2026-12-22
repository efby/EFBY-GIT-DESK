import Foundation
import Testing
@testable import EfbyGitDeskInfrastructure

@MainActor struct TerminalPipeIsolationTests {
    @Test func openingTerminalCannotKeepAnotherJobsPipesAlive() async throws {
        // Pause between pipe creation and launch, exactly when the PTY can fork.
        let job = try ProcessJob(executable: "/bin/sh", arguments: ["-c", "printf 'two commits'; printf 'ready' >&2"],
                             directory: NSTemporaryDirectory(), input: nil, environment: [:],
                             limit: 1024, timeout: 10)
        let terminal = PTYTerminal(shell: "/bin/sh", login: false)
        try terminal.start(directory: NSTemporaryDirectory(), columns: 80, rows: 24)
        defer { terminal.close() }
        let result = try await Task.detached { try job.run() }.value
        #expect(terminal.running)
        #expect(result.status == 0)
        #expect(result.output == Data("two commits".utf8))
        #expect(result.error == Data("ready".utf8))
        #expect(!result.truncated)
        #expect(!result.drainTimedOut)
    }
}
