import Foundation
import Testing
@testable import StableBar

/// Two stores of one configuration file, as the bar and Settings have in their own processes.
@MainActor
private final class Pair {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let url: URL
    let bar: BarStore
    let settings: BarStore
    private var fromSettings: SharedDisplay?
    private var known: (undo: [UUID], redo: [UUID]) = ([], [])

    init(_ configuration: String = #"{"bar":{"spacing":4},"widgets":[{"id":"a","type":"text","position":"left","text":"A"}]}"#) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appending(path: "config.json")
        try Data(configuration.utf8).write(to: url)
        bar = BarStore(configurationURL: url, customizationSaveDelay: .seconds(600))
        settings = BarStore(configurationURL: url, customizationSaveDelay: .seconds(600))
        bar.configurationStore.reloadConfiguration()
        settings.configurationStore.reloadConfiguration()
    }

    /// Passes on what Settings shows through the same encoding the channel uses.
    func share() throws {
        let steps = settings.customizationHistory
        let history = SharedHistory(undo: steps.undoSteps, redo: steps.redoSteps, known: known)
        known = (steps.undoSteps.map(\.id), steps.redoSteps.map(\.id))
        let display = try copy(settings.configurationStore.sharedDisplay)
        bar.configurationStore.adopt(display, after: fromSettings, history: try copy(history), followsPlace: true)
        fromSettings = display
    }

    func closeSettings() { bar.configurationStore.stopFollowing(fromSettings) }

    func close() {
        for store in [bar, settings] { store.stop() }
        try? FileManager.default.removeItem(at: directory)
    }
}

private func copy<Value: Codable>(_ value: Value) throws -> Value {
    try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value))
}

private func spacing(_ value: Double) -> ConfigurationEdit { ConfigurationEdit(action: .bar, properties: ["spacing": .number(value)]) }

@Test @MainActor func theBarShowsAChangeInSettingsBeforeItIsSaved() throws {
    let pair = try Pair()
    defer { pair.close() }
    let saved = try Data(contentsOf: pair.url)
    try pair.settings.customizationHistory.change(spacing(11))
    try pair.share()
    #expect(pair.bar.configuration?.bar.spacing == 11)
    #expect(try Data(contentsOf: pair.url) == saved)
    #expect(!pair.bar.customizationHistory.hasPendingChanges)
    // The next steps of a slider take the short way.
    for value in [12.0, 13] {
        try pair.settings.customizationHistory.change(spacing(value))
        try pair.share()
        #expect(pair.bar.configuration?.bar.spacing == value)
    }

    try pair.settings.customizationHistory.flush()
    try pair.share()
    #expect(pair.bar.configuration?.bar.spacing == 13)
    #expect(try Data(contentsOf: pair.url) != saved)
}

@Test @MainActor func undoOnTheBarTakesBackAChangeFromSettings() throws {
    let pair = try Pair()
    defer { pair.close() }
    try pair.settings.customizationHistory.change([spacing(11)])
    try pair.share()
    #expect(pair.bar.customizationHistory.undoSteps.map(\.id) == pair.settings.customizationHistory.undoSteps.map(\.id))
    try pair.bar.customizationHistory.undo()
    #expect(pair.bar.configuration?.bar.spacing == 4)
    #expect(pair.bar.customizationHistory.notice == nil)
    #expect(pair.bar.customizationHistory.redoSteps.count == 1)
}

@Test @MainActor func theBarGoesBackToWhatIsSavedWhenSettingsEnds() throws {
    let pair = try Pair()
    defer { pair.close() }
    try pair.settings.customizationHistory.change(spacing(11))
    pair.settings.customizationHistory.editingProfile = "work"
    try pair.share()
    #expect(pair.bar.customizationHistory.editingProfile == "work")
    pair.closeSettings()
    #expect(pair.bar.configuration?.bar.spacing == 4)
    #expect(pair.bar.customizationHistory.editingProfile == nil)
    #expect(pair.bar.configurationStore.sharedDisplay.pending.isEmpty)
}

@Test @MainActor func commandLineChangesSavedInSettingsLeaveTheBar() throws {
    let pair = try Pair()
    defer { pair.close() }
    try pair.bar.configurationStore.applyEdits([spacing(9)], persist: false)
    pair.settings.configurationStore.adopt(try copy(pair.bar.configurationStore.sharedDisplay), after: nil, followsPlace: false)
    #expect(pair.settings.configuration?.bar.spacing == 9)
    try pair.share()
    try pair.settings.customizationHistory.saveCommandLineChanges()
    try pair.share()
    #expect(pair.bar.configurationStore.sessionEdits.isEmpty)
    #expect(pair.bar.configuration?.bar.spacing == 9)
}

