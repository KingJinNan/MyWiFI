import AppKit
#if canImport(Sparkle)
import Sparkle
#endif

@main
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private var controller: WiFiWindow?
    private let automaticAudio = AutomaticAudio()
    #if canImport(Sparkle)
    private let updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    #endif

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        let application = NSMenuItem()
        menu.addItem(application)
        application.submenu = NSMenu()
        #if canImport(Sparkle)
        if let submenu = application.submenu {
            let check = submenu.addItem(withTitle: "检查更新…",
                                        action: #selector(SPUStandardUpdaterController.checkForUpdates(_:)), keyEquivalent: "")
            check.target = updates
            for (title, action) in [("自动检查更新", #selector(toggleUpdateChecks)),
                                    ("自动下载并安装更新", #selector(toggleUpdateInstallation))] {
                let item = submenu.addItem(withTitle: title, action: action, keyEquivalent: "")
                item.target = self
            }
            submenu.addItem(.separator())
        }
        #endif
        application.submenu?.addItem(withTitle: "退出网序", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenuItem()
        menu.addItem(edit)
        edit.submenu = NSMenu(title: "编辑")
        for (title, action, key) in [("撤销", "undo:", "z"), ("剪切", "cut:", "x"), ("拷贝", "copy:", "c"),
                                      ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.submenu?.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        NSApp.mainMenu = menu
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(surgeLifecycleChanged),
                              name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(surgeLifecycleChanged),
                              name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        workspace.addObserver(self, selector: #selector(syncAutomaticAudio),
                              name: NSWorkspace.willSleepNotification, object: nil)
        workspace.addObserver(self, selector: #selector(syncAutomaticAudio),
                              name: NSWorkspace.didWakeNotification, object: nil)
        showWindow()
        NSApp.activate(ignoringOtherApps: true)
    }

    #if canImport(Sparkle)
    @objc private func toggleUpdateChecks() {
        updates.updater.automaticallyChecksForUpdates.toggle()
    }

    @objc private func toggleUpdateInstallation() {
        updates.updater.automaticallyDownloadsUpdates.toggle()
    }

    @objc func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(toggleUpdateChecks):
            item.state = updates.updater.automaticallyChecksForUpdates ? .on : .off
        case #selector(toggleUpdateInstallation):
            let enabled = updates.updater.automaticallyChecksForUpdates
            item.state = enabled && updates.updater.automaticallyDownloadsUpdates ? .on : .off
            return enabled && updates.updater.allowsAutomaticUpdates
        default:
            break
        }
        return true
    }
    #endif

    private func showWindow() {
        let ui = controller ?? WiFiWindow(automaticAudio: automaticAudio)
        controller = ui
        ui.window.delegate = self
        if ui.window.isMiniaturized { ui.window.deminiaturize(nil) }
        ui.window.makeKeyAndOrderFront(nil)
    }

    @objc private func syncAutomaticAudio(_ notification: Notification) {
        automaticAudio.sync()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if !hasVisibleWindows { showWindow() }
        return true
    }

    @objc private func surgeLifecycleChanged(_ notification: Notification) {
        guard let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              app.bundleIdentifier == SurgeClient.bundleIdentifier else { return }
        controller?.reloadSurge()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        controller?.reloadIfStale()
        automaticAudio.sync()
    }

    func applicationWillTerminate(_ notification: Notification) {
        automaticAudio.stop()
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool { controller?.mayClose() ?? true }
    func windowWillClose(_ notification: Notification) { controller = nil }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !automaticAudio.isMonitoring }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        controller?.mayClose() == false ? .terminateCancel : .terminateNow
    }

    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.setActivationPolicy(.regular)
        app.delegate = delegate
        withExtendedLifetime(delegate) { app.run() }
    }
}
