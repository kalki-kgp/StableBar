import AppKit

/// Runs the configuration's reflexes for all of StableBar: it follows the facts their triggers check, has
/// `AutopilotStateMachine` decide which run, changes the Mac as they say, and puts each change back once no reflex
/// asks for it, unless the person changed it since. There is one, since the Mac it changes is shared by every bar.
@MainActor @Observable
final class Autopilot {
    static var shared = Autopilot()

    @ObservationIgnored weak var store: BarStore?
    private(set) var machine = AutopilotStateMachine()
    private(set) var configuration = AutopilotConfiguration()
    @ObservationIgnored private lazy var sensors = AutopilotSensors { [weak self] in self?.sense() }
    /// The reflexes' commands, each waiting for the one before.
    let commands = AutopilotWork()
    /// Finder's desktop-icons toggles, so a quick restore waits for Finder's relaunch instead of being dropped.
    let desktopIcons = AutopilotWork()
    /// Pausing and playing music, so a quick restore decides once the pause has gone out.
    let media = AutopilotWork()
    /// Deferred profile refresh so `.setProfiles` never re-enters `perform` or loops synchronously on `configure`.
    @ObservationIgnored private var profileRefreshTask: Task<Void, Never>?
    /// Call apps from the configuration without Autopilot profile overrides, preventing profile-reload trigger cycles.
    @ObservationIgnored private var baseCallApps: [String] = DuckingRule.callApps
    /// Guards against synchronous reentry while performing effects.
    @ObservationIgnored private var isPerforming = false
    /// Avoids toast popups during initial startup configuration.
    @ObservationIgnored private var hasConfigured = false

    /// The profiles the running reflexes use, which the bar applies on top of those whose conditions match.
    var profiles: [String] { machine.profiles }
    var screenSharing: Bool { machine.facts.screenSharing }
    var isOn: Bool { machine.mode == .on }
    /// Whether a reflex changed the Mac, or a change or a restore is still under way, which StableBar waits for before
    /// it quits.
    var hasWork: Bool {
        !machine.applied.isEmpty || !machine.running.isEmpty || ![commands, desktopIcons, media].allSatisfy(\.isIdle)
    }
    /// The longest StableBar waits for the reflexes' restores as it quits, so a command that hangs can't keep it open.
    static let quitTimeout = Duration.seconds(30)

    init() {}

    /// Autopilot as a scene draws it: the configuration's reflexes, none running, and nothing followed or changed.
    init(sample configuration: AutopilotConfiguration) {
        self.configuration = configuration
        machine = AutopilotStateMachine(sample: configuration.allReflexes, enabled: configuration.enabled)
    }

    var shared: BarState.Reflexes {
        BarState.Reflexes(isOn: isOn, screenSharing: screenSharing, running: machine.runningIDs, overrides: machine.overrides.mapValues { $0 == .on },
                          hiddenWidgets: machine.hiddenWidgets, profiles: machine.profiles)
    }

    /// In Settings: shows the reflexes the bar runs.
    func follow(_ bar: BarState.Reflexes, configuration: AutopilotConfiguration) {
        if self.configuration != configuration { self.configuration = configuration }
        let next = AutopilotStateMachine(following: bar, reflexes: configuration.allReflexes)
        if machine != next { machine = next }
    }

    func hides(_ widget: String) -> Bool { machine.hiddenWidgets.contains(widget) }

    func configure(_ configuration: AutopilotConfiguration, audio: AudioConfiguration) {
        guard machine.mode != .stopped else { return }
        self.configuration = configuration
        let reflexes = configuration.enabled ? configuration.allReflexes : []
        // Only adopt new call apps when no Autopilot profile is active so a reflex profile can't change its own trigger.
        if machine.profiles.isEmpty {
            baseCallApps = audio.ducking.priorityApps
        }
        sensors.callApps = baseCallApps
        sensors.watch(AutopilotSensors.Needs(reflexes))
        if reflexes.contains(where: { $0.actions.pauseMedia || $0.actions.duck || !$0.actions.muteApps.isEmpty || !$0.actions.rewind.isEmpty }) {
            AudioMixer.shared.start()
        }
        guard !isPerforming else { return }
        // The facts first, so a reflex doesn't start on the facts before the first read.
        sense(announce: false)
        perform(machine.handle(.configure(configuration.allReflexes, enabled: configuration.enabled)), announce: false)
        hasConfigured = true
        if reflexes.isEmpty {
            CommandPalette.shared.unregister(source: "reflexes")
        } else {
            CommandPalette.shared.register(source: "reflexes") { [weak self] in self?.paletteEntries() ?? [] }
        }
    }

