import AppKit
import Carbon
import SwiftUI

/// What a palette source offers: a command, what flipping its switch does when it has one, and what running it does.
struct PaletteEntry {
    let command: PaletteCommand
    /// Sets the command's switch to `Bool` while the palette stays open, returning why it failed, if it did.
    var flip: (@MainActor (Bool) -> Task<String?, Never>?)? = nil
    /// Runs the action of `command.actions` with this id.
    var perform: (@MainActor (String) -> Void)? = nil
    /// Runs a command that has an `argument` with what was typed for it.
    var runWithInput: (@MainActor (String) -> Void)? = nil
    let run: @MainActor () -> Void

    /// Runs a throwing change on a background thread and returns why it failed, if it did.
    @MainActor static func attempt(_ work: @escaping @Sendable () throws -> Void) -> Task<String?, Never> {
        Task {
            do {
                try await BlockingWork.run(work)
                return nil
            } catch {
                return errorMessage(error)
            }
        }
    }
}

/// Runs the command palette for all of StableBar: it opens the panel from its shortcut, the command line, the StableBar
/// menu or the HUD, gathers the commands of its sources, has `CommandPaletteStateMachine` search them and runs the one
/// chosen. Autopilot adds its reflexes with `register(source:_:)`.
@MainActor @Observable
final class CommandPalette {
    static var shared = CommandPalette()
    static let usageKey = "commandPaletteUsage"

