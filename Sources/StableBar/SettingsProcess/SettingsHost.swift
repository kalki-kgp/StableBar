import AppKit

/// Settings as the bar sees it: a process of its own, so macOS takes all of its memory back once its window closes.
/// Here the bar opens it, tells it what only the running bar knows and does what it asks.
@MainActor
final class SettingsHost {
    /// Whether Settings is open in a process of its own.
    private(set) static var isOpen = false

    private weak var store: BarStore?
    private let channel: SettingsChannel
    private let process: Process
    private let openSetup: () -> Void
    private let closed: () -> Void
    private var followers: [ChangeFollower] = []
    /// What Settings last sent, and what it has from here.
    private var received: SharedDisplay?
    private var sentDisplay: SharedDisplay?
    private var sentHistory: (undo: [UUID], redo: [UUID]) = ([], [])
    private var sentState: BarState?
    private var sentOutputs = ScriptCopies()
    private var sentImages: [String: MenuBarItemCopy] = [:]

    /// Opens Settings on `target`, or throws when it couldn't start.
    init(store: BarStore, target: SettingsTarget, executable: URL, openSetup: @escaping () -> Void, closed: @escaping () -> Void) throws {
        self.store = store
        self.openSetup = openSetup
        self.closed = closed
        let (channel, input) = try SettingsChannel.pair()
        self.channel = channel
        process = Process()
        process.executableURL = executable
        process.arguments = ["--config", store.configurationStore.sharedConfigurationURL.path, "--settings-process"]
        process.standardInput = input
        store.configurationStore.flushCustomization()
        try process.run()
        // Only Settings holds its end now, so the bar hears when it's gone, even after a crash.
        try? input.close()
        setOtherHalf(process.processIdentifier)
        Self.isOpen = true
        let history = store.customizationHistory
        let state = currentState(of: store), display = store.configurationStore.sharedDisplay, outputs = store.widgetScripts.currentCopies
        (sentState, sentDisplay, sentOutputs) = (state, display, outputs)
        sentHistory = (history.undoSteps.map(\.id), history.redoSteps.map(\.id))
        channel.send(SettingsUpdate.start(SettingsStart(
            environment: shellEnvironment.withLock { $0 }, arguments: Array(CommandLine.arguments.dropFirst()), target: target, display: display,
            history: SharedHistory(undo: history.undoSteps, redo: history.redoSteps, known: ([], [])), state: state, outputs: outputs)))
        store.onEndCustomizationEditing = { [channel] in channel.send(SettingsUpdate.finishEditing) }
        store.widgetScripts.setInspectorOpen(true)
        channel.listen(SettingsRequest.self, messages: { [weak self] in self?.handle($0) }, closed: { [weak self] in self?.end() })
        followers = [
            ChangeFollower { [weak self] in self?.share() },
            ChangeFollower { [weak self] in self?.shareState() },
            ChangeFollower(pause: .milliseconds(30)) { [weak self] in self?.shareOutputs() },
            ChangeFollower { [weak self] in self?.shareImages() },
        ]
    }