    /// Stops every reflex for good as StableBar quits, and waits until what they changed is put back.
    func stop() async {
        profileRefreshTask?.cancel()
        profileRefreshTask = nil
        // The reflexes stop for good, so their reverts needn't wait for the commands that started them.
        commands.cancel()
        perform(machine.handle(.stop), announce: false)
        for work in [commands, desktopIcons, media] { await work.finish() }
    }

    /// Stops every reflex as StableBar quits and calls `done` once what they changed is put back, or after `timeout`.
    /// Returns false, without calling `done`, when there's nothing to put back.
    func stopBeforeQuitting(timeout: Duration = quitTimeout, done: @escaping @MainActor () -> Void) -> Bool {
        guard hasWork else { return false }
        let finish: @MainActor () -> Void = {
            var finished = false
            return {
                guard !finished else { return }
                finished = true
                done()
            }
        }()
        Task {
            await stop()
            finish()
        }
        Task {
            try? await Task.sleep(for: timeout)
            finish()
        }
        return true
    }

    // MARK: The person's choices

    @discardableResult
    func setOverride(_ id: String, _ override: AutopilotStateMachine.Override?) -> Bool {
        guard reflex(id) != nil else { return false }
        perform(machine.handle(.setOverride(id, override)), announce: hasConfigured)
        return true
    }

    @discardableResult
    func toggle(_ id: String) -> Bool {
        guard reflex(id) != nil else { return false }
        if let bar = SettingsLink.current { bar.ask(.toggleReflex(id)); return true }
        perform(machine.handle(.toggle(id)), announce: hasConfigured)
        return true
    }

    /// Tells Autopilot the screen is shared, since macOS doesn't tell other apps.
    func setScreenSharing(_ sharing: Bool) {
        if let bar = SettingsLink.current { return bar.ask(.shareScreen(sharing)) }
        sensors.screenSharing = sharing
        sense(announce: hasConfigured)
        CommandPalette.shared.reloadClipboard()
    }

    func reflex(_ id: String) -> AutopilotReflex? { machine.reflexes.first { $0.id == id } }

    func isRunning(_ id: String) -> Bool { machine.runningIDs.contains(id) }

    /// Each reflex and whether it runs, for the command line.
    var status: ConfigurationValue {
        .object([
            "enabled": .bool(configuration.enabled),
            "screenSharing": .bool(screenSharing),
            "hiddenWidgets": .array(machine.hiddenWidgets.map(ConfigurationValue.string)),
            "reflexes": .array(machine.reflexes.map { reflex in
                .object(["id": .string(reflex.id), "name": .string(reflex.title), "running": .bool(isRunning(reflex.id)),
                         "enabled": .bool(reflex.enabled), "override": machine.overrides[reflex.id].map { .string($0.rawValue) } ?? .null])
            }),
        ])
    }

    private func paletteEntries() -> [PaletteEntry] {
        machine.reflexes.map { reflex in
            let running = isRunning(reflex.id)
            let command = PaletteCommand(id: "reflex.\(reflex.id)", title: "\(running ? "Stop" : "Run") \(reflex.title)", kind: .reflex,
                                         subtitle: running ? "Running" : "Autopilot", keywords: ["autopilot", "reflex", reflex.id])
            return PaletteEntry(command: command) { [weak self] in self?.toggle(reflex.id) }
        } + [PaletteEntry(command: PaletteCommand(id: "reflex.sharing", title: screenSharing ? "Stop Screen Sharing" : "Start Screen Sharing",
                                                  kind: .reflex, subtitle: "Autopilot", keywords: ["autopilot", "share", "present", "shield"])) {
            [weak self] in
            guard let self else { return }
            setScreenSharing(!screenSharing)
        }]
    }

    // MARK: Effects

    private func sense(announce: Bool = true) {
        var next = machine
        let effects = next.handle(.factsChanged(sensors.read()))
        if next != machine { machine = next }
        perform(effects, announce: announce && hasConfigured)
    }

