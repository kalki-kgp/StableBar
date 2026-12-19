import AppKit

/// A pane of System Settings, which `x-apple.systempreferences:` opens by its extension's bundle identifier.
struct SettingsPane: Equatable, Sendable {
    let id: String
    let title: String
    /// Its other names, such as Energy for the Battery pane of a Mac without a battery.
    let otherNames: [String]
}

/// What macOS does from the palette: restart, shut down, log out, sleep, quit the apps, open a System Settings pane or
/// run a shortcut. The panes and shortcuts are read off the main thread and kept, so the palette lists them at once.
@MainActor
final class PaletteSystemCommands {
    static let shared = PaletteSystemCommands()

    private(set) var panes: [SettingsPane] = []
    private(set) var shortcuts: [String] = []
    private var refreshing: Task<Bool, Never>?

    var entries: [PaletteEntry] {
        [
            loginWindow("system:restart", "Restart…", symbol: "restart", event: kAEShowRestartDialog, keywords: ["reboot"]),
            loginWindow("system:shutDown", "Shut Down…", symbol: "power", event: kAEShowShutdownDialog, keywords: ["power off", "turn off"]),
            loginWindow("system:logOut", "Log Out…", symbol: "rectangle.portrait.and.arrow.right", event: kAELogOut, keywords: ["sign out"]),
            sleep(),
            quitApps(),
        ] + panes.map(open) + shortcuts.map(run)
    }

    /// Reads the panes once and the shortcuts each time, and says whether either changed.
    @discardableResult
    func refresh() async -> Bool {
        if let refreshing { return await refreshing.value }
        let readsPanes = panes.isEmpty
        let task = Task { [weak self] () -> Bool in
            let folder = URL(filePath: "/System/Library/ExtensionKit/Extensions")
            let panes = readsPanes ? (try? await BlockingWork.run { PaletteSystemCommands.panes(in: folder) }) : nil
            let listed = try? await runCommand("/usr/bin/shortcuts", arguments: ["list"])
            guard let self else { return false }
            var changed = false
            if let panes, panes != self.panes {
                self.panes = panes
                changed = true
            }
            if let listed {
                let shortcuts = String(decoding: listed, as: UTF8.self).split(separator: "\n").map(String.init)
                if shortcuts != self.shortcuts {
                    self.shortcuts = shortcuts
                    changed = true
                }
            }
            return changed
        }
        refreshing = task
        let changed = await task.value
        refreshing = nil
        return changed
    }

    /// The panes in `folder` that the URL opens, by title. A pane macOS lists only on some Macs, such as Mouse or CDs &
    /// DVDs, is left out, since only System Settings can tell whether this one has it.
    nonisolated static func panes(in folder: URL) -> [SettingsPane] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return urls.compactMap { url -> SettingsPane? in
            guard let bundle = Bundle(url: url), let id = bundle.bundleIdentifier,
                  let attributes = bundle.infoDictionary?["EXAppExtensionAttributes"] as? [String: Any],
                  attributes["EXExtensionPointIdentifier"] as? String == "com.apple.Settings.extension.ui",
                  let settings = attributes["SettingsExtensionAttributes"] as? [String: Any],
                  settings["allowsXAppleSystemPreferencesURLScheme"] as? Bool == true,
                  settings["providesAvailabilityCheck"] as? Bool != true,
                  let name = bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String else { return nil }
            // A pane whose name depends on the Mac, such as Battery or Energy, lists a laptop's name last.
            let names = (settings["representations"] as? [[String: Any]] ?? []).compactMap { $0["sidebar-name"] as? String }
                .map { bundle.localizedString(forKey: $0, value: nil, table: nil) }
            return SettingsPane(id: id, title: names.last ?? name, otherNames: Array(names.dropLast()))
        }
        .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    /// Asks loginwindow to show its own confirmation, as the Apple menu does.
    private func loginWindow(_ id: String, _ title: String, symbol: String, event eventID: AEEventID, keywords: [String]) -> PaletteEntry {
        var command = PaletteCommand(id: id, title: title, kind: .system, symbol: symbol, keywords: keywords)
        command.listedBeforeTyping = .whenRecent
        return PaletteEntry(command: command) {
            Task {
                do {
                    try await BlockingWork.run {
                        let event = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: eventID,
                                                           targetDescriptor: NSAppleEventDescriptor(bundleIdentifier: "com.apple.loginwindow"),
                                                           returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
                        _ = try event.sendEvent(options: [.noReply], timeout: 10)
                    }
                } catch {
                    Self.warn(title, errorMessage(error))
                }
            }
        }
    }

    private func sleep() -> PaletteEntry {
        var command = PaletteCommand(id: "system:sleep", title: "Sleep", kind: .system, symbol: "moon.zzz", keywords: ["suspend"])
        command.listedBeforeTyping = .never
        return PaletteEntry(command: command) {
            Task {
                do {
                    _ = try await runCommand("/usr/bin/pmset", arguments: ["sleepnow"])
                } catch {
                    Self.warn("Sleep", errorMessage(error))
                }
            }
        }
    }

    /// Quits the apps in the Dock's sense, keeping Finder and StableBar.
    private func quitApps() -> PaletteEntry {
        var command = PaletteCommand(id: "system:quitApps", title: "Quit All Apps", kind: .system, symbol: "xmark.app", keywords: ["close"])
        command.listedBeforeTyping = .never
        return PaletteEntry(command: command) {
            for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular
                && app.bundleIdentifier != "com.apple.finder" && !isOwnProcess(app.processIdentifier) {
                app.terminate()
            }
        }
    }

    private func open(_ pane: SettingsPane) -> PaletteEntry {
        var command = PaletteCommand(id: "settings:\(pane.id)", title: pane.title, kind: .system, subtitle: "System Settings",
                                     keywords: ["settings"] + pane.otherNames, appIcon: "com.apple.systempreferences")
        command.listedBeforeTyping = .whenRecent
        return PaletteEntry(command: command) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:\(pane.id)")!)
        }
    }

    private func run(_ shortcut: String) -> PaletteEntry {
        var command = PaletteCommand(id: "shortcut:\(shortcut)", title: shortcut, kind: .system, subtitle: "Shortcut",
                                     keywords: ["shortcuts"], appIcon: "com.apple.shortcuts")
        command.listedBeforeTyping = .whenRecent
        return PaletteEntry(command: command) {
            Task {
                do {
                    // A shortcut can wait for the person, such as to choose from a list.
                    _ = try await runCommand("/usr/bin/shortcuts", arguments: ["run", shortcut], timeout: 600)
                } catch {
                    Self.warn("Couldn’t run \(shortcut)", errorMessage(error))
                }
            }
        }
    }

    /// Says on screen why a command failed, as the palette is gone by then.
    static func warn(_ title: String, _ detail: String) {
        FeedbackToast.shared.show(title, detail: detail, symbol: "exclamationmark.triangle.fill", tone: .warning)
    }
}