    func show(_ target: SettingsTarget) {
        // The app in front lets another one take its place only when it says so first.
        if #available(macOS 14, *), let settings = NSRunningApplication(processIdentifier: process.processIdentifier) {
            NSApp.yieldActivation(to: settings)
        }
        channel.send(SettingsUpdate.show(target))
    }

    /// Ends Settings along with the bar, which hears that the bar is gone.
    func close() {
        channel.finishSending()
        channel.close()
    }

    private func handle(_ requests: [SettingsRequest]) {
        // Each shows everything, so only the last one that arrived is worth drawing, once the history has its steps.
        let lastShare = requests.lastIndex { if case .share(_, nil) = $0 { true } else { false } }
        for (index, request) in requests.enumerated() {
            if case .share(_, nil) = request, index != lastShare { continue }
            perform(request)
        }
    }

    private func perform(_ request: SettingsRequest) {
        guard let store else { return }
        switch request {
        case let .share(display, history):
            share()
            let previous = received
            received = display
            store.configurationStore.adopt(display, after: previous, history: history, followsPlace: true)
            // Settings has all of this already.
            sentDisplay = store.configurationStore.sharedDisplay
            sentHistory = (store.customizationHistory.undoSteps.map(\.id), store.customizationHistory.redoSteps.map(\.id))
        case let .editBar(on): if on { store.barEditing.begin() } else { store.barEditing.end() }
        case .endThemeTrial: store.onWindowRequest?(.endThemeTrial)
        case .openSetup: openSetup()
        case let .openPalette(clipboard): CommandPalette.shared.open(clipboard ? .clipboard : .everything)
        case let .pauseShortcuts(paused): CommandPalette.shared.pauseShortcuts(paused)
        case .requestSoundPermission: AudioMixer.shared.requestPermission()
        case let .toggleReflex(id): Autopilot.shared.toggle(id)
        case let .shareScreen(sharing): Autopilot.shared.setScreenSharing(sharing)
        case let .inspect(id): store.widgetScripts.setInspectedWidget(id)
        case let .refresh(id):
            guard let widget = store.configuration?.widgets.first(where: { $0.id == id }) else { return }
            store.widgetScripts.refresh(widget, event: ScriptEvent(sender: "manual"))
        case let .broadcast(event): store.widgetScripts.refreshScripts(for: event)
        case let .run(command, id, reply):
            guard let widget = store.configuration?.widgets.first(where: { $0.id == id }) else {
                channel.send(SettingsUpdate.reply(reply, nil, error: "This widget is no longer on the bar."))
                return
            }
            let action = store.widgetScripts.runAction(command, widget: widget)
            Task { [channel] in
                await action.value
                channel.send(SettingsUpdate.reply(reply, nil, error: store.widgetScripts.actionErrors[id]))
            }
        case let .snapshot(id, reply):
            do { channel.send(SettingsUpdate.reply(reply, try store.snapshot(id: id), error: nil)) }
            catch { channel.send(SettingsUpdate.reply(reply, nil, error: errorMessage(error))) }
        case let .report(reply):
            let value = (try? JSONEncoder().encode(store.liveReport())).flatMap { try? JSONDecoder().decode(ConfigurationValue.self, from: $0) }
            channel.send(SettingsUpdate.reply(reply, value, error: nil))
        case .reconnectWorkspaces: store.workspaceStore.reconnect()
        case .checkAccess: store.appMenu.refresh()
        case .packagesChanged: Task { await store.packageLibrary.followSettings() }
        case .crashReportsChanged: Task { await store.crashReports.followSettings() }
        case .folderMoved:
            NotificationCenter.default.post(name: RuntimeControl.configurationFolderMoved, object: nil)
            store.reloadMovedFolder()
        case let .quit(cause): QuitLog.quit(cause)
        }
    }

    /// Settings' window closed, or its process ended some other way: the bar goes back to what's saved.
    private func end() {
        guard !followers.isEmpty else { return }
        followers.forEach { $0.stop() }
        followers = []
        setOtherHalf(nil)
        Self.isOpen = false
        guard let store else { return }
        store.onEndCustomizationEditing = nil
        CommandPalette.shared.pauseShortcuts(false)
        store.widgetScripts.setInspectorOpen(false)
        if let received { store.configurationStore.stopFollowing(received) }
        closed()
    }

    private func share() {
        guard let store else { return }
        let display = store.configurationStore.sharedDisplay
        let undo = store.customizationHistory.undoSteps, redo = store.customizationHistory.redoSteps
        let ids = (undo: undo.map(\.id), redo: redo.map(\.id))
        let historyChanged = ids != sentHistory
        guard historyChanged || display != sentDisplay else { return }
        channel.send(SettingsUpdate.share(display, historyChanged ? SharedHistory(undo: undo, redo: redo, known: sentHistory) : nil))
        (sentDisplay, sentHistory) = (display, ids)
    }

    private func shareState() {
        guard let store else { return }
        let state = currentState(of: store)
        guard state != sentState else { return }
        sentState = state
        channel.send(SettingsUpdate.state(state))
    }

    private func shareOutputs() {
        guard let store else { return }
        let outputs = store.widgetScripts.currentCopies
        let changed = ScriptCopies(scripts: outputs.scripts.filter { sentOutputs.scripts[$0.key] != $0.value },
                                   providers: outputs.providers.filter { sentOutputs.providers[$0.key] != $0.value })
        sentOutputs = outputs
        if !changed.isEmpty { channel.send(SettingsUpdate.outputs(changed)) }
    }

    private func shareImages() {
        guard let store else { return }
        let images = store.appMenu.mirror.shared
        guard images != sentImages else { return }
        sentImages = images
        channel.send(SettingsUpdate.menuBarImages(images))
    }

    private func currentState(of store: BarStore) -> BarState {
        // Read, since the push depends on the bar's settings and isn't observed itself.
        _ = store.configuration
        return BarState(context: store.configurationStore.context, isEditing: store.barEditing.isActive, setupIsOpen: store.barEditing.setupIsOpen,
                        reflexes: Autopilot.shared.shared, workspaces: store.workspaceStore.shared, actionErrors: store.widgetScripts.actionErrors,
                        paletteConflict: CommandPalette.shared.hotkeyConflict, clipboardConflict: CommandPalette.shared.clipboardHotkeyConflict,
                        clipboardDoublePressConflict: CommandPalette.shared.clipboardDoublePressConflict,
                        agentsConflict: AgentSessions.shared.hotkeyConflict,
                        clipboardNeedsAccess: ClipboardHistory.shared.machine.mode == .needsAccess, pushesMenuBar: store.menuBarDelay.needsPush,
                        darkMenuBars: MenuBarAppearance.shared.schemes.mapValues { $0 == .dark }, agents: AgentSessions.shared.sessions,
                        hud: ContextualHUD.shared.shared, keepAwake: QuickToggles.existing?.keepAwake.state.mode ?? .off)
    }
}
