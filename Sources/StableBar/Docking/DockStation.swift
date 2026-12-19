import AppKit
import SwiftUI

/// The stations of the `dockedApp` widgets, where their icons sit: whether another app's window is being dragged onto
/// one, as each station shows it, and docking or undocking an app, which edits the widget's `apps`. It watches the
/// mouse across apps while the bar has docked apps, and its `WindowDockStateMachine` decides when a drag carries a
/// window. An icon dragged out of its station undocks its app once its `DockedAppDragStateMachine` tears it loose.
@MainActor @Observable
final class DockStation {
    static var shared = DockStation()

    /// Whether a window is on its way to a station.
    private(set) var isDragging = false
    /// The station under the dragged window's pointer.
    private(set) var hovered: String?
    /// The stations that already dock the dragged window's app, which don't offer to dock it.
    private(set) var declining: Set<String> = []
    /// The entry ID of the app just docked, which its icon greets.
    private(set) var justDocked: String?
    /// The icon being dragged out of its station.
    private(set) var iconDrag: IconDrag?
    /// The entry ID of the app just undocked by dragging its icon away, whose place stays empty until its station
    /// lets it go.
    private(set) var leaving: String?

    /// A docked app's icon dragged out of its station: on the bar of which display, how far from where the drag began,
    /// in points, and whether it has torn loose.
    struct IconDrag: Equatable {
        let entry: String
        let display: Int
        var translation: CGSize
        var torn: Bool
    }

    @ObservationIgnored weak var store: BarStore?
    @ObservationIgnored private var machine = WindowDockStateMachine()
    @ObservationIgnored private var monitor: Any?
    @ObservationIgnored private var pressLocation: CGPoint?
    @ObservationIgnored private var lastFrameCheck: ContinuousClock.Instant?
    @ObservationIgnored private var bays: [String: [WeakView]] = [:]
    @ObservationIgnored private var greeting: Task<Void, Never>?
    @ObservationIgnored private var dragMachine = DockedAppDragStateMachine()
    @ObservationIgnored private var dragged: (settings: DockedAppSettings, station: String)?
    @ObservationIgnored private weak var dragBar: NSWindow?
    @ObservationIgnored private var token: DockedAppDragToken?
    @ObservationIgnored private var leavingTask: Task<Void, Never>?

    private final class WeakView {
        weak var view: NSView?
        init(_ view: NSView) { self.view = view }
    }

    init() {}

    /// A station as a scene draws it: a window on its way, over `hovered` when given, `justDocked` greeted, and an
    /// icon dragged out.
    init(sampleDragging dragging: Bool, hovered: String?, justDocked: String?, iconDrag: IconDrag? = nil) {
        isDragging = dragging || hovered != nil
        self.hovered = hovered
        self.justDocked = justDocked
        self.iconDrag = iconDrag
    }

    /// Watches the mouse while the bar has docked apps.
    func configure(_ widgets: [WidgetConfiguration]) {
        watch(widgets.contains { $0.enabled && $0.dockedApps != nil })
    }

    /// The view a station draws its bay in, on one bar, which a dragged window drops onto.
    func register(bay: NSView, for station: String) {
        var views = (bays[station] ?? []).filter { $0.view != nil }
        if !views.contains(where: { $0.view === bay }) { views.append(WeakView(bay)) }
        bays[station] = views
    }

    // MARK: Docking

    /// Adds the app with bundle ID or path `app` to the end of `station`, unless it's there already. False when it
    /// added nothing.
    @discardableResult
    func dock(_ app: String, into station: String) throws -> Bool {
        guard let store, let apps = store.configuration?.widgets.first(where: { $0.id == station })?.dockedApps,
              let next = DockStationEdits.adding(app, to: apps) else { return false }
        // Saved before it returns, unlike a single edit's delayed save, so a file that can't be written fails here.
        try DockStationEdits.save(next, of: station, in: store)
        return true
    }

    @discardableResult
    func undock(_ app: String, from station: String) -> Bool {
        guard let store, let apps = store.configuration?.widgets.first(where: { $0.id == station })?.dockedApps else { return false }
        do {
            try DockStationEdits.save(DockStationEdits.removing(app, from: apps), of: station, in: store)
            return true
        } catch {
            FeedbackToast.shared.show("Couldn’t undock the app", detail: errorMessage(error), symbol: "exclamationmark.triangle.fill", tone: .warning)
            return false
        }
    }

