import AppKit

/// Runs Settings on its own, started by the bar and ended with its window.
@MainActor
final class SettingsProcess: NSObject, NSApplicationDelegate {
    private let store: BarStore
    private let link: SettingsLink
    private let start: SettingsStart
    private let moveResume = ApplicationMoveLaunchResume()
    private lazy var settings = CustomizationWindow(store: store, launchResume: moveResume)

    /// Nil when the bar didn't start it.
    init?(configurationURL: URL) {
        guard let channel = SettingsChannel.inherited(), case let .start(start)? = channel.next(SettingsUpdate.self) else { return nil }
        shellEnvironment.withLock { $0 = start.environment }
        self.start = start
        link = SettingsLink(channel: channel, start: start)
        store = BarStore(configurationURL: configurationURL)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.mainMenu = EditMenu.make()
        store.configurationStore.prepareScreenSetup(ScreenSetup(NSScreen.screens.map(BarDisplay.init)))
        moveResume.failed(start.target.moveFailure)
        store.onConfigurationChange = { [link] in link.configurationChanged() }
        store.onWindowRequest = { [weak self] in self?.handle($0) }
        link.follow(start, in: store, show: { [weak self] in self?.show($0) }, closed: { NSApp.terminate(nil) })
        store.appWatcher.start()
        show(start.target)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        center.addObserver(self, selector: #selector(windowWillClose), name: NSWindow.willCloseNotification, object: nil)
        center.addObserver(self, selector: #selector(becameActive), name: NSApplication.didBecomeActiveNotification, object: nil)
        Task { await store.crashReports.refresh() }
    }

    private func show(_ target: SettingsTarget) {
        switch target.page {
        case .crashes: settings.showCrashes(store: store)
        case .feedback: settings.showFeedback(store: store)
        case .status: settings.showStatus(store: store)
        case .store:
            settings.editor?.selectedPackageID = nil
            settings.show(store: store)
            settings.editor?.showSetting(.store)
        case nil:
            let section = target.links.isEmpty ? target.section.flatMap(CustomizationSection.init(rawValue:)) : store.receive(target.links)
            settings.show(store: store, widgetID: target.widget, groupID: target.group, section: section)
        }
    }

    private func handle(_ request: WindowRequest) {
        switch request {
        case .customize: settings.show(store: store)
        case .showCrashes: settings.showCrashes(store: store)
        case .customizePackages: settings.show(store: store, section: .packages)
        case let .customizeItem(.widget(id)): settings.show(store: store, widgetID: id)
        case let .customizeItem(.group(group)): settings.show(store: store, groupID: group)
        case .endThemeTrial: link.ask(.endThemeTrial)
        case .tryThemes, .setBarHidden: break
        }
    }

    /// What the General and Help pages send to the app's delegate, which in Settings is this one.
    @objc func showSetup() { link.ask(.openSetup) }

    @objc private func screensChanged() {
        store.configurationStore.showScreenSetup(ScreenSetup(NSScreen.screens.map(BarDisplay.init)))
    }

    @objc private func becameActive() { store.workspaceStore.refreshDesktopShortcuts() }

    /// Ends once the last window is closed: Settings, and Share My Bar when it was opened from it.
    @objc private func windowWillClose(_ notification: Notification) {
        // The window's delegate saves the last edits as it closes.
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.settings.isClosed, barShare.window == nil else { return }
                NSApp.terminate(nil)
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        show(SettingsTarget(links: urls))
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if settings.isClosed, barShare.window != nil { barShare.bringBack() } else { settings.show(store: store) }
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        store.configurationStore.flushCustomization()
        link.finish()
        store.stop()
    }
}
