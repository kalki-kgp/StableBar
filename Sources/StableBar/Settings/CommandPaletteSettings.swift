import AppKit
import SwiftUI

/// Labs › Command palette: whether the palette is on, its shortcut, the modifier pressed twice that opens it, where it
/// searches, what it lists before you type, its web search and its clipboard history.
struct CommandPaletteSettings: View {
    typealias Target = ShortcutRecorderStateMachine.Target

    let editor: ConfigurationEditor
    private var store: BarStore { editor.store }
    @State private var recorder = ShortcutRecorderStateMachine()
    @State private var keys: Any?
    @State private var icons = WorkspaceAppIcons()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let palette = fields("commandPalette", action: .commandPalette)
        let clipboard = StyleFields(store: store, path: "commandPalette.clipboard",
                                    values: (try? palette.values["clipboard"]?.decoded([String: ConfigurationValue].self)) ?? [:],
                                    set: { editor.change(ConfigurationEdit(action: .commandPalette, properties: ["clipboard": .object($0)])) },
                                    unset: { editor.change(ConfigurationEdit(action: .unset,
                                                                             properties: ["commandPalette": .object(["clipboard": .object($0)])])) })
        // Without `enabled`, a shortcut or a double press turns the palette on, as the configuration decodes it.
        let opens = ["hotkey", "doublePress"].contains { palette.values[$0].flatMap { try? $0.decoded(String.self) } != nil }
        // Read from the layer being edited, as the switch is, so the rows follow the switch while a profile overrides it.
        let enabled = if case let .bool(value) = palette.property("enabled").editingValue { value } else { opens }
        VStack(spacing: 0) {
            palette.toggle("Turn on", "enabled", default: enabled,
                           hint: "Search the menus of the app in front, apps, windows, toggles and more from the keyboard.")
            if enabled {
                VStack(spacing: 0) { paletteRows(palette, clipboard) }
                    .transition(.opacity)
            }
        }
        .animation(reduceMotion ? .easeOut(duration: 0.12) : .snappy(duration: 0.25), value: enabled)
    }

    @ViewBuilder
    private func paletteRows(_ palette: StyleFields, _ clipboard: StyleFields) -> some View {
        shortcutRow(.palette, palette, hint: "Opens the palette in any app.", conflict: CommandPalette.shared.hotkeyConflict) {
            Button("Open Palette") { CommandPalette.shared.open() }
        }
        .onDisappear { record(.stop) }
        doublePressRow(.palette, palette, hint: "Press a modifier key twice on its own to open the palette.")
        palette.number("Results", "limit", default: 60, in: 5...500, step: 5, unit: "")
        sourcesRow(palette)
        palette.number("Suggestions", "suggestions", default: 8, in: 0...20, step: 1, unit: "",
                       hint: "Before you type, lists the commands you run often and lately, after your favorites.")
        palette.number("Keep last search", "keepSearch", default: 60, in: 0...600, step: 10, unit: "s",
                       hint: "Opened again within this time, the palette shows your last search, selected. 0 always opens it empty.")
        palette.choice("Web search", "webSearch", choices: CommandPaletteConfiguration.WebSearch.allCases.map(\.rawValue), default: "google",
                       hint: "Offered for any search, below the results, while none of your own commands is.",
                       name: { CommandPaletteConfiguration.WebSearch(rawValue: $0)?.engine?.name ?? "Off" })
        palette.toggle("Expand snippets", "expandSnippets", default: false,
                       hint: "Types a snippet in place of its keyword as you type the keyword in any app. It watches the keys you press, which needs Accessibility access.")
        clipboard.toggle("Clipboard history", "enabled", default: false,
                         hint: "Keeps the text, images and files you copy. Unless it’s saved on disk, it forgets all but what you pin when the screen locks. Leaves out what password managers copy and what you copy while macOS’s secure input is on.")
        if (try? clipboard.values["enabled"]?.decoded(Bool.self)) == true {
            clipboardRows(clipboard)
        }
    }

    @ViewBuilder
    private func clipboardRows(_ clipboard: StyleFields) -> some View {
        shortcutRow(.clipboard, clipboard, hint: "Opens the clipboard history in any app.", conflict: CommandPalette.shared.clipboardHotkeyConflict) {
            Button("Open History") { CommandPalette.shared.open(.clipboard) }
        }
        .onDisappear { record(.removed(.clipboard)) }
        doublePressRow(.clipboard, clipboard, hint: "Press a modifier key twice on its own to open the clipboard history.",
                       conflict: CommandPalette.shared.clipboardDoublePressConflict)
        clipboard.number("Copies", "limit", default: 50, in: 5...500, step: 5, unit: "")
        clipboard.number("Keep for", "hours", default: 24, in: 1...168, step: 1, unit: "h")
        clipboard.toggle("Save on disk", "persist", default: false,
                         hint: "Keeps the history after StableBar quits, the screen locks or the Mac sleeps. Turning it off deletes what was saved.")
        let ignored = clipboard.values["ignoreApps"].flatMap { try? $0.decoded([String].self) } ?? []
        SettingRow(title: "Ignored apps", hint: "What these apps copy isn’t kept, besides password managers, which are always left out.") {
            VStack(alignment: .trailing, spacing: 4) {
                ForEach(ignored, id: \.self) { bundle in
                    HStack(spacing: 6) {
                        if let icon = icons.image(for: bundle, size: NSSize(width: 16, height: 16), scale: 2) {
                            Image(nsImage: icon).resizable().frame(width: 16, height: 16)
                        }
                        Text(Self.appName(bundle)).lineLimit(1)
                        Button {
                            saveIgnored(ignored.filter { $0 != bundle })
                        } label: {
                            Image(systemName: "minus.circle.fill").foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Keep what \(Self.appName(bundle)) copies")
                        .accessibilityLabel("Remove \(Self.appName(bundle))")
                    }
                }
                Button("Add App…") {
                    if let bundle = Self.chooseApp(), !ignored.contains(bundle) { saveIgnored(ignored + [bundle]) }
                }
            }
        }
        if ClipboardHistory.access != .allowed || (SettingsLink.current?.state.clipboardNeedsAccess ?? (ClipboardHistory.shared.machine.mode == .needsAccess)) {
            SettingRow(title: "Paste from other apps", hint: ClipboardHistory.access == .denied
                       ? "macOS doesn’t let StableBar read what you copy. Choose Always Allow for StableBar."
                       : "macOS asks before each read, so StableBar keeps no new copies. Choose Always Allow for StableBar.") {
                Button("Open Privacy & Security") { NSWorkspace.shared.open(ClipboardHistory.privacyPane) }
            }
        }
    }

    private func sourcesRow(_ palette: StyleFields) -> some View {
        let all = CommandPaletteConfiguration.Source.allCases
        // Read from the layer being edited, as the switch is, so a profile's list doesn't hide this one's.
        let property = palette.property("sources")
        let chosen = property.editingValue.flatMap { try? $0.decoded([CommandPaletteConfiguration.Source].self) } ?? all
        let inherited = property.sources.count > (property.saved == nil ? 0 : 1)
        return VStack(alignment: .leading, spacing: 8) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Search in")
                Text("Where the palette finds what you type. Your own commands and snippets are always listed.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), alignment: .leading), count: 3), alignment: .leading, spacing: 6) {
                ForEach(all, id: \.self) { source in
                    Toggle(Self.title(source), isOn: Binding(get: { chosen.contains(source) }, set: { on in
                        saveSources(all.filter { $0 == source ? on : chosen.contains($0) }, inherited: inherited)
                    }))
                    .toggleStyle(.checkbox)
                }
            }
        }
        .labeledContentStyle(.automatic)
        .groupRow()
    }

    /// Saves every source as no list at all, which also takes in the sources later versions add, unless an included file
    /// or a profile has a list that only a complete one overrides.
    private func saveSources(_ sources: [CommandPaletteConfiguration.Source], inherited: Bool) {
        guard sources.count < CommandPaletteConfiguration.Source.allCases.count || inherited else {
            return editor.change(ConfigurationEdit(action: .unset, properties: ["commandPalette": .object(["sources": .null])]))
        }
        editor.change(ConfigurationEdit(action: .commandPalette, properties: ["sources": .array(sources.map { .string($0.rawValue) })]))
    }

    private static func title(_ source: CommandPaletteConfiguration.Source) -> String {
        switch source {
        case .menus: "Menus of the app in front"
        case .menuBarItems: "Menu bar items"
        case .windows: "Windows"
        case .apps: "Apps"
        case .dockedApps: "Docked apps"
        case .toggles: "Quick toggles"
        case .audio: "Sound"
        case .popups: "Widget popups"
        case .reflexes: "Autopilot reflexes"
        case .stableBar: "StableBar commands"
        case .files: "Files"
        case .system: "System commands and windows"
        case .agents: "Coding agents"
        }
    }

    private func saveIgnored(_ apps: [String]) {
        editor.change(Self.ignoreApps(apps))
    }

    /// Saves an empty list too, so a list from an included file doesn't come back.
    static func ignoreApps(_ apps: [String]) -> ConfigurationEdit {
        ConfigurationEdit(action: .commandPalette, properties: ["clipboard": .object(["ignoreApps": .array(apps.map(ConfigurationValue.string))])])
    }

    private static func appName(_ bundle: String) -> String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle)
            .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") } ?? bundle
    }

    private static func chooseApp() -> String? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(filePath: "/Applications")
        panel.prompt = "Ignore"
        panel.message = "Choose an app whose copies the clipboard history leaves out."
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        return Bundle(url: url)?.bundleIdentifier
    }

    private func shortcutRow(_ target: Target, _ fields: StyleFields, hint: String, conflict: String?,
                             @ViewBuilder button: () -> some View) -> some View {
        let shortcut = fields.values["hotkey"].flatMap { try? $0.decoded(String.self) }.flatMap(HotKeyShortcut.init)
        let hint: String = if recorder.mode == .recording(target, refused: true) {
            "Use ⌘, ⌃ or ⌥ with a key, or F1 to F12 alone."
        } else if recorder.isRecording(target) {
            "Press the keys, such as ⇧⌘Space. Escape stops, Delete removes the shortcut."
        } else {
            conflict ?? hint
        }
        return SettingRow(title: "Shortcut", hint: hint) {
            HStack(spacing: 6) {
                shortcutField(shortcut, target)
                button()
            }
        }
    }

    private func doublePressRow(_ target: Target, _ fields: StyleFields, hint: String, conflict: String? = nil) -> some View {
        let doublePress = fields.values["doublePress"].flatMap { try? $0.decoded(String.self) }.flatMap(DoublePressKey.init)
        return SettingRow(title: "Double-press", hint: conflict ?? (AXIsProcessTrusted() ? hint : hint + " Needs Accessibility access.")) {
            Picker("Double-press", selection: Binding(get: { doublePress?.text ?? "" }, set: { saveDoublePress($0, target) })) {
                Text("Off").tag("")
                Divider()
                ForEach(doublePressChoices(including: doublePress), id: \.text) { Text($0.title).tag($0.text) }
            }
            .labelsHidden()
            .frame(width: 196)
        }
    }

    private func fields(_ key: String, action: ConfigurationEdit.Action) -> StyleFields {
        StyleFields(store: store, path: key,
                    values: (try? store.effectiveDocument[key]?.decoded([String: ConfigurationValue].self)) ?? [:],
                    set: { editor.change(ConfigurationEdit(action: action, properties: $0)) },
                    unset: { editor.change(ConfigurationEdit(action: .unset, properties: [key: .object($0)])) })
    }

    /// A field that records the next shortcut typed.
    private func shortcutField(_ shortcut: HotKeyShortcut?, _ target: Target) -> some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let recording = recorder.isRecording(target)
        return HStack(spacing: 6) {
            Button(action: { record(.toggle(target)) }) {
                HStack(spacing: 6) {
                    Image(systemName: recording ? "record.circle" : "keyboard")
                        .foregroundStyle(recording ? Color.accentColor : .secondary)
                    Text(recording ? "Type a shortcut…" : shortcut?.display ?? "Record Shortcut")
                        .foregroundStyle(recording || shortcut == nil ? .secondary : .primary)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(width: shortcut != nil && !recording ? 136 : 162, height: 22)
                .background(SettingsPalette.field, in: shape)
                .overlay(shape.strokeBorder(recording ? Color.accentColor : SettingsPalette.groupBorder, lineWidth: recording ? 1.5 : 1))
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Shortcut")
            .accessibilityValue(recording ? "Recording" : shortcut?.display ?? "None")
            if shortcut != nil && !recording {
                Button {
                    saveHotkey(nil, target)
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .frame(width: 20)
                .help("Remove the shortcut")
                .accessibilityLabel("Remove the shortcut")
            }
        }
    }

    private func record(_ event: ShortcutRecorderStateMachine.Event) {
        for effect in recorder.handle(event) {
            switch effect {
            case .listen:
                CommandPalette.shared.pauseShortcuts(true)
                keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                    let keyCode = event.keyCode
                    let flags = event.modifierFlags
                    MainActor.assumeIsolated { record(.keyDown(keyCode: keyCode, modifiers: HotKeyShortcut.modifiers(flags))) }
                    return nil
                }
            case .stopListening:
                if let keys { NSEvent.removeMonitor(keys) }
                keys = nil
                CommandPalette.shared.pauseShortcuts(false)
            case let .save(text, target): saveHotkey(text, target)
            case .beep: NSSound.beep()
            }
        }
    }

    private func saveHotkey(_ text: String?, _ target: Target) {
        save("hotkey", text, target)
    }

    /// None is saved as null, which also turns off a shortcut or double-press from an included file.
    private func save(_ key: String, _ text: String?, _ target: Target) {
        let properties: [String: ConfigurationValue] = [key: text.map(ConfigurationValue.string) ?? .null]
        editor.change(ConfigurationEdit(action: .commandPalette,
                                        properties: target == .palette ? properties : ["clipboard": .object(properties)]))
    }

    /// Either side of each modifier, then the right side alone, and the configuration's own choice if it's another.
    private func doublePressChoices(including current: DoublePressKey?) -> [DoublePressKey] {
        let choices = DoublePressKey.Modifier.allCases.map { DoublePressKey($0) }
            + [DoublePressKey.Modifier.command, .option, .control, .shift].map { DoublePressKey($0, side: .right) }
        return choices + (current.map { choices.contains($0) ? [] : [$0] } ?? [])
    }

    private func saveDoublePress(_ text: String, _ target: Target) {
        save("doublePress", text.isEmpty ? nil : text, target)
    }
}