    private(set) var machine: CommandPaletteStateMachine
    let motion: PaletteMotion
    private(set) var hotkeyConflict: String?
    private(set) var clipboardHotkeyConflict: String?
    private(set) var clipboardDoublePressConflict: String?
    /// The bar theme's popup style on the screen the palette last opened on.
    private(set) var look = PaletteLook()
    @ObservationIgnored private var lookScreen = ScreenKind.laptop
    @ObservationIgnored weak var store: BarStore?
    @ObservationIgnored private(set) var configuration = CommandPaletteConfiguration()
    @ObservationIgnored private var actions: [String: @MainActor () -> Void] = [:]
    @ObservationIgnored private var flips: [String: @MainActor (Bool) -> Task<String?, Never>?] = [:]
    @ObservationIgnored private var performers: [String: @MainActor (String) -> Void] = [:]
    @ObservationIgnored private var inputs: [String: @MainActor (String) -> Void] = [:]
    @ObservationIgnored private var usage: PaletteUsage
    /// What was typed last, and when the palette closed on it.
    @ObservationIgnored private var typed = ""
    @ObservationIgnored private var lastSearch: (query: String, closed: Date)?
    /// Whether the search field selects what it holds when it next takes the keyboard, as it does for the last search.
    var selectsQuery = false
    /// The meeting the world clock strip shows, read while the palette is open.
    let meeting = HUDMeeting()
    /// The menus last read of each app, by process, listed at once while they're read again.
    @ObservationIgnored private var menus: [pid_t: [PaletteEntry]] = [:]
    @ObservationIgnored private var answering: Task<Void, Never>?
    @ObservationIgnored private var commandHotKeys: [PaletteHotKeyRegistration] = []
    /// The commands whose hotkey another app or macOS already has.
    @ObservationIgnored private var hotkeyConflicts: Set<String> = []
    @ObservationIgnored private let fileSearch = PaletteFileSearch()
    @ObservationIgnored private var searching: Task<Void, Never>?
    /// The files found for the search, which stay listed while other sources answer.
    @ObservationIgnored private var foundFiles: [PaletteEntry] = []
    @ObservationIgnored private var loadingRates: Task<Void, Never>?
    @ObservationIgnored private var sources: [String: @MainActor () -> [PaletteEntry]] = [:]
    @ObservationIgnored private var panel: CommandPalettePanel?
    @ObservationIgnored private var loading: Task<Void, Never>?
    /// The entries last listed, so the clipboard history's commands can change without reading the rest again.
    @ObservationIgnored private var published: [PaletteEntry] = []
    /// Last microphone mute state observed, so frame 0 skips synchronous CoreAudio IPC without flashing stale state.
    @ObservationIgnored private var lastMicrophoneMuted: Bool?
    @ObservationIgnored private var launchDelay: Task<Void, Never>?
    @ObservationIgnored private var announcement: Task<Void, Never>?
    @ObservationIgnored private var keys: Any?
    @ObservationIgnored private let hotKey = PaletteHotKeyRegistration(id: 1)
    @ObservationIgnored private let clipboardHotKey = PaletteHotKeyRegistration(id: 2)
    @ObservationIgnored let doublePress = PaletteDoublePress()
    /// Whether Settings is recording a shortcut, which the palette's own shortcuts would otherwise take.
    @ObservationIgnored private var shortcutsPaused = false
    /// The app in front when the palette opened, whose menus it lists.
    @ObservationIgnored private(set) var target: NSRunningApplication?
    /// The last app other than StableBar in front, whose menus the palette lists when it opens from StableBar's own
    /// windows, such as Settings.
    @ObservationIgnored private var lastApp: NSRunningApplication?
    @ObservationIgnored private var activation: NSObjectProtocol?
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, clock: SpringClock = .shared) {
        self.defaults = defaults
        motion = PaletteMotion(clock: clock)
        usage = defaults.data(forKey: Self.usageKey).flatMap { try? JSONDecoder().decode(PaletteUsage.self, from: $0) } ?? PaletteUsage()
        machine = CommandPaletteStateMachine(recents: usage.ranked(at: .now), enabled: false, clocks: Self.clockPlaces().count)
    }

    /// The world clock's places now, as the idle header shows them.
    static func clockPlaces(at date: Date = .now) -> [PaletteWorldClock.Place] {
        PaletteWorldClock.places(here: .autoupdatingCurrent, at: date)
    }

    /// Current auto-fitted card height for offscreen scenes and panel hit-testing.
    var cardHeight: CGFloat {
        PaletteCardLayout.cardHeight(for: machine, isLoading: machine.isLoading)
    }

    var isOpen: Bool { machine.mode == .open }
    /// Whether the configuration turned the palette on. Off, nothing opens it, its clipboard history keeps nothing and
    /// it doesn't follow the app in front.
    var isEnabled: Bool { machine.mode != .off }
    /// What the panel says when it lists nothing.
    /// What the panel says when `scope` lists nothing for `query`; a closing panel passes its snapshot's.
    func emptyMessage(scope: CommandPaletteStateMachine.Scope, query: String) -> String {
        guard scope == .clipboard else { return query.isEmpty ? "Nothing to show" : "No commands match “\(query)”" }
        if ClipboardHistory.shared.machine.mode == .off { return "Clipboard history is off. Turn it on in Settings › Labs › Command palette." }
        if Autopilot.shared.screenSharing { return "Hidden while your screen is shared" }
        return query.isEmpty ? "Nothing copied yet" : "Nothing you copied matches “\(query)”"
    }

    /// Whether the panel is on screen, and so has the keyboard.
    var holdsKeyboard: Bool { panel?.isVisible == true }

    func configure(_ configuration: CommandPaletteConfiguration) {
        self.configuration = configuration
        send(.configure(limit: configuration.limit, enabled: configuration.enabled, favorites: configuration.favorites,
                        aliases: Dictionary(configuration.aliases.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { first, _ in first }),
                        hotkeys: Set(configuration.hotkeys.keys), searchesFiles: configuration.sources.contains(.files),
                        suggestions: configuration.suggestions))
        followTheme()
        // Palettes without a bar, as in tests, leave the history alone, so they never touch a history saved on disk.
        if let store {
            ClipboardHistory.shared.configure(configuration.enabled ? configuration.clipboard : ClipboardHistoryConfiguration(),
                                              folder: ClipboardHistoryFolder(configuration: store.configurationStore.sharedConfigurationURL))
            FloatingNotes.shared.load()
        }
        SnippetExpander.shared.configure(configuration)
        registerShortcuts()
        followFrontApp(configuration.enabled)
        // Reads the installed apps ahead, so the first opening lists them at once.
        if configuration.enabled && configuration.sources.contains(.apps) { Task { await InstalledApps.shared.refresh() } }
    }

    /// The bar's mode on the palette's screen, whose `mode` states restyle it; the panel follows it while open.
    var mode: ModePresentation { store?.barPresentation.modePresentation(on: lookScreen) ?? ModePresentation() }

    /// Wears the bar theme's popup style on `screen`, or on the screen it last opened on.
    func followTheme(on screen: NSScreen? = nil) {
        if let screen { lookScreen = ScreenKind(BarDisplay(screen: screen)) }
        guard store != nil else { return }
        look = PaletteLook(store?.configuration, on: lookScreen, mode: mode)
        panel?.appearance = look.windowAppearance
    }

    private func followFrontApp(_ follows: Bool) {
        guard follows else {
            if let activation { NSWorkspace.shared.notificationCenter.removeObserver(activation) }
            activation = nil
            lastApp = nil
            return
        }
        if activation == nil {
            let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let previous = Self.previousApp(front: isOwnProcess(front) ? getpid() : front, windowOwners: Self.windowOwners().filter { !isOwnProcess($0) })
            lastApp = previous.flatMap(NSRunningApplication.init(processIdentifier:))
            activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                           object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated { CommandPalette.shared.noteFront(app) }
            }
        }
    }

    /// Lets go of the shortcut and the double press while Settings records a new shortcut, and takes them back after.
    /// In Settings: shows which of the bar's shortcuts another app has.
    func followConflicts(palette: String?, clipboard: String?, doublePress: String?) {
        if hotkeyConflict != palette { hotkeyConflict = palette }
        if clipboardHotkeyConflict != clipboard { clipboardHotkeyConflict = clipboard }
        if clipboardDoublePressConflict != doublePress { clipboardDoublePressConflict = doublePress }
    }

    func pauseShortcuts(_ paused: Bool) {
        if let bar = SettingsLink.current { return bar.ask(.pauseShortcuts(paused)) }
        guard paused != shortcutsPaused else { return }
        shortcutsPaused = paused
        registerShortcuts()
    }

    private func registerShortcuts() {
        let listens = isEnabled && !shortcutsPaused
        let clipboard = configuration.clipboard.enabled ? configuration.clipboard : ClipboardHistoryConfiguration()
        let shortcut = listens ? configuration.hotkey : nil
        let clipboardShortcut = listens ? clipboard.hotkey : nil
        let registered = hotKey.register(shortcut) { CommandPalette.shared.toggle() }
        let clipboardRegistered = clipboardHotKey.register(clipboardShortcut) { CommandPalette.shared.toggle(.clipboard) }
        let commands = listens ? configuration.hotkeys.sorted { $0.key < $1.key } : []
        while commandHotKeys.count < commands.count {
            commandHotKeys.append(PaletteHotKeyRegistration(id: UInt32(100 + commandHotKeys.count)))
        }
        hotkeyConflicts = []
        // Each lets go first: a shortcut that moves to another slot is still held by the one it leaves.
        for registration in commandHotKeys { registration.register(nil) {} }
        for (registration, command) in zip(commandHotKeys, commands)
        where !registration.register(command.value, action: { CommandPalette.shared.run(command.key) }) {
            hotkeyConflicts.insert(command.key)
        }
        doublePress.watch(listens ? [configuration.doublePress.map { ($0, .everything) },
                                     configuration.clipboardDoublePress.map { ($0, .clipboard) }].compactMap { $0 } : [])
        guard !shortcutsPaused else { return }
        hotkeyConflict = conflict(shortcut, registered)
        clipboardHotkeyConflict = conflict(clipboardShortcut, clipboardRegistered)
        clipboardDoublePressConflict = isEnabled && clipboard.doublePress != nil && configuration.clipboardDoublePress == nil
            ? configuration.doublePress.map { "\($0.title) pressed twice already opens the palette." } : nil
    }

    private func conflict(_ shortcut: HotKeyShortcut?, _ registered: Bool) -> String? {
        guard let shortcut, !registered else { return nil }
        return "“\(shortcut.display)” is already in use by another app or macOS."
    }

    private func noteFront(_ app: NSRunningApplication?) {
        guard let app, !isOwnProcess(app.processIdentifier) else { return }
        lastApp = app
    }

    /// The app whose menus the palette lists from StableBar's own windows, when it starts following the app in front:
    /// the app in front, or while StableBar is, such as after turning the palette on in Settings, the owner of the
    /// frontmost window that isn't StableBar's. `windowOwners` lists the owners of the windows on screen, front first.
    static func previousApp(front: pid_t?, windowOwners: @autoclosure () -> [pid_t],
                            ours: pid_t = ProcessInfo.processInfo.processIdentifier) -> pid_t? {
        guard front == ours else { return front }
        return windowOwners().first { $0 != ours }
    }

    /// The owners of the ordinary windows on screen, front first.
    private static func windowOwners() -> [pid_t] {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        return windows.filter { $0[kCGWindowLayer as String] as? Int == 0 }.compactMap { $0[kCGWindowOwnerPID as String] as? pid_t }
    }

    /// Adds commands from elsewhere in StableBar, such as Autopilot's reflexes, read each time the palette opens.
    func register(source id: String, _ entries: @escaping @MainActor () -> [PaletteEntry]) {
        sources[id] = entries
    }

    func unregister(source id: String) {
        sources[id] = nil
    }

    /// Lists the clipboard history again while the palette is open, after it changed on its own, such as when the screen
    /// is shared or a copy expires, so neither scope shows copies or a count it no longer should. Everything only swaps
    /// the history's commands, keeping the menus it read and the command selected.
    func reloadClipboard() {
        guard isOpen else { return }
        guard machine.scope == .everything else { return load() }
        publish(published, finished: !machine.isLoading)
    }

    /// Lists `commands` searched for `query` without opening the panel or running anything, for a scene drawn offscreen.
    func showSample(_ commands: [PaletteCommand], query: String, look: PaletteLook = PaletteLook(), clocks: Int = 0,
                    input: (id: String, text: String)? = nil, reply: String? = nil, showsActions: Bool = false,
                    favorites: [String] = [], recents: [String] = []) {
        self.look = look
        machine = CommandPaletteStateMachine(recents: recents, clocks: clocks)
        _ = machine.handle(.configure(limit: machine.limit, enabled: true, favorites: favorites))
        _ = machine.handle(.open(.everything))
        _ = machine.handle(.commandsLoaded(commands, finished: true))
        _ = machine.handle(.queryChanged(query))
        if let input {
            _ = machine.handle(.startInput(input.id))
            _ = machine.handle(.queryChanged(input.text))
        }
        if let reply {
            _ = machine.handle(.submit)
            _ = machine.handle(.replied(reply))
        }
        if showsActions { _ = machine.handle(.toggleActions) }
    }

    func open(_ scope: CommandPaletteStateMachine.Scope = .everything) {
        if let bar = SettingsLink.current { return bar.ask(.openPalette(clipboard: scope == .clipboard)) }
        send(.open(scope))
    }

    func close() {
        send(.close)
    }

    func toggle(_ scope: CommandPaletteStateMachine.Scope = .everything) {
        send(.toggle(scope))
    }

    func setQuery(_ query: String) {
        guard isOpen, query != machine.query else { return }
        send(.queryChanged(query))
        typed = machine.scope == .everything && machine.asking == nil ? machine.query : ""
    }

    func move(_ rows: Int) {
        guard isOpen else { return }
        let count = machine.results.count
        guard count > 0 else { return }
        if count == 1 && machine.selection == 0 {
            motion.bumpEdge()
            return
        }
        send(.move(rows))
    }

    /// The rows Page Up and Page Down move: those that fit in the list, less one kept in view.
    static let pageRows = max(1, Int((PaletteCardLayout.maxHeight - PaletteCardLayout.headerHeight - PaletteCardLayout.footerHeight
                                      - 2 * PaletteCardLayout.listVerticalPadding)
                                     / (PaletteCardLayout.rowHeight + PaletteCardLayout.rowSpacing)) - 1)

    /// Moves the selection by `rows` without wrapping, as Page Up, Page Down, Home and End do; at an end it pushes back.
    func page(_ rows: Int) {
        guard isOpen, !machine.results.isEmpty else { return }
        let previous = machine.selection
        send(.page(rows))
        if machine.selection == previous { motion.bumpEdge() }
    }

    /// Selects the row at `index` as the pointer presses or scrubs across rows.
    func selectFromPointer(_ index: Int) {
        guard isOpen, machine.results.indices.contains(index) else { return }
        send(.select(index))
    }

    func cycleChip(_ steps: Int) {
        guard isOpen, machine.canCycleChips else { return }
        send(.cycleChip(steps))
        motion.click()
    }

    func submit() { submit(pasting: false) }
    func submitPasting() { submit(pasting: true) }

    private func submit(pasting: Bool) {
        guard isOpen else { return }
        // A reply or what's typed for a command is submitted even once a late source took the selection away.
        guard machine.reply != nil || machine.asking != nil || machine.selected?.isEnabled == true else {
            motion.refuse()
            return
        }
        send(pasting ? .submitPasting : .submit)
    }

    func choose(_ id: String) {
        guard isOpen else { return }
        if let command = machine.results.first(where: { $0.command.id == id })?.command, !command.isEnabled {
            motion.refuse()
            return
        }
        send(.choose(id))
    }

    func flip(_ id: String) {
        guard isOpen else { return }
        send(.flip(id))
    }

    func chooseAction(_ id: String) {
        guard isOpen else { return }
        send(.chooseAction(id))
    }

    /// Joins the call of the meeting the world clock strip shows.
    func join(_ link: URL) {
        close()
        NSWorkspace.shared.open(link)
    }

    /// Runs the command with `id` from its hotkey, in any app: a switch flips, a command that asks for something opens the
    /// palette on it, and the rest run at once.
    func run(_ id: String) {
        let wanted = Set(configuration.sources), store = store
        let front = NSWorkspace.shared.frontmostApplication
        let entries = immediateEntries(wanted, target: front)
        Task {
            var entry = entries.first { $0.command.id == id }
            // Shortcuts and Settings panes are read when the palette first opens, which may not have happened yet.
            if entry == nil, id.hasPrefix("settings:") || id.hasPrefix("shortcut:"), wanted.contains(.system),
               await PaletteSystemCommands.shared.refresh() {
                entry = PaletteSystemCommands.shared.entries.first { $0.command.id == id }
            }
            if entry == nil, id.hasPrefix("menu:"), wanted.contains(.menus), let front {
                entry = await PaletteSources.menus(of: front).first { $0.command.id == id }
            } else if entry == nil, id.hasPrefix("menubar:"), wanted.contains(.menuBarItems), let store {
                entry = await PaletteSources.menuBarItems(store: store).first { $0.command.id == id }
            }
            guard let entry, entry.command.isEnabled else {
                PaletteSystemCommands.warn("Nothing to run", "The command of this hotkey isn’t available here.")
                return
            }
            if entry.command.argument != nil {
                open()
                send(.startInput(id))
                return
            }
            record(id)
            guard let on = entry.command.isOn else { return entry.run() }
            if let failure = await entry.flip?(!on)?.value {
                PaletteSystemCommands.warn(entry.command.title, failure)
            }
        }
    }

    /// Copies the answer's notation at `index`.
    func copyAnswer(_ index: Int) {
        guard isOpen else { return }
        send(.copyAnswer(index))
    }

    /// Copies the idle world clock's time at `index`.
    func copyClock(_ index: Int) {
        guard isOpen else { return }
        send(.copyClock(index))
    }

    private func send(_ event: CommandPaletteStateMachine.Event) {
        let wasOpen = isOpen
        let previousScope = machine.scope
        let before = NSWorkspace.shared.isVoiceOverEnabled ? machine : nil
        let selected = machine.selected?.id
        let asked = machine.reply != nil
        let effects = machine.handle(event)
        // An agent's answer the palette no longer shows isn't waited for.
        if asked, machine.reply == nil { answering?.cancel() }
        if machine.selected?.id != selected, PaletteQuickLook.shared.isShown {
            if let file = machine.selected, file.kind == .file {
                PaletteQuickLook.shared.show(PaletteFileSearch.url(of: file))
            } else {
                PaletteQuickLook.shared.hide()
            }
        }
        if wasOpen, isOpen, previousScope != machine.scope {
            motion.flipScope(toClipboard: machine.scope == .clipboard)
            typed = ""
        }
        if let panel {
            panel.cardHeight = cardHeight
        }
        if let before { announce(event, before: before) }
        perform(effects)
    }

    private func announce(_ event: CommandPaletteStateMachine.Event, before: CommandPaletteStateMachine) {
        guard NSWorkspace.shared.isVoiceOverEnabled, machine != before else { return }
        switch event {
        case .open, .queryChanged, .commandsLoaded:
            announcement?.cancel()
            announcement = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self, isOpen else { return }
                AccessibilityNotification.Announcement(PaletteAnnouncement.summary(machine)).post()
            }
        default:
            if let message = PaletteAnnouncement.change(from: before, to: machine) {
                AccessibilityNotification.Announcement(message).post()
            }
        }
    }

    private func perform(_ effects: [CommandPaletteStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case .show: show()
            case .hide: hide()
            case .loadCommands: load()
            case let .copy(answer): ClipboardHistory.shared.put(answer.value, pasting: false)
            case let .paste(answer): ClipboardHistory.shared.put(answer.value, pasting: true)
            case let .copyClock(index):
                let now = Date.now
                let places = Self.clockPlaces(at: now)
                guard places.indices.contains(index) else { continue }
                ClipboardHistory.shared.put(PaletteWorldClock.time(places[index], at: now), pasting: false)
            case let .run(command):
                let id = CommandPaletteStateMachine.commandID(of: command)
                let run = actions[id], runWithInput = inputs[id]
                actions = [:]
                inputs = [:]
                flips = [:]
                if command.kind == .emoji {
                    ClipboardHistory.shared.put(command.emoji, pasting: true)
                } else if let input = command.input {
                    runWithInput?(input)
                } else {
                    run?()
                }
            case let .put(text, pasting):
                ClipboardHistory.shared.put(text, pasting: pasting)
            case let .perform(command, action):
                performers[command.id]?(action)
            case let .used(id):
                record(id)
            case let .forget(id):
                usage.forget(id)
                defaults.set(try? JSONEncoder().encode(usage), forKey: Self.usageKey)
            case let .favorite(command, on):
                let favorites = on ? configuration.favorites + [command.id] : configuration.favorites.filter { $0 != command.id }
                save([ConfigurationEdit(action: .commandPalette, properties: ["favorites": .array(favorites.map(ConfigurationValue.string))])])
            case let .alias(command, alias):
                // A command has one alias, so the one it had goes.
                save(configuration.aliases.filter { $0.value == command.id }.map { Self.edit("aliases", $0.key, to: nil) }
                     + [alias.map { Self.edit("aliases", $0, to: command.id) }].compactMap(\.self))
                if let alias {
                    FeedbackToast.shared.show("Type “\(alias)” for \(command.title)", symbol: "character.cursor.ibeam", tone: .neutral)
                }
            case let .hotkey(command, text):
                save([Self.edit("hotkeys", command.id, to: text)])
                if let text, let shortcut = HotKeyShortcut(text) {
                    if hotkeyConflicts.contains(command.id) {
                        PaletteSystemCommands.warn(command.title, "“\(shortcut.display)” is already in use by another app or macOS.")
                    } else {
                        FeedbackToast.shared.show("Press \(shortcut.display) for \(command.title)", symbol: "keyboard", tone: .neutral)
                    }
                }
            case let .searchFiles(text):
                searching?.cancel()
                searching = Task { [weak self] in
                    // Spotlight is asked once typing pauses, not for every key.
                    try? await Task.sleep(for: .milliseconds(120))
                    guard !Task.isCancelled, let self else { return }
                    let found = await fileSearch.search(text)
                    guard !Task.isCancelled else { return }
                    foundFiles = found
                    for entry in found {
                        actions[entry.command.id] = entry.run
                        performers[entry.command.id] = entry.perform
                    }
                    send(.filesFound(text, found.map(\.command)))
                }
            case let .ask(command):
                answering?.cancel()
                let question = command.input!
                answering = Task { [weak self] in
                    do {
                        let answer = try await PaletteAgents.answer(question, for: command)
                        self?.send(.replied(answer))
                    } catch {
                        guard !Task.isCancelled else { return }
                        self?.send(.replyFailed(errorMessage(error)))
                    }
                }
            case .loadRates:
                guard loadingRates == nil else { continue }
                loadingRates = Task { [weak self] in
                    defer { self?.loadingRates = nil }
                    do {
                        self?.send(.ratesLoaded(try await PaletteRates.load()))
                    } catch {
                        guard let self, isOpen else { return }
                        send(.ratesFailed)
                        PaletteSystemCommands.warn("Couldn’t get exchange rates", errorMessage(error))
                    }
                }
            case let .flip(id, on, generation):
                let title = machine.commands.first { $0.id == id }?.title ?? "Switch"
                motion.click()
                guard let work = flips[id]?(on) else {
                    if id == "audio:mic" { lastMicrophoneMuted = on }
                    send(.flipSucceeded(id, generation: generation))
                    continue
                }
                Task { [weak self] in
                    let failure = await work.value
                    guard let self else { return }
                    guard let failure else {
                        if id == "audio:mic" { lastMicrophoneMuted = on }
                        send(.flipSucceeded(id, generation: generation))
                        return
                    }
                    // Once the palette is gone, its row can't say why, so a toast does. A newer flip supersedes this one.
                    if isOpen, machine.flipGeneration[id] == generation {
                        send(.flipFailed(id, failure, generation: generation))
                    } else if !isOpen || machine.flipGeneration[id] == nil {
                        FeedbackToast.shared.show(title, detail: failure, symbol: "exclamationmark.triangle.fill", tone: .warning)
                    }
                }
            case .edge:
                motion.refuse()
            case .startLaunchDelay:
                // Some apps, such as VS Code, ignore a menu item pressed before their window has the keyboard back.
                launchDelay = Task { [weak self] in
                    try? await Task.sleep(for: .milliseconds(60))
                    guard !Task.isCancelled, let self else { return }
                    send(.launchDelayEnded)
                }
            }
        }
    }

    private func record(_ id: String) {
        usage.record(id, at: .now)
        defaults.set(try? JSONEncoder().encode(usage), forKey: Self.usageKey)
    }

    /// Writes `edits` to the configuration file as Settings does, leaving the command line's unsaved edits unsaved, or
    /// says on screen why it couldn't.
    private func save(_ edits: [ConfigurationEdit]) {
        guard let configurationStore = store?.configurationStore else { return }
        do {
            _ = configurationStore.flushCustomization()
            let before = try Data(contentsOf: configurationStore.configurationURL)
            try configurationStore.writeCustomization(configurationStore.customizationData(edits, editing: before), replacing: before)
        } catch {
            PaletteSystemCommands.warn("Couldn’t save the change", errorMessage(error))
        }
    }

    /// The edit that sets `name` of the `commandPalette` object `key`, such as one alias, to `value`, or removes it.
    private static func edit(_ key: String, _ name: String, to value: String?) -> ConfigurationEdit {
        guard let value else { return ConfigurationEdit(action: .unset, properties: ["commandPalette": .object([key: .object([name: .null])])]) }
        return ConfigurationEdit(action: .commandPalette, properties: [key: .object([name: .string(value)])])
    }

    private func show() {
        launchDelay?.cancel()
        launchDelay = nil
        let front = NSWorkspace.shared.frontmostApplication
        target = isOwnProcess(front?.processIdentifier)
            ? lastApp.flatMap { $0.isTerminated ? nil : $0 }
            : front
        let panel = panel ?? CommandPalettePanel(rootView: CommandPaletteView(palette: self))
        self.panel = panel
        panel.motion = motion
        panel.cardHeight = cardHeight
        panel.onResignKey = { [weak self] in self?.close() }
        panel.onClickOutside = { [weak self] in self?.close() }
        panel.onResetPosition = { [weak self] in self?.resetPosition() }
        _ = machine.handle(.clocksChanged(Self.clockPlaces().count))
        _ = machine.handle(.usage(usage.ranked(at: .now)))
        meeting.read(store?.configuration.map(HUDMeeting.calendars) ?? [])
        meeting.watch(true)

        motion.onPositionUpdate = { [weak panel] cardOrigin in
            guard let panel else { return }
            let cardFrame = CGRect(origin: cardOrigin, size: CommandPalettePanel.size)
            panel.setFrameOrigin(PaletteCardLayout.windowFrame(for: cardFrame).origin)
        }
        motion.onPositionSettle = { [weak self, weak panel] cardOrigin in
            guard let self, let panel, let visible = panel.screen?.visibleFrame else { return }
            let cardFrame = CGRect(origin: cardOrigin, size: CommandPalettePanel.size)
            let saved = PalettePlacement.saved(cardFrame, visible: visible)
            self.defaults.set([Double(saved.x), Double(saved.y)], forKey: PalettePlacement.key)
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        followTheme(on: screen)
        if let screen {
            let visible = screen.visibleFrame
            let targetFrame = PalettePlacement.frame(size: CommandPalettePanel.size, visible: visible, saved: savedPosition)
            panel.setFrame(PaletteCardLayout.windowFrame(for: targetFrame), display: true)
            motion.show(cardFrame: targetFrame, visible: visible)
            panel.makeKeyAndOrderFront(nil)
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            MainActor.assumeIsolated { self?.handleKey(event) ?? false } ? nil : event
        }
        // Opened again soon after, it shows the last search selected, so Return runs it again and typing replaces it.
        selectsQuery = false
        if let lastSearch, machine.scope == .everything, lastSearch.closed.timeIntervalSinceNow > -TimeInterval(configuration.keepSearch) {
            send(.queryChanged(lastSearch.query))
            typed = lastSearch.query
            selectsQuery = true
        }
    }

    private var savedPosition: CGPoint? {
        guard let saved = defaults.array(forKey: PalettePlacement.key) as? [Double], saved.count == 2 else { return nil }
        return CGPoint(x: saved[0], y: saved[1])
    }

    /// Forgets the saved drag location and boomerangs the panel back to its home placement on springs.
    private func resetPosition() {
        defaults.removeObject(forKey: PalettePlacement.key)
        guard let panel, let visible = panel.screen?.visibleFrame else { return }
        let home = PalettePlacement.frame(size: CommandPalettePanel.size, visible: visible, saved: nil)
        motion.springHome(to: home.origin, visible: visible)
    }

    private func hide() {
        loading?.cancel()
        loading = nil
        announcement?.cancel()
        announcement = nil
        searching?.cancel()
        searching = nil
        fileSearch.cancel()
        answering?.cancel()
        answering = nil
        if let keys { NSEvent.removeMonitor(keys) }
        keys = nil
        panel?.onResignKey = nil
        panel?.onClickOutside = nil
        PaletteQuickLook.shared.hide()
        meeting.watch(false)
        lastSearch = typed.isEmpty ? nil : (typed, .now)
        typed = ""
        published = []
        foundFiles = []
        flips = [:]
        target = nil
        // The command chosen keeps what runs it; an action chosen runs from `performers`, which the next opening replaces.
        if case let .closing(command) = machine.mode {
            let id = CommandPaletteStateMachine.commandID(of: command)
            actions = actions[id].map { [id: $0] } ?? [:]
            inputs = inputs[id].map { [id: $0] } ?? [:]
        } else {
            actions = [:]
            inputs = [:]
        }
        panel?.orderOut(nil)
        motion.settleAtRest()
        send(.hidden)
    }

    /// Arrows, Page Up and Down, Home and End, Return and Escape go to the list, except while an input method holds
    /// uncommitted marked text. ⌘↑ and ⌘↓ go to the first and last result; Tab / ⇧Tab and ⌥← / ⌥→ cycle notation
    /// chips while a multi-notation answer is selected. Tab also cycles the kinds of copies the clipboard history lists,
    /// and starts typing what the selected command asks for. ⌘K lists the selected command's actions, and an action's
    /// shortcut runs it. While a hotkey is asked for, the keys pressed are the answer.
    private func handleKey(_ event: NSEvent) -> Bool {
        guard isOpen, event.window === panel else { return false }
        if (panel?.firstResponder as? NSTextView)?.hasMarkedText() == true { return false }
        let control = event.modifierFlags.contains(.control), command = event.modifierFlags.contains(.command)
        let option = event.modifierFlags.contains(.option), shift = event.modifierFlags.contains(.shift)
        if case .hotkey = machine.asking,
           let text = HotKeyShortcut.text(keyCode: UInt32(event.keyCode), modifiers: HotKeyShortcut.modifiers(event.modifierFlags)) {
            setQuery(text)
            return true
        }
        if let selection = machine.actionSelection {
            switch event.keyCode {
            case 125: send(.moveAction(1)); return true
            case 126: send(.moveAction(-1)); return true
            case 36, 76: send(.chooseAction(machine.actions[selection].id)); return true
            case 53: send(.toggleActions); return true
            default: break
            }
        }
        if command, !control, !option, event.charactersIgnoringModifiers?.lowercased() == "k" {
            send(.toggleActions)
            return true
        }
        if let keys = Self.shortcut(event), let action = machine.actions.first(where: { $0.shortcut == keys }) {
            send(.chooseAction(action.id))
            return true
        }
        if control, !command, !option, let letter = event.charactersIgnoringModifiers?.lowercased() {
            if letter == "n" { move(1); return true }
            if letter == "p" { move(-1); return true }
        }
        switch event.keyCode {
        case 48 where !command && !control && !option && machine.canCycleChips:
            cycleChip(shift ? -1 : 1)
        case 48 where !command && !control && !option && machine.scope == .clipboard:
            send(.filterClipboard(shift ? -1 : 1))
        case 48 where !command && !control && !option && !shift && machine.asking == nil && machine.selected?.argument != nil:
            send(.startInput(machine.selected!.id))
        case 123 where option && !command && !control && machine.canCycleChips:
            cycleChip(-1)
        case 124 where option && !command && !control && machine.canCycleChips:
            cycleChip(1)
        case 125 where command, 119:
            page(.max)
        case 126 where command, 115:
            page(.min)
        case 121:
            page(Self.pageRows)
        case 116:
            page(-Self.pageRows)
        case 125:
            move(1)
        case 126:
            move(-1)
        case 36 where command, 76 where command:
            submitPasting()
        case 36, 76:
            submit()
        case 51 where machine.asking != nil && machine.query.isEmpty:
            send(.stopInput)
        case 53 where machine.asking != nil || machine.reply != nil:
            send(.stopInput)
        case 53:
            send(.back)
        default: return false
        }
        return true
    }

    /// The keys of `event` as a menu writes them, such as ⇧⌘C, while ⌘, ⌃ or ⌥ is held.
    private static func shortcut(_ event: NSEvent) -> String? {
        let flags = event.modifierFlags
        guard !flags.isDisjoint(with: [.command, .control, .option]) else { return nil }
        let key = switch event.keyCode {
        case 36, 76: "↩"
        case 51: "⌫"
        default: event.charactersIgnoringModifiers?.uppercased() ?? ""
        }
        let held: [(NSEvent.ModifierFlags, String)] = [(.control, "⌃"), (.option, "⌥"), (.shift, "⇧"), (.command, "⌘")]
        return held.filter { flags.contains($0.0) }.map(\.1).joined() + key
    }

    private func load() {
        loading?.cancel()
        loading = nil
        guard machine.scope == .everything else {
            publish(PaletteSources.clipboard(), finished: true)
            return
        }
        let wanted = Set(configuration.sources), target = target, store = store
        var entries = immediateEntries(wanted, target: target, refreshLiveState: false)
        let wantsSlowSources = (wanted.contains(.menus) && target != nil) || (wanted.contains(.menuBarItems) && store != nil)
        let wantsAsyncRefresh = wanted.contains(.apps) || wanted.contains(.toggles) || wanted.contains(.audio) || wanted.contains(.system)
        guard wantsSlowSources || wantsAsyncRefresh else {
            publish(entries, finished: true)
            return
        }
        // The app's menus as last read list at once, while they're read again.
        let readMenus = wanted.contains(.menus) ? target.flatMap { menus[$0.processIdentifier] } ?? [] : []
        publish(entries + readMenus, finished: false)
        loading = Task { [weak self] in
            async let systemChanged: Bool = wanted.contains(.system) ? PaletteSystemCommands.shared.refresh() : false
            async let appsChanged: Bool = wanted.contains(.apps) ? InstalledApps.shared.refresh() : false
            async let togglesChanged: Bool = wanted.contains(.toggles)
                ? QuickToggles.shared.refreshStatesAsync(includeMicrophone: !wanted.contains(.audio)) : false
            async let permissionChanged: Bool = wanted.contains(.audio) ? AudioMixer.shared.refreshPermissionAsync() : false
            async let micMuted: Bool? = wanted.contains(.audio)
                ? (try? await BlockingWork.run { AudioMonitor.isMuted(input: true) == true }) : nil

            let (didChangeSystem, didChangeApps, didChangeToggles, didChangePermission, liveMicMuted) =
                await (systemChanged, appsChanged, togglesChanged, permissionChanged, micMuted)
            guard !Task.isCancelled, let self else { return }
            let previousMicMuted = lastMicrophoneMuted ?? QuickToggles.existing?.states[.microphone] ?? false
            let didChangeMic = liveMicMuted.map { $0 != previousMicMuted } ?? false
            if let liveMicMuted { lastMicrophoneMuted = liveMicMuted }
            if didChangeSystem || didChangeApps || didChangeToggles || didChangePermission || didChangeMic {
                entries = immediateEntries(wanted, target: target, refreshLiveState: false)
                publish(entries + readMenus, finished: !wantsSlowSources)
            } else if !wantsSlowSources {
                publish(entries, finished: true)
            }
            guard wantsSlowSources else { return }
            var more: [PaletteEntry] = []
            if wanted.contains(.menus), let target {
                more += await PaletteSources.menus(of: target)
                // The app's menus show as soon as they're read, without waiting for every app's menu bar items.
                guard !Task.isCancelled else { return }
                menus[target.processIdentifier] = more
                publish(entries + more, finished: !(wanted.contains(.menuBarItems) && store != nil))
            }
            if wanted.contains(.menuBarItems), let store { more += await PaletteSources.menuBarItems(store: store) }
            guard !Task.isCancelled else { return }
            publish(entries + more, finished: true)
        }
    }

    private func immediateEntries(_ wanted: Set<CommandPaletteConfiguration.Source>, target: NSRunningApplication?,
                                  refreshLiveState: Bool = true) -> [PaletteEntry] {
        let initialMicMuted = lastMicrophoneMuted ?? QuickToggles.existing?.states[.microphone] ?? false
        var entries = PaletteSources.immediate(wanted, store: store, target: target,
                                               refreshLiveState: refreshLiveState,
                                               microphoneMuted: refreshLiveState ? nil : initialMicMuted)
        entries += PaletteScripts.entries(configuration.commands, webSearch: configuration.webSearch,
                                          environment: store?.configuration?.environment ?? [:], app: target)
        entries += PaletteSnippets.entries(configuration.snippets)
        if wanted.contains(.system) { entries += PaletteSystemCommands.shared.entries + PaletteWindowCommands.entries(target: target) }
        if wanted.contains(.agents) { entries += PaletteAgents.entries() }
        if wanted.contains(.reflexes) { entries += sources.values.flatMap { $0() } }
        return entries
    }

    private func publish(_ entries: [PaletteEntry], finished: Bool) {
        // The history's commands as they are now, since a load still reading menus took them when it started; StableBar's
        // own commands, which they belong to, list them, and none are left once those aren't listed.
        let lists = configuration.sources.contains(.stableBar) && store != nil
        let entries = machine.scope == .everything
            ? PaletteSources.replacingClipboardCommands(in: entries, with: lists ? PaletteSources.clipboardCommands() : []) : entries
        // Only everything is kept, which holds no copy: the clipboard scope's rows carry whole copies, which go when cleared.
        published = machine.scope == .everything ? entries : []
        var seen = Set<String>()
        seen.reserveCapacity(entries.count)
        var commands: [PaletteCommand] = []
        commands.reserveCapacity(entries.count)
        var nextActions: [String: @MainActor () -> Void] = [:]
        nextActions.reserveCapacity(entries.count)
        var nextFlips: [String: @MainActor (Bool) -> Task<String?, Never>?] = [:]
        var nextPerformers: [String: @MainActor (String) -> Void] = [:]
        var nextInputs: [String: @MainActor (String) -> Void] = [:]
        for entry in entries {
            let id = entry.command.id
            guard seen.insert(id).inserted else { continue }
            commands.append(entry.command)
            nextActions[id] = entry.run
            if let flip = entry.flip { nextFlips[id] = flip }
            if let perform = entry.perform { nextPerformers[id] = perform }
            if let runWithInput = entry.runWithInput { nextInputs[id] = runWithInput }
        }
        for entry in foundFiles {
            nextActions[entry.command.id] = entry.run
            nextPerformers[entry.command.id] = entry.perform
        }
        actions = nextActions
        flips = nextFlips
        performers = nextPerformers
        inputs = nextInputs
        send(.commandsLoaded(commands, finished: finished))
    }
}

