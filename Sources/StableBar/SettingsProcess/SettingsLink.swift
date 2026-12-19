import AppKit
import Observation

/// The running bar as Settings sees it, in Settings' own process: what the bar last said, and the way to ask it for what
/// only the bar can do.
@MainActor @Observable
final class SettingsLink {
    /// Nil in the bar's own process.
    private(set) static var current: SettingsLink?

    let process = getppid()
    /// The bar's command line, to open it again the same way.
    let arguments: [String]
    private(set) var state: BarState
    @ObservationIgnored private let channel: SettingsChannel
    @ObservationIgnored private weak var store: BarStore?
    @ObservationIgnored private var follower: ChangeFollower?
    @ObservationIgnored private var received: SharedDisplay?
    @ObservationIgnored private var sentDisplay: SharedDisplay?
    @ObservationIgnored private var sentHistory: (undo: [UUID], redo: [UUID]) = ([], [])
    @ObservationIgnored private var replies: [UUID: CheckedContinuation<(ConfigurationValue?, String?), Never>] = [:]
    /// While it shows what the bar sent, there's nothing to send back.
    @ObservationIgnored private var adopting = false
    /// Uninstalling goes on after the bar has quit.
    @ObservationIgnored private var staysWithoutBar = false

    init(channel: SettingsChannel, start: SettingsStart) {
        self.channel = channel
        arguments = start.arguments
        state = start.state
        Self.current = self
        setOtherHalf(process)
    }

    /// Shows in `store` what the bar shows, then follows it. `show` opens a page of the window, `finishEditing` ends
    /// typing in a field, and `closed` follows the bar's quitting.
    func follow(_ start: SettingsStart, in store: BarStore, show: @escaping (SettingsTarget) -> Void, closed: @escaping () -> Void) {
        self.store = store
        store.configurationStore.barContext = start.state.context
        store.configurationStore.context = start.state.context
        store.widgetScripts.show(start.outputs)
        adoptState(start.state, isFirst: true)
        adopt(start.display, start.history)
        follower = ChangeFollower { [weak self] in self?.share() }
        channel.listen(SettingsUpdate.self, messages: { [weak self] in
            for update in $0 { self?.handle(update, show: show) }
        }, closed: { [weak self] in if self?.staysWithoutBar != true { closed() } })
    }

    func ask(_ request: SettingsRequest) {
        switch request {
        // Both are saved as preferences, which macOS writes a moment later.
        case .packagesChanged, .crashReportsChanged: UserDefaults.standard.synchronize()
        // What was chosen here comes first, such as a theme trial's end before the bar is edited.
        default: share()
        }
        channel.send(request)
    }

    /// Runs a widget's click action on the bar and returns why it failed.
    func run(_ command: String, widget: String) async -> String? { await reply { .run(command, widget: widget, reply: $0) }.1 }

    func snapshot(id: String?) async throws -> ConfigurationValue {
        let (value, error) = await reply { .snapshot(id, reply: $0) }
        guard let value else { throw CommandFailure(message: error ?? "The bar didn’t answer.") }
        return value
    }

    func report() async -> BugReport.Live? { try? await reply { .report(reply: $0) }.0?.decoded(BugReport.Live.self) }

    private func reply(to request: (UUID) -> SettingsRequest) async -> (ConfigurationValue?, String?) {
        let id = UUID()
        let request = request(id)
        return await withCheckedContinuation {
            replies[id] = $0
            ask(request)
        }
    }

    /// Quits the bar and waits until it's gone; Settings stays open.
    func quitBar(_ cause: QuitRecord.Cause) async {
        staysWithoutBar = true
        ask(.quit(cause))
        _ = try? await Uninstall.waitForQuit(polls: 300) { [process] in kill(process, 0) == 0 }
    }

    /// Sends what's left to the bar, before Settings ends.
    func finish() {
        share()
        follower?.stop()
        channel.finishSending()
    }

    private func handle(_ update: SettingsUpdate, show: (SettingsTarget) -> Void) {
        guard let store else { return }
        switch update {
        case .start: break
        case let .share(display, history):
            share()
            adopt(display, history)
        case let .state(state): adoptState(state)
        case let .outputs(changed): store.widgetScripts.show(changed)
        case let .menuBarImages(images): store.appMenu.mirror.follow(images)
        case let .show(target): show(target)
        case .finishEditing: store.onEndCustomizationEditing?()
        case let .reply(id, value, error): replies.removeValue(forKey: id)?.resume(returning: (value, error))
        }
    }

    private func adopt(_ display: SharedDisplay, _ history: SharedHistory?) {
        guard let store else { return }
        let previous = received
        received = display
        adopting = true
        defer { adopting = false }
        store.configurationStore.adopt(display, after: previous, history: history, followsPlace: false)
        sentDisplay = store.configurationStore.sharedDisplay
        sentHistory = (store.customizationHistory.undoSteps.map(\.id), store.customizationHistory.redoSteps.map(\.id))
    }

    private func share() {
        guard let store, !adopting else { return }
        let display = store.configurationStore.sharedDisplay
        let undo = store.customizationHistory.undoSteps, redo = store.customizationHistory.redoSteps
        let ids = (undo: undo.map(\.id), redo: redo.map(\.id))
        let historyChanged = ids != sentHistory
        guard historyChanged || display != sentDisplay else { return }
        channel.send(SettingsRequest.share(display, historyChanged ? SharedHistory(undo: undo, redo: redo, known: sentHistory) : nil))
        (sentDisplay, sentHistory) = (display, ids)
    }

    private func adoptState(_ next: BarState, isFirst: Bool = false) {
        guard let store else { return }
        let previous = state
        if state != next { state = next }
        store.barEditing.follow(isActive: next.isEditing, setupIsOpen: next.setupIsOpen)
        let configuration = store.configuration
        Autopilot.shared.follow(next.reflexes, configuration: configuration?.autopilot ?? AutopilotConfiguration())
        store.workspaceStore.follow(next.workspaces, source: configuration?.workspaceSource ?? .aerospace)
        if store.widgetScripts.actionErrors != next.actionErrors { store.widgetScripts.actionErrors = next.actionErrors }
        CommandPalette.shared.followConflicts(palette: next.paletteConflict, clipboard: next.clipboardConflict,
                                              doublePress: next.clipboardDoublePressConflict)
        AgentSessions.shared.follow(next.agents, configuration: configuration?.agents ?? AgentsConfiguration(), conflict: next.agentsConflict)
        ContextualHUD.shared.follow(next.hud)
        MenuBarAppearance.shared.follow(next.darkMenuBars)
        QuickToggles.shared.keepAwake.follow(next.keepAwake)
        if isFirst { return }
        store.configurationStore.barContext = next.context
        if previous.context != next.context || previous.reflexes.profiles != next.reflexes.profiles { store.configurationStore.refreshContext(next.context) }
        if previous.reflexes != next.reflexes || previous.agents != next.agents || previous.hud != next.hud || previous.workspaces != next.workspaces {
            store.barPresentation.updatePresentations()
        }
    }

    /// After the configuration shown changed: tells the bar before this window draws the change, so both draw at once, and
    /// follows the parts of the bar's state that depend on it.
    func configurationChanged() {
        share()
        adoptState(state, isFirst: true)
    }
}

@MainActor
func reconnectWorkspaces(_ store: BarStore) -> () -> Void {
    if let bar = SettingsLink.current { return { bar.ask(.reconnectWorkspaces) } }
    return store.workspaceStore.reconnect
}
