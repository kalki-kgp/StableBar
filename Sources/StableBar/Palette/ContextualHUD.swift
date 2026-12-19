import AppKit
import SwiftUI

/// Runs the contextual HUD widget for all of StableBar: it follows the app in front and the microphone and camera while
/// a strip that shows them is out, has `ContextualHUDStateMachine` decide which strip shows, and runs its buttons.
/// Callers can put an override strip over the rules' with `setOverride`.
@MainActor @Observable
final class ContextualHUD {
    static var shared = ContextualHUD()

    private(set) var machine = ContextualHUDStateMachine()
    /// The app the strip is for.
    private(set) var frontApp: NSRunningApplication?
    /// Whether another app records from any input device, as macOS's microphone indicator shows, for `privacy` and `onAir`.
    private(set) var microphoneInUse = false
    /// Whether the last read, since the monitor started, saw another app recording from the default input device, which
    /// the meter listens to. Only this opens the microphone for the meter, while `microphoneInUse` keeps what an earlier
    /// read saw for the indicators.
    @ObservationIgnored private var recordingSeen = false
    private(set) var cameraInUse = false
    private(set) var inputMuted = false
    /// The branch and CI of the project in the front window, for `git` and `ci`.
    let project = HUDProject()
    let meeting = HUDMeeting()
    let microphoneLevel = HUDMicrophone()
    @ObservationIgnored weak var store: BarStore?
    /// The palette that the `palette` button opens, shown only while it's turned on.
    @ObservationIgnored var palette = CommandPalette.shared
    @ObservationIgnored private var activation: NSObjectProtocol?
    @ObservationIgnored private var settleTimer: Task<Void, Never>?
    @ObservationIgnored private var categories: [String: String] = [:]
    @ObservationIgnored private var microphone: AudioMonitor?
    @ObservationIgnored private var camera: CameraMonitor?
    @ObservationIgnored private var privacyReadTask: Task<Void, Never>?
    @ObservationIgnored private var privacyReadPending = false
    @ObservationIgnored private var privacyGeneration = 0

    var strip: ContextualHUDStrip? { machine.strip }
    private var followed: BarState.HUD?

    var shared: BarState.HUD? { strip.map { BarState.HUD(strip: $0, shown: $0.items.map(shows)) } }

    /// In Settings: shows the bar's strip, whose app and microphone the bar follows.
    func follow(_ bar: BarState.HUD?) {
        guard followed != bar else { return }
        followed = bar
        machine = ContextualHUDStateMachine(following: bar?.strip)
    }