/// Where the palette opens: where it was last left, kept as the place of its top center on the screen, so it opens at the
/// same place on a screen of another size; otherwise centered, near the top.
enum PalettePlacement {
    static let key = "commandPalettePosition"

    static func frame(size: CGSize, visible: CGRect, saved: CGPoint?) -> CGRect {
        let midX = saved.map { visible.minX + $0.x * visible.width } ?? visible.midX
        let top = saved.map { visible.maxY - $0.y * visible.height } ?? visible.maxY - visible.height * 0.18
        let x = min(max(midX - size.width / 2, visible.minX), visible.maxX - size.width)
        let y = min(max(top - size.height, visible.minY), visible.maxY - size.height)
        return CGRect(x: x.rounded(), y: y.rounded(), width: size.width, height: size.height)
    }

    /// `frame`'s top center as fractions of `visible`, its screen's visible area.
    static func saved(_ frame: CGRect, visible: CGRect) -> CGPoint {
        CGPoint(x: (frame.midX - visible.minX) / visible.width, y: (visible.maxY - frame.maxY) / visible.height)
    }
}

/// The palette's window: it takes the keyboard without bringing StableBar to the front, so the app in front keeps its
/// menus and gets the keyboard back when it closes. Its footer, and its search row outside the field, pick it up to
/// carry or throw with momentum; a double click there boomerangs it back home.
final class CommandPalettePanel: NSPanel {
    static let size = CGSize(width: PaletteCardLayout.width, height: PaletteCardLayout.maxHeight)
    /// The heights of the search row and of the footer, which move the panel.
    static let header: CGFloat = PaletteCardLayout.headerHeight, footer: CGFloat = PaletteCardLayout.footerHeight
    weak var motion: PaletteMotion?
    var cardHeight: CGFloat = PaletteCardLayout.maxHeight
    var onResignKey: (() -> Void)?
    var onClickOutside: (() -> Void)?
    var onResetPosition: (() -> Void)?
    private var draggingPanel = false
    private var pushedCursor = false