    /// Asks for an app in the Applications folder and docks it in `station`.
    func chooseApp(for station: String) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        panel.prompt = "Dock"
        NSApp.activate()
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try dock(Bundle(url: url)?.bundleIdentifier ?? url.path, into: station)
        } catch {
            FeedbackToast.shared.show("Couldn’t dock the app", detail: errorMessage(error), symbol: "exclamationmark.triangle.fill", tone: .warning)
        }
    }

    /// Docks the app whose window was dropped on `station` and tucks it away.
    private func dock(_ window: WindowDockStateMachine.Window, into station: String) {
        guard let app = NSRunningApplication(processIdentifier: window.pid), app.activationPolicy == .regular,
              let id = app.bundleIdentifier ?? app.bundleURL?.path else { return }
        let apps = store?.configuration?.widgets.first { $0.id == station }?.dockedApps ?? []
        guard !Self.docks(apps, pid: window.pid) else { return }
        let bar = bays[station]?.lazy.compactMap(\.view?.window).first
        do {
            // Another copy of an app the station docks already, such as one with the same bundle ID, stays out.
            guard try dock(id, into: station) else { return }
        } catch {
            FeedbackToast.shared.show("Couldn’t dock the app", detail: errorMessage(error), symbol: "exclamationmark.triangle.fill",
                                      tone: .warning, bar: bar)
            return
        }
        DockedApps.shared.hide(app)
        greet(DockedApps.entryID(station: station, app: id))
        FeedbackToast.shared.show("Docked \(app.localizedName ?? DockedApps.name(DockedAppSettings(app: id)))",
                                  detail: "Click its icon to slide it out", symbol: "menubar.dock.rectangle", tone: .positive,
                                  duration: 2.4, bar: bar)
    }

    /// Whether `apps` has the app of process `pid`, by bundle ID or by path.
    private static func docks(_ apps: [DockedAppSettings], pid: Int32) -> Bool {
        let app = NSRunningApplication(processIdentifier: pid)
        let id = app?.bundleIdentifier ?? app?.bundleURL?.path
        return apps.contains { $0.app == id || DockedApps.running($0)?.processIdentifier == pid }
    }

    private func greet(_ entry: String) {
        greeting?.cancel()
        justDocked = entry
        greeting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(700))
            guard !Task.isCancelled else { return }
            self?.justDocked = nil
        }
    }

    // MARK: Dragging icons out

    /// Follows a drag on the icon of `settings` in `station`, `translation` points from where it began, on the bar of
    /// `display` that `view` is in.
    func dragIcon(_ settings: DockedAppSettings, in station: String, display: Int, translation: CGSize, from view: NSView) {
        let entry = DockedApps.entryID(station: station, app: settings.app)
        if dragMachine.entry != entry {
            perform(dragMachine.handle(.began(entry)))
            dragged = (settings, station)
            dragBar = view.window
            token = DockedAppDragToken(icon: DockedApps.icon(settings))
        }
        let location = NSEvent.mouseLocation
        let over = self.station(at: location) != nil
        let distance = hypot(translation.width, translation.height)
        perform(dragMachine.handle(.moved(distance: distance, overStation: over)))
        let torn = dragMachine.isTorn
        iconDrag = IconDrag(entry: entry, display: display, translation: translation, torn: torn)
        let level = NSWindow.Level((dragBar?.level ?? .statusBar).rawValue + 1)
        token?.move(to: location, pull: DockedAppDragStateMachine.pull(distance: distance), torn: torn, shown: !over, level: level)
        // AppKit puts the arrow back as the pointer crosses the bar's views.
        if torn { NSCursor.disappearingItem.set() }
    }

    func endIconDrag() {
        perform(dragMachine.handle(.ended))
    }

    /// Ends a drag on the icon of `entry` that stopped without letting go, such as when its station went away.
    func cancelIconDrag(_ entry: String) {
        guard dragMachine.entry == entry else { return }
        perform(dragMachine.handle(.cancelled))
    }

    private func perform(_ effects: [DockedAppDragStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .tore:
                NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
                NSCursor.disappearingItem.set()
            case .reattached:
                NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                NSCursor.arrow.set()
            case .settle:
                NSCursor.arrow.set()
                token?.dismiss()
                token = nil
                dragged = nil
                let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
                withAnimation(reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.34, dampingFraction: 0.5)) { iconDrag = nil }
            case let .undock(entry):
                NSCursor.arrow.set()
                token?.puff()
                token = nil
                iconDrag = nil
                guard let dragged else { break }
                self.dragged = nil
                leave(entry)
                if !undock(dragged.settings.app, from: dragged.station) { leaving = nil }
            }
        }
    }

    /// Keeps the place of `entry` empty while its station drops it, rather than showing its icon again for a moment.
    private func leave(_ entry: String) {
        leavingTask?.cancel()
        leaving = entry
        leavingTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, let self, self.leaving == entry else { return }
            self.leaving = nil
        }
    }

    // MARK: Watching windows dragged

    private func watch(_ watches: Bool) {
        guard watches == (monitor == nil) else { return }
        guard watches else {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            machine = WindowDockStateMachine()
            isDragging = false
            hovered = nil
            declining = []
            return
        }
        // Another app takes the mouse while its window moves, so only a monitor of every app's events sees the drag.
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp]) { event in
            let type = event.type
            let location = NSEvent.mouseLocation
            MainActor.assumeIsolated { DockStation.shared.mouse(type, at: location) }
        }
    }

    private func mouse(_ type: NSEvent.EventType, at location: CGPoint) {
        switch type {
        case .leftMouseDown:
            // A bar being edited only rearranges its stations.
            guard store?.barEditing.allowsWidgetActions != false else { return }
            pressLocation = location
            lastFrameCheck = nil
            perform(machine.handle(.pressed))
        case .leftMouseDragged:
            if machine.mode == .pressed, let pressLocation {
                perform(machine.handle(.dragStarted(Self.window(at: pressLocation))))
            }
            if case let .watching(window) = machine.mode {
                // The window server answers quickly, but a drag sends events at the display's refresh rate.
                let now = ContinuousClock.now
                if lastFrameCheck.map({ $0.duration(to: now) >= .milliseconds(30) }) ?? true {
                    lastFrameCheck = now
                    perform(machine.handle(.windowFrame(Self.frame(of: window.id))))
                }
            }
            if case .moving = machine.mode { perform(machine.handle(.pointer(over: stationTaking(at: location)))) }
        case .leftMouseUp:
            // A window let go of before its first frame check, or off the station the last drag event was over.
            if case let .watching(window) = machine.mode { perform(machine.handle(.windowFrame(Self.frame(of: window.id)))) }
            if case .moving = machine.mode { perform(machine.handle(.pointer(over: stationTaking(at: location)))) }
            perform(machine.handle(.released))
        default:
            break
        }
    }

    private func perform(_ effects: [WindowDockStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case let .show(over):
                if !isDragging {
                    if case let .moving(window, _) = machine.mode { declining = declining(window.pid) }
                    isDragging = true
                }
                if hovered != over { hovered = over }
            case .hide:
                isDragging = false
                hovered = nil
                declining = []
            case let .dock(window, station):
                dock(window, into: station)
            }
        }
    }

    private func declining(_ pid: Int32) -> Set<String> {
        Set((store?.configuration?.widgets ?? []).filter { $0.dockedApps.map { Self.docks($0, pid: pid) } ?? false }.map(\.id))
    }

    /// The station under `location` that would dock the dragged window's app.
    private func stationTaking(at location: CGPoint) -> String? {
        stations(at: location).first { !declining.contains($0) }
    }

    private func station(at location: CGPoint) -> String? {
        stations(at: location).first
    }

    /// The stations whose bays are under `location`, in AppKit's screen coordinates, taking the bar's whole height so
    /// the pointer can rest on the screen's edge. A bay under the pointer comes first, then the nearest whose margin
    /// is, since two bays' margins can overlap.
    private func stations(at location: CGPoint) -> [String] {
        var hits: [(station: String, distance: CGFloat)] = []
        for (station, views) in bays {
            for view in views.compactMap(\.view) {
                guard let window = view.window, window.isVisible, location.y >= window.frame.minY, location.y < window.frame.maxY
                else { continue }
                let bay = window.convertToScreen(view.convert(view.bounds, to: nil))
                let distance = max(bay.minX - location.x, location.x - bay.maxX, 0)
                if distance <= 6 { hits.append((station, distance)) }
            }
        }
        return hits.sorted { ($0.distance, $0.station) < ($1.distance, $1.station) }.map(\.station)
    }

    /// Another app's window under `location`, in AppKit's screen coordinates.
    private static func window(at location: CGPoint) -> WindowDockStateMachine.Window? {
        guard let height = NSScreen.screens.first?.frame.height,
              let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]]
        else { return nil }
        return window(at: CGPoint(x: location.x, y: height - location.y), in: list, excluding: ProcessInfo.processInfo.processIdentifier)
    }

    /// The frontmost ordinary window in `list`, the window server's list, under `point` in its coordinates, unless it
    /// belongs to `excluded`.
    nonisolated static func window(at point: CGPoint, in list: [[String: Any]], excluding excluded: Int32) -> WindowDockStateMachine.Window? {
        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0, (info[kCGWindowAlpha as String] as? Double ?? 1) > 0,
                  let bounds = info[kCGWindowBounds as String] as? NSDictionary,
                  let frame = CGRect(dictionaryRepresentation: bounds), frame.contains(point) else { continue }
            guard let pid = info[kCGWindowOwnerPID as String] as? Int32, pid != excluded, !isOwnProcess(pid),
                  let id = info[kCGWindowNumber as String] as? Int else { return nil }
            return WindowDockStateMachine.Window(id: id, pid: pid, frame: frame)
        }
        return nil
    }

    private static func frame(of window: Int) -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(window)) as? [[String: Any]],
              let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary else { return nil }
        return CGRect(dictionaryRepresentation: bounds)
    }
}