    private func perform(_ effects: [AutopilotStateMachine.Effect], announce: Bool = true) {
        let wasPerforming = isPerforming
        isPerforming = true
        defer { isPerforming = wasPerforming }
        for effect in effects {
            switch effect {
            case let .apply(actuator, value, captures, previous, takesOver):
                if captures { _ = machine.handle(.captured(actuator, current(actuator))) }
                apply(actuator, value, snapshot: machine.snapshots[actuator], previous: previous, takesOver: takesOver)
            case let .restore(actuator, snapshot, applied):
                restore(actuator, snapshot: snapshot, applied: applied)
            case .setProfiles:
                // The bar needn't change its profiles as StableBar quits.
                guard machine.mode != .stopped else { break }
                // Defer profile reload off the current `perform` stack so `Autopilot.configure` cannot re-enter.
                profileRefreshTask?.cancel()
                profileRefreshTask = Task { @MainActor [weak self] in
                    guard !Task.isCancelled else { return }
                    self?.store?.configurationStore.refreshContext()
                }
            case .setHiddenWidgets:
                store?.barPresentation.updatePresentations()
            case let .run(command, reflex):
                run(command, reflex: reflex, reverts: false)
            case let .revert(command, reflex):
                run(command, reflex: reflex, reverts: true)
            case let .play(app):
                media.enqueue { [weak self] in await self?.play(app) }
            case let .reflexesChanged(started, stopped):
                guard announce, store?.managesConnections == true else { break }
                if let first = started.first, let reflex = reflex(first) {
                    let detail = started.count > 1 ? "+\(started.count - 1) more" : "Autopilot active"
                    FeedbackToast.shared.show(reflex.title, detail: detail, symbol: "sparkles", tone: .positive)
                } else if let first = stopped.first, let reflex = reflex(first) {
                    let detail = stopped.count > 1 ? "Restored \(stopped.count) reflexes" : "Restored previous settings"
                    FeedbackToast.shared.show("\(reflex.title) ended", detail: detail, symbol: "arrow.uturn.backward.circle.fill", tone: .neutral)
                }
            }
        }
    }

    /// How the actuator is now: `.on` when it's already in the target state (so Autopilot leaves it alone), or the
    /// prior value/identity to restore later.
    private func current(_ actuator: AutopilotActuator) -> AutopilotValue? {
        switch actuator {
        // The pause tells what it paused, with `paused`, once it has gone out.
        case .pauseMedia: return .on
        case .ducking:
            return AudioMixer.shared.ducking.override.map { .text($0.rawValue) }
        case let .mute(app):
            return AudioMixer.shared.state.setting(app).muted ? .on : nil
        case let .rewind(app):
            // Note when the user's own setting already keeps rewind on so restore won't wipe their personal buffer.
            return AudioMixer.shared.state.setting(app).rewind ? .on : nil
        case .keepAwake: return QuickToggles.shared.keepAwake.state.mode == .off ? nil : .on
        case .desktopIcons:
            QuickToggles.shared.readStates()
            return QuickToggles.shared.states[.desktopIcons] == true ? .on : nil
        case .hud:
            return ContextualHUD.shared.machine.override.map(AutopilotValue.hud)
        case .shelfMask: return DropShelfStore.shared.isMasked ? .on : nil
        case .audioOutput: return (try? AudioMonitor.defaultDevice(input: false)).map { .text(String($0)) }
        case .brightness: return builtInDisplay.map { .number($0.level) }
        case .tuckDocked:
            let out = DockedApps.shared.listDockedApps().filter(\.revealed).map(\.id)
            return out.isEmpty ? .on : .ids(out)
        }
    }

