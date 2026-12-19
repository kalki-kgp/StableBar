import Foundation

/// What Autopilot knows about the Mac, which the reflexes' triggers check.
struct AutopilotFacts: Equatable, Sendable {
    var microphone = false
    var camera = false
    /// The call app that runs while the microphone or camera is in use.
    var callApp: String?
    var screenSharing = false
    var onBattery = false
    var externalDisplay = false
    var wifi: String?
    var frontApp: String?
    var meeting = false

    var callActive: Bool { callApp != nil }
}

/// Something a reflex changes, which Autopilot notes before the first reflex changes it and puts back after the last.
enum AutopilotActuator: Hashable, Comparable, Sendable {
    case pauseMedia, ducking, keepAwake, desktopIcons, hud, tuckDocked, shelfMask, audioOutput, brightness
    case mute(String)
    case rewind(String)
}

/// What a reflex sets an actuator to, or how the actuator was before.
enum AutopilotValue: Equatable, Sendable {
    case on
    /// Rewind for an app, whose sound is forgotten once no reflex keeps it when `clears`.
    case rewind(clears: Bool)
    case number(Double)
    case text(String)
    /// The docked apps that were out, by id.
    case ids([String])
    case hud(ContextualHUDStrip)
}

/// Runs the reflexes whose triggers hold, or that the person turned on, and works out what each actuator should be:
/// where two reflexes change the same one, the higher priority wins, and the one listed first among equals. The first
/// reflex to change an actuator has its owner note how it was; once none changes it, the owner puts it back, unless the
/// person changed it since.
struct AutopilotStateMachine: StateMachine, Equatable {
    enum Mode: Equatable, Sendable {
        /// Autopilot is turned off or has no reflexes: nothing runs and nothing is changed.
        case off
        case on
        /// StableBar quits: every reflex has stopped, and none runs again.
        case stopped
    }

    /// The person's choice for a reflex, over its triggers.
    enum Override: String, Equatable, Sendable {
        case on, off
    }

    enum Event: Equatable, Sendable {
        case configure([AutopilotReflex], enabled: Bool)
        case factsChanged(AutopilotFacts)
        /// Runs or stops the reflex whatever its triggers say, or leaves it to them with nil.
        case setOverride(String, Override?)
        /// Stops the reflex if it runs, or runs it, until its triggers agree.
        case toggle(String)
        /// How the actuator was before the first reflex changed it, as its owner read it.
        case captured(AutopilotActuator, AutopilotValue?)
        /// The person changed the actuator since Autopilot set it, so Autopilot yields it and drops its snapshot.
        case yielded(AutopilotActuator)
        /// StableBar quits: stops every reflex for good.
        case stop
        /// The music app Autopilot paused for a reflex, once the pause has gone out.
        case paused(String)
        /// The music app a reflex that stopped had paused, due to play again.
        case playDue(String)
    }

    enum Effect: Equatable, Sendable {
        /// Sets the actuator, after reading how it is now and sending `captured` when `captures`. When handing off from
        /// another reflex, `previous` is the value the previous reflex applied so the owner can detect manual changes.
        /// With `takesOver`, the reflex that claims it just started: it sets its value over the person's, which it notes
        /// to put back, instead of yielding to it.
        case apply(AutopilotActuator, AutopilotValue, captures: Bool, previous: AutopilotValue? = nil, takesOver: Bool = false)
        /// Puts the actuator back as `snapshot` says, unless it's no longer as `applied` left it.
        case restore(AutopilotActuator, snapshot: AutopilotValue?, applied: AutopilotValue)
        /// The profiles the running reflexes use, which the bar applies on top of those whose conditions match.
        case setProfiles([String])
        case setHiddenWidgets([String])
        /// Runs a starting reflex's `command`, which quitting StableBar stops if it hasn't ended.
        case run(String, reflex: String)
        /// Runs a stopping reflex's `revertCommand`, which quitting StableBar waits for.
        case revert(String, reflex: String)
        case reflexesChanged(started: [String], stopped: [String])
        /// Plays the music app Autopilot paused again, unless other music plays by then.
        case play(String)
    }

