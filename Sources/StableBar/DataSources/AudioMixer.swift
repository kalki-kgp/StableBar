import AppKit
import CoreAudio

/// Runs the Sound details' mixer for all of StableBar: it follows the processes that talk to CoreAudio and the output
/// devices, asks for System Audio Recording, saves each app's choice and plays apps back through their taps as
/// `MixerState` decides. It also ducks apps as `AudioDucking` decides and replays the last seconds an app's rewind
/// buffer holds, for the Sound details, the contextual HUD and Autopilot. There is one, since taps belong to
/// StableBar's process.
@MainActor @Observable
final class AudioMixer {
    static var shared = AudioMixer()
    /// Each app's volume, mute and output, by app, kept across launches.
    static let settingsKey = "audioMixer"
    private nonisolated static let service = "kTCCServiceAudioCapture"

    /// Taps came with macOS 14.2, and only TCC's private calls tell whether the permission they need is allowed.
    static var isAvailable: Bool {
        guard #available(macOS 14.2, *) else { return false }
        return PrivateAPI.accessPreflight != nil && PrivateAPI.accessRequest != nil
    }

    private(set) var state: MixerState
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let taps = Taps()
    /// The last work on the taps, which the next waits for.
    @ObservationIgnored private var tapsTail: Task<Void, Never>?
    @ObservationIgnored private var reader: MixerReader?
    /// Whether it follows CoreAudio, which a scene's sample mixer doesn't.
    @ObservationIgnored private var follows = true
    private(set) var ducking = AudioDucking()
    private(set) var replay = AudioRewindReplay()
    private(set) var microphoneInUse = false
    @ObservationIgnored private var configuration = AudioConfiguration()
    /// The apps a caller such as Autopilot keeps rewind on for, over the configuration's.
    @ObservationIgnored private var temporaryRewind: Set<String> = []
    /// The apps a caller such as Autopilot mutes temporarily without persisting into user settings.
    @ObservationIgnored private var temporaryMuted: Set<String> = []
    @ObservationIgnored private let rewindBuffers = AudioRewindBuffers()
    @ObservationIgnored private let replayPlayer = AudioRewindPlayer()
    /// The share of their gain ducked apps play at now: the rule's level while ducked, 1 while they fade back, and nil
    /// once they're back.
    @ObservationIgnored private var duckTarget: Double?
    @ObservationIgnored private var duckingTimer: Task<Void, Never>?
    @ObservationIgnored private var microphone: AudioMonitor?
    @ObservationIgnored private var sampleRewind: [String: Double] = [:]
    @ObservationIgnored private var sampleElapsed: Double?
    @ObservationIgnored private var permissionWaiters: [CheckedContinuation<Bool, Never>] = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let saved = defaults.data(forKey: Self.settingsKey).flatMap { try? JSONDecoder().decode([String: MixerState.Setting].self, from: $0) }
        state = MixerState(settings: saved ?? [:])
    }

    /// A mixer that shows `state` and never touches CoreAudio, for drawing scenes: `rewind` holds the seconds each app's
    /// buffer keeps, and `replay` a replay `elapsed` seconds in.
    init(sample state: MixerState, rewind: [String: Double] = [:], replay: (app: String, seconds: Double, elapsed: Double)? = nil) {
        defaults = .standard
        self.state = state
        follows = false
        sampleRewind = rewind
        if let replay {
            _ = self.replay.handle(.replay(app: replay.app, seconds: replay.seconds, available: rewind[replay.app] ?? 0))
            sampleElapsed = replay.elapsed
        }
    }

    /// Checks System Audio Recording now without starting CoreAudio listeners.
    func refreshPermission() {
        guard follows, Self.isAvailable else { return }
        checkPermission()
    }

    /// Checks System Audio Recording off the main thread without starting CoreAudio listeners. Returns whether permission changed.
    @discardableResult
    func refreshPermissionAsync() async -> Bool {
        guard follows, Self.isAvailable, let preflight = PrivateAPI.accessPreflight else { return false }
        let previous = state.permission
        guard let answer = try? await BlockingWork.run({ preflight(Self.service as CFString, nil) }) else { return false }
        // Drop a preflight read that raced with a newer prompt response or check.
        guard state.permission == previous else { return false }
        perform(state.handle(.permissionChecked(answer == 0 ? .allowed : answer == 1 ? .denied : .unknown)))
        return state.permission != previous
    }

    /// Waits for an in-flight System Audio Recording prompt to finish and returns whether access was allowed.
    func awaitPermission() async -> Bool {
        switch state.permission {
        case .allowed: return true
        case .denied, .unknown: return false
        case .asking:
            guard follows else { return false }
            return await withCheckedContinuation { permissionWaiters.append($0) }
        }
    }

    /// Follows CoreAudio from the first call, and checks the permission again on each, since the person can change it
    /// in System Settings.
    func start() {
        // The bar's mixer sets each app's volume. A second one, in Settings, would set it twice.
        guard follows, Self.isAvailable, SettingsLink.current == nil else { return }
        checkPermission()
        guard reader == nil else { return }
        reader = MixerReader { [weak self] found in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.perform(self.state.handle(.processesChanged(found.clients, apps: found.apps)))
                self.perform(self.state.handle(.outputsChanged(found.outputs, defaultOutput: found.defaultOutput)))
                self.updateTriggers()
            }
        }
    }

    func setVolume(_ volume: Double, of app: String) {
        guard !follows || Self.isAvailable else { return }
        perform(state.handle(.setVolume(app, volume)))
    }
    /// Mutes the app as the person's own choice, or unmutes it, which also ends a mute Autopilot holds for now.
    func setMuted(_ muted: Bool, of app: String) {
        guard !follows || Self.isAvailable else { return }
        if !muted, temporaryMuted.remove(app) != nil { perform(state.handle(.setTemporaryMuted(temporaryMuted))) }
        perform(state.handle(.setMuted(app, muted)))
    }
    func setOutput(_ output: String?, of app: String) {
        guard !follows || Self.isAvailable else { return }
        perform(state.handle(.setOutput(app, output)))
    }
    /// Plays the app above its volume, up to 300%, through the limiter.
    func setBoost(_ boost: Double, of app: String) {
        guard !follows || Self.isAvailable else { return }
        perform(state.handle(.setBoost(app, boost)))
    }
    func setNormalize(_ normalize: Bool, of app: String) {
        guard !follows || Self.isAvailable else { return }
        perform(state.handle(.setNormalize(app, normalize)))
    }

    /// Mutes an app transiently (for Autopilot reflexes) without touching persisted user preferences.
    func setTemporaryMuted(_ muted: Bool, for app: String) {
        guard !follows || Self.isAvailable else { return }
        if muted {
            temporaryMuted.insert(app)
            start()
        } else {
            temporaryMuted.remove(app)
        }
        perform(state.handle(.setTemporaryMuted(temporaryMuted)))
    }

    /// Keeps the app's last seconds in memory from now on, or stops and forgets them, as the app's own choice.
    func setRewind(_ rewind: Bool, of app: String) {
        guard !follows || Self.isAvailable else { return }
        perform(state.handle(.setRewind(app, rewind)))
        forgetUnusedRewindBuffers()
    }

    /// Asks for System Audio Recording, which ducking and rewind need, without changing an app.
    func requestPermission() {
        if let bar = SettingsLink.current { return bar.ask(.requestSoundPermission) }
        guard follows, Self.isAvailable else { return }
        start()
        perform(state.handle(.requestPermission))
    }

    /// Takes the configuration's `audio`, and follows CoreAudio when ducking or rewind need it.
    func configure(_ audio: AudioConfiguration) {
        guard audio != configuration else { return }
        configuration = audio
        perform(state.handle(.setRewindSeconds(audio.rewind.seconds)))
        updateRewindApps()
        watchMicrophone(audio.ducking.enabled && audio.ducking.microphone)
        if audio.ducking.enabled || !audio.rewind.apps.isEmpty { start() }
        performDucking(ducking.handle(.configure(audio.ducking)))
        updateTriggers()
        // The rule's apps may have changed while they're ducked or fading back.
        if duckTarget != nil { applyDucking() }
    }

    // MARK: Ducking

    /// Whether ducked apps play below their volume now, or fade back up.
    var isDucking: Bool { ducking.isActive }

    /// Forces ducking on, keeps it off, or leaves it to the rule with nil, for Autopilot and the contextual HUD.
    func setDuckingOverride(_ override: AudioDucking.Override?) {
        if override == .duck { start() }
        performDucking(ducking.handle(.setOverride(override)))
    }

    private func watchMicrophone(_ watches: Bool) {
        guard follows, watches != (microphone != nil) else { return }
        microphone?.stop()
        microphone = nil
        microphoneInUse = false
        guard watches else { return }
        let monitor = AudioMonitor(input: true)
        do {
            try monitor.start { [weak self] in
                MainActor.assumeIsolated { self?.readMicrophone() }
            }
            microphone = monitor
            readMicrophone()
        } catch {
            monitor.stop()
        }
    }

    private func readMicrophone() {
        let inUse = (try? microphone?.read())?.fields?["inUse"] == "true"
        guard inUse != microphoneInUse else { return }
        microphoneInUse = inUse
        updateTriggers()
    }

    private func updateTriggers() {
        let playing = Set(state.apps.filter(\.playing).map(\.id))
        let triggers = AudioDucking.triggers(rule: configuration.ducking, microphoneInUse: microphoneInUse, playing: playing)
        guard triggers != ducking.triggers else { return }
        performDucking(ducking.handle(.triggersChanged(triggers)))
        // The apps that duck the others stay at their volume.
        if duckTarget != nil { applyDucking() }
    }

    private func performDucking(_ effects: [AudioDucking.Effect]) {
        for effect in effects {
            switch effect {
            case let .duck(level, _):
                duckTarget = level
                applyDucking()
            case .release:
                duckTarget = 1
                applyDucking()
            case let .startHoldTimer(seconds, number): startDuckingTimer(seconds) { .holdEnded(number) }
            case let .startFadeTimer(seconds, number): startDuckingTimer(seconds) { .fadeEnded(number) }
            case .finish:
                duckTarget = nil
                applyDucking()
            }
        }
    }

    /// The ducked apps at `duckTarget`, leaving out those that duck the others, and the app a replay plays lowered.
    private func applyDucking() {
        let triggering = Set(ducking.triggers.compactMap { trigger -> String? in
            guard case let .app(id) = trigger else { return nil }
            return id
        })
        let apps = configuration.ducking.apps.filter { !triggering.contains($0) }
        let ducked = duckTarget.map { level in Dictionary(apps.map { ($0, level) }) { first, _ in first } } ?? [:]
        perform(state.handle(.setDucking(replay.lowering(ducked))))
    }

    private func startDuckingTimer(_ seconds: Double, _ event: @escaping @MainActor () -> AudioDucking.Event) {
        duckingTimer?.cancel()
        duckingTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled, let self else { return }
            performDucking(ducking.handle(event()))
        }
    }

    // MARK: Rewind

    /// Keeps the app's last seconds in memory while `enabled`, besides its own choice and the configuration's, such as
    /// for Autopilot during a call. Turning it off forgets them unless another reason keeps them.
    func setRewindEnabled(_ enabled: Bool, for app: String) {
        if enabled {
            temporaryRewind.insert(app)
            start()
        } else {
            temporaryRewind.remove(app)
        }
        updateRewindApps()
    }

    /// Seconds of the app's sound its rewind buffer holds.
    func rewindSeconds(of app: String) -> Double {
        follows ? rewindBuffers.existing(app)?.bufferedSeconds ?? 0 : sampleRewind[app] ?? 0
    }

    /// The app whose buffer holds the most seconds, for a replay that names none.
    var longestRewindApp: String? {
        rewindBuffers.apps.max { rewindSeconds(of: $0) < rewindSeconds(of: $1) }
    }

    /// Plays the app's last `seconds` again on the default output, from memory, or the app's with the most when `app` is
    /// nil.
    func replayRecentAudio(of app: String? = nil, seconds: Double) {
        guard let app = app ?? longestRewindApp else { return }
        performReplay(replay.handle(.replay(app: app, seconds: seconds, available: rewindSeconds(of: app))))
    }

    func stopReplay() {
        performReplay(replay.handle(.stop))
    }

    /// Seconds the replay has played, or nil when none plays.
    var replayElapsed: Double? { replay.mode == .idle ? nil : follows ? replayPlayer.elapsed : sampleElapsed }

    /// Overwrites and forgets the app's buffer, or every app's. Apps that are still recording keep their registered
    /// buffer cleared in place so running taps remain reachable for future replays.
    func clearRewindBuffer(of app: String? = nil) {
        performReplay(replay.handle(.cleared(app: app)))
        let buffers = rewindBuffers
        let active: Set<String> = Set(buffers.apps.filter { state.rewinds($0) })
        // After the work already queued, so a tap that still writes the buffer has stopped if rewind was turned off.
        onTaps { _ in buffers.clear(app, keeping: active) }
    }

    private func performReplay(_ effects: [AudioRewindReplay.Effect]) {
        for effect in effects {
            switch effect {
            case let .play(app, seconds, number):
                guard let buffer = rewindBuffers.existing(app) else {
                    performReplay(replay.handle(.finished(number)))
                    continue
                }
                do {
                    try replayPlayer.play(buffer.recent(seconds: seconds), sampleRate: buffer.sampleRate,
                                          output: state.taps[app]?.output ?? state.output(of: app)) { [weak self] in
                        guard let self else { return }
                        performReplay(replay.handle(.finished(number)))
                    }
                } catch {
                    performReplay(replay.handle(.finished(number)))
                }
            case .stopPlayback: replayPlayer.stop()
            }
        }
        applyDucking()
    }

    private func updateRewindApps() {
        perform(state.handle(.setRewindApps(Set(configuration.rewind.apps).union(temporaryRewind))))
        forgetUnusedRewindBuffers()
    }

    /// Clears the buffers of apps that no longer keep their sound.
    private func forgetUnusedRewindBuffers() {
        for app in rewindBuffers.apps where !state.rewinds(app) { clearRewindBuffer(of: app) }
        // A tap still queued to start makes its buffer later, and the tap stopping after it leaves the buffer behind.
        let buffers = rewindBuffers
        let kept = Set(state.settings.filter(\.value.rewind).keys).union(state.rewindApps)
        onTaps { _ in
            for app in buffers.apps where !kept.contains(app) { buffers.clear(app) }
        }
    }

    private func checkPermission() {
        guard let preflight = PrivateAPI.accessPreflight else { return }
        let answer = preflight(Self.service as CFString, nil)
        perform(state.handle(.permissionChecked(answer == 0 ? .allowed : answer == 1 ? .denied : .unknown)))
    }

    private func perform(_ effects: [MixerState.Effect]) {
        for effect in effects {
            switch effect {
            case .askPermission:
                guard let request = PrivateAPI.accessRequest else {
                    perform(state.handle(.permissionAnswered(allowed: false)))
                    continue
                }
                // TCC's request holds its thread until the person answers the prompt.
                Task {
                    try? await BlockingWork.run { [self] in
                        request(Self.service as CFString, nil) { allowed in
                            Task { @MainActor in self.perform(self.state.handle(.permissionAnswered(allowed: allowed))) }
                        }
                    }
                }
            case let .save(settings):
                if settings.isEmpty {
                    defaults.removeObject(forKey: Self.settingsKey)
                } else {
                    defaults.set(try? JSONEncoder().encode(settings), forKey: Self.settingsKey)
                }
            case let .stopTap(id): onTaps { $0.byApp.removeValue(forKey: id)?.stop() }
            case let .startTap(id, tap): startTap(tap, of: id)
            case let .setProcesses(id, processes):
                onTaps(failing: state.taps[id].map { (id, $0) }) { taps in
                    guard #available(macOS 14.2, *) else { return }
                    // The start failed, and `MixerState` ignores that failure now that the plan has other processes.
                    guard let tap = taps.byApp[id] else { throw CommandFailure(message: "The app’s tap isn’t running.") }
                    try tap.setProcesses(processes)
                }
            case let .setGain(id, gain): onTaps { $0.byApp[id]?.setGain(gain) }
            case let .setDuck(id, duck):
                let fade = configuration.ducking.fade
                onTaps { $0.byApp[id]?.setDuck(duck, fade: fade) }
            case let .setNormalize(id, normalize): onTaps { $0.byApp[id]?.setNormalize(normalize) }
            case let .setPlaying(id, playing):
                onTaps(failing: state.taps[id].map { (id, $0) }) { try $0.byApp[id]?.setPlaying(playing) }
            }
        }
        if state.permission != .asking, !permissionWaiters.isEmpty {
            let allowed = state.permission == .allowed
            let waiters = permissionWaiters
            permissionWaiters.removeAll()
            for waiter in waiters { waiter.resume(returning: allowed) }
        }
    }

    /// Runs `work` on the taps after the work before it, off the main actor, since starting and stopping a tap waits for
    /// CoreAudio. When it fails, `MixerState` hears of the plan named by `failing` and ends the app's tap.
    private func onTaps(failing plan: (id: String, tap: MixerState.Tap)? = nil, _ work: @escaping @Sendable (Taps) throws -> Void) {
        let previous = tapsTail
        tapsTail = Task { [taps] in
            await previous?.value
            do {
                try await BlockingWork.run { try work(taps) }
            } catch {
                if let plan { perform(state.handle(.tapFailed(plan.id, plan.tap))) }
            }
        }
    }

    /// Opens the app's tap in place of the one running, or only in place of `stale` when given, unless another tap has
    /// replaced that one already.
    private func startTap(_ plan: MixerState.Tap, of id: String, replacing stale: AppAudioTap? = nil) {
        let fade = configuration.ducking.fade
        let seconds = configuration.rewind.seconds
        let buffers = rewindBuffers
        onTaps(failing: (id, plan)) { [weak self] taps in
            guard #available(macOS 14.2, *) else { return }
            if let stale, taps.byApp[id] !== stale { return }
            let replaced = taps.byApp.removeValue(forKey: id)
            defer { replaced?.stop() }
            let rewind = { buffers.buffer(for: id, sampleRate: $0, seconds: seconds) }
            taps.byApp[id] = try AppAudioTap(plan, fade: fade, rewind: rewind, replaces: replaced != nil, rateChanged: { changed in
                // The new tap opens at the output's new rate, with a rewind buffer for it.
                Task { @MainActor in
                    guard let self, let plan = self.state.taps[id] else { return }
                    self.startTap(plan, of: id, replacing: changed)
                }
            }) { failed in
                Task { @MainActor in self?.tapFailed(failed, of: id) }
            }
        }
    }

    /// Ends the app's tap as a failed call would, for a start the tap made on its own, unless another tap has replaced it
    /// or a later start succeeded.
    private func tapFailed(_ tap: AppAudioTap, of id: String) {
        onTaps(failing: state.taps[id].map { (id, $0) }) { taps in
            guard taps.byApp[id] === tap, tap.lastStartFailed else { return }
            throw CommandFailure(message: "Could not play the app’s sound.")
        }
    }
}