    private func apply(_ actuator: AutopilotActuator, _ value: AutopilotValue, snapshot: AutopilotValue?, previous: AutopilotValue?,
                       takesOver: Bool) {
        // On a handoff to a reflex that was running, respect manual user adjustments made since `previous`; one that
        // just started takes the value, and the person's comes back once no reflex asks for it.
        if let previous {
            let changed = userChanged(actuator, since: previous)
            if changed && !takesOver {
                _ = machine.handle(.yielded(actuator))
                return
            }
            // A reflex that just started sets its value even when it's the one already set: the person may have changed
            // what Autopilot can't read back, such as music they played again.
            if changed { _ = machine.handle(.captured(actuator, current(actuator))) }
        }
        let changes = snapshot == nil
        switch (actuator, value) {
        case (.pauseMedia, _):
            media.enqueue { [weak self] in await self?.pauseMedia() }
        case (.ducking, _): AudioMixer.shared.setDuckingOverride(.duck)
        case let (.mute(app), _):
            if changes { AudioMixer.shared.setTemporaryMuted(true, for: app) }
        case let (.rewind(app), _): AudioMixer.shared.setRewindEnabled(true, for: app)
        case (.keepAwake, _): if changes { QuickToggles.shared.keepAwake.turnOn(.turnedOff) }
        case (.desktopIcons, _):
            if changes { queueDesktopIcons(hidden: true) }
        case let (.hud, .hud(strip)): ContextualHUD.shared.setOverride(strip)
        case (.tuckDocked, _): DockedApps.shared.tuckAll()
        case (.shelfMask, _): if changes { DropZone.shared.maskShelf(true) }
        case let (.audioOutput, .text(name)):
            guard let device = Self.outputDevice(named: name) else { return }
            try? AudioMonitor.setDefaultDevice(device, input: false)
        case let (.brightness, .number(level)):
            guard let display = builtInDisplay else { return }
            QuickToggles.shared.displays.setLevel(level, of: display.id)
        default: break
        }
    }

    /// Whether the person changed `actuator` away from `previous` while a reflex was holding it.
    private func userChanged(_ actuator: AutopilotActuator, since previous: AutopilotValue) -> Bool {
        switch (actuator, previous) {
        case let (.brightness, .number(level)):
            guard let display = builtInDisplay else { return false }
            return abs(display.level - level) >= 0.02
        case let (.audioOutput, .text(name)):
            guard let now = try? AudioMonitor.name(of: AudioMonitor.defaultDevice(input: false)) else { return false }
            return now.localizedCaseInsensitiveCompare(name) != .orderedSame
        default:
            return false
        }
    }

    /// Puts the actuator back, unless the person changed it since Autopilot did.
    private func restore(_ actuator: AutopilotActuator, snapshot: AutopilotValue?, applied: AutopilotValue) {
        let changed = snapshot == nil
        switch actuator {
        case .pauseMedia:
            // Decided in turn, after the pause has gone out, since a reflex that starts by then keeps the music paused.
            guard case let .text(pausedApp) = snapshot else { break }
            media.enqueue { [weak self] in
                guard let self else { return }
                perform(machine.handle(.playDue(pausedApp)))
            }
        case .ducking:
            if AudioMixer.shared.ducking.override == .duck {
                let prior: AudioDucking.Override? = if case let .text(raw) = snapshot { AudioDucking.Override(rawValue: raw) } else { nil }
                AudioMixer.shared.setDuckingOverride(prior)
            }
        case let .mute(app):
            if changed { AudioMixer.shared.setTemporaryMuted(false, for: app) }
        case let .rewind(app):
            AudioMixer.shared.setRewindEnabled(false, for: app)
            // Don't wipe the user's own rewind buffer when their personal setting kept it enabled.
            if applied == .rewind(clears: true), snapshot != .on, !AudioMixer.shared.state.setting(app).rewind {
                AudioMixer.shared.clearRewindBuffer(of: app)
            }
        case .keepAwake:
            if changed, case .on(.turnedOff, _) = QuickToggles.shared.keepAwake.state.mode { QuickToggles.shared.keepAwake.turnOff() }
        case .desktopIcons:
            if changed { queueDesktopIcons(hidden: false) }
        case .hud:
            if case let .hud(strip) = applied, ContextualHUD.shared.machine.override == strip {
                let prior: ContextualHUDStrip? = if case let .hud(before) = snapshot { before } else { nil }
                ContextualHUD.shared.setOverride(prior)
            }
        case .tuckDocked:
            // A slide started as StableBar quits wouldn't finish.
            guard case let .ids(ids) = snapshot, machine.mode != .stopped else { break }
            for id in ids where DockedApps.shared.machines[id]?.isOut == false { DockedApps.shared.reveal(id) }
        case .shelfMask: if changed { DropZone.shared.maskShelf(false) }
        case .audioOutput:
            guard case let .text(before) = snapshot, case let .text(name) = applied,
                  let now = try? AudioMonitor.name(of: AudioMonitor.defaultDevice(input: false)),
                  now.localizedCaseInsensitiveCompare(name) == .orderedSame else { return }
            try? AudioMonitor.setDefaultDevice(before, input: false)
        case .brightness:
            guard case let .number(before) = snapshot, case let .number(level) = applied, let display = builtInDisplay,
                  abs(display.level - level) < 0.02 else { return }
            QuickToggles.shared.displays.setLevel(before, of: display.id)
        }
    }

