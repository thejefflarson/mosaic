import AppKit
@preconcurrency import Sparkle
import UserNotifications

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var mainWindowController: NSWindowController?
    private var themeMenu: NSMenu?
    private(set) var canvasViewController: CanvasViewController?
    private var updaterController: SPUStandardUpdaterController?

    /// Held for the whole app lifetime. Every terminal on the canvas is a live PTY
    /// that is a child of this process, so if macOS terminates Mosaic while it is
    /// backgrounded — sudden or automatic termination under energy/memory pressure
    /// — every running session dies with it. `.userInitiatedAllowingIdleSystemSleep`
    /// disables sudden and automatic termination (and App Nap, which would otherwise
    /// coalesce timers and lower I/O priority, slowing PTY-output processing and
    /// attention detection on occluded terminals) while still letting the Mac
    /// idle-sleep normally when the user is away.
    private var backgroundActivity: NSObjectProtocol?

    /// Xcode sets this variable in the app that hosts the unit tests.
    private static let isTestHost =
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The host shares the user's Application Support directory, so opening the canvas
        // would start every saved terminal and write back to the real workspace.json.
        guard !Self.isTestHost else { return }
        backgroundActivity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep,
            reason: "Terminals run live PTYs that must survive and keep processing while backgrounded")
        updaterController = SPUStandardUpdaterController(
            startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
        setupMenuBar()
        openMainWindow()
        // Retain scripting command classes so the linker doesn't dead-strip them.
        // NSScriptCommand subclasses are instantiated by class name at runtime
        // (from the SDEF) so Swift sees no direct references.
        _ = FocusTerminalCommand.self
        _ = OpenTerminalCommand.self
        _ = CountTerminalsCommand.self
        _ = CwdCommand.self
        // Notification permission is requested lazily on first need (see
        // requestNotificationAuthorizationIfNeeded) — asking at launch front-loads
        // a permission prompt the user may not want yet.
    }

    private nonisolated(unsafe) static var notificationAuthorizationRequested = false

    /// Call before posting a UNUserNotification — requests permission the first
    /// time only, and is a no-op thereafter. Safe to call repeatedly.
    ///
    /// `.badge` is load-bearing for the dock-icon waiting count, not just the
    /// notification-center badge: since macOS Monterey, `NSDockTile.badgeLabel`
    /// is silently suppressed unless the app has requested badge authorization
    /// (Apple DTS, developer.apple.com/forums/thread/696708). Without `.badge`
    /// here the dock badge never paints even though `badgeLabel` is set correctly
    /// (JEF-904). We keep the request lazy — deferred to the first attention
    /// event rather than front-loaded at launch — because that's the same moment
    /// the first badge/notification is produced, so nothing that wants the grant
    /// precedes it by much. On the grant we repaint the tile, so a badge set in
    /// the brief window before the async grant lands isn't left suppressed.
    static func requestNotificationAuthorizationIfNeeded() {
        guard !notificationAuthorizationRequested else { return }
        notificationAuthorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            if granted {
                Task { @MainActor in NSApp.dockTile.display() }
            } else {
                NSLog("[Mosaic] notification authorization denied")
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // Force a final save so state added since the last debounce isn't lost,
        // then drain the queue before the process exits.
        canvasViewController?.saveWorkspace()
        WorkspaceStore.shared.flushSynchronously()
    }

    private func openMainWindow() {
        let vc = CanvasViewController()
        canvasViewController = vc
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1440, height: 900),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "Mosaic"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentViewController = vc
        window.isRestorable = true
        // Enable frame autosave, then try to restore the saved frame.
        // On first launch (no saved frame) fall back to the visible screen frame.
        let autosaveName = NSWindow.FrameAutosaveName("MainWindow")
        window.setFrameAutosaveName(autosaveName)
        if !window.setFrameUsingName(autosaveName) {
            if let screen = NSScreen.main {
                window.setFrame(screen.visibleFrame, display: true)
            } else {
                window.center()
            }
        }
        window.makeKeyAndOrderFront(nil)

        let wc = NSWindowController(window: window)
        mainWindowController = wc
    }

    // MARK: - Menu Bar

    private func setupMenuBar() {
        let mainMenu = NSMenu()
        NSApp.mainMenu = mainMenu

        // ── App menu ──────────────────────────────────────────────────────────
        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenuItem.submenu = appMenu
        appMenu.addItem(withTitle: "About Mosaic",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        let checkForUpdatesItem = NSMenuItem(title: "Check for Updates…",
                                             action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)),
                                             keyEquivalent: "")
        checkForUpdatesItem.target = updaterController
        appMenu.addItem(checkForUpdatesItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Terminal Settings…",
                        action: #selector(CanvasViewController.openTerminalSettings),
                        keyEquivalent: ",")
        appMenu.addItem(NSMenuItem.separator())
        let servicesItem = NSMenuItem(title: "Services", action: nil, keyEquivalent: "")
        let servicesMenu = NSMenu(title: "Services")
        servicesItem.submenu = servicesMenu
        NSApp.servicesMenu = servicesMenu
        appMenu.addItem(servicesItem)
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Hide Mosaic",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        let hideOthersItem = NSMenuItem(title: "Hide Others",
                                        action: #selector(NSApplication.hideOtherApplications(_:)),
                                        keyEquivalent: "h")
        hideOthersItem.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(hideOthersItem)
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit Mosaic",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")

        // ── File menu ─────────────────────────────────────────────────────────
        let fileMenuItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "File")
        fileMenuItem.submenu = fileMenu
        fileMenu.addItem(withTitle: "New Terminal",
                         action: #selector(CanvasViewController.spawnTerminalAtCenter),
                         keyEquivalent: "t")
        fileMenu.addItem(withTitle: "Save Workspace",
                         action: #selector(CanvasViewController.saveWorkspace),
                         keyEquivalent: "s")

        // ── Edit menu — standard actions travel the responder chain automatically
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenuItem.submenu = editMenu
        editMenu.addItem(withTitle: "Undo", action: #selector(CanvasViewController.undo(_:)), keyEquivalent: "z")
        let redoItem = NSMenuItem(title: "Redo", action: #selector(CanvasViewController.redo(_:)), keyEquivalent: "z")
        redoItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redoItem)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut",        action: #selector(NSText.cut(_:)),       keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy",       action: #selector(NSText.copy(_:)),      keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste",      action: #selector(NSText.paste(_:)),     keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editMenu.addItem(NSMenuItem.separator())

        // Find — selector resolves on the focused terminal via the responder chain.
        let findPanelAction = #selector(NSTextView.performFindPanelAction(_:))
        let findMenuItem = NSMenuItem(title: "Find", action: nil, keyEquivalent: "")
        let findMenu = NSMenu(title: "Find")
        let findItem = NSMenuItem(title: "Find…", action: findPanelAction, keyEquivalent: "f")
        findItem.tag = Int(NSFindPanelAction.showFindPanel.rawValue)
        findMenu.addItem(findItem)
        let findNextItem = NSMenuItem(title: "Find Next", action: findPanelAction, keyEquivalent: "g")
        findNextItem.tag = Int(NSFindPanelAction.next.rawValue)
        findMenu.addItem(findNextItem)
        let findPrevItem = NSMenuItem(title: "Find Previous", action: findPanelAction, keyEquivalent: "g")
        findPrevItem.keyEquivalentModifierMask = [.command, .shift]
        findPrevItem.tag = Int(NSFindPanelAction.previous.rawValue)
        findMenu.addItem(findPrevItem)
        findMenuItem.submenu = findMenu
        editMenu.addItem(findMenuItem)
        editMenu.addItem(NSMenuItem.separator())

        let broadcastItem = NSMenuItem(title: "Broadcast Mode",
                                       action: #selector(CanvasViewController.toggleBroadcast),
                                       keyEquivalent: "b")
        broadcastItem.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(broadcastItem)

        // ── View menu ─────────────────────────────────────────────────────────
        let viewMenuItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenuItem.submenu = viewMenu
        viewMenu.addItem(withTitle: "Reset Zoom",
                         action: #selector(CanvasViewController.resetZoom),
                         keyEquivalent: "0")
        viewMenu.addItem(withTitle: "Fit All Windows",
                         action: #selector(CanvasViewController.fitAll),
                         keyEquivalent: "")
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(withTitle: "Snap to Alignment",
                         action: #selector(CanvasViewController.toggleSnapping),
                         keyEquivalent: "")
        viewMenu.addItem(withTitle: "Show FPS",
                         action: #selector(CanvasViewController.toggleFPSOverlay),
                         keyEquivalent: "")
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(withTitle: "Clear Scrollback",
                         action: #selector(CanvasViewController.clearActiveTerminalScrollback),
                         keyEquivalent: "k")
        viewMenu.addItem(NSMenuItem.separator())
        viewMenu.addItem(withTitle: "Edit Theme…",
                         action: #selector(CanvasViewController.openThemeEditor),
                         keyEquivalent: "")
        viewMenu.addItem(NSMenuItem.separator())
        let themeMenuItem = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        let themeSubmenu = NSMenu(title: "Theme")
        themeSubmenu.delegate = self
        themeMenuItem.submenu = themeSubmenu
        viewMenu.addItem(themeMenuItem)
        themeMenu = themeSubmenu
        rebuildThemeMenuItems()

        // ── Window menu ───────────────────────────────────────────────────────
        let windowMenuItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        mainMenu.addItem(windowMenuItem)
        let windowMenu = NSMenu(title: "Window")
        windowMenuItem.submenu = windowMenu
        NSApp.windowsMenu = windowMenu

        windowMenu.addItem(withTitle: "Close Terminal",
                           action: #selector(CanvasViewController.closeActiveTerminal(_:)),
                           keyEquivalent: "w")
        let closeWindowItem = NSMenuItem(
            title: "Close Window",
            action: #selector(NSWindow.performClose(_:)),
            keyEquivalent: "w")
        closeWindowItem.keyEquivalentModifierMask = [.command, .shift]
        windowMenu.addItem(closeWindowItem)
        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.miniaturize(_:)),
                           keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom",
                           action: #selector(NSWindow.zoom(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(NSMenuItem.separator())

        for (title, sel, key) in [
            ("Focus Terminal Left",  #selector(CanvasViewController.focusTerminalLeft),  "\u{F702}"),
            ("Focus Terminal Right", #selector(CanvasViewController.focusTerminalRight), "\u{F703}"),
            ("Focus Terminal Above", #selector(CanvasViewController.focusTerminalUp),    "\u{F700}"),
            ("Focus Terminal Below", #selector(CanvasViewController.focusTerminalDown),  "\u{F701}"),
        ] {
            let item = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            item.keyEquivalentModifierMask = [.command]
            windowMenu.addItem(item)
        }

        windowMenu.addItem(NSMenuItem.separator())
        // ADR 007: routes to the terminal that's been waiting longest (FIFO).
        let jumpToWaitingItem = NSMenuItem(
            title: "Jump to Waiting Terminal",
            action: #selector(CanvasViewController.jumpToWaitingTerminal),
            keyEquivalent: "j")
        jumpToWaitingItem.keyEquivalentModifierMask = [.command, .option]
        windowMenu.addItem(jumpToWaitingItem)

        let agentsItem = NSMenuItem(
            title: "Agents",
            action: #selector(CanvasViewController.toggleAgentsPanel(_:)),
            keyEquivalent: "a")
        agentsItem.keyEquivalentModifierMask = [.command, .option]
        windowMenu.addItem(agentsItem)

        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(withTitle: "Bring All to Front",
                           action: #selector(NSApplication.arrangeInFront(_:)),
                           keyEquivalent: "")

        // ── Help menu ─────────────────────────────────────────────────────────
        let helpMenuItem = NSMenuItem(title: "Help", action: nil, keyEquivalent: "")
        mainMenu.addItem(helpMenuItem)
        let helpMenu = NSMenu(title: "Help")
        helpMenuItem.submenu = helpMenu
        NSApp.helpMenu = helpMenu
        helpMenu.addItem(withTitle: "Mosaic Help", action: nil, keyEquivalent: "?")
    }

    private func rebuildThemeMenuItems() {
        guard let menu = themeMenu else { return }
        menu.removeAllItems()
        for (i, theme) in Theme.allThemes.enumerated() {
            let item = NSMenuItem(title: theme.name,
                                  action: #selector(CanvasViewController.selectTheme(_:)),
                                  keyEquivalent: "")
            item.tag = i
            menu.addItem(item)
        }
    }

    // NSMenuDelegate — rebuild items every time the menu opens so tags stay correct.
    // AppKit always calls menuNeedsUpdate on the main thread, so assumeIsolated is safe.
    nonisolated func menuNeedsUpdate(_ menu: NSMenu) {
        MainActor.assumeIsolated { rebuildThemeMenuItems() }
    }
}