    /// Lets the transparent overshoot padding extend past screen edges while `PaletteDragBounds` constrains the visible
    /// card itself with rubber-band resistance.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .leftMouseDown:
            let card = visibleCardRect
            let grabHalo = card.insetBy(dx: -8, dy: -8)
            guard grabHalo.contains(event.locationInWindow) else {
                onClickOutside?()
                return
            }
            if movesPanel(at: event.locationInWindow, in: card) {
                if event.clickCount == 2 {
                    onResetPosition?()
                } else if let context = dragScreenContext {
                    draggingPanel = true
                    let grabOffsetX = Double(event.locationInWindow.x - card.midX)
                    motion?.beginDrag(mouse: NSEvent.mouseLocation,
                                      cardOrigin: PaletteCardLayout.cardFrame(for: frame).origin,
                                      visible: context.visible,
                                      openEdges: context.openEdges,
                                      grabOffsetX: grabOffsetX)
                    pushClosedHand()
                }
            } else {
                super.sendEvent(event)
            }
        case .rightMouseDown:
            guard visibleCardRect.insetBy(dx: -8, dy: -8).contains(event.locationInWindow) else {
                onClickOutside?()
                return
            }
            super.sendEvent(event)
        case .leftMouseDragged where draggingPanel:
            if let context = dragScreenContext {
                motion?.drag(mouse: NSEvent.mouseLocation, visible: context.visible, openEdges: context.openEdges)
            }
        case .leftMouseUp where draggingPanel:
            draggingPanel = false
            popClosedHand()
            if let visible = settleVisibleFrame {
                motion?.endDrag(visible: visible)
            }
        default:
            super.sendEvent(event)
        }
    }

    private var visibleCardRect: CGRect { PaletteCardLayout.cardRectInWindow(height: cardHeight) }

    private var dragScreenContext: (visible: CGRect, openEdges: PaletteOpenEdges)? {
        let screens = NSScreen.screens
        let mouse = NSEvent.mouseLocation
        guard let active = screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? screen ?? NSScreen.main else {
            return nil
        }
        return (active.visibleFrame, PaletteOpenEdges.of(active.frame, among: screens.map(\.frame)))
    }

    /// The screen where the card's center currently sits, so a cross-monitor drag settles onto the display it moved to.
    private var settleVisibleFrame: CGRect? {
        let card = PaletteCardLayout.cardFrame(for: frame)
        let center = CGPoint(x: card.midX, y: card.midY)
        return NSScreen.screens.first { $0.frame.contains(center) }?.visibleFrame
            ?? dragScreenContext?.visible
    }

    /// The footer, the forgiving halo just outside the card rim, and the search row except its field and trailing buttons.
    private func movesPanel(at point: NSPoint, in card: CGRect) -> Bool {
        if !card.contains(point) { return true }
        let localX = point.x - card.minX
        let localY = point.y - card.minY
        if localY <= Self.footer { return true }
        guard localY >= card.height - Self.header, localX < card.width - 64 else { return false }
        let hit = contentView?.hitTest(contentView?.convert(point, from: nil) ?? point)
        return !(hit is NSText || hit is NSTextField || hit?.superview is NSTextField)
    }

    private func pushClosedHand() {
        guard !pushedCursor else { return }
        pushedCursor = true
        NSCursor.closedHand.push()
    }

    private func popClosedHand() {
        guard pushedCursor else { return }
        pushedCursor = false
        NSCursor.pop()
    }

    init(rootView: some View) {
        super.init(contentRect: NSRect(origin: .zero, size: PaletteCardLayout.panelSize),
                   styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
                   backing: .buffered, defer: true)
        isFloatingPanel = true
        level = .popUpMenu
        backgroundColor = .clear
        isOpaque = false
        // Drawn inside SwiftUI so the shadow lifts and softens smoothly with drag and height morphs.
        hasShadow = false
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        contentView = NSHostingView(rootView: rootView)
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func resignKey() {
        if draggingPanel {
            draggingPanel = false
            popClosedHand()
            motion?.cancelDrag()
        }
        super.resignKey()
        onResignKey?()
    }
}

