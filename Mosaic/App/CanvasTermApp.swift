import AppKit

@main
struct CanvasTermApp {
    @MainActor
    static func main() {
        OpenFileLimit.raise()
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
