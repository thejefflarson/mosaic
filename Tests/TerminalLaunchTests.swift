import Foundation
import Testing
@testable import Mosaic

@MainActor
struct TerminalLaunchTests {
    @Test func shellStartsInItsDirectoryWithARealWindowSize() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let shell = directory.appendingPathComponent("shell")
        try """
        #!/bin/sh
        set -- $(stty size)
        [ "$1" -gt 0 ] && [ "$2" -gt 0 ] && [ -f ./shell ] && echo LAUNCHED
        sleep 30
        """.write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)

        let terminal = TerminalWindowView(frame: CGRect(x: 0, y: 0, width: 800, height: 600),
                                          shell: shell.path, cwd: directory.path)
        defer { terminal.terminate() }

        let deadline = ContinuousClock.now + .seconds(10)
        while !terminal.extractScrollbackText().contains("LAUNCHED"), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(terminal.extractScrollbackText().contains("LAUNCHED"))
    }
}