@Test @MainActor func settingsShowsTheBarsScriptWithoutRunningIt() async throws {
    let mark = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let pair = try Pair(#"{"widgets":[{"id":"a","type":"script","position":"left","command":"echo run >> \#(mark.path); echo hello"}]}"#)
    defer { pair.close(); try? FileManager.default.removeItem(at: mark) }
    try await awaitCondition { pair.bar.widgetScripts.scripts["a"]?.text == "hello" }
    let fresh = BarStore(configurationURL: pair.url)
    defer { fresh.stop() }
    let ranBefore = try await awaitStableLines(of: mark)
    fresh.widgetScripts.show(try copy(pair.bar.widgetScripts.currentCopies))
    fresh.configurationStore.reloadConfiguration()
    #expect(fresh.widgetScripts.scripts["a"]?.text == "hello")
    #expect(fresh.widgetScripts.scripts["a"]?.diagnostics.executionCount ?? 0 > 0)
    #expect(try await awaitStableLines(of: mark) == ranBefore)
}

/// The lines in `file` once a while has passed without a new one.
@MainActor private func awaitStableLines(of file: URL) async throws -> Int {
    try await Task.sleep(for: .milliseconds(300))
    return try String(contentsOf: file, encoding: .utf8).split(separator: "\n").count
}

@Test func outputsKeepEverythingOnTheWayToSettings() throws {
    let json = """
        {"text":"42%","icon":"cpu","color":{"light":"#112233","dark":"#445566aa"},"tooltip":"t","hidden":false,"menu":[{"title":"One","onClick":"true"}],
        "value":0.42,"fields":{"a":"b"},"lists":{"l":[{"x":"y"}]},"values":{"v":1},"targets":{"v":2},"style":{"foreground":"#ffffff","states":{"hover":{"opacity":0.5}}},
        "styles":{"s":{"fontSize":12}},"barStyle":{"background":{"gradient":{"colors":["#000000","#ffffff"],"angle":45}}},"animation":{"curve":"spring","duration":1},
        "display":["builtIn","vertical"],"series":{"s":[1,2]},"onClick":"open","widgetStyles":{"w":{"width":3}},"interval":5,"state":{"any":[1]},
        "temporary":{"fields":{"a":"c"},"duration":2}}
        """
    let output = try ScriptOutput.read(Data(json.utf8))
    #expect(output.display != nil && output.temporary != nil && output.widgetStyles != nil)
    #expect(try copy(output) == output)
}

@Test func editsKeepTheirProfileOnTheWayToTheBar() throws {
    var edit = spacing(3)
    edit.profile = "work"
    edit.profileConditions = ["onBattery": .bool(true)]
    #expect(try copy(SharedEdit(edit)).original == edit)
}

@Test func onlyNewUndoStepsAreSent() {
    let steps = (0..<3).map { _ in ConfigurationHistory.Step(before: Data(), after: Data([1]), profile: nil) }
    let added = SharedHistory(undo: steps, redo: [], known: (steps.prefix(2).map(\.id), []))
    #expect(added.undoKept == 2 && added.undo.map(\.id) == [steps[2].id])
    let undone = SharedHistory(undo: Array(steps.prefix(2)), redo: [steps[2]], known: (steps.map(\.id), []))
    #expect(undone.undoKept == 2 && undone.undo.isEmpty && undone.redo.map(\.id) == [steps[2].id])
}

@Test @MainActor func messagesArriveWholeAndInOrderUntilTheOtherEndCloses() async throws {
    let (near, handle) = try SettingsChannel.pair()
    let far = SettingsChannel(socket: dup(handle.fileDescriptor))
    try handle.close()
    var arrived: [String] = []
    var closed = false
    far.listen(String.self, messages: { arrived += $0 }, closed: { closed = true })
    let large = String(repeating: "x", count: 400_000)
    near.send("one")
    near.send(large)
    near.send("three")
    try await awaitCondition { arrived.count == 3 }
    #expect(arrived == ["one", large, "three"])
    near.finishSending()
    near.close()
    try await awaitCondition { closed }
}

@Test @MainActor func settingsFollowsTheReflexesOfTheBar() throws {
    let configuration = AutopilotConfiguration()
    let state = BarState.Reflexes(isOn: true, screenSharing: true, running: ["inCall"], overrides: ["inCall": true], hiddenWidgets: ["clock"], profiles: ["p"])
    let reflexes = AutopilotConfiguration.Preset.allCases.map(\.reflex)
    let machine = AutopilotStateMachine(following: try copy(state), reflexes: reflexes)
    #expect(machine.runningIDs == ["inCall"] && machine.facts.screenSharing && machine.hiddenWidgets == ["clock"])
    #expect(machine.overrides["inCall"] == .on && machine.mode == .on && configuration.reflexes.isEmpty)
}

@Test func theOtherHalfCountsAsStableBar() {
    #expect(isOwnProcess(getpid()))
    #expect(!isOwnProcess(nil))
    #expect(!isOwnProcess(1))
}

@Test @MainActor func theBarHearsWhenSettingsCrashes() async throws {
    let (channel, input) = try SettingsChannel.pair()
    let settings = Process()
    settings.executableURL = URL(filePath: "/bin/sleep")
    settings.arguments = ["600"]
    settings.standardInput = input
    try settings.run()
    try input.close()
    var closed = false
    channel.listen(SettingsRequest.self, messages: { _ in }, closed: { closed = true })
    kill(settings.processIdentifier, SIGKILL)
    try await awaitCondition { closed }
}