    /// Follows the app in front once a contextual HUD widget has been on the bar, so a widget put back, often from
    /// Settings, knows the app behind it.
    func configure(_ configuration: ContextualHUDConfiguration, active: Bool) {
        if active, activation == nil {
            activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                                           object: nil, queue: .main) { note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                MainActor.assumeIsolated { ContextualHUD.shared.frontChanged(app) }
            }
            frontChanged(NSWorkspace.shared.frontmostApplication)
        }
        if !active {
            settleTimer?.cancel()
            settleTimer = nil
        }
        meeting.read(store?.configuration.map(HUDMeeting.calendars(in:)) ?? [])
        perform(machine.handle(.configure(rules: configuration.allRules, settle: configuration.settle, active: active)))
    }

    /// Shows `strip` whatever app is in front, or the rules' again with nil.
    func setOverride(_ strip: ContextualHUDStrip?) {
        perform(machine.handle(.override(strip)))
    }

    /// Hides the strip until another app comes to the front.
    func dismiss() {
        perform(machine.handle(.dismiss))
    }

    private func frontChanged(_ app: NSRunningApplication?) {
        // StableBar's own windows, such as Settings, keep the strip of the app behind them.
        if isOwnProcess(app?.processIdentifier) { return }
        frontApp = app
        perform(machine.handle(.frontAppChanged(app.flatMap(hudApp))))
        followStrip()
    }

    private func hudApp(_ app: NSRunningApplication) -> ContextualHUDApp? {
        guard let bundleID = app.bundleIdentifier else { return nil }
        if categories[bundleID] == nil {
            categories[bundleID] = app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary?["LSApplicationCategoryType"] as? String } ?? ""
        }
        return ContextualHUDApp(bundleID: bundleID, category: categories[bundleID].flatMap { $0.isEmpty ? nil : $0 })
    }

    private func perform(_ effects: [ContextualHUDStateMachine.Effect]) {
        for effect in effects {
            switch effect {
            case let .startSettleTimer(seconds, timer):
                settleTimer?.cancel()
                settleTimer = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    guard !Task.isCancelled, let self else { return }
                    perform(machine.handle(.settled(timer)))
                }
            case .show, .hide:
                watchPrivacy(strip?.items.contains { [.builtIn(.privacy), .builtIn(.onAir), .builtIn(.micMute), .builtIn(.micLevel)].contains($0) } == true)
                followStrip()
                store?.barPresentation.updatePresentations()
            }
        }
    }

    private func watchPrivacy(_ watches: Bool) {
        guard watches else {
            privacyGeneration += 1
            privacyReadPending = false
            privacyReadTask?.cancel()
            privacyReadTask = nil
            microphone?.stop()
            camera?.stop()
            microphone = nil
            camera = nil
            recordingSeen = false
            return
        }
        // A monitor is kept only once it started, so one that couldn't is tried again the next time a strip shows.
        if microphone == nil {
            let monitor = AudioMonitor(input: true)
            do {
                try monitor.start { MainActor.assumeIsolated { ContextualHUD.shared.readPrivacy() } }
                microphone = monitor
            } catch { monitor.stop() }
        }
        if camera == nil {
            let monitor = CameraMonitor()
            do {
                try monitor.start { MainActor.assumeIsolated { ContextualHUD.shared.readPrivacy() } }
                camera = monitor
            } catch { monitor.stop() }
        }
        readPrivacy()
    }

    /// A read that fails keeps what the last one found, rather than showing a device off that may be on.
    private func readPrivacy() {
        guard microphone != nil || camera != nil else { return }
        if privacyReadTask != nil {
            privacyReadPending = true
            return
        }
        let taskGeneration = privacyGeneration
        privacyReadTask = Task { [weak self] in
            while let self, !Task.isCancelled, self.privacyGeneration == taskGeneration {
                self.privacyReadPending = false
                let mic = self.microphone
                let cam = self.camera
                guard mic != nil || cam != nil else { break }
                let result = try? await BlockingWork.run { () -> (mic: AudioMonitor.InputUse?, camera: Bool?) in
                    let micUse = try? mic?.readInputUse()
                    let camInUse = try? cam?.inUse()
                    return (micUse, camInUse)
                }
                guard !Task.isCancelled, self.privacyGeneration == taskGeneration else { break }
                if let result {
                    if let use = result.mic {
                        if use.anyDevice != self.microphoneInUse { self.microphoneInUse = use.anyDevice }
                        let muted = use.muted == true
                        if muted != self.inputMuted { self.inputMuted = muted }
                    }
                    let micInUse = result.mic?.defaultDevice == true
                    if micInUse != self.recordingSeen {
                        self.recordingSeen = micInUse
                        self.followStrip()
                    }
                    if let camera = result.camera, camera != self.cameraInUse { self.cameraInUse = camera }
                }
                if !self.privacyReadPending { break }
            }
            if let self, self.privacyGeneration == taskGeneration {
                self.privacyReadTask = nil
            }
        }
    }

    /// Starts what the strip's buttons show, for the app in front, and stops the rest. The microphone meter listens only
    /// while another app records.
    private func followStrip() {
        let items = strip?.items ?? []
        func has(_ item: ContextualHUDItem.BuiltIn) -> Bool { items.contains(.builtIn(item)) }
        project.watch(pid: has(.git) || has(.ci) ? frontApp?.processIdentifier : nil, ci: has(.ci))
        meeting.watch(has(.meeting))
        microphoneLevel.watch(has(.micLevel) && recordingSeen)
    }

    /// Whether a button has something to show now: a branch for `git`, a run for `ci`, a meeting for `meeting`, a call
    /// for `micLevel`, and a palette turned on for `palette`.
    func shows(_ item: ContextualHUDItem) -> Bool {
        if let followed, let index = followed.strip.items.firstIndex(of: item) { return followed.shown[index] }
        return switch item {
        case .builtIn(.palette): palette.isEnabled
        case .builtIn(.git): project.git != nil
        case .builtIn(.ci): project.ci != nil
        case .builtIn(.meeting): meeting.meeting != nil
        case .builtIn(.micLevel): microphoneLevel.listening
        default: true
        }
    }

    // MARK: Buttons

    /// The app's mixer id, its bundle identifier.
    private var appID: String? { frontApp?.bundleIdentifier }

    /// Whether the buttons act: not while the bar is being edited, as other widgets' actions don't.
    var runsButtons: Bool { store?.barEditing.allowsWidgetActions == true }

    func run(_ item: ContextualHUDItem, widget: WidgetConfiguration) {
        guard runsButtons else { return }
        let mixer = AudioMixer.shared
        switch item {
        case .builtIn(.privacy), .builtIn(.onAir), .builtIn(.micLevel): break
        case .builtIn(.git):
            guard let branch = project.git?.branch else { return }
            guard GitStatus.isPlainName(branch) else {
                FeedbackToast.shared.show("Branch not copied", detail: "Its name has characters a shell would run",
                                          symbol: "exclamationmark.triangle.fill", tone: .warning)
                return
            }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(branch, forType: .string)
            FeedbackToast.shared.show("Copied branch", detail: branch, symbol: "arrow.triangle.branch", tone: .positive)
        case .builtIn(.ci):
            if let url = project.ci?.url { NSWorkspace.shared.open(url) }
        case .builtIn(.cleanURL):
            if let frontApp { HUDBrowser.copyCleanURL(of: frontApp) }
        case .builtIn(.pip):
            if let frontApp { HUDBrowser.pictureInPicture(in: frontApp) }
        case .builtIn(.meeting):
            if let link = meeting.meeting?.link { NSWorkspace.shared.open(link) }
        case .builtIn(.micMute):
            try? AudioMonitor.setMuted(!inputMuted, input: true)
            readPrivacy()
        case .builtIn(.cameraMirror): QuickToggles.shared.press(.cameraMirror)
        case .builtIn(.replay):
            let app = appID.flatMap { mixer.rewindSeconds(of: $0) > 0 ? $0 : nil }
            if mixer.replay.mode == .idle {
                let target = app ?? mixer.longestRewindApp
                if let target, mixer.rewindSeconds(of: target) > 0 {
                    mixer.replayRecentAudio(of: target, seconds: 15)
                    let name = NSRunningApplication.runningApplications(withBundleIdentifier: target).first?.localizedName ?? target
                    FeedbackToast.shared.show("Replaying last 15s", detail: name, symbol: "gobackward.15", tone: .positive)
                } else {
                    FeedbackToast.shared.show("No rewind audio yet", detail: "Enable Keep Last 30 Seconds in Sound", symbol: "gobackward.15", tone: .warning)
                }
            } else {
                mixer.stopReplay()
                FeedbackToast.shared.show("Replay stopped", symbol: "stop.fill", tone: .neutral)
            }
        case .builtIn(.appMute):
            guard let appID, AudioMixer.isAvailable else { return }
            mixer.start()
            mixer.setMuted(!mixer.state.isMuted(appID), of: appID)
        case .builtIn(.appVolume):
            guard let appID, AudioMixer.isAvailable else { return }
            mixer.start()
            mixer.setVolume(Self.next(after: mixer.state.setting(appID).volume, in: Self.volumes), of: appID)
        case .builtIn(.appBoost):
            guard let appID, AudioMixer.isAvailable else { return }
            mixer.start()
            mixer.setBoost(Self.next(after: mixer.state.setting(appID).boost, in: Self.boosts), of: appID)
        case .builtIn(.duck):
            let next: AudioDucking.Override? = mixer.ducking.override == .duck ? nil : .duck
            mixer.setDuckingOverride(next)
            FeedbackToast.shared.show(next == .duck ? "Ducking other sounds" : "Ducking stopped", symbol: "waveform.badge.minus", tone: .neutral)
        case .builtIn(.palette): palette.toggle()
        case .builtIn(.tuckDocked):
            DockedApps.shared.tuckAll()
            FeedbackToast.shared.show("Docked apps tucked", symbol: "dock.arrow.down.rectangle", tone: .neutral)
        case let .custom(_, _, command?, _):
            store?.widgetScripts.runAction(.command(command), widget: widget,
                                           event: ScriptEvent(sender: "hud.clicked", environment: ["HUD_APP": appID ?? ""]))
        case let .custom(_, _, _, menu?):
            guard let pid = frontApp?.processIdentifier else { return }
            let path = ContextualHUDItem.menuPath(menu)
            Task {
                if let found = MenuCommands.find(path, in: await MenuCommands.read(pid: pid)), found.isEnabled { MenuCommands.press(found.element) }
            }
        case .custom: break
        }
    }

    nonisolated static let volumes = [1.0, 0.75, 0.5, 0.25]
    nonisolated static let boosts = [1.0, 1.5, 2.0, 3.0]

    /// The step after `value` in `steps`, round to the first: the HUD's volume and boost buttons go through these. A value
    /// between two steps, set with a slider, goes on to the later one.
    nonisolated static func next(after value: Double, in steps: [Double]) -> Double {
        guard let index = steps.firstIndex(where: { abs($0 - value) < 0.01 }) else {
            return zip(steps, steps.dropFirst()).first { min($0, $1) < value && value < max($0, $1) }?.1 ?? steps[0]
        }
        return steps[(index + 1) % steps.count]
    }

    /// How a button looks now: its symbol, its name for its tooltip and VoiceOver, its text if it shows one and whether it
    /// lights up.
    func look(of item: ContextualHUDItem) -> (symbol: String, title: String, text: String?, lit: Bool) {
        let mixer = AudioMixer.shared
        let setting = appID.map(mixer.state.setting)
        switch item {
        case .builtIn(.privacy):
            // Show distinct live dot indicator rather than duplicating micMute's microphone glyph.
            let symbol = cameraInUse ? "video.circle.fill" : microphoneInUse ? "record.circle.fill" : "circle.dotted"
            return (symbol, cameraInUse || microphoneInUse ? "Camera or microphone in use" : "Camera and microphone off", nil,
                    cameraInUse || microphoneInUse)
        case .builtIn(.onAir):
            let live = cameraInUse || microphoneInUse
            return ("dot.radiowaves.left.and.right", live ? "On air" : "Standby (mic & camera off)", live ? "ON AIR" : "STANDBY", live)
        case .builtIn(.micMute): return (inputMuted ? "mic.slash.fill" : "mic.fill", inputMuted ? "Unmute Microphone" : "Mute Microphone", nil, inputMuted)
        case .builtIn(.cameraMirror): return ("person.crop.rectangle", "Camera Mirror", nil, false)
        case .builtIn(.replay):
            let playing = mixer.replay.mode != .idle
            return (playing ? "stop.fill" : "gobackward.15", playing ? "Stop Replay" : "Replay Last 15 Seconds", nil, playing)
        case .builtIn(.appMute):
            let muted = appID.map(mixer.state.isMuted) == true
            return (muted ? "speaker.slash.fill" : "speaker.wave.2.fill", muted ? "Unmute App" : "Mute App", nil, muted)
        case .builtIn(.appVolume):
            let volume = setting?.volume ?? 1
            return ("speaker.wave.1", "App Volume", "\(Int((volume * 100).rounded()))%", volume < 1)
        case .builtIn(.appBoost):
            let boost = setting?.boost ?? 1
            return ("speaker.plus", "App Boost", boost > 1 ? "\(Int((boost * 100).rounded()))%" : nil, boost > 1)
        case .builtIn(.duck):
            let ducking = mixer.ducking.override == .duck
            return ("waveform.badge.minus", ducking ? "Stop Ducking" : "Duck Other Sounds", nil, ducking)
        case .builtIn(.palette): return ("command", "Command Palette", nil, false)
        case .builtIn(.tuckDocked): return ("dock.arrow.down.rectangle", "Tuck Docked Apps", nil, false)
        case .builtIn(.micLevel): return (inputMuted ? "mic.slash" : "mic", inputMuted ? "Microphone muted" : "Microphone level", nil, microphoneLevel.listening)
        case .builtIn(.git):
            guard let git = project.git else { return ("arrow.triangle.branch", "No git repository", nil, false) }
            let changes = git.changes == 1 ? "1 file changed" : "\(git.changes) files changed"
            let sync = [git.ahead > 0 ? "\(git.ahead) to push" : nil, git.behind > 0 ? "\(git.behind) to pull" : nil].compactMap(\.self)
            let name = project.root?.lastPathComponent.appending(" · ") ?? ""
            return ("arrow.triangle.branch", ([name + git.branch, changes] + sync).joined(separator: " · ") + ". Click to copy the branch.",
                    git.branch, git.changes > 0)
        case .builtIn(.ci):
            let workflows = project.ci?.workflows.joined(separator: ", ") ?? ""
            return switch project.ci?.state {
            case .running: ("arrow.triangle.2.circlepath", "CI running: \(workflows)", nil, true)
            case .failed: ("xmark.circle.fill", "CI failing: \(workflows)", nil, true)
            case .passed: ("checkmark.circle.fill", "CI passing: \(workflows)", nil, false)
            case nil: ("circle.dashed", "No CI run for this commit", nil, false)
            }
        case .builtIn(.cleanURL): return ("link", "Copy Clean Link", nil, false)
        case .builtIn(.pip): return ("pip.enter", "Picture in Picture", nil, false)
        case .builtIn(.meeting):
            guard let meeting = meeting.meeting else { return ("calendar", "No meeting soon", nil, false) }
            return ("calendar", "\(meeting.title), \(meeting.countdown)" + (meeting.link == nil ? "" : ". Click to join."), meeting.countdown,
                    meeting.live)
        case let .custom(title, symbol, _, _): return (symbol ?? "circle", title, symbol == nil ? title : nil, false)
        }
    }
}