    /// Serializes Finder's desktop-icons toggle so a quick restore waits for an in-flight relaunch instead of being
    /// dropped by `QuickToggles.toggle`.
    private func queueDesktopIcons(hidden: Bool) {
        desktopIcons.enqueue {
            QuickToggles.shared.readStates()
            let isHidden = QuickToggles.shared.states[.desktopIcons] == true
            guard isHidden != hidden else { return }
            if let task = QuickToggles.shared.toggle(.desktopIcons, from: isHidden) {
                _ = await task.value
            }
        }
    }

    /// Pauses the music app Now Playing follows, while a reflex still asks for it and the mixer hears it play.
    private func pauseMedia() async {
        let playing = playingMedia
        guard machine.applied[.pauseMedia] != nil, !playing.isEmpty, let app = await NowPlaying.pause(oneOf: playing) else { return }
        perform(machine.handle(.paused(app)))
    }

    /// Plays the music app Autopilot paused again, unless other music plays by now or the app quit. The mixer may
    /// still hear the paused app for a moment.
    private func play(_ app: String) async {
        // A reflex that started since this was queued keeps the music paused, and plays it once it stops.
        if machine.applied[.pauseMedia] != nil {
            _ = machine.handle(.playDue(app))
            return
        }
        guard playingMedia.allSatisfy({ $0 == app }), !NSRunningApplication.runningApplications(withBundleIdentifier: app).isEmpty else { return }
        try? await NowPlaying.play(app)
    }

    /// The music apps that play now, as the mixer sees them; none when it can't tell, so Autopilot never starts music.
    private var playingMedia: [String] {
        AudioMixer.shared.state.apps.filter { $0.playing && DuckingRule.musicApps.contains($0.id) }.map(\.id)
    }

    private var builtInDisplay: DisplayControls.Display? {
        QuickToggles.shared.displays.read()
        return QuickToggles.shared.displays.displays.first(where: \.builtIn)
    }

    /// The output device's ID by its name, as Sound settings shows it.
    private static func outputDevice(named name: String) -> String? {
        let devices = (try? AudioMonitor(input: false).read().lists?["devices"]) ?? []
        return devices.first { $0["name"]?.localizedCaseInsensitiveCompare(name) == .orderedSame }?["id"]
    }

    private func run(_ command: String, reflex: String, reverts: Bool) {
        commands.enqueue(cancellable: !reverts) {
            _ = try? await runCommand("/bin/sh", arguments: ["-c", command], timeout: 60, environment: ["STABLEBAR_REFLEX": reflex])
        }
    }
}

/// Work Autopilot does on the Mac, one piece after another, which StableBar waits for before it quits.
@MainActor
final class AutopilotWork {
    private var tail: Task<Void, Never>?
    private var pending = 0
    /// The cancellable work that hasn't ended, by its place in the queue.
    private var cancellable: [Int: Task<Void, Never>] = [:]
    private var queued = 0

    var isIdle: Bool { pending == 0 }

    /// Queues `work` after the work queued before it. Cancellable work, such as a reflex's start command, is skipped
    /// once cancelled, or cancelled while it runs.
    func enqueue(cancellable: Bool = false, _ work: @escaping @MainActor () async -> Void) {
        let previous = tail
        let number = queued
        queued += 1
        pending += 1
        tail = Task { @MainActor [weak self] in
            await previous?.value
            if !(cancellable && Task.isCancelled) { await work() }
            self?.pending -= 1
            self?.cancellable[number] = nil
        }
        if cancellable { self.cancellable[number] = tail }
    }

    /// Stops the cancellable work, under way or queued, and lets the rest run in turn.
    func cancel() {
        for task in cancellable.values { task.cancel() }
    }

    /// Waits for the work queued so far, and for any queued meanwhile.
    func finish() async {
        while !isIdle, let tail { await tail.value }
    }
}
