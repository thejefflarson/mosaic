import Darwin

enum OpenFileLimit {
    /// `OPEN_MAX`, the highest soft limit setrlimit(2) documents as portable on macOS.
    static let target = rlim_t(OPEN_MAX)

    /// launchd starts GUI apps with a soft limit of 256 open files. Each terminal holds
    /// several, so a few dozen exhaust it, and AppKit aborts when it cannot open an icon.
    /// Shells inherit the raised limit, because forkpty leaves no hook to restore it.
    @discardableResult
    static func raise() -> Bool {
        var limit = rlimit()
        guard getrlimit(RLIMIT_NOFILE, &limit) == 0 else { return false }
        guard limit.rlim_cur < target else { return true }
        limit.rlim_cur = min(target, limit.rlim_max)
        return setrlimit(RLIMIT_NOFILE, &limit) == 0
    }
}