/// The contextual HUD widget's buttons in the bar, sized to match neighboring pills with ease-in-out cubic transitions.
struct ContextualHUDStripView: View {
    let widget: WidgetConfiguration
    let appearance: WidgetAppearance
    let padding: EdgeInsets
    private var hud: ContextualHUD { .shared }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let strip = hud.strip {
            let shown = strip.items.filter(hud.shows)
            HStack(spacing: max(appearance.spacing, 3)) {
                ForEach(Shown.keyed(shown)) { shown in
                    ContextualHUDButton(item: shown.item, widget: widget, appearance: appearance)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.8)))
                }
            }
            // A branch, a CI run or a meeting that turns up or goes away moves the buttons beside it.
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeInOutCubic(duration: 0.24), value: shown)
            .id(strip.id)
            .padding(padding)
            .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.94)))
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .easeInOutCubic(duration: 0.24), value: strip.id)
        }
    }

    /// A button with an id that holds while the buttons beside it come and go; the same item twice gets one each.
    struct Shown: Identifiable {
        let id: String
        let item: ContextualHUDItem

        static func keyed(_ items: [ContextualHUDItem]) -> [Shown] {
            var seen: [String: Int] = [:]
            return items.map { item in
                let key = String(describing: item)
                seen[key, default: 0] += 1
                return Shown(id: "\(key)#\(seen[key]!)", item: item)
            }
        }
    }
}