/// The running taps by app. Only the work `AudioMixer` chains touches them, one piece at a time.
private final class Taps: @unchecked Sendable {
    var byApp: [String: AppAudioTap] = [:]
}

/// Follows the processes that talk to CoreAudio and the output devices for `AudioMixer`, off the main thread: every read
/// waits on `coreaudiod`, which answers slowly and reports a burst of changes while it moves every app to another output.
private final class MixerReader: @unchecked Sendable {
    struct Found: Equatable, Sendable {
        var clients: [MixerState.Client]
        /// The running regular apps' names by bundle ID.
        var apps: [String: String]
        var outputs: [MixerState.Output]
        var defaultOutput: String?
    }

    /// Set once, as it starts.
    private var reader: QueueReader<Found>?
    // Only touched on the reader's queue.
    private var listener: AudioObjectPropertyListenerBlock?
    private var processes: [AudioObjectID] = []

    /// Reads now and after each change, and calls `changed` on the main queue with each read that differs from the last.
    init(changed: @escaping @Sendable (Found) -> Void) {
        let reader = QueueReader(label: "StableBar.AudioMixer", read: { [weak self] in self?.read() }, changed: changed)
        self.reader = reader
        reader.queue.async { [self] in
            let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.reader?.notify() }
            for var address in Self.systemAddresses {
                AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, reader.queue, listener)
            }
            self.listener = listener
        }
        reader.notify()
    }

    /// On the reader's queue.
    private func read() -> Found {
        let system = AudioObjectID(kAudioObjectSystemObject)
        let objects = AudioMonitor.objects(of: system, at: Self.address(kAudioHardwarePropertyProcessObjectList))
        if objects != processes { watch(objects) }
        let clients: [MixerState.Client] = objects.compactMap { object in
            var pid: pid_t = 0
            var size = UInt32(MemoryLayout<pid_t>.size)
            var address = Self.address(kAudioProcessPropertyPID)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid) == noErr, !isOwnProcess(pid) else { return nil }
            let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? Self.processName(pid)
            let bundleID = AudioMonitor.string(of: object, at: Self.address(kAudioProcessPropertyBundleID)).flatMap { $0.isEmpty ? nil : $0 } ?? name
            return MixerState.Client(object: object, bundleID: bundleID, name: name,
                                      playing: AudioMonitor.flag(of: object, at: Self.address(kAudioProcessPropertyIsRunningOutput)))
        }
        var apps: [String: String] = [:]
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let id = app.bundleIdentifier { apps[id] = app.localizedName ?? id }
        }
        let outputs = AudioMonitor.objects(of: system, at: Self.address(kAudioHardwarePropertyDevices)).compactMap { device -> MixerState.Output? in
            guard AudioMonitor.hasStreams(device, scope: kAudioDevicePropertyScopeOutput),
                  let uid = AudioMonitor.string(of: device, at: Self.address(kAudioDevicePropertyDeviceUID)), !uid.hasPrefix(AppAudioTap.uidPrefix),
                  let name = try? AudioMonitor.name(of: device) else { return nil }
            return MixerState.Output(uid: uid, name: name)
        }
        let defaultOutput = (try? AudioMonitor.defaultDevice(input: false)).flatMap { AudioMonitor.string(of: $0, at: Self.address(kAudioDevicePropertyDeviceUID)) }
        return Found(clients: clients, apps: apps, outputs: outputs, defaultOutput: defaultOutput)
    }

    /// On the reader's queue: adds listeners to newly arrived processes and leaves existing listeners intact on
    /// surviving ones (exited process IDs are already gone in CoreAudio, so removing on them only logs errors).
    private func watch(_ objects: [AudioObjectID]) {
        guard let listener, let queue = reader?.queue else { return }
        let existing = Set(processes)
        let added = objects.filter { !existing.contains($0) }
        for var address in [kAudioProcessPropertyIsRunningOutput, kAudioProcessPropertyIsRunning].map(Self.address) {
            for process in added { AudioObjectAddPropertyListenerBlock(process, &address, queue, listener) }
        }
        processes = objects
    }

    private static let systemAddresses = [kAudioHardwarePropertyProcessObjectList, kAudioHardwarePropertyDevices,
                                          kAudioHardwarePropertyDefaultOutputDevice].map(address)

    private static func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    }

    /// A process without an app, such as `afplay`, goes by its executable's name.
    private static func processName(_ pid: pid_t) -> String {
        var name = [UInt8](repeating: 0, count: 256)
        let length = Int(proc_name(pid, &name, UInt32(name.count)))
        return length > 0 ? String(decoding: name.prefix(length), as: UTF8.self) : "Process \(pid)"
    }
}