    private(set) var mode = Mode.off
    private(set) var reflexes: [AutopilotReflex] = []
    private(set) var facts = AutopilotFacts()
    private(set) var overrides: [String: Override] = [:]
    /// The running reflexes, the highest priority first.
    private(set) var running: [AutopilotReflex] = []
    private(set) var applied: [AutopilotActuator: AutopilotValue] = [:]
    private(set) var snapshots: [AutopilotActuator: AutopilotValue] = [:]
    private(set) var profiles: [String] = []
    private(set) var hiddenWidgets: [String] = []
    /// The reflexes whose triggers held when the facts last changed.
    private var holding: Set<String> = []
    /// The actuators the person changed while a reflex held them, which Autopilot leaves alone until no running reflex
    /// asks for them, or one that starts does.
    private(set) var yielded: Set<AutopilotActuator> = []

    var runningIDs: [String] { running.map(\.id) }

    /// The reflexes as the bar runs them, for Settings to show; nothing runs here.
    init(following bar: BarState.Reflexes, reflexes: [AutopilotReflex]) {
        mode = bar.isOn ? .on : .off
        self.reflexes = reflexes
        facts.screenSharing = bar.screenSharing
        overrides = bar.overrides.mapValues { $0 ? .on : .off }
        running = bar.running.compactMap { id in reflexes.first { $0.id == id } }
        profiles = bar.profiles
        hiddenWidgets = bar.hiddenWidgets
    }

    init() {}

    mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case let .configure(reflexes, enabled):
            self.reflexes = reflexes
            if mode != .stopped { mode = enabled && !reflexes.isEmpty ? .on : .off }
            // Turned off, Autopilot forgets what the person chose, so nothing runs by hand once it's on again.
            overrides = mode == .on ? overrides.filter { id, _ in reflexes.contains { $0.id == id } } : [:]
            holding = Set(reflexes.filter { triggersRun($0) }.map(\.id))
        case let .factsChanged(facts):
            guard facts != self.facts else { return [] }
            self.facts = facts
            let holds = Set(reflexes.filter { triggersRun($0) }.map(\.id))
            // An override lasts until the triggers turn to agree with it: turned off during a call, the reflex runs
            // again for the next one.
            for (id, override) in overrides {
                let turned = holding.contains(id) != holds.contains(id)
                if turned && holds.contains(id) == (override == .on) { overrides[id] = nil }
            }
            holding = holds
        case let .setOverride(id, override):
            guard mode == .on, reflexes.contains(where: { $0.id == id }) else { return [] }
            overrides[id] = override
        case let .toggle(id):
            guard mode == .on, let reflex = reflexes.first(where: { $0.id == id }) else { return [] }
            let runs = !isRunning(reflex)
            overrides[id] = runs == triggersRun(reflex) ? nil : (runs ? .on : .off)
        case let .captured(actuator, value):
            if applied[actuator] != nil { snapshots[actuator] = value }
            return []
        case let .yielded(actuator):
            applied[actuator] = nil
            snapshots[actuator] = nil
            yielded.insert(actuator)
            return []
        case .stop:
            mode = .stopped
            overrides = [:]
        case let .paused(app):
            // The media queue runs in turn, so the app paused last is the one the person listened to last.
            guard applied[.pauseMedia] != nil else { return [.play(app)] }
            snapshots[.pauseMedia] = .text(app)
            return []
        case let .playDue(app):
            // While a reflex pauses music, the app stays paused, and plays once that reflex stops, unless the reflex
            // paused another app since.
            guard applied[.pauseMedia] != nil else { return [.play(app)] }
            if snapshots[.pauseMedia] == nil || snapshots[.pauseMedia] == .on { snapshots[.pauseMedia] = .text(app) }
            return []
        }
        return reconcile()
    }

    /// Whether the reflex runs now, by its triggers or the person's override.
    func isRunning(_ reflex: AutopilotReflex) -> Bool {
        guard mode == .on else { return false }
        return overrides[reflex.id].map { $0 == .on } ?? triggersRun(reflex)
    }

    /// Whether the triggers alone run the reflex; one turned off in the configuration runs only by hand.
    func triggersRun(_ reflex: AutopilotReflex) -> Bool {
        reflex.enabled && reflex.when.matches(facts, match: reflex.match)
    }

    /// What the reflex sets each actuator to, given the facts now.
    func claims(of reflex: AutopilotReflex) -> [(AutopilotActuator, AutopilotValue)] {
        let actions = reflex.actions
        let app = { (app: String) in app == AutopilotActions.callApp ? facts.callApp : app }
        var claims: [(AutopilotActuator, AutopilotValue)] = []
        if actions.pauseMedia { claims.append((.pauseMedia, .on)) }
        if actions.duck { claims.append((.ducking, .on)) }
        claims += actions.muteApps.compactMap(app).map { (.mute($0), .on) }
        claims += actions.rewind.compactMap(app).map { (.rewind($0), .rewind(clears: actions.clearRewind)) }
        if actions.keepAwake { claims.append((.keepAwake, .on)) }
        if actions.hideDesktopIcons { claims.append((.desktopIcons, .on)) }
        if let items = actions.hud, !items.isEmpty {
            claims.append((.hud, .hud(ContextualHUDStrip(id: "autopilot.\(reflex.id)", title: reflex.title, items: items))))
        }
        if actions.tuckDocked { claims.append((.tuckDocked, .on)) }
        if actions.maskShelf { claims.append((.shelfMask, .on)) }
        if let output = actions.audioOutput { claims.append((.audioOutput, .text(output))) }
        if let brightness = actions.brightness { claims.append((.brightness, .number(brightness))) }
        return claims
    }

    private mutating func reconcile() -> [Effect] {
        let ordered = reflexes.enumerated().filter { isRunning($0.element) }
            .sorted { $0.element.priority != $1.element.priority ? $0.element.priority > $1.element.priority : $0.offset < $1.offset }
            .map(\.element)
        var wanted: [AutopilotActuator: AutopilotValue] = [:]
        var owners: [AutopilotActuator: String] = [:]
        for reflex in ordered {
            for (actuator, value) in claims(of: reflex) where wanted[actuator] == nil {
                wanted[actuator] = value
                owners[actuator] = reflex.id
            }
        }
        let ids = ordered.map(\.id)
        let started = ordered.filter { reflex in !running.contains { $0.id == reflex.id } }
        let stopped = running.filter { !ids.contains($0.id) }
        yielded = yielded.filter { actuator in owners[actuator].map { owner in !started.contains { $0.id == owner } } ?? false }
        var effects: [Effect] = []
        for actuator in applied.keys.sorted() where wanted[actuator] == nil {
            effects.append(.restore(actuator, snapshot: snapshots[actuator], applied: applied[actuator]!))
            applied[actuator] = nil
            snapshots[actuator] = nil
        }
        effects += stopped.compactMap { reflex in reflex.actions.revertCommand.map { .revert($0, reflex: reflex.id) } }
        for (actuator, value) in wanted.sorted(by: { $0.key < $1.key }) where !yielded.contains(actuator) {
            let previous = applied[actuator]
            let takesOver = previous != nil && started.contains { $0.id == owners[actuator] }
            // A reflex that starts and asks for the value already set still takes it back if the person changed it.
            guard previous != value || takesOver else { continue }
            effects.append(.apply(actuator, value, captures: previous == nil, previous: previous, takesOver: takesOver))
            applied[actuator] = value
        }
        let profiles = ordered.compactMap(\.actions.profile).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        if profiles != self.profiles {
            self.profiles = profiles
            effects.append(.setProfiles(profiles))
        }
        let hidden = Array(Set(ordered.flatMap(\.actions.hideWidgets))).sorted()
        if hidden != hiddenWidgets {
            hiddenWidgets = hidden
            effects.append(.setHiddenWidgets(hidden))
        }
        effects += started.compactMap { reflex in reflex.actions.command.map { .run($0, reflex: reflex.id) } }
        if !started.isEmpty || !stopped.isEmpty {
            effects.append(.reflexesChanged(started: started.map(\.id), stopped: stopped.map(\.id)))
        }
        running = ordered
        return effects
    }
}

extension AutopilotStateMachine {
    /// The reflexes as a scene shows them: a scene follows nothing, so none runs.
    init(sample reflexes: [AutopilotReflex], enabled: Bool) {
        self.init()
        self.reflexes = reflexes
        mode = enabled && !reflexes.isEmpty ? .on : .off
    }
}