/// Registers one of the palette's system-wide shortcuts with Carbon, which needs no permission, unlike watching every key.
/// Each registration hears every shortcut StableBar registers and answers only its own, known by `id`.
@MainActor
final class PaletteHotKeyRegistration {
    private let id: UInt32
    private var hotKey: EventHotKeyRef?
    private var handler: EventHandlerRef?
    private var registered: HotKeyShortcut?
    private var action: (@MainActor () -> Void)?

    init(id: UInt32) {
        self.id = id
    }

    /// Registers `shortcut` without discarding a working previous binding if the new one conflicts with another app.
    @discardableResult
    func register(_ shortcut: HotKeyShortcut?, action: @escaping @MainActor () -> Void) -> Bool {
        self.action = action
        guard shortcut != registered else { return true }
        guard let shortcut else {
            if let hotKey { UnregisterEventHotKey(hotKey) }
            hotKey = nil
            registered = nil
            return true
        }
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
                guard let data, let event else { return OSStatus(eventNotHandledErr) }
                var pressed = EventHotKeyID()
                guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                        MemoryLayout<EventHotKeyID>.size, nil, &pressed) == noErr else { return OSStatus(eventNotHandledErr) }
                let registration = Unmanaged<PaletteHotKeyRegistration>.fromOpaque(data).takeUnretainedValue()
                return MainActor.assumeIsolated {
                    guard pressed.signature == PaletteHotKeyRegistration.signature, pressed.id == registration.id else { return OSStatus(eventNotHandledErr) }
                    registration.action?()
                    return noErr
                }
            }, 1, &type, Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        // Try registering the new binding before letting go of the previous one.
        let id = EventHotKeyID(signature: Self.signature, id: id)
        var candidate: EventHotKeyRef?
        guard RegisterEventHotKey(shortcut.keyCode, shortcut.modifiers, id, GetApplicationEventTarget(), 0, &candidate) == noErr else {
            return false
        }
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = candidate
        registered = shortcut
        return true
    }

    /// "SBCP": StableBar's command palette.
    private nonisolated static let signature: OSType = 0x5342_4350
}