/// The edits that dock and undock apps in a `dockedApp` widget.
enum DockStationEdits {
    /// `apps` with `app` at the end, or nil when it's there already, by its bundle ID or by its path.
    static func adding(_ app: String, to apps: [DockedAppSettings]) -> [DockedAppSettings]? {
        let added = DockedAppSettings(app: app)
        let bundleID = DockedApps.bundleID(added)
        return apps.contains { $0.app == app || bundleID != nil && DockedApps.bundleID($0) == bundleID } ? nil : apps + [added]
    }

    static func removing(_ app: String, from apps: [DockedAppSettings]) -> [DockedAppSettings] {
        apps.filter { $0.app != app }
    }

    /// `apps` with the window of `app` sized to `size`, in whole points within what a configuration allows, or nil when
    /// that's its size already.
    static func resizing(_ app: String, to size: CGSize, in apps: [DockedAppSettings]) -> [DockedAppSettings]? {
        let width = min(max(size.width.rounded(), 200), 10_000)
        let height = min(max(size.height.rounded(), 200), 10_000)
        guard let index = apps.firstIndex(where: { $0.app == app }), apps[index].width != width || apps[index].height != height
        else { return nil }
        var apps = apps
        apps[index].width = width
        apps[index].height = height
        return apps
    }

    /// The edit that sets the apps of `station` in `document`, the configuration as it applies. A station that names its
    /// app with `dock`, the earlier form, can't have `apps` too, so the edit clears it.
    static func edit(station: String, apps: [DockedAppSettings], in document: [String: ConfigurationValue]) -> ConfigurationEdit {
        var properties: [String: ConfigurationValue] = ["apps": .array(apps.map(\.configurationValue))]
        if usesDock(station, in: document) { properties["dock"] = .null }
        return ConfigurationEdit(action: .set, id: station, properties: properties)
    }

