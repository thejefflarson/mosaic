import AppKit
import Darwin
import Testing
@testable import Mosaic

@Suite(.serialized)
struct AppLaunchTests {
    private func softLimit() -> rlim_t {
        var limit = rlimit()
        getrlimit(RLIMIT_NOFILE, &limit)
        return limit.rlim_cur
    }

    @Test func launchRaisesTheOpenFileLimit() {
        #expect(softLimit() >= OpenFileLimit.target)
    }

    @Test func raiseLiftsTheLaunchdDefault() {
        var original = rlimit()
        getrlimit(RLIMIT_NOFILE, &original)
        defer { setrlimit(RLIMIT_NOFILE, &original) }

        // Above launchd's 256 so suites running in parallel keep working meanwhile.
        var lowered = original
        lowered.rlim_cur = 1024
        #expect(setrlimit(RLIMIT_NOFILE, &lowered) == 0)
        #expect(OpenFileLimit.raise())
        #expect(softLimit() == OpenFileLimit.target)
    }

    @Test func opensMoreFilesThanTheLaunchdDefaultAllows() {
        let descriptors = (0..<512).map { _ in open("/dev/null", O_RDONLY | O_CLOEXEC) }
        defer { for fd in descriptors where fd >= 0 { close(fd) } }
        #expect(descriptors.allSatisfy { $0 >= 0 })
    }

    @MainActor
    @Test func testHostLeavesTheUsersWorkspaceClosed() throws {
        let delegate = try #require(NSApplication.shared.delegate as? AppDelegate)
        #expect(delegate.canvasViewController == nil)
    }
}