/// Watches the modifier keys for the palette's double presses, one for each scope, in other apps and in StableBar's own
/// windows, so a double press closes the open palette too. macOS passes other apps' keys on only with Accessibility
/// access.
@MainActor
final class PaletteDoublePress {
    private var keys: [(key: DoublePressKey, scope: CommandPaletteStateMachine.Scope)] = []
    private var machines: [DoublePressStateMachine] = []
    private var monitors: [Any] = []

    func watch(_ keys: [(DoublePressKey, CommandPaletteStateMachine.Scope)]) {
        guard keys.map(\.0) != self.keys.map(\.key) || keys.map(\.1) != self.keys.map(\.scope) else { return }
        self.keys = keys.map { (key: $0.0, scope: $0.1) }
        machines = keys.map { _ in DoublePressStateMachine() }
        for monitor in monitors { NSEvent.removeMonitor(monitor) }
        monitors = []
        guard !keys.isEmpty else { return }
        let types: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: types, handler: { event in
            let change = PaletteDoublePress.change(event)
            MainActor.assumeIsolated { CommandPalette.shared.doublePress.handle(change) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: types, handler: { event in
            let change = PaletteDoublePress.change(event)
            MainActor.assumeIsolated { CommandPalette.shared.doublePress.handle(change) }
            return event
        }) { monitors.append(local) }
    }

    /// A change of the modifier keys as its key code, flags and time, or nil for another key or a click. Only a key
    /// event has a key code.
    private nonisolated static func change(_ event: NSEvent) -> (keyCode: Int, flags: UInt, time: TimeInterval)? {
        event.type == .flagsChanged ? (Int(event.keyCode), UInt(event.modifierFlags.rawValue), event.timestamp) : nil
    }

    private func handle(_ change: (keyCode: Int, flags: UInt, time: TimeInterval)?) {
        for (index, watched) in keys.enumerated() {
            let event = change.map { watched.key.event(keyCode: $0.keyCode, flags: $0.flags, time: $0.time) } ?? .interrupted
            if machines[index].handle(event).contains(.trigger) { CommandPalette.shared.toggle(watched.scope) }
        }
    }
}
