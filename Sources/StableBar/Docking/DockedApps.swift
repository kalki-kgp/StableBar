import AppKit
import ApplicationServices
import os

/// Runs the drawer of every app in a `dockedApp` widget, for all of StableBar: it launches the docked app, slides its
/// real window out under its icon through Accessibility, and hides the app again, as each app's
/// `DockedAppStateMachine` decides.
/// It watches which app is in front, apps quitting and displays changing, and offers the docked apps to the command
/// palette, the drop zone and Autopilot.
@MainActor @Observable
final class DockedApps {
    static var shared = DockedApps()

    /// A docked app as the palette and the command line list it.
    struct Info: Equatable, Sendable {
        let id: String
        let name: String
        let app: String
        let revealed: Bool
    }

    private(set) var machines: [String: DockedAppStateMachine] = [:]
    /// The docked apps that are open, by their `app`, so the widget dims those that aren't.
    private(set) var openApps: Set<String> = []
    /// The docked apps' bundle IDs, which the workspace widgets leave out, since a docked app lives in its station.
    private(set) var bundleIDs: [String] = []
    /// The apps' names, by entry ID.
    @ObservationIgnored private var names: [String: String] = [:]
    @ObservationIgnored weak var store: BarStore?
    /// The apps' icons on each display's bar, which a reveal hangs the window under.
    @ObservationIgnored private var anchors: [String: [WeakView]] = [:]
    @ObservationIgnored private var observers: [(center: NotificationCenter, token: NSObjectProtocol)] = []
    @ObservationIgnored private var keyMonitor: Any?
    @ObservationIgnored private var reveals: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var tucks: [String: Task<Void, Never>] = [:]
    /// Entries whose active reveal has already activated the docked app.
    @ObservationIgnored private var revealActivated: Set<String> = []
    /// Entries that lost focus to another app after activation while still revealing.
    @ObservationIgnored private var revealingLostFocus: Set<String> = []
    /// State of an in-flight cancelable tuck so bouncing back to the docked app or leaving its workspace can react cleanly.
    @ObservationIgnored private var tuckingState: [String: TuckingState] = [:]
    /// The windows out, watched for resize/move/minimize/close, by entry ID.
    @ObservationIgnored private var resizeObservers: [String: DockedWindowObserver] = [:]
    /// The observers starting, each with its own token, so only the latest start for a window takes effect.
    @ObservationIgnored private var startingResizeObservers: [String: UUID] = [:]
    /// The exact revealed window and its AeroSpace workspace, by entry ID.
    @ObservationIgnored private var trackedWindows: [String: TrackedWindow] = [:]
    /// The window last minimized for each entry, so the next reveal restores it even if the app has another window.
    @ObservationIgnored private var minimizedWindows: [String: TrackedWindow] = [:]
    /// Debounced move inspections after a revealed window moves, tokenized so stale results never overwrite a newer state.
    @ObservationIgnored private var moveChecks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Whether any move notification in the current debounce window happened during a mouse drag, by entry ID.
    @ObservationIgnored private var moveWasDrag: [String: Bool] = [:]
    /// Workspace-change checks against AeroSpace, tokenized so stale snapshots never act after returning to a workspace.
    @ObservationIgnored private var workspaceChecks: [String: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Pending visibility query from the standalone AeroSpace watcher, tokenized so older replies never cancel newer ones.
    @ObservationIgnored private var watcherQuery: (token: UUID, task: Task<Void, Never>)?
    /// Monotonic counter incremented on every AeroSpace workspace-visibility snapshot to reject superseded async checks.
    @ObservationIgnored private var workspaceEpoch: UInt64 = 0
    /// Last set of visible AeroSpace workspaces reported to `DockedApps`, when AeroSpace workspace tracking is active.
    @ObservationIgnored private var lastVisibleWorkspaces: Set<String>?
    /// The sizes waiting to be kept, by entry ID.
    @ObservationIgnored private var sizeSaves: [String: SizeSave] = [:]
    /// A toggle or reveal waiting for a size to be kept, by entry ID, which a tuck or another click drops.
    @ObservationIgnored private var waitingRequests: [String: UUID] = [:]
    /// Moving tucked windows back to where they were out, by entry ID.
    @ObservationIgnored private var homings: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var broughtBack = BroughtBackStateMachine()
    /// Token identifying the latest `.outWentAway` event so an older async window-count reply cannot clear a newer one.
    @ObservationIgnored private var broughtBackToken: UUID?
    /// Last user-facing status/error note for a docked app, such as missing Accessibility access.
    private(set) var lastNotice: String?

    private final class WeakView {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    private struct TrackedWindow {
        let element: DockedWindowElement
        let pid: pid_t
        let windowID: Int?
        var workspace: String?
    }

    private struct TuckingState {
        let token: UUID
        let placement: DockedAppPlacement
        let tracked: TrackedWindow?
        let pendingDrag: Bool
        let canReactivate: Bool
        let settings: DockedAppSettings
        var startOrigin: CGPoint?
        var workspaceLeftView = false
    }

    init() {}

    /// Docked apps as a scene draws them, watching nothing: those whose `app` is in `open` are open and those in
    /// `revealed` are out, while those in `revealing` are still coming out.
    init(sample widgets: [WidgetConfiguration], open: Set<String>, revealed: Set<String>, revealing: Set<String> = []) {
        for (id, entry) in Self.docked(widgets) {
            var machine = DockedAppStateMachine(settings: entry.settings)
            names[id] = entry.name
            // A scene can name an app docked by its path by its bundle ID.
            let app = Set([entry.settings.app] + [Self.bundleID(entry.settings)].compactMap { $0 })
            if !app.isDisjoint(with: revealed.union(revealing)) {
                _ = machine.handle(.reveal(DockedAppPlacement(display: 0, frame: .zero)))
                if app.isDisjoint(with: revealing) { _ = machine.handle(.revealFinished(succeeded: true)) }
            }
            if !app.isDisjoint(with: open.union(revealed)) { openApps.insert(entry.settings.app) }
            machines[id] = machine
        }
        bundleIDs = Self.bundleIDs(Self.docked(widgets).values.map(\.settings))
    }

    /// The ID of an app in a `dockedApp` widget, as the command line and the palette name it.
    nonisolated static func entryID(station: String, app: String) -> String { "\(station)/\(app)" }

    /// The configuration's docked apps by ID, with their names.
    private static func docked(_ widgets: [WidgetConfiguration]) -> [String: (settings: DockedAppSettings, name: String)] {
        var docked: [String: (settings: DockedAppSettings, name: String)] = [:]
        for widget in widgets where widget.enabled {
            guard case let .dockedApp(apps) = widget.content else { continue }
            for settings in apps { docked[entryID(station: widget.id, app: settings.app)] = (settings, name(settings)) }
        }
        return docked
    }

    /// Takes the configuration's docked apps: new ones start tucked, changed ones keep their state, and removed ones
    /// hide at once, since a screen share's `tuckAll` can no longer reach them.
    func configure(_ widgets: [WidgetConfiguration]) {
        var docked: [String: DockedAppSettings] = [:]
        for (id, entry) in Self.docked(widgets) {
            docked[id] = entry.settings
            names[id] = entry.name
        }
        for id in machines.keys where docked[id] == nil {
            waitingRequests[id] = nil
            send(.forceTuck, to: id)
            machines[id] = nil
            names[id] = nil
            revealActivated.remove(id)
            revealingLostFocus.remove(id)
            tuckingState[id] = nil
            trackedWindows[id] = nil
            minimizedWindows[id] = nil
            moveWasDrag[id] = nil
            moveChecks.removeValue(forKey: id)?.task.cancel()
            workspaceChecks.removeValue(forKey: id)?.task.cancel()
        }
        for (id, settings) in docked {
            if machines[id] == nil {
                machines[id] = DockedAppStateMachine(settings: settings)
            } else {
                if let current = machines[id]?.settings,
                   current.app != settings.app || current.isPath != settings.isPath {
                    minimizedWindows[id] = nil
                }
                send(.configure(settings), to: id)
            }
        }
        watch(!machines.isEmpty)
        syncAeroSpaceWatcher()
        refreshOpenApps()
    }

    private static func bundleIDs(_ apps: [DockedAppSettings]) -> [String] {
        Set(apps.compactMap(bundleID)).sorted()
    }

    private struct AppMetadataCache: @unchecked Sendable {
        var icons: [String: NSImage] = [:]
        var names: [String: String] = [:]
        var bundleIDs: [String: String] = [:]
        /// Where each app was found, checked before a cached value is used.
        var urls: [String: URL] = [:]

        mutating func remember(_ url: URL?, for app: String) {
            guard let url else { return }
            // Everything goes at once, so no icon or name outlives the place that tells whether its app is still there.
            if urls.count >= 128 { self = AppMetadataCache() }
            urls[app] = url
        }

        mutating func forget(_ app: String) {
            icons[app] = nil
            names[app] = nil
            bundleIDs[app] = nil
            urls[app] = nil
        }
    }

    private nonisolated static let metadataCache = OSAllocatedUnfairLock(initialState: AppMetadataCache())

    /// Forgets what's cached about an app once nothing is where it was found, so it falls back as an uninstalled app
    /// does. A file check, unlike asking Launch Services or reading the bundle again.
    private nonisolated static func forgetIfGone(_ settings: DockedAppSettings) {
        guard let url = metadataCache.withLock({ $0.urls[settings.app] }), !FileManager.default.fileExists(atPath: url.path) else { return }
        metadataCache.withLock { $0.forget(settings.app) }
    }

    /// The app's bundle ID, read from the app when it's docked by path.
    nonisolated static func bundleID(_ settings: DockedAppSettings) -> String? {
        guard settings.isPath else { return settings.app }
        forgetIfGone(settings)
        if let cached = metadataCache.withLock({ $0.bundleIDs[settings.app] }) { return cached }
        // An app that isn't installed yet isn't cached, so it gets its bundle ID once it is.
        let url = applicationURL(settings)
        guard let id = url.flatMap({ Bundle(url: $0)?.bundleIdentifier }) else { return nil }
        metadataCache.withLock { cache in
            if cache.bundleIDs.count >= 128 { cache.bundleIDs.removeAll(keepingCapacity: true) }
            cache.bundleIDs[settings.app] = id
            cache.remember(url, for: settings.app)
        }
        return id
    }

    func isOpen(_ settings: DockedAppSettings) -> Bool { openApps.contains(settings.app) }

    private func refreshOpenApps() {
        let open = Set(machines.values.map(\.settings).filter { Self.running($0) != nil }.map(\.app))
        if open != openApps {
            openApps = open
            // An app that launched or quit may have been installed, updated or replaced meanwhile.
            Self.metadataCache.withLock { $0 = AppMetadataCache() }
        }
        // An app docked by its path has a bundle ID only once it's installed.
        let ids = Self.bundleIDs(machines.values.map(\.settings))
        if ids != bundleIDs { bundleIDs = ids }
    }

    func register(anchor: NSView, for id: String) {
        var views = (anchors[id] ?? []).filter { $0.view != nil }
        if !views.contains(where: { $0.view === anchor }) { views.append(WeakView(anchor)) }
        anchors[id] = views
    }

    /// The visible anchor for `id` on `screen` (defaulting to the pointer's screen), falling back to any visible one.
    private func anchorView(for id: String, on screen: NSScreen? = nil) -> NSView? {
        let views = (anchors[id] ?? []).compactMap(\.view).filter { $0.window?.isVisible == true }
        guard !views.isEmpty else { return nil }
        let targetScreen = screen ?? NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) }) ?? NSScreen.main
        if let targetScreen, let matching = views.first(where: { $0.window?.screen == targetScreen }) { return matching }
        return views.first
    }

    /// The bar window on `display` for `id`, for tuck direction and toast anchoring.
    private func barWindow(for display: Int?, id: String) -> NSWindow? {
        if let display {
            let screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map(Int.init) == display
            }
            if let screen {
                if let bar = anchorView(for: id, on: screen)?.window, bar.screen == screen { return bar }
                if let bar = store?.barPanel(BarDisplay(screen: screen).id) { return bar }
            }
        }
        return anchorView(for: id)?.window
    }

    func isRevealed(_ id: String) -> Bool { machines[id]?.isOut == true }

    /// Whether the app `pid` is out in any station.
    private func showsApp(_ pid: pid_t) -> Bool {
        machines.values.contains { $0.isOut && Self.running($0.settings)?.processIdentifier == pid }
    }

    /// Marks the stations other than `id` that show the app `pid`, out or sliding back, as tucked: one process has one
    /// window to show, which another station took. Returns their resizes, kept first.
    @discardableResult
    private func letGo(of pid: pid_t, except id: String? = nil) -> [Task<Void, Never>] {
        var sizesKept: [Task<Void, Never>] = []
        for (other, machine) in machines where other != id && Self.running(machine.settings)?.processIdentifier == pid {
            // A reveal still waiting there, even while that station is tucked, would take the window back.
            waitingRequests[other] = nil
            guard machine.mode != .tucked else { continue }
            if let pending = sizeSaves[other] {
                sizesKept.append(saveSize(of: pending.window, pid: pending.pid, windowID: pending.windowID, for: other, after: .zero))
            }
            reveals.removeValue(forKey: other)?.cancel()
            revealActivated.remove(other)
            revealingLostFocus.remove(other)
            tucks.removeValue(forKey: other)?.cancel()
            tuckingState[other] = nil
            moveChecks.removeValue(forKey: other)?.task.cancel()
            moveWasDrag[other] = nil
            workspaceChecks.removeValue(forKey: other)?.task.cancel()
            trackedWindows[other] = nil
            minimizedWindows[other] = nil
            send(.shownElsewhere, to: other)
        }
        return sizesKept
    }

    /// Hides `app`, such as one just docked in a station, which every station showing it lets go of.
    func hide(_ app: NSRunningApplication) {
        letGo(of: app.processIdentifier)
        app.hide()
    }

    func isRevealing(_ id: String) -> Bool {
        if case .revealing = machines[id]?.mode { true } else { false }
    }

    /// Whether a docked app's window slides or waits to come forward.
    var isMoving: Bool {
        reveals.values.contains { !$0.isCancelled } || tucks.values.contains { !$0.isCancelled }
    }

    /// Slides the app out, or tucks it away when it's out. `anchor` is the icon clicked, if any.
    func toggle(_ id: String, anchor: NSView? = nil) {
        if let anchor { register(anchor: anchor, for: id) }
        // A second click while the first waits takes it back.
        if waitingRequests.removeValue(forKey: id) != nil { return }
        afterSizeSave(of: id) { [weak self] in
            guard let self, let placement = self.placement(for: id, preferredAnchor: anchor) else { return }
            self.send(.toggle(placement), to: id)
        }
    }

    func reveal(_ id: String) {
        afterSizeSave(of: id) { [weak self] in
            guard let self, let placement = self.placement(for: id) else { return }
            self.send(.reveal(placement), to: id)
        }
    }

    /// Runs `work` once the size that `id`'s window, tucked, was resized to is saved, so the window comes back out at
    /// that size.
    private func afterSizeSave(of id: String, _ work: @escaping @MainActor () -> Void) {
        waitingRequests[id] = nil
        guard machines[id]?.isOut == false, sizeSaves[id] != nil else { return work() }
        let request = UUID()
        waitingRequests[id] = request
        Task { @MainActor [weak self] in
            // A save asked again, such as at once, replaces the one waited for.
            while let pending = self?.sizeSaves[id]?.task, !pending.isCancelled { await pending.value }
            guard let self, self.waitingRequests[id] == request else { return }
            self.waitingRequests[id] = nil
            work()
        }
    }

    func tuck(_ id: String) {
        waitingRequests[id] = nil
        send(.tuck, to: id)
    }

    /// Tucks every docked app away, whatever `autoTuck` says, such as for a screen share.
    func tuckAll() {
        waitingRequests.removeAll()
        for id in machines.keys { send(.forceTuck, to: id) }
    }

    func listDockedApps() -> [Info] {
        machines.map { id, machine in
            Info(id: id, name: names[id] ?? machine.settings.app, app: machine.settings.app, revealed: machine.isOut)
        }
        .sorted { ($0.name.localizedLowercase, $0.id) < ($1.name.localizedLowercase, $1.id) }
    }

    /// Opens `urls` in the docked app and slides it out, or throws when the app is gone or macOS won't open them.
    func openURLs(_ urls: [URL], inDockedApp id: String) async throws {
        guard let settings = machines[id]?.settings, let appURL = Self.applicationURL(settings) else {
            throw CommandFailure(message: "The docked app isn't on this Mac.")
        }
        guard !urls.isEmpty else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { _, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
        reveal(id)
    }

    // MARK: Placing the window

    /// Where the app's window goes now: under its icon on the clicked/active display when visible, otherwise under the
    /// bar of the display with the pointer.
    private func placement(for id: String, preferredAnchor: NSView? = nil) -> DockedAppPlacement? {
        guard let settings = machines[id]?.settings else { return nil }
        let chosen = (preferredAnchor?.window?.isVisible == true ? preferredAnchor : nil) ?? anchorView(for: id)
        let icon = chosen.flatMap { view -> (CGRect, NSWindow)? in
            guard let window = view.window, window.isVisible else { return nil }
            return (window.convertToScreen(view.convert(view.bounds, to: nil)), window)
        }
        let mouse = NSEvent.mouseLocation
        guard let screen = icon?.1.screen ?? NSScreen.screens.first(where: { $0.frame.contains(mouse) }) ?? NSScreen.main,
              let display = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else { return nil }
        let bar = icon?.1.frame ?? store?.barPanel(BarDisplay(screen: screen).id)?.frame
        let visible = screen.visibleFrame
        let edge: DockedAppLayout.Edge = if let bar, bar.midY < screen.frame.midY { .above(max(bar.maxY, visible.minY)) }
            else { .below(min(bar?.minY ?? visible.maxY, visible.maxY)) }
        return DockedAppPlacement(display: Int(display),
                                  frame: DockedAppLayout.frame(for: settings, icon: icon?.0, edge: edge, visible: visible))
    }

    private func send(_ event: DockedAppStateMachine.Event, to id: String) {
        guard var machine = machines[id] else { return }
        let previousMode = machine.mode
        let previousPlacement = machine.placement
        let effects = machine.handle(event)
        // Each write redraws every view that reads the docked apps, at once, even with nothing changed.
        if machine != machines[id] { machines[id] = machine }
        for effect in effects {
            switch effect {
            case let .reveal(placement):
                let tucking = tucks.removeValue(forKey: id)
                tucking?.cancel()
                tuckingState[id] = nil
                let homing = homings.removeValue(forKey: id)
                homing?.cancel()
                moveChecks.removeValue(forKey: id)?.task.cancel()
                moveWasDrag[id] = nil
                workspaceChecks.removeValue(forKey: id)?.task.cancel()
                reveals[id]?.cancel()
                revealActivated.remove(id)
                revealingLostFocus.remove(id)
                let settings = machine.settings
                let bar = barWindow(for: placement.display, id: id)
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                let atBottom = bar.map { b in
                    (b.screen.map { b.frame.midY < $0.frame.midY }) ?? false
                } ?? false
                let targetScreen = NSScreen.screens.first {
                    ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map(Int.init) == placement.display
                }
                let screen = targetScreen.flatMap { NSScreen.screens.firstIndex(of: $0) }
                let mainHeight = NSScreen.screens.first?.frame.height ?? 0
                let visibleAX = targetScreen.map { DockedAppLayout.accessibilityFrame($0.visibleFrame, mainHeight: mainHeight) }
                let frame = Self.frameDuration
                // Another station showing the same process lets go of its window, after keeping its resize, which is
                // read before this reveal sizes the window for its own.
                let pid = Self.running(settings)?.processIdentifier
                let preferredMinimized = pid.flatMap { currentPID in
                    minimizedWindows[id].flatMap { $0.pid == currentPID ? $0.element : nil }
                }
                let takesOver = pid.map { pid in
                    machines.contains { $0.key != id && $0.value.mode != .tucked && Self.running($0.value.settings)?.processIdentifier == pid }
                } ?? false
                let sizesKept = pid.map { letGo(of: $0, except: id) } ?? []
                for (other, machine) in machines where other != id && machine.isOvertaken(by: placement) { send(.tuck, to: other) }
                let swaps = machines.contains { $0.key != id && $0.value.givesWay(to: placement) }
                reveals[id] = Task { [weak self, takesOver] in
                    for kept in sizesKept { await kept.value }
                    // A move the tuck already asked for could land after the reveal places the window.
                    await tucking?.value
                    await homing?.value
                    let result = await Self.reveal(settings, at: placement, screen: screen, visibleAX: visibleAX,
                                                   preferredMinimized: preferredMinimized,
                                                   atBottom: atBottom, slides: !reduceMotion && !swaps,
                                                   mainHeight: mainHeight, frame: frame,
                                                   onActivate: { self?.revealActivated.insert(id) },
                                                   lostFocus: { self?.revealingLostFocus.contains(id) == true })
                    guard !Task.isCancelled else {
                        // A reveal started since then shows the same app, here or in another station, so it isn't
                        // hidden from under it.
                        if let shown = result.shown, self?.showsApp(shown) != true {
                            NSRunningApplication(processIdentifier: shown)?.hide()
                        }
                        return
                    }
                    self?.reveals[id] = nil
                    self?.revealActivated.remove(id)
                    let lostFocusDuringReveal = self?.revealingLostFocus.remove(id) != nil
                    if !result.succeeded, let reason = result.failureReason {
                        self?.lastNotice = reason
                        FeedbackToast.shared.show(reason, detail: result.failureDetail, symbol: "hand.raised.fill",
                                                  tone: .warning, duration: 3.0, bar: bar)
                    } else if result.succeeded {
                        self?.lastNotice = nil
                        self?.minimizedWindows[id] = nil
                        if let window = result.window, let pid = result.pid {
                            self?.trackedWindows[id] = TrackedWindow(element: window, pid: pid,
                                                                     windowID: result.windowID, workspace: result.workspace)
                        }
                    }
                    self?.send(.revealFinished(succeeded: result.succeeded), to: id)
                    // Handle focus lost during reveal before `othersGiveWay`, so a reveal the user already switched
                    // away from (including back to another docked app) never steals focus or hides the chosen app.
                    if result.succeeded, lostFocusDuringReveal,
                       let pid = result.pid,
                       let front = NSWorkspace.shared.frontmostApplication?.processIdentifier,
                       front != pid, !isOwnProcess(front) {
                        self?.send(.appActivated(isDockedApp: false), to: id)
                    } else {
                        self?.othersGiveWay(to: id)
                        if result.succeeded, let ws = result.workspace {
                            if let visible = self?.lastVisibleWorkspaces, !visible.contains(ws) {
                                self?.reconcileVisibleWorkspaces(visible)
                            } else if result.leftWorkspace {
                                self?.refreshVisibleWorkspaces()
                            }
                        }
                    }
                    // The station that showed the app let go of it, so the app hides rather than stay out with no
                    // station to tuck it.
                    if !result.succeeded, takesOver, let app = Self.running(settings), self?.showsApp(app.processIdentifier) != true {
                        app.hide()
                    }
                }
            case let .tuck(targetSettings, immediate, checkDetached):
                // A resize still settling is kept now, or a reveal soon after would put back the size saved before it.
                if let pending = sizeSaves[id] {
                    saveSize(of: pending.window, pid: pending.pid, windowID: pending.windowID, for: id, after: .zero)
                }
                stopObservingSize(id)
                moveChecks.removeValue(forKey: id)?.task.cancel()
                let pendingDrag = moveWasDrag.removeValue(forKey: id) == true
                workspaceChecks.removeValue(forKey: id)?.task.cancel()
                let tracked = trackedWindows.removeValue(forKey: id)
                reveals[id]?.cancel()
                reveals[id] = nil
                revealActivated.remove(id)
                revealingLostFocus.remove(id)
                tucks.removeValue(forKey: id)?.cancel()
                tuckingState[id] = nil
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                let placement = previousPlacement
                let wasRevealing: Bool = if case .revealing = previousMode { true } else { false }
                let bar = barWindow(for: placement?.display, id: id)
                let atBottom = bar.map { b in
                    (b.screen.map { b.frame.midY < $0.frame.midY }) ?? false
                } ?? false
                if immediate && !checkDetached {
                    Self.running(targetSettings)?.hide()
                    send(.tuckFinished, to: id)
                } else {
                    let app = Self.running(targetSettings)
                    let mainHeight = NSScreen.screens.first?.frame.height ?? 0
                    let frame = Self.frameDuration
                    let tuckToken = UUID()
                    if !immediate, let placement, targetSettings == machine.settings {
                        tuckingState[id] = TuckingState(token: tuckToken, placement: placement, tracked: tracked,
                                                        pendingDrag: pendingDrag, canReactivate: checkDetached,
                                                        settings: targetSettings)
                    }
                    tucks[id] = Task { [weak self] in
                        var slid: (window: DockedWindowElement, home: CGPoint)?
                        var shouldHide = true
                        var shouldSlide = !(immediate || reduceMotion)
                        var shouldForgetAeroSpace = false
                        var rememberWorkspace: String?
                        var minimizedToRemember: TrackedWindow?
                        if let app {
                            let window: DockedWindowElement?
                            if let element = tracked?.element {
                                window = element
                            } else {
                                window = (try? await BlockingWork.run { DockedWindow.front(pid: app.processIdentifier) }) ?? nil
                            }
                            // A minimized window is already tucked into the Dock: never glide or double-hide it,
                            // and keep its identity so the next reveal restores it even if another window is open.
                            if let window, await Self.isMinimized(window) {
                                if let tracked {
                                    minimizedToRemember = tracked
                                } else {
                                    let windowID = (try? await BlockingWork.run { DockedWindow.windowID(of: window.element) }) ?? nil
                                    minimizedToRemember = TrackedWindow(element: window, pid: app.processIdentifier,
                                                                        windowID: windowID, workspace: nil)
                                }
                                shouldForgetAeroSpace = true
                                shouldHide = false
                                shouldSlide = false
                            } else if checkDetached, AeroSpaceDocking.isRunning {
                                let title: String? = if let window { await Self.windowTitle(window) } else { nil }
                                let state = await AeroSpaceDocking.state(pid: app.processIdentifier,
                                                                         windowID: tracked?.windowID, title: title)
                                switch state {
                                case .tiled:
                                    shouldForgetAeroSpace = true
                                    shouldHide = false
                                    shouldSlide = false
                                case .absent:
                                    // Skip hiding only when the window is confirmed gone; an Accessibility-fallback
                                    // window AeroSpace never listed still needs normal auto-tuck while open.
                                    let confirmedGone: Bool = if let window {
                                        !(await Self.windowExists(window, pid: app.processIdentifier))
                                    } else {
                                        tracked?.workspace != nil
                                    }
                                    if confirmedGone {
                                        shouldForgetAeroSpace = true
                                        shouldHide = false
                                        shouldSlide = false
                                    }
                                case let .floatingHidden(ws):
                                    if let revealedWS = tracked?.workspace, ws != revealedWS {
                                        // User moved the window to another workspace in AeroSpace: leave it unhidden there.
                                        shouldForgetAeroSpace = true
                                        shouldHide = false
                                        shouldSlide = false
                                    } else {
                                        // AeroSpace already parked the window in a screen corner on workspace switch.
                                        shouldSlide = false
                                    }
                                case let .floatingVisible(ws):
                                    if let revealedWS = tracked?.workspace, ws != revealedWS {
                                        if pendingDrag {
                                            // User dragged the window onto another monitor's workspace and switched away
                                            // before the move debounce settled: keep ownership and hide it.
                                            rememberWorkspace = ws
                                        } else {
                                            // AeroSpace moved the window to another monitor's visible workspace: detach.
                                            shouldForgetAeroSpace = true
                                            shouldHide = false
                                            shouldSlide = false
                                        }
                                    }
                                case .native, .unmanaged, .unknown:
                                    break
                                }
                                // Recheck after the AeroSpace query in case the user minimized the window while the
                                // CLI ran and after the AX observer had already been removed.
                                if shouldHide, let window, await Self.isMinimized(window) {
                                    if let tracked {
                                        minimizedToRemember = tracked
                                    } else {
                                        let windowID = (try? await BlockingWork.run { DockedWindow.windowID(of: window.element) }) ?? nil
                                        minimizedToRemember = TrackedWindow(element: window, pid: app.processIdentifier,
                                                                            windowID: windowID, workspace: nil)
                                    }
                                    shouldForgetAeroSpace = true
                                    shouldHide = false
                                    shouldSlide = false
                                }
                            }
                            let workspaceLeft = self?.tuckingState[id]?.token == tuckToken
                                && self?.tuckingState[id]?.workspaceLeftView == true
                            if shouldHide, shouldSlide, !workspaceLeft, !Task.isCancelled, let window, let placement {
                                let placementOrigin = DockedAppLayout.accessibilityFrame(placement.frame, mainHeight: mainHeight).origin
                                // From where the window is, such as where the user dragged it or partway out on cancel.
                                let start = (try? await BlockingWork.run { DockedWindow.origin(of: window) }) ?? nil ?? placementOrigin
                                if !Task.isCancelled, self?.tuckingState[id]?.token == tuckToken {
                                    self?.tuckingState[id]?.startOrigin = start
                                }
                                let outcome = await Self.glide(
                                    window, x: start.x, from: start.y, to: start.y + (atBottom ? Self.slide : -Self.slide),
                                    duration: 0.16, frame: frame,
                                    abortIfDisplaced: AeroSpaceDocking.isRunning,
                                    shouldAbort: { [weak self] in
                                        await MainActor.run {
                                            self?.tuckingState[id]?.token == tuckToken
                                                && self?.tuckingState[id]?.workspaceLeftView == true
                                        }
                                    },
                                    curve: { $0 * $0 * $0 }
                                )
                                // Keep a dragged window where the user moved it; only a canceled slide returns to placement.
                                // If AeroSpace parked the window in a corner mid-glide, don't pull it back onto the new workspace.
                                if outcome != .aborted {
                                    slid = (window, wasRevealing ? placementOrigin : start)
                                }
                            }
                        }
                        guard !Task.isCancelled else { return }
                        if let minimizedToRemember { self?.minimizedWindows[id] = minimizedToRemember }
                        if shouldForgetAeroSpace { AeroSpaceDocking.forget(windowID: tracked?.windowID) }
                        if let rememberWorkspace { AeroSpaceDocking.remember(windowID: tracked?.windowID, workspace: rememberWorkspace) }
                        if shouldHide { app?.hide() }
                        self?.tucks[id] = nil
                        if self?.tuckingState[id]?.token == tuckToken { self?.tuckingState[id] = nil }
                        self?.send(.tuckFinished, to: id)
                        if shouldHide, let app, let slid { self?.moveHome(id, slid.window, to: slid.home, pid: app.processIdentifier) }
                    }
                }
            }
        }
        // Only a window at rest is watched, since a reveal moves and resizes it too.
        if case .revealed = machine.mode {
            observeSize(id, pid: trackedWindows[id]?.pid ?? Self.running(machine.settings)?.processIdentifier,
                        window: trackedWindows[id]?.element)
        } else {
            stopObservingSize(id)
            if machine.mode == .tucked { trackedWindows[id] = nil }
        }
        syncAeroSpaceWatcher()
    }

    /// Tucks the other docked apps still out once `id` is out, except stations showing the same app. Tucking them when
    /// macOS reports `id`'s app in front misses one that comes back to the front meanwhile.
    private func othersGiveWay(to id: String) {
        guard let machine = machines[id], case let .revealed(placement) = machine.mode else { return }
        let app = Self.running(machine.settings)
        let giving = machines.filter { other, out in
            var tucks = out
            return other != id && !tucks.handle(.anotherCameOut(placement)).isEmpty
                && Self.running(out.settings)?.processIdentifier != app?.processIdentifier
        }
        // Hiding the app in front brings Finder forward, which would tuck `id` in turn.
        if giving.values.contains(where: { Self.running($0.settings)?.isActive == true }) { app?.activate() }
        for other in giving.keys { send(.anotherCameOut(placement), to: other) }
    }

    /// Moves the window of `id`, once its app's hiding takes it off the screen, back to where it was out, so an app
    /// brought back another way, such as with ⌘Tab, doesn't show it slid partly behind the bar. A reveal cancels it and
    /// moves the window to its slide's start.
    private func moveHome(_ id: String, _ window: DockedWindowElement, to origin: CGPoint, pid: pid_t) {
        homings[id]?.cancel()
        homings[id] = Task {
            guard await Self.leavesScreen(pid: pid), !Task.isCancelled else { return }
            _ = try? await BlockingWork.run { DockedWindow.move(window, to: origin) }
        }
    }

    /// Converts an AX-coordinate frame to AppKit coordinates and matches it to the display containing its center.
    private func placement(forAXFrame axFrame: CGRect, fallbackDisplay: Int) -> DockedAppPlacement {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let appKit = DockedAppLayout.appKitFrame(from: axFrame, mainHeight: mainHeight)
        let center = CGPoint(x: appKit.midX, y: appKit.midY)
        let screen = NSScreen.screens.first { $0.frame.contains(center) }
            ?? NSScreen.screens.max {
                let a = $0.frame.intersection(appKit)
                let b = $1.frame.intersection(appKit)
                return (a.isNull ? 0 : a.width * a.height) < (b.isNull ? 0 : b.width * b.height)
            }
        let display = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map(Int.init)
            ?? fallbackDisplay
        return DockedAppPlacement(display: display, frame: appKit)
    }

    // MARK: Watching the revealed window (resize, move, minimize, close, workspace)

    /// Watches the window of `id`, out now, so resizes, drags, minimizes and closes are handled.
    private func observeSize(_ id: String, pid: pid_t?, window: DockedWindowElement? = nil) {
        guard let pid, resizeObservers[id] == nil, startingResizeObservers[id] == nil else { return }
        let start = UUID()
        startingResizeObservers[id] = start
        Task { [weak self] in
            let made: (observer: DockedWindowObserver, window: DockedWindowElement, minimized: Bool)? = (try? await BlockingWork.run {
                guard let observer = DockedWindowObserver.make(pid: pid, window: window) else { return nil }
                let watched = observer.watchedWindow
                var value: CFTypeRef?
                let minimized = AXUIElementCopyAttributeValue(watched.element, kAXMinimizedAttribute as CFString, &value) == .success
                    && value as? Bool == true
                return (observer: observer, window: watched, minimized: minimized)
            }) ?? nil
            guard let self, self.startingResizeObservers[id] == start else {
                made?.observer.stop()
                return
            }
            self.startingResizeObservers[id] = nil
            guard case .revealed = self.machines[id]?.mode, let made else {
                made?.observer.stop()
                return
            }
            self.resizeObservers[id] = made.observer
            made.observer.attach()
            if made.minimized {
                self.windowMinimized(made.window)
            }
        }
    }

    private func stopObservingSize(_ id: String) {
        startingResizeObservers[id] = nil
        resizeObservers.removeValue(forKey: id)?.stop()
    }

    /// Keeps the size a docked app's window was resized to, as its `width` and `height`, once the resize settles.
    func windowResized(_ window: DockedWindowElement) {
        for (id, observer) in resizeObservers where observer.watches(window) && observer.isSettled {
            let pid = trackedWindows[id]?.pid ?? machines[id].flatMap { Self.running($0.settings)?.processIdentifier }
            saveSize(of: window, pid: pid, windowID: trackedWindows[id]?.windowID, for: id, after: .milliseconds(800))
        }
    }

    /// Tracks a revealed window moved by the user (updating its placement/display/workspace) or detaches it when
    /// AeroSpace tiles it or sends it to another workspace. Moves during the post-reveal settle period are queued to
    /// reconcile once settled rather than dropped.
    func windowMoved(_ window: DockedWindowElement) {
        let draggingNow = NSEvent.pressedMouseButtons != 0 || DockStation.shared.isDragging
        for (id, observer) in resizeObservers where observer.watches(window) {
            guard reveals[id] == nil, tucks[id] == nil else { continue }
            let wait = max(Duration.milliseconds(180), observer.remainingSettle)
            scheduleMoveCheck(for: id, window: window, delay: wait, wasDrag: draggingNow)
        }
    }

    private func scheduleMoveCheck(for id: String, window: DockedWindowElement, delay: Duration, wasDrag: Bool) {
        if wasDrag { moveWasDrag[id] = true }
        let token = UUID()
        moveChecks.removeValue(forKey: id)?.task.cancel()
        let task = Task { [weak self] in
            defer {
                if self?.moveChecks[id]?.token == token {
                    self?.moveChecks[id] = nil
                    self?.moveWasDrag[id] = nil
                }
            }
            do {
                try await Task.sleep(for: delay)
                while NSEvent.pressedMouseButtons != 0 {
                    self?.moveWasDrag[id] = true
                    try await Task.sleep(for: .milliseconds(50))
                }
            } catch { return }
            guard !Task.isCancelled, let self, self.moveChecks[id]?.token == token,
                  case let .revealed(currentPlacement) = self.machines[id]?.mode,
                  self.trackedWindows[id].map({ CFEqual($0.element.element, window.element) }) ?? true else { return }
            // Keep `moveWasDrag[id]` intact across awaits so an interrupting auto-tuck still sees pending drag evidence.
            let dragged = self.moveWasDrag[id] == true
            if await Self.isMinimized(window) {
                guard !Task.isCancelled, self.moveChecks[id]?.token == token else { return }
                self.windowMinimized(window)
                return
            }
            guard !Task.isCancelled, self.moveChecks[id]?.token == token,
                  case .revealed = self.machines[id]?.mode,
                  self.trackedWindows[id].map({ CFEqual($0.element.element, window.element) }) ?? true else { return }
            let tracked = self.trackedWindows[id]
            let pid = tracked?.pid ?? self.machines[id].flatMap { Self.running($0.settings)?.processIdentifier }
            if let pid, AeroSpaceDocking.isRunning {
                var state = AeroSpaceDocking.WindowState.unmanaged
                var settled = false
                for _ in 0..<3 {
                    let epoch = self.workspaceEpoch
                    let title = await Self.windowTitle(window)
                    state = await AeroSpaceDocking.state(pid: pid, windowID: tracked?.windowID, title: title)
                    guard !Task.isCancelled, self.moveChecks[id]?.token == token,
                          case .revealed = self.machines[id]?.mode,
                          self.trackedWindows[id].map({ CFEqual($0.element.element, window.element) }) ?? true else { return }
                    if self.workspaceEpoch == epoch {
                        settled = true
                        break
                    }
                }
                guard settled else { return }
                switch state {
                case .tiled:
                    self.detach(id, forgetWindowID: tracked?.windowID)
                    return
                case let .floatingHidden(ws):
                    if let revealedWS = tracked?.workspace, ws != revealedWS {
                        self.detach(id, forgetWindowID: tracked?.windowID)
                    } else if self.lastVisibleWorkspaces?.contains(ws) != true {
                        self.moveWasDrag[id] = nil
                        let active = NSRunningApplication(processIdentifier: pid)?.isActive == true
                        self.send(.workspaceChanged(canHide: !active), to: id)
                    } else {
                        self.moveWasDrag[id] = nil
                    }
                    return
                case let .floatingVisible(ws):
                    if let revealedWS = tracked?.workspace, ws != revealedWS, !dragged {
                        // AeroSpace moved the window to another monitor's visible workspace via command: detach it.
                        self.detach(id, forgetWindowID: tracked?.windowID)
                        return
                    }
                    self.trackedWindows[id]?.workspace = ws
                    AeroSpaceDocking.remember(windowID: tracked?.windowID, workspace: ws)
                case .absent:
                    if await Self.isMinimized(window), !Task.isCancelled, self.moveChecks[id]?.token == token {
                        self.windowMinimized(window)
                    } else if !Task.isCancelled, self.moveChecks[id]?.token == token {
                        self.moveWasDrag[id] = nil
                    }
                    return
                case .unknown:
                    self.moveWasDrag[id] = nil
                    return
                case .native, .unmanaged:
                    break
                }
            }
            guard let axFrame = await Self.frame(of: window), !Task.isCancelled,
                  self.moveChecks[id]?.token == token,
                  case .revealed = self.machines[id]?.mode,
                  self.trackedWindows[id].map({ CFEqual($0.element.element, window.element) }) ?? true else { return }
            self.moveWasDrag[id] = nil
            let updated = self.placement(forAXFrame: axFrame, fallbackDisplay: currentPlacement.display)
            self.send(.windowMoved(updated), to: id)
        }
        moveChecks[id] = (token, task)
    }

    /// Detaches a revealed window that AeroSpace tiled or moved away, without hiding the app or saving a tiled size.
    private func detach(_ id: String, forgetWindowID: Int?) {
        homings.removeValue(forKey: id)?.cancel()
        sizeSaves.removeValue(forKey: id)?.task.cancel()
        moveChecks.removeValue(forKey: id)?.task.cancel()
        moveWasDrag[id] = nil
        workspaceChecks.removeValue(forKey: id)?.task.cancel()
        trackedWindows[id] = nil
        AeroSpaceDocking.forget(windowID: forgetWindowID)
        send(.windowDetached, to: id)
    }

    /// Starts an on-demand AeroSpace workspace watcher only while a docked window is revealed on AeroSpace and the bar
    /// doesn't already run `WorkspaceStore` for AeroSpace.
    private func syncAeroSpaceWatcher() {
        let hasRevealedAeroSpace = machines.contains { id, machine in
            if case .revealed = machine.mode { return trackedWindows[id]?.workspace != nil }
            return false
        }
        let workspaceStoreCoversAeroSpace = store?.workspaceStore.source == .aerospace
            && store?.workspaceStore.tracksWorkspaces == true
            && store?.workspaceStore.isRunning == true
        let shouldWatch = hasRevealedAeroSpace && !workspaceStoreCoversAeroSpace
        if !shouldWatch {
            watcherQuery?.task.cancel()
            watcherQuery = nil
            if !workspaceStoreCoversAeroSpace { lastVisibleWorkspaces = nil }
        }
        AeroSpaceDocking.watchWorkspaces(shouldWatch) { [weak self] in
            self?.refreshVisibleWorkspaces()
        }
    }

    private func refreshVisibleWorkspaces() {
        watcherQuery?.task.cancel()
        let token = UUID()
        let task = Task { @MainActor [weak self] in
            defer {
                if self?.watcherQuery?.token == token { self?.watcherQuery = nil }
            }
            guard let visible = await AeroSpaceDocking.currentVisibleWorkspaces(),
                  !Task.isCancelled, let self, self.watcherQuery?.token == token else { return }
            self.reconcileVisibleWorkspaces(visible)
        }
        watcherQuery = (token, task)
    }

    /// Called when AeroSpace's visible workspaces change, so a docked app left behind on an invisible workspace doesn't
    /// stay stuck as revealed (or wait in AeroSpace's corner).
    func workspacesChanged(_ workspaces: [Workspace]) {
        let visible = Set(workspaces.filter(\.isVisible).map(\.name))
        guard !visible.isEmpty else { return }
        reconcileVisibleWorkspaces(visible)
    }

    private func reconcileVisibleWorkspaces(_ visible: Set<String>) {
        let previous = lastVisibleWorkspaces
        lastVisibleWorkspaces = visible
        workspaceEpoch &+= 1
        let epoch = workspaceEpoch
        // Cancel every in-flight workspace check before filtering so returning quickly to workspace A drops B's stale check.
        for id in Array(workspaceChecks.keys) {
            workspaceChecks.removeValue(forKey: id)?.task.cancel()
        }
        // Cancel non-drag move checks whose workspace just returned to view so a stale `.floatingHidden` from the
        // previous workspace cannot tuck a now-visible window.
        for id in Array(moveChecks.keys) where moveWasDrag[id] != true {
            if let ws = trackedWindows[id]?.workspace, visible.contains(ws), previous?.contains(ws) == false {
                moveChecks.removeValue(forKey: id)?.task.cancel()
            }
        }
        // An auto-tuck still gliding when its workspace leaves view skips the rest of the glide so it doesn't pull the
        // window back out of AeroSpace's corner onto the new workspace.
        for id in Array(tuckingState.keys) {
            if let ws = tuckingState[id]?.tracked?.workspace, !visible.contains(ws) {
                tuckingState[id]?.workspaceLeftView = true
            }
        }
        for (id, machine) in machines {
            guard case .revealed = machine.mode, let tracked = trackedWindows[id],
                  let ws = tracked.workspace, !visible.contains(ws) else { continue }
            // Stop any in-flight reverse glide before AeroSpace moves the window off-workspace.
            homings.removeValue(forKey: id)?.cancel()
            let token = UUID()
            let task = Task { [weak self] in
                defer {
                    if self?.workspaceChecks[id]?.token == token { self?.workspaceChecks[id] = nil }
                }
                var state = AeroSpaceDocking.WindowState.unknown
                for attempt in 0..<3 {
                    let title = await Self.windowTitle(tracked.element)
                    state = await AeroSpaceDocking.state(pid: tracked.pid, windowID: tracked.windowID, title: title)
                    guard !Task.isCancelled, let self, self.workspaceChecks[id]?.token == token,
                          self.workspaceEpoch == epoch,
                          case .revealed = self.machines[id]?.mode,
                          self.trackedWindows[id].map({ CFEqual($0.element.element, tracked.element.element) && $0.workspace == ws }) == true
                    else { return }
                    guard state == .unknown, attempt < 2 else { break }
                    try? await Task.sleep(for: .milliseconds(attempt == 0 ? 250 : 500))
                }
                guard !Task.isCancelled, let self, self.workspaceChecks[id]?.token == token,
                      self.workspaceEpoch == epoch,
                      case .revealed = self.machines[id]?.mode,
                      self.trackedWindows[id].map({ CFEqual($0.element.element, tracked.element.element) && $0.workspace == ws }) == true
                else { return }
                switch state {
                case let .floatingVisible(currentWS):
                    if currentWS != ws, !(self.moveWasDrag[id] == true && self.moveChecks[id] != nil) {
                        // The window was sent to another workspace in AeroSpace (e.g. --focus-follows-window): detach it.
                        self.detach(id, forgetWindowID: tracked.windowID)
                    }
                case .tiled:
                    self.detach(id, forgetWindowID: tracked.windowID)
                case let .floatingHidden(currentWS):
                    if currentWS != ws {
                        self.detach(id, forgetWindowID: tracked.windowID)
                    } else {
                        self.homings.removeValue(forKey: id)?.cancel()
                        self.sizeSaves.removeValue(forKey: id)?.task.cancel()
                        let active = NSRunningApplication(processIdentifier: tracked.pid)?.isActive == true
                        if active { self.trackedWindows[id] = nil }
                        self.send(.workspaceChanged(canHide: !active), to: id)
                    }
                case .absent:
                    if await Self.isMinimized(tracked.element), !Task.isCancelled, self.workspaceChecks[id]?.token == token {
                        self.windowMinimized(tracked.element)
                    }
                case .native, .unmanaged, .unknown:
                    break
                }
            }
            workspaceChecks[id] = (token, task)
        }
    }

    /// A size waiting to be kept: the window it reads, and where the station's apps came from when it was resized.
    private struct SizeSave {
        let token: UUID
        let window: DockedWindowElement
        let pid: pid_t?
        let windowID: Int?
        let layer: DockStationEdits.Layer?
        let task: Task<Void, Never>
    }

    /// Keeps the size of `window`, out for `id`, once `delay` passes without another resize. Skips saving when the
    /// window was tiled, moved off its workspace or minimized.
    @discardableResult
    private func saveSize(of window: DockedWindowElement, pid: pid_t?, windowID: Int?,
                          for id: String, after delay: Duration) -> Task<Void, Never> {
        let layer = if let pending = sizeSaves[id] { pending.layer } else { station(of: id).flatMap { station in
            store.flatMap { DockStationEdits.layer(of: station.id, in: $0) }
        } }
        let token = UUID()
        sizeSaves[id]?.task.cancel()
        let task = Task { [weak self] in
            defer {
                if self?.sizeSaves[id]?.token == token { self?.sizeSaves[id] = nil }
            }
            if delay > .zero {
                try? await Task.sleep(for: delay)
                while NSEvent.pressedMouseButtons != 0, !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
            guard !Task.isCancelled, let self, self.sizeSaves[id]?.token == token else { return }
            if await Self.isMinimized(window) { return }
            guard !Task.isCancelled, self.sizeSaves[id]?.token == token else { return }
            if let pid, AeroSpaceDocking.isRunning {
                let title = await Self.windowTitle(window)
                let state = await AeroSpaceDocking.state(pid: pid, windowID: windowID, title: title)
                guard !Task.isCancelled, self.sizeSaves[id]?.token == token else { return }
                switch state {
                case .tiled:
                    self.sizeSaves[id] = nil
                    if case .revealed = self.machines[id]?.mode {
                        self.detach(id, forgetWindowID: windowID)
                    }
                    return
                case .absent:
                    let exists = await Self.windowExists(window, pid: pid)
                    let minimized = exists ? await Self.isMinimized(window) : true
                    guard !Task.isCancelled, self.sizeSaves[id]?.token == token else { return }
                    if !exists || minimized { return }
                case .floatingHidden, .unknown:
                    return
                case .floatingVisible, .native, .unmanaged:
                    break
                }
            }
            // Asking the app waits on it, so the size is read off the main thread.
            let size = try? await BlockingWork.run { DockedWindow.size(of: window.element) } ?? nil
            guard !Task.isCancelled, self.sizeSaves[id]?.token == token else { return }
            self.sizeSaves[id] = nil
            if let size { self.save(size, of: id, layer: layer) }
        }
        sizeSaves[id] = SizeSave(token: token, window: window, pid: pid, windowID: windowID, layer: layer, task: task)
        return task
    }

    /// The station holding `id`, with its apps as they apply now.
    private func station(of id: String) -> (id: String, apps: [DockedAppSettings], settings: DockedAppSettings)? {
        for widget in store?.configuration?.widgets ?? [] {
            guard let apps = widget.dockedApps,
                  let settings = apps.first(where: { Self.entryID(station: widget.id, app: $0.app) == id }) else { continue }
            return (widget.id, apps, settings)
        }
        return nil
    }

    /// Saves `size` where the station's apps came from when the window was resized, `layer`.
    func save(_ size: CGSize, of id: String, layer: DockStationEdits.Layer?) {
        guard let store else { return }
        do {
            // The resize belongs to the profile that set the apps then, not to one that came on since.
            guard let station = station(of: id), DockStationEdits.layer(of: station.id, in: store) == layer else {
                throw CommandFailure(message: "The station’s apps changed while the window was resized.")
            }
            guard let resized = DockStationEdits.resizing(station.settings.app, to: size, in: station.apps) else { return }
            try DockStationEdits.save(resized, of: station.id, in: store)
        } catch {
            lastNotice = errorMessage(error)
            FeedbackToast.shared.show("Couldn’t keep the window’s size", detail: errorMessage(error),
                                      symbol: "exclamationmark.triangle.fill", tone: .warning)
        }
    }

    private struct RevealResult: Sendable {
        let succeeded: Bool
        var failureReason: String?
        var failureDetail: String?
        /// The app a canceled reveal leaves showing, for its owner to hide.
        var shown: pid_t?
        var pid: pid_t?
        var window: DockedWindowElement?
        var windowID: Int?
        var workspace: String?
        var leftWorkspace = false
    }

    /// Kept off the main actor, so a profile reload that the app coming forward starts doesn't stop the glide.
    nonisolated private static func reveal(_ settings: DockedAppSettings, at placement: DockedAppPlacement, screen: Int?,
                                           visibleAX: CGRect?, preferredMinimized: DockedWindowElement?, atBottom: Bool,
                                           slides: Bool, mainHeight: CGFloat, frame: Double,
                                           onActivate: @escaping @MainActor @Sendable () -> Void,
                                           lostFocus: @escaping @MainActor @Sendable () -> Bool) async -> RevealResult {
        let trusted = AXIsProcessTrusted()
        guard trusted else {
            return RevealResult(succeeded: false, failureReason: "Allow Accessibility to dock apps",
                                failureDetail: "Privacy & Security › Accessibility")
        }
        let wasRunning = running(settings) != nil
        guard let app = await launch(settings) else {
            return RevealResult(succeeded: false, failureReason: "Couldn’t open app", failureDetail: settings.app)
        }
        if Task.isCancelled { return RevealResult(succeeded: false, shown: wasRunning ? nil : app.processIdentifier) }
        let pid = app.processIdentifier
        // Inspect the app's existing window once so handover, placement and observation target the same window.
        let initial = await inspectWindow(pid: pid, preferredMinimized: preferredMinimized)
        let reopens = wasRunning && initial.count == 0
        let wasMinimized = initial.isMinimized
        let slides = slides && !reopens && !wasMinimized
        let targetFrame = DockedAppLayout.accessibilityFrame(placement.frame, mainHeight: mainHeight)
        let startOffset: CGFloat = slides ? (atBottom ? slide : -slide) : 0
        let initialFrame = CGRect(x: targetFrame.minX, y: targetFrame.minY + startOffset,
                                  width: targetFrame.width, height: targetFrame.height)

        var targetWindow = initial.window
        var targetWindowID = initial.windowID
        var targetTitle = initial.title
        var aeroSpaceWorkspace: String?
        var handedOver = screen == nil
        var handoverElapsed: Duration = .zero
        var handoverFailures = 0
        let handoverBudget = Duration.milliseconds(2500)

        if wasMinimized, let minWindow = targetWindow {
            // AeroSpace omits minimized windows from its tree until they unminimize, so deminiaturize first and wait
            // for macOS's Dock restore before handing over and placing.
            if await MainActor.run(body: { app.isHidden }) {
                await unlessCanceled { _ = app.unhide() }
            }
            await unminimize(minWindow)
            _ = await waitUntilUnminimized(minWindow, pid: pid, windowID: targetWindowID)
            if Task.isCancelled { return RevealResult(succeeded: false, shown: pid) }
            handedOver = screen == nil
        } else {
            if !handedOver, let screen {
                let readyDeadline = ContinuousClock.now + .milliseconds(1500)
                switch await AeroSpaceDocking.isReady(pid: pid, windowID: targetWindowID, title: targetTitle,
                                                      screen: screen, deadline: readyDeadline) {
                case .notManaged:
                    handedOver = true
                case let .ready(ws):
                    handedOver = true
                    aeroSpaceWorkspace = ws
                case .needsHandover:
                    handedOver = false
                }
            }
            // AeroSpace lets go of a window only once its app shows. Otherwise the app stays hidden until it comes forward.
            if !handedOver {
                // A tucked window waits where it was out, so it moves to the slide's start before it shows there.
                if await MainActor.run(body: { app.isHidden }), !Task.isCancelled {
                    _ = await place(window: targetWindow, pid: pid, frame: initialFrame, within: visibleAX, unminimizeIfNeeded: false)
                }
                await unlessCanceled { _ = app.unhide() }
            }
            if reopens, !Task.isCancelled { await reopen(settings) }
        }

        // A freshly launched app opens its window a moment later.
        for attempt in 0..<30 {
            if Task.isCancelled { return RevealResult(succeeded: false, shown: pid) }
            if await lostFocus() {
                await unlessCanceled { _ = app.hide() }
                return RevealResult(succeeded: false)
            }
            if let existing = targetWindow {
                if targetWindowID == nil || targetTitle == nil {
                    let identity = await inspectElement(existing)
                    targetWindowID = targetWindowID ?? identity.windowID
                    targetTitle = identity.title ?? targetTitle
                }
            } else {
                let inspected = await inspectWindow(pid: pid, preferredMinimized: nil)
                if let found = inspected.window {
                    targetWindow = found
                    targetWindowID = inspected.windowID
                    targetTitle = inspected.title
                }
            }
            if !handedOver, let screen {
                let remaining = max(.zero, handoverBudget - handoverElapsed)
                let started = ContinuousClock.now
                let outcome = await handOver(pid: pid, window: targetWindow, windowID: targetWindowID,
                                             title: targetTitle, screen: screen,
                                             maxAttempts: targetWindow == nil ? 1 : 8,
                                             budget: remaining)
                handoverElapsed += started.duration(to: .now)
                switch outcome {
                case let .ready(ws):
                    handedOver = true
                    aeroSpaceWorkspace = ws
                case .failed:
                    handoverFailures += 1
                    if handoverFailures >= 2 || handoverElapsed >= .seconds(2) {
                        handedOver = true
                    } else {
                        try? await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                case .notYet:
                    if let existing = targetWindow, !(await windowExists(existing, pid: pid)) {
                        targetWindow = nil
                        targetWindowID = nil
                        targetTitle = nil
                        aeroSpaceWorkspace = nil
                    }
                    if attempt >= 20 || handoverElapsed >= handoverBudget {
                        handedOver = true
                    } else {
                        // AeroSpace waits for a window that an app without one opens only when asked.
                        if attempt == 5, !reopens, !wasMinimized { await reopen(settings) }
                        try? await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                }
                // AeroSpace's commands end early once the reveal is canceled, and the window must not move after that.
                if Task.isCancelled { return RevealResult(succeeded: false, shown: pid) }
            }
            guard let placed = await place(window: targetWindow, pid: pid, frame: initialFrame, within: visibleAX,
                                           unminimizeIfNeeded: true) else {
                if let existing = targetWindow, !(await windowExists(existing, pid: pid)) {
                    targetWindow = nil
                    targetWindowID = nil
                    targetTitle = nil
                    aeroSpaceWorkspace = nil
                    handedOver = screen == nil
                }
                // A hidden app without a window opens one only once it shows.
                if attempt == 0 { await unlessCanceled { _ = app.unhide() } }
                if attempt == 5, !reopens, !wasMinimized { await reopen(settings) }
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            // Whatever canceled the reveal, a tuck or another reveal, takes the window from here.
            if Task.isCancelled { return RevealResult(succeeded: false) }
            let window = placed.window
            let resolvedID = targetWindowID ?? placed.windowID
            let finalTargetOrigin = visibleAX.map {
                DockedAppLayout.clampedOrigin(for: targetFrame.origin, size: placed.actualSize, within: $0)
            } ?? targetFrame.origin

            // A window unhidden before its app is in front shows behind the front app's windows, and a raise can't
            // lift it past them, so the hidden app comes forward with its window already where the slide starts.
            // Check cancellation and focus loss in the same main-actor turn as `activate()` so an intervening app
            // switch cannot lose focus back to the docked app.
            let activated = await MainActor.run { () -> Bool in
                guard !Task.isCancelled else { return false }
                if lostFocus() {
                    _ = app.hide()
                    return false
                }
                onActivate()
                _ = app.activate()
                return true
            }
            guard activated else { return RevealResult(succeeded: false) }
            if await !showsWindow(pid: pid) { await unlessCanceled { _ = app.unhide() } }
            if !Task.isCancelled, !(await lostFocus()) {
                _ = try? await BlockingWork.run { DockedWindow.raise(window) }
            }
            if slides, !Task.isCancelled, !(await lostFocus()) {
                let outcome = await glide(window, x: finalTargetOrigin.x, from: placed.origin.y, to: finalTargetOrigin.y,
                                          duration: 0.22, frame: frame,
                                          shouldAbort: lostFocus) {
                    1 - pow(1 - $0, 3)
                }
                // A window that won't take its last step is asked again with time to answer, then hidden.
                if outcome == .incomplete, !Task.isCancelled, !(await lostFocus()),
                   (try? await BlockingWork.run { DockedWindow.move(window, to: finalTargetOrigin, timeout: 1) }) != true {
                    await unlessCanceled { _ = app.hide() }
                    return RevealResult(succeeded: false, failureReason: "Couldn’t position window")
                }
            }

            // AeroSpace applies floating frames and `on-window-detected` rules asynchronously after its CLI returns,
            // so verify once it settles and re-assert the docked frame if AeroSpace nudged or re-tiled the window.
            var leftWorkspace = false
            if !Task.isCancelled, !(await lostFocus()), let screen, await AeroSpaceDocking.isRunning {
                try? await Task.sleep(for: .milliseconds(slides ? 80 : 120))
                let stillActive = await MainActor.run { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
                if !Task.isCancelled, !(await lostFocus()), stillActive {
                    let settleDeadline = ContinuousClock.now + .milliseconds(1500)
                    let title = await windowTitle(window)
                    let state = await AeroSpaceDocking.state(pid: pid, windowID: resolvedID, title: title,
                                                             deadline: settleDeadline)
                    // When initial handover fell back to Accessibility, check the screen's destination workspace
                    // before accepting whatever workspace AeroSpace reports.
                    let expectedWorkspace: String? = if let known = aeroSpaceWorkspace {
                        known
                    } else {
                        await AeroSpaceDocking.workspace(forScreen: screen, deadline: settleDeadline)
                    }
                    let needsRehandover: Bool
                    switch state {
                    case .tiled:
                        needsRehandover = true
                    case let .floatingHidden(ws):
                        if let expected = expectedWorkspace {
                            if ws != expected {
                                needsRehandover = true
                            } else {
                                aeroSpaceWorkspace = ws
                                needsRehandover = false
                                leftWorkspace = true
                            }
                        } else {
                            needsRehandover = false
                        }
                    case let .floatingVisible(ws):
                        if let expected = expectedWorkspace {
                            if ws != expected {
                                needsRehandover = true
                            } else {
                                aeroSpaceWorkspace = ws
                                needsRehandover = false
                            }
                        } else {
                            needsRehandover = false
                        }
                    case .native, .absent, .unmanaged, .unknown:
                        needsRehandover = false
                    }
                    if needsRehandover, !Task.isCancelled, !(await lostFocus()),
                       await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }) {
                        if case let .ready(ws) = await AeroSpaceDocking.prepare(pid: pid, windowID: resolvedID,
                                                                                title: title, screen: screen,
                                                                                deadline: settleDeadline) {
                            aeroSpaceWorkspace = ws
                        }
                        try? await Task.sleep(for: .milliseconds(60))
                    }
                    if !leftWorkspace, !Task.isCancelled, !(await lostFocus()),
                       await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }),
                       let actual = await Self.frame(of: window),
                       !Task.isCancelled, !(await lostFocus()),
                       await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }) {
                        let expectedOrigin = visibleAX.map {
                            DockedAppLayout.clampedOrigin(for: targetFrame.origin, size: actual.size, within: $0)
                        } ?? targetFrame.origin
                        let drifted = abs(actual.minX - expectedOrigin.x) > 2 || abs(actual.minY - expectedOrigin.y) > 2
                        if drifted || needsRehandover {
                            let corrected = await place(window: window, pid: pid, frame: targetFrame, within: visibleAX, unminimizeIfNeeded: false)
                            if corrected == nil, drifted, !Task.isCancelled, !(await lostFocus()) {
                                await unlessCanceled { _ = app.hide() }
                                return RevealResult(succeeded: false, failureReason: "Couldn’t position window")
                            }
                            if corrected != nil, !Task.isCancelled, !(await lostFocus()),
                               await MainActor.run(body: { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }) {
                                _ = try? await BlockingWork.run { DockedWindow.raise(window) }
                            }
                        }
                    }
                }
            }
            return RevealResult(succeeded: !Task.isCancelled, pid: pid, window: window,
                                windowID: resolvedID, workspace: aeroSpaceWorkspace, leftWorkspace: leftWorkspace)
        }
        if Task.isCancelled { return RevealResult(succeeded: false, shown: pid) }
        await unlessCanceled { _ = app.hide() }
        return RevealResult(succeeded: false, failureReason: "Couldn’t position window",
                            failureDetail: "Open a standard window in the app first")
    }

    private struct InspectedWindow: Sendable {
        let window: DockedWindowElement?
        let windowID: Int?
        let title: String?
        let isMinimized: Bool
        let count: Int?
    }

    nonisolated private static func inspectWindow(pid: pid_t, preferredMinimized: DockedWindowElement?) async -> InspectedWindow {
        (try? await BlockingWork.run {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.5)
            let standard = DockedWindow.windows(of: app)
            let count = standard?.count
            var chosen: AXUIElement?
            // If this station's window was minimized, prefer it over another open window of the same app while it
            // still exists and stays minimized.
            if let preferred = preferredMinimized,
               let match = standard?.first(where: { CFEqual($0, preferred.element) }) {
                var minValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(match, kAXMinimizedAttribute as CFString, &minValue) == .success,
                   minValue as? Bool == true {
                    chosen = match
                }
            }
            guard let element = chosen ?? DockedWindow.front(of: app) else {
                return InspectedWindow(window: nil, windowID: nil, title: nil, isMinimized: false, count: count)
            }
            let window = DockedWindowElement(element: element)
            var titleValue: CFTypeRef?
            let title = AXUIElementCopyAttributeValue(element, kAXTitleAttribute as CFString, &titleValue) == .success
                ? titleValue as? String : nil
            var minValue: CFTypeRef?
            let minimized = AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minValue) == .success
                && minValue as? Bool == true
            return InspectedWindow(window: window, windowID: DockedWindow.windowID(of: element),
                                   title: title, isMinimized: minimized, count: count)
        }) ?? InspectedWindow(window: nil, windowID: nil, title: nil, isMinimized: false, count: nil)
    }

    nonisolated private static func inspectElement(_ window: DockedWindowElement) async -> (windowID: Int?, title: String?) {
        (try? await BlockingWork.run {
            AXUIElementSetMessagingTimeout(window.element, 0.25)
            var titleValue: CFTypeRef?
            let title = AXUIElementCopyAttributeValue(window.element, kAXTitleAttribute as CFString, &titleValue) == .success
                ? titleValue as? String : nil
            return (DockedWindow.windowID(of: window.element), title)
        }) ?? (nil, nil)
    }

    /// False when the element is confirmed invalid or the app answers with live standard windows that no longer include it.
    nonisolated private static func windowExists(_ window: DockedWindowElement, pid: pid_t) async -> Bool {
        (try? await BlockingWork.run {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.25)
            if let standard = DockedWindow.windows(of: app), !standard.isEmpty {
                return standard.contains { CFEqual($0, window.element) }
            }
            AXUIElementSetMessagingTimeout(window.element, 0.25)
            var role: CFTypeRef?
            return AXUIElementCopyAttributeValue(window.element, kAXRoleAttribute as CFString, &role) != .invalidUIElement
        }) ?? true
    }

    nonisolated private static func isMinimized(_ window: DockedWindowElement) async -> Bool {
        (try? await BlockingWork.run {
            AXUIElementSetMessagingTimeout(window.element, 0.25)
            var value: CFTypeRef?
            return AXUIElementCopyAttributeValue(window.element, kAXMinimizedAttribute as CFString, &value) == .success
                && value as? Bool == true
        }) ?? false
    }

    nonisolated private static func unminimize(_ window: DockedWindowElement) async {
        _ = try? await BlockingWork.run {
            AXUIElementSetMessagingTimeout(window.element, 1)
            AXUIElementSetAttributeValue(window.element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
    }

    /// Waits for macOS to finish deminiaturizing `window` and put it on screen before AeroSpace inspects or moves it.
    nonisolated private static func waitUntilUnminimized(_ window: DockedWindowElement, pid: pid_t, windowID: Int?) async -> Bool {
        for _ in 0..<60 where !Task.isCancelled {
            if !(await isMinimized(window)), await hasOnScreenWindow(pid: pid, windowID: windowID) {
                // Give WindowServer a beat to complete the Dock restore animation so its final frame doesn't overwrite ours.
                try? await Task.sleep(for: .milliseconds(150))
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    nonisolated private static func hasOnScreenWindow(pid: pid_t, windowID: Int?) async -> Bool {
        (try? await BlockingWork.run {
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            if let windowID {
                return windows.contains {
                    $0[kCGWindowNumber as String] as? Int == windowID && ($0[kCGWindowAlpha as String] as? Double ?? 1) > 0
                }
            }
            return showsWindow(of: pid, over: nil, in: windows)
        }) ?? false
    }

    nonisolated private static func frame(of window: DockedWindowElement) async -> CGRect? {
        (try? await BlockingWork.run { () -> CGRect? in
            AXUIElementSetMessagingTimeout(window.element, 0.25)
            guard let origin = DockedWindow.origin(of: window), let size = DockedWindow.size(of: window.element) else { return nil }
            return CGRect(origin: origin, size: size)
        }) ?? nil
    }

    nonisolated private static func windowTitle(_ window: DockedWindowElement) async -> String? {
        (try? await BlockingWork.run { () -> String? in
            AXUIElementSetMessagingTimeout(window.element, 0.25)
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window.element, kAXTitleAttribute as CFString, &value) == .success else { return nil }
            return value as? String
        }) ?? nil
    }

    private struct PlacedWindow: Sendable {
        let window: DockedWindowElement
        let windowID: Int?
        let origin: CGPoint
        let actualSize: CGSize
    }

    /// Places `target` (or the app's front window) at `frame`, clamping its origin into `visible` if the app enforces
    /// a minimum size larger than requested.
    nonisolated private static func place(window target: DockedWindowElement?, pid: pid_t, frame: CGRect,
                                          within visible: CGRect?, unminimizeIfNeeded: Bool) async -> PlacedWindow? {
        (try? await BlockingWork.run { () -> PlacedWindow? in
            let element: AXUIElement
            if let target {
                element = target.element
                AXUIElementSetMessagingTimeout(element, 1)
            } else {
                let app = AXUIElementCreateApplication(pid)
                AXUIElementSetMessagingTimeout(app, 1)
                guard let front = DockedWindow.front(of: app) else { return nil }
                element = front
            }
            if unminimizeIfNeeded {
                var minValue: CFTypeRef?
                if AXUIElementCopyAttributeValue(element, kAXMinimizedAttribute as CFString, &minValue) == .success,
                   minValue as? Bool == true {
                    AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
                }
            }
            var size = frame.size
            var origin = frame.origin
            guard let sizeValue = AXValueCreate(.cgSize, &size), let originValue = AXValueCreate(.cgPoint, &origin) else { return nil }
            // Moving first keeps a window that grows from overflowing the screen it lands on.
            AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, originValue)
            AXUIElementSetAttributeValue(element, kAXSizeAttribute as CFString, sizeValue)
            let actualSize = DockedWindow.size(of: element) ?? frame.size
            var finalOrigin = visible.map {
                DockedAppLayout.clampedOrigin(for: frame.origin, size: actualSize, within: $0)
            } ?? frame.origin
            guard let finalValue = AXValueCreate(.cgPoint, &finalOrigin),
                  AXUIElementSetAttributeValue(element, kAXPositionAttribute as CFString, finalValue) == .success else { return nil }
            return PlacedWindow(window: DockedWindowElement(element: element),
                                windowID: DockedWindow.windowID(of: element),
                                origin: finalOrigin, actualSize: actualSize)
        }) ?? nil
    }

    /// Runs `work` on the main actor unless the reveal is canceled. A tuck cancels the reveal and hides the app there
    /// too, so it can't come between the check and `work`, and a canceled reveal never shows the app again.
    nonisolated private static func unlessCanceled(_ work: @MainActor @Sendable () -> Void) async {
        await MainActor.run { if !Task.isCancelled { work() } }
    }

    /// Asks a running app without a window to open one, as a click on its Dock icon does.
    nonisolated private static func reopen(_ settings: DockedAppSettings) async {
        guard let url = applicationURL(settings) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        _ = try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// How far the window slides in from the bar and back.
    nonisolated private static let slide: CGFloat = 22

    /// One frame at the main display's refresh rate, at least 60 a second.
    private static var frameDuration: Double { 1 / Double(max(NSScreen.main?.maximumFramesPerSecond ?? 60, 60)) }

    /// Whether the app shows a window within about a second, over `area` when given, in Accessibility's coordinates.
    /// An app coming forward can stay busy for a few hundred milliseconds before it shows its windows, well after macOS
    /// reports it active and unhidden.
    nonisolated private static func showsWindow(pid: pid_t, over area: CGRect? = nil) async -> Bool {
        for _ in 0..<100 where !Task.isCancelled {
            let shown = (try? await BlockingWork.run {
                let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]] ?? []
                return showsWindow(of: pid, over: area, in: windows)
            }) ?? false
            if shown { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Whether the app's windows on the screen leave it within about a second, as hiding it takes effect.
    nonisolated private static func leavesScreen(pid: pid_t) async -> Bool {
        let shown = (try? await BlockingWork.run { () -> [CGWindowID] in
            let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] ?? []
            return windows.compactMap { window in
                guard window[kCGWindowOwnerPID as String] as? pid_t == pid, window[kCGWindowLayer as String] as? Int == 0
                else { return nil }
                return window[kCGWindowNumber as String] as? CGWindowID
            }
        }) ?? []
        guard !shown.isEmpty else { return true }
        // Only the app's own windows are looked up again, rather than every window on the screen.
        for _ in 0..<50 where !Task.isCancelled {
            let gone = (try? await BlockingWork.run {
                var ids = shown.map { UnsafeRawPointer(bitPattern: UInt($0)) }
                guard let list = CFArrayCreate(nil, &ids, ids.count, nil) else { return true }
                let described = CGWindowListCreateDescriptionFromArray(list) as? [[String: Any]] ?? []
                return !described.contains { $0[kCGWindowIsOnscreen as String] as? Bool == true }
            }) ?? true
            if gone { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    /// Whether `windows`, as `CGWindowListCopyWindowInfo` lists them, hold a visible ordinary window of the app `pid`
    /// over `area`, or anywhere without one.
    nonisolated static func showsWindow(of pid: pid_t, over area: CGRect?, in windows: [[String: Any]]) -> Bool {
        windows.contains { window in
            guard window[kCGWindowOwnerPID as String] as? pid_t == pid, window[kCGWindowLayer as String] as? Int == 0,
                  (window[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { return false }
            guard let area else { return true }
            guard let bounds = window[kCGWindowBounds as String] as? [String: Any],
                  let frame = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return frame.intersects(area)
        }
    }

    /// Asks AeroSpace to let go of the window a few times in quick succession, since it notices the app unhide a
    /// moment later. Returns `.notYet` while the app has no window AeroSpace knows, or `.failed` on a CLI error.
    private static func handOver(pid: pid_t, window: DockedWindowElement?, windowID: Int?, title: String?,
                                 screen: Int, maxAttempts: Int, budget: Duration) async -> AeroSpaceDocking.Outcome {
        guard budget > .zero else { return .notYet }
        let clock = ContinuousClock()
        let deadline = clock.now + budget
        var resolvedID = windowID
        var resolvedTitle = title
        for attempt in 0..<maxAttempts {
            if Task.isCancelled { return .notYet }
            if attempt > 0, clock.now >= deadline { return .notYet }
            if resolvedID == nil || resolvedTitle == nil {
                if let window {
                    let identity = await inspectElement(window)
                    resolvedID = resolvedID ?? identity.windowID
                    resolvedTitle = identity.title ?? resolvedTitle
                } else {
                    let inspected = await inspectWindow(pid: pid, preferredMinimized: nil)
                    resolvedID = inspected.windowID ?? resolvedID
                    resolvedTitle = inspected.title ?? resolvedTitle
                }
            }
            let outcome = await AeroSpaceDocking.prepare(pid: pid, windowID: resolvedID, title: resolvedTitle,
                                                         screen: screen, deadline: deadline)
            switch outcome {
            case .ready, .failed: return outcome
            case .notYet:
                if attempt + 1 < maxAttempts, clock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
        return .notYet
    }

    private enum GlideOutcome {
        case arrived
        case incomplete
        case aborted
    }

    /// Slides the window's top edge from `start` to `end`, in Accessibility's coordinates, over `duration` seconds
    /// along `curve`, one step every `frame` seconds. Each frame goes where the time says rather than one step further,
    /// so a slow frame shortens the slide instead of stretching it. A brief stall pauses instead of jumping, while a
    /// wall-clock cap prevents a sluggish app from lingering mid-slide.
    @discardableResult
    nonisolated private static func glide(_ window: DockedWindowElement, x: CGFloat, from start: CGFloat, to end: CGFloat,
                                          duration: Double, frame: Double, abortIfDisplaced: Bool = false,
                                          shouldAbort: (@Sendable () async -> Bool)? = nil,
                                          curve: @Sendable (Double) -> Double) async -> GlideOutcome {
        let clock = ContinuousClock()
        let started = clock.now
        let maxDuration = max(duration * 2.5, 0.4)
        var last = started
        var played = 0.0
        var arrived = false
        while played < duration, !Task.isCancelled {
            if let shouldAbort, await shouldAbort() { return .aborted }
            let now = clock.now
            let total = started.duration(to: now)
            let totalSeconds = Double(total.components.seconds) + Double(total.components.attoseconds) / 1e18
            if totalSeconds >= maxDuration {
                played = duration
            } else {
                let elapsed = last.duration(to: now)
                let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
                played = min(played + (seconds > 0.05 ? frame : seconds), duration)
            }
            last = now
            let origin = CGPoint(x: x, y: (start + (end - start) * CGFloat(curve(played / duration))).rounded())
            let step: (moved: Bool, displaced: Bool) = (try? await BlockingWork.run {
                if abortIfDisplaced, let current = DockedWindow.origin(of: window), abs(current.x - x) > 50 {
                    return (moved: false, displaced: true)
                }
                return (moved: DockedWindow.move(window, to: origin), displaced: false)
            }) ?? (moved: false, displaced: false)
            if step.displaced { return .aborted }
            arrived = played >= duration && step.moved
            if played < duration { try? await Task.sleep(for: .seconds(frame)) }
        }
        return arrived ? .arrived : .incomplete
    }

    private static func launch(_ settings: DockedAppSettings) async -> NSRunningApplication? {
        if let running = running(settings) { return running }
        guard let url = applicationURL(settings) else { return nil }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        return try? await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    /// The app running now: one that just quit can still be listed as it goes.
    nonisolated static func running(_ settings: DockedAppSettings) -> NSRunningApplication? {
        if settings.isPath {
            let path = URL(filePath: (settings.app as NSString).expandingTildeInPath).standardizedFileURL
            return NSWorkspace.shared.runningApplications.first { !$0.isTerminated && $0.bundleURL?.standardizedFileURL == path }
        }
        return NSRunningApplication.runningApplications(withBundleIdentifier: settings.app).first { !$0.isTerminated }
    }

    nonisolated static func applicationURL(_ settings: DockedAppSettings) -> URL? {
        if settings.isPath {
            let url = URL(filePath: (settings.app as NSString).expandingTildeInPath)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return NSWorkspace.shared.urlForApplication(withBundleIdentifier: settings.app)
    }

    /// The app's icon, or a generic one while it isn't installed.
    nonisolated static func icon(_ settings: DockedAppSettings) -> NSImage {
        forgetIfGone(settings)
        if let cached = metadataCache.withLock({ $0.icons[settings.app] }) { return cached }
        let url = applicationURL(settings)
        guard let image = running(settings)?.icon ?? url.map({ NSWorkspace.shared.icon(forFile: $0.path) }) else {
            return NSWorkspace.shared.icon(for: .application)
        }
        metadataCache.withLock { cache in
            if cache.icons.count >= 128 { cache.icons.removeAll(keepingCapacity: true) }
            cache.icons[settings.app] = image
            cache.remember(url, for: settings.app)
        }
        return image
    }

    // MARK: Watching

    private func watch(_ watches: Bool) {
        guard watches == observers.isEmpty else { return }
        guard watches else {
            for observer in observers { observer.center.removeObserver(observer.token) }
            observers = []
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
            return
        }
        let center = NSWorkspace.shared.notificationCenter
        observers.append((center, center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let pid = app?.processIdentifier
            MainActor.assumeIsolated { DockedApps.shared.activated(pid) }
        }))
        observers.append((center, center.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { note in
            guard let pid = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier else { return }
            MainActor.assumeIsolated { DockedApps.shared.bringingBack(.unhid(pid, now: .now)) }
        }))
        observers.append((center, center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            let bundleID = app?.bundleIdentifier
            let url = app?.bundleURL
            MainActor.assumeIsolated {
                DockedApps.shared.terminated(bundleID: bundleID, url: url)
                DockedApps.shared.refreshOpenApps()
            }
        }))
        observers.append((center, center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DockedApps.shared.refreshOpenApps() }
        }))
        observers.append((.default, NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
                                                                           object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { DockedApps.shared.displaysChanged() }
        }))
        // Escape reaches the docked app, which is in front, so only a monitor of every app's keys hears it.
        keyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard event.keyCode == 53 else { return }
            MainActor.assumeIsolated { DockedApps.shared.escapePressed() }
        }
    }

    private func activated(_ pid: pid_t?) {
        let stations = machines.filter { pid != nil && Self.running($0.value.settings)?.processIdentifier == pid }
        let showing = stations.contains { id, machine in machine.isOut || tuckingState[id]?.canReactivate == true }
        bringingBack(.activated(pid, tucked: !stations.isEmpty && !showing, now: .now))
        let incoming = machines.first { _, machine in
            guard case .revealing = machine.mode else { return false }
            return Self.running(machine.settings)?.processIdentifier == pid
        }
        let own = isOwnProcess(pid)
        let isPermissionPrompt = pid.flatMap { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
            .map(AppWatcher.permissionPrompts.contains) == true
        let anyTucking = machines.values.contains { if case .tucking = $0.mode { true } else { false } }
        for id in Array(machines.keys) {
            guard let machine = machines[id] else { continue }
            // Switching back to a docked app while it's still auto-tucking cancels the tuck so it doesn't hide in front of the user.
            if case .tucking = machine.mode, let pid, incoming == nil,
               let state = tuckingState[id], state.canReactivate,
               Self.running(state.settings)?.processIdentifier == pid {
                let cancelledTuck = tucks.removeValue(forKey: id)
                cancelledTuck?.cancel()
                tuckingState[id] = nil
                if let tracked = state.tracked { trackedWindows[id] = tracked }
                send(.reactivated(state.placement), to: id)
                othersGiveWay(to: id)
                if let tracked = state.tracked, let startOrigin = state.startOrigin {
                    let window = tracked.element
                    let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                    let frame = Self.frameDuration
                    homings[id]?.cancel()
                    homings[id] = Task { [weak self] in
                        // Wait for any in-flight glide step from the cancelled tuck before reversing the glide.
                        await cancelledTuck?.value
                        guard !Task.isCancelled, case .revealed = self?.machines[id]?.mode else { return }
                        let current = (try? await BlockingWork.run { DockedWindow.origin(of: window) }) ?? nil
                        guard !Task.isCancelled, case .revealed = self?.machines[id]?.mode else { return }
                        if !reduceMotion, let current, abs(current.y - startOrigin.y) > 1 {
                            let fraction = min(Double(abs(current.y - startOrigin.y) / Self.slide), 1)
                            let duration = max(0.06, 0.16 * fraction)
                            let outcome = await Self.glide(
                                window, x: startOrigin.x, from: current.y, to: startOrigin.y,
                                duration: duration, frame: frame,
                                abortIfDisplaced: AeroSpaceDocking.isRunning,
                                shouldAbort: { [weak self] in
                                    await MainActor.run {
                                        if case .revealed = self?.machines[id]?.mode { return false }
                                        return true
                                    }
                                },
                                curve: { 1 - pow(1 - $0, 3) }
                            )
                            if outcome == .incomplete, !Task.isCancelled, case .revealed = self?.machines[id]?.mode {
                                _ = try? await BlockingWork.run { DockedWindow.move(window, to: startOrigin) }
                            }
                        } else {
                            _ = try? await BlockingWork.run { DockedWindow.move(window, to: startOrigin) }
                        }
                    }
                }
                if state.pendingDrag, let window = state.tracked?.element {
                    scheduleMoveCheck(for: id, window: window, delay: .milliseconds(180), wasDrag: true)
                }
                continue
            }
            guard machine.isOut else { continue }
            if let pid, let incoming, let placement = incoming.value.placement, machine.givesWay(to: placement) {
                swapOut(id, for: pid, from: incoming.key, at: placement)
                continue
            }
            let docked = Self.running(machine.settings)?.processIdentifier
            if case .revealing = machine.mode {
                if docked != nil, docked == pid {
                    revealActivated.insert(id)
                    revealingLostFocus.remove(id)
                } else if !own, !isPermissionPrompt, machine.settings.autoTuck,
                          revealActivated.contains(id) || !anyTucking {
                    revealingLostFocus.insert(id)
                }
            }
            // The app coming back to the front stays out, at least until the other app is out: a swap waiting to hide
            // it is called off.
            if docked != nil, docked == pid, case .revealed = machine.mode { tucks.removeValue(forKey: id)?.cancel() }
            // StableBar's own windows, such as a popup, don't take the docked app away.
            send(.appActivated(isDockedApp: own || (docked != nil && docked == pid)), to: id)
        }
    }

    /// Hands `event` to `broughtBack` and hides again the docked app it names, unless a station shows that app.
    private func bringingBack(_ event: BroughtBackStateMachine.Event) {
        for case let .keepHidden(pid) in broughtBack.handle(event) {
            let stations = machines.filter { Self.running($0.value.settings)?.processIdentifier == pid }
            guard !stations.values.contains(where: \.isOut), let id = stations.keys.first else { continue }
            send(.broughtBack, to: id)
        }
    }

    /// Marks the docked app tucked without hiding it when the user minimizes its window into the Dock, and guards
    /// against macOS bringing back a previously tucked docked app.
    func windowMinimized(_ window: DockedWindowElement) {
        let minimized = resizeObservers.filter { $0.value.watches(window) }
        guard !minimized.isEmpty else { return }
        let pid = minimized.keys.lazy.compactMap {
            self.trackedWindows[$0]?.pid ?? self.machines[$0].flatMap { Self.running($0.settings)?.processIdentifier }
        }.first
        for id in minimized.keys {
            resizeObservers[id] = nil
            homings.removeValue(forKey: id)?.cancel()
            sizeSaves.removeValue(forKey: id)?.task.cancel()
            moveChecks.removeValue(forKey: id)?.task.cancel()
            moveWasDrag[id] = nil
            workspaceChecks.removeValue(forKey: id)?.task.cancel()
            let tracked = trackedWindows.removeValue(forKey: id)
            if let tracked { minimizedWindows[id] = tracked }
            AeroSpaceDocking.forget(windowID: tracked?.windowID)
            send(.windowMinimized, to: id)
        }
        let token = UUID()
        broughtBackToken = token
        bringingBack(.outWentAway(now: .now))
        Task { [weak self] in
            for observer in minimized.values { observer.stop() }
            guard let pid else { return }
            let left = (try? await BlockingWork.run { DockedWindow.visibleWindowCount(pid: pid, besides: window) }) ?? nil
            if let left, left > 0, self?.broughtBackToken == token { self?.bringingBack(.outStayed) }
        }
    }

    /// Notes that the window of a docked app out closed, after which macOS may bring back the app used before it.
    func windowClosed(_ window: DockedWindowElement) {
        let closed = resizeObservers.filter { $0.value.watches(window) }
        guard !closed.isEmpty else { return }
        // Dropped, so the next event sent while the app is still out watches the window it opens next. This runs in
        // the observer's own callback, so it stops once the callback returns.
        let pid = closed.keys.lazy.compactMap {
            self.trackedWindows[$0]?.pid ?? self.machines[$0].flatMap { Self.running($0.settings)?.processIdentifier }
        }.first
        for id in closed.keys {
            resizeObservers[id] = nil
            homings.removeValue(forKey: id)?.cancel()
            moveChecks.removeValue(forKey: id)?.task.cancel()
            moveWasDrag[id] = nil
            workspaceChecks.removeValue(forKey: id)?.task.cancel()
            let tracked = trackedWindows.removeValue(forKey: id)
            minimizedWindows[id] = nil
            AeroSpaceDocking.forget(windowID: tracked?.windowID)
        }
        // macOS brings back the app before it about 20 ms after the window closes, too soon to wait for the app to
        // answer, so the count of windows left only calls it off afterwards.
        let token = UUID()
        broughtBackToken = token
        bringingBack(.outWentAway(now: .now))
        Task { [weak self] in
            for observer in closed.values { observer.stop() }
            guard let pid else { return }
            let left = (try? await BlockingWork.run { DockedWindow.windowCount(pid: pid, besides: window) }) ?? nil
            if let left, left > 0, self?.broughtBackToken == token { self?.bringingBack(.outStayed) }
        }
    }

    /// Hides `id` as soon as the docked app `pid` of the station `incoming`, coming out at `placement`, shows its
    /// window over `id`'s, so one window replaces the other without the desktop showing between them. `id` coming back
    /// to the front meanwhile cancels it, until the incoming app is out and `othersGiveWay` tucks it. With nothing over
    /// its window, `id` slides back as it would for any other app.
    private func swapOut(_ id: String, for pid: pid_t, from incoming: String, at placement: DockedAppPlacement) {
        tucks[id]?.cancel()
        guard let spot = machines[id]?.placement else { return }
        let area = DockedAppLayout.accessibilityFrame(spot.frame, mainHeight: NSScreen.screens.first?.frame.height ?? 0)
        tucks[id] = Task { [weak self] in
            let covered = await Self.showsWindow(pid: pid, over: area)
            guard !Task.isCancelled, let self else { return }
            self.tucks[id] = nil
            guard self.machines[id]?.givesWay(to: placement) == true else { return }
            // A reload may have tucked the incoming app while its window was looked for.
            self.send(covered && self.machines[incoming]?.isOut == true ? .forceTuck : .tuck, to: id)
        }
    }

    private func terminated(bundleID: String?, url: URL?) {
        for (id, machine) in machines {
            let settings = machine.settings
            let matches = settings.isPath
                ? url?.standardizedFileURL == URL(filePath: (settings.app as NSString).expandingTildeInPath).standardizedFileURL
                : bundleID == settings.app
            guard matches else { continue }
            if machine.isOut {
                broughtBackToken = UUID()
                bringingBack(.outWentAway(now: .now))
            }
            // A reveal still under way would open the app again.
            homings.removeValue(forKey: id)?.cancel()
            reveals.removeValue(forKey: id)?.cancel()
            revealActivated.remove(id)
            revealingLostFocus.remove(id)
            tucks.removeValue(forKey: id)?.cancel()
            tuckingState[id] = nil
            moveChecks.removeValue(forKey: id)?.task.cancel()
            moveWasDrag[id] = nil
            workspaceChecks.removeValue(forKey: id)?.task.cancel()
            let tracked = trackedWindows.removeValue(forKey: id)
            minimizedWindows[id] = nil
            AeroSpaceDocking.forget(windowID: tracked?.windowID)
            send(.appTerminated, to: id)
        }
    }

    private func displaysChanged() {
        let displays = Set(NSScreen.screens.compactMap { screen in
            (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID).map(Int.init)
        })
        for id in machines.keys { send(.displaysChanged(displays), to: id) }
    }

    private func escapePressed() {
        for (id, machine) in machines where machine.isOut {
            guard let docked = Self.running(machine.settings), docked.isActive else { continue }
            send(.escape, to: id)
        }
    }
}

/// An app's window that Accessibility moves, kept from one call to the next so a reveal raises and slides the window it
/// placed, whichever of the app's windows comes to the front meanwhile.
struct DockedWindowElement: @unchecked Sendable {
    let element: AXUIElement
}

/// Moves an app's front window through Accessibility, off the main actor, since a busy app answers slowly.
enum DockedWindow {
    /// CoreGraphics / AeroSpace window ID of `window`, looked up through the runtime-loaded private symbol.
    static func windowID(of window: AXUIElement) -> Int? {
        guard let getWindow = PrivateAPI.axUIElementGetWindow else { return nil }
        var id: CGWindowID = 0
        guard getWindow(window, &id) == .success, id != 0 else { return nil }
        return Int(id)
    }

    /// Puts `window` above the app's other windows and makes it the app's main one. Raising a hidden app's window shows
    /// it behind the app in front, so this waits until the app has come forward.
    static func raise(_ window: DockedWindowElement) {
        AXUIElementSetMessagingTimeout(window.element, 0.25)
        AXUIElementPerformAction(window.element, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(window.element, kAXMainAttribute as CFString, kCFBooleanTrue)
    }

    /// The window a reveal acts on now, such as to tuck it away.
    static func front(pid: pid_t) -> DockedWindowElement? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.25)
        return front(of: app).map(DockedWindowElement.init)
    }

    /// The window's top left corner, in Accessibility's coordinates.
    static func origin(of window: DockedWindowElement) -> CGPoint? {
        var value: CFTypeRef?
        var origin = CGPoint.zero
        guard AXUIElementCopyAttributeValue(window.element, kAXPositionAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cgPoint, &origin) else { return nil }
        return origin
    }

    /// How many windows the app has that a reveal could move, minimized ones too, other than `closed`, which it may
    /// still list as it goes; nil when it doesn't answer.
    static func windowCount(pid: pid_t, besides closed: DockedWindowElement? = nil) -> Int? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return windows(of: app)?.filter { window in closed.map { !CFEqual($0.element, window) } ?? true }.count
    }

    /// How many unminimized standard windows the app still has besides `excluded`.
    static func visibleWindowCount(pid: pid_t, besides excluded: DockedWindowElement? = nil) -> Int? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.5)
        return windows(of: app)?.filter { window in
            (excluded.map { !CFEqual($0.element, window) } ?? true) && !isMinimized(window)
        }.count
    }

    /// The window a reveal moves: the focused one, else one that isn't minimized.
    static func front(of app: AXUIElement) -> AXUIElement? {
        if let focused = focusedWindow(of: app) { return focused }
        let windows = windows(of: app) ?? []
        return windows.first { !isMinimized($0) } ?? windows.first
    }

    private static func isMinimized(_ window: AXUIElement) -> Bool {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, kAXMinimizedAttribute as CFString, &value) == .success && value as? Bool == true
    }

    static func size(of window: AXUIElement) -> CGSize? {
        // A window coming back out waits for its size.
        AXUIElementSetMessagingTimeout(window, 0.5)
        var value: CFTypeRef?
        var size = CGSize.zero
        guard AXUIElementCopyAttributeValue(window, kAXSizeAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetValue(value as! AXValue, .cgSize, &size) else { return nil }
        return size
    }

    /// Whether the app took the move.
    @discardableResult
    static func move(_ window: DockedWindowElement, to origin: CGPoint, timeout: Float = 0.25) -> Bool {
        AXUIElementSetMessagingTimeout(window.element, timeout)
        var point = origin
        guard let value = AXValueCreate(.cgPoint, &point) else { return false }
        return AXUIElementSetAttributeValue(window.element, kAXPositionAttribute as CFString, value) == .success
    }

    private static func focusedWindow(of app: AXUIElement) -> AXUIElement? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &value) == .success, let value,
              CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let window = value as! AXUIElement
        return isStandard(window) ? window : nil
    }

    /// Nil when the app doesn't answer.
    static func windows(of app: AXUIElement) -> [AXUIElement]? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &value) == .success,
              let windows = value as? [AXUIElement] else { return nil }
        return windows.filter(isStandard)
    }

    /// A hidden or minimized app's windows report themselves as dialogs, so a dialog with a minimize button counts too:
    /// alerts, sheets and panels have none or aren't `AXWindow`.
    private static func isStandard(_ window: AXUIElement) -> Bool {
        var values: CFArray?
        let attributes = [kAXRoleAttribute, kAXSubroleAttribute, kAXMinimizeButtonAttribute] as CFArray
        guard AXUIElementCopyMultipleAttributeValues(window, attributes, [], &values) == .success,
              let list = values as? [AnyObject], list.count == 3 else { return true }
        if let role = list[0] as? String, role != kAXWindowRole as String { return false }
        guard let subrole = list[1] as? String else { return true }
        if subrole == kAXStandardWindowSubrole as String { return true }
        return subrole == kAXDialogSubrole as String && CFGetTypeID(list[2]) == AXUIElementGetTypeID()
    }
}

extension DockedApps {
    /// The app's name, or the end of its bundle ID while it isn't installed.
    nonisolated static func name(_ settings: DockedAppSettings) -> String {
        forgetIfGone(settings)
        if let cached = metadataCache.withLock({ $0.names[settings.app] }) { return cached }
        guard let url = applicationURL(settings) else { return settings.app.split(separator: ".").last.map(String.init) ?? settings.app }
        let resolved = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
        metadataCache.withLock { cache in
            if cache.names.count >= 128 { cache.names.removeAll(keepingCapacity: true) }
            cache.names[settings.app] = resolved
            cache.remember(url, for: settings.app)
        }
        return resolved
    }
}