private struct ContextualHUDButton: View {
    let item: ContextualHUDItem
    let widget: WidgetConfiguration
    let appearance: WidgetAppearance
    private var hud: ContextualHUD { .shared }
    @State private var hovered = false
    @State private var pulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let look = hud.look(of: item)
        let isPrivacy = item == .builtIn(.privacy)
        let isOnAir = item == .builtIn(.onAir)
        let isMeter = item == .builtIn(.micLevel)
        let ci = item == .builtIn(.ci) ? hud.project.ci?.state : nil
        let changes = item == .builtIn(.git) ? hud.project.git?.changes ?? 0 : 0
        let interactive = !isPrivacy && !isOnAir && !isMeter && (item != .builtIn(.meeting) || hud.meeting.meeting?.link != nil)
        let color: Color = if isPrivacy && look.lit {
            hud.cameraInUse ? .green : .orange
        } else if isOnAir && look.lit {
            .red
        } else if ci == .passed {
            .green
        } else if ci == .failed {
            .red
        } else if item == .builtIn(.git) {
            appearance.foreground
        } else if look.lit {
            appearance.accent
        } else {
            appearance.foreground.opacity(isOnAir ? 0.55 : 1)
        }
        Button {
            if interactive { hud.run(item, widget: widget) }
        } label: {
            HStack(spacing: 3.5) {
                if isOnAir && look.lit {
                    Circle()
                        .fill(Color.red)
                        .frame(width: 6, height: 6)
                        .opacity(pulsing ? 0.4 : 1)
                        .onAppear {
                            guard !reduceMotion else { return }
                            withAnimation(.easeInOutCubic(duration: 0.95).repeatForever(autoreverses: true)) {
                                pulsing = true
                            }
                        }
                        .onDisappear { pulsing = false }
                } else if isMeter {
                    MicrophoneLevelMeter(level: hud.microphoneLevel.level, muted: hud.inputMuted, height: appearance.iconSize,
                                         color: appearance.foreground, reduceMotion: reduceMotion)
                } else {
                    Image(systemName: look.symbol)
                        .font(.system(size: appearance.iconSize))
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.pulse, isActive: ci == .running && !reduceMotion)
                }
                if let text = look.text {
                    // A long branch keeps its start and its end.
                    Text(text.count > 26 ? text.prefix(12) + "…" + text.suffix(13) : text)
                        .font(isOnAir ? .system(size: 10, weight: .bold) : appearance.font)
                        .monospacedDigit()
                        .lineLimit(1)
                        .contentTransition(.numericText())
                }
                if changes > 0 {
                    HStack(spacing: 2) {
                        Circle().frame(width: 4, height: 4)
                        Text("\(changes)").font(appearance.font).monospacedDigit().contentTransition(.numericText())
                    }
                    .foregroundStyle(appearance.accent)
                }
            }
            .foregroundStyle(color)
            .padding(.horizontal, isOnAir ? 6 : 4)
            .padding(.vertical, 2)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isOnAir && look.lit ? Color.red.opacity(0.16)
                          : (hovered && interactive ? appearance.foreground.opacity(0.12) : .clear))
            )
            .scaleEffect(hovered && interactive && !reduceMotion ? 1.04 : 1)
            .contentShape(Rectangle())
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.16), value: hovered)
            .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.2), value: look.lit)
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .help(look.title)
        .accessibilityLabel(look.title)
        .accessibilityValue(isMeter && !hud.inputMuted ? "\(MicrophoneLevelMeter.lit(hud.microphoneLevel.level)) of 5 bars" : "")
    }
}

/// The microphone's level as five bars rising with it, all dimmed while it's muted.
struct MicrophoneLevelMeter: View {
    let level: Double
    let muted: Bool
    let height: CGFloat
    let color: Color
    let reduceMotion: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 1.5) {
            ForEach(0..<5, id: \.self) { bar in
                let lit = !muted && bar < Self.lit(level)
                Capsule()
                    .fill(lit ? (bar == 4 ? Color.orange : Color.green) : color.opacity(0.22))
                    .frame(width: 2.5, height: height * (0.4 + 0.15 * Double(bar)))
            }
        }
        .frame(height: height)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: level)
        .accessibilityHidden(true)
    }

    /// How many bars `level` lights.
    nonisolated static func lit(_ level: Double) -> Int {
        (0..<5).filter { level >= Double($0) * 0.2 + 0.04 }.count
    }
}