    /// Where the apps of a station come from: the file, and the profile of it that sets them, if any.
    struct Layer: Equatable {
        let file: String
        let profile: String?
    }

    @MainActor static func layer(of station: String, in store: BarStore) -> Layer? {
        (store.origins["widgets.\(station).apps"] ?? store.origins["widgets.\(station).dock"]).map { Layer(file: $0.file, profile: $0.profile) }
    }

    /// The edit that saves `apps` as the apps of `station` where they come from: the station itself, or a profile of
    /// the main file that sets them, which would outweigh an edit of the station.
    @MainActor static func edit(_ apps: [DockedAppSettings], of station: String, in store: BarStore) throws -> ConfigurationEdit {
        var edit = edit(station: station, apps: apps, in: store.effectiveDocument)
        if let layer = layer(of: station, in: store), let profile = layer.profile {
            guard layer.file == store.configurationStore.configurationURL.standardizedFileURL.path else {
                throw CommandFailure(message: "The profile “\(profile)” in \(URL(filePath: layer.file).lastPathComponent) sets these apps. Change them there.")
            }
            edit.profile = profile
        }
        return edit
    }

    @MainActor static func save(_ apps: [DockedAppSettings], of station: String, in store: BarStore) throws {
        try store.customizationHistory.change([edit(apps, of: station, in: store)])
    }

    static func usesDock(_ station: String, in document: [String: ConfigurationValue]) -> Bool {
        guard case let .array(widgets)? = document["widgets"] else { return false }
        return widgets.contains { widget in
            guard case let .object(widget) = widget, widget["id"] == .string(station), let dock = widget["dock"] else { return false }
            return dock != .null
        }
    }
}

extension WidgetConfiguration {
    /// A `dockedApp` widget's apps, or nil for another widget.
    var dockedApps: [DockedAppSettings]? {
        guard case let .dockedApp(apps) = content else { return nil }
        return apps
    }
}
