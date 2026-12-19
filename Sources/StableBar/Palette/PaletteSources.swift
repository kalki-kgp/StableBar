import AppKit
import UniformTypeIdentifiers

/// The command palette's sources: what each offers now, for the app that was in front when it opened.
@MainActor
enum PaletteSources {
    /// The commands at hand right away: StableBar's own, apps, windows, docked apps, toggles, sound and popups, then
    /// the installed apps that aren't running, from `installed`. Pass `refreshLiveState: false` on frame 0 when the
    /// caller refreshes toggles, microphone mute and mixer permission off the main thread immediately after.
    static func immediate(_ sources: Set<CommandPaletteConfiguration.Source>, store: BarStore?,
                          target: NSRunningApplication?, installed: [InstalledApp] = InstalledApps.shared.apps,
                          refreshLiveState: Bool = true, microphoneMuted: Bool? = nil) -> [PaletteEntry] {
        var entries: [PaletteEntry] = []
        if sources.contains(.stableBar), let store { entries += stableBar(store) }
        // One row per app: a docked app is listed as docked only, and an app with one window by its app row.
        let wantsDocked = sources.contains(.dockedApps)
        let docked: Set<String> = wantsDocked ? Set(DockedApps.shared.bundleIDs) : []
        let dockedRunning: [String: NSRunningApplication] = wantsDocked
            ? Dictionary(uniqueKeysWithValues: DockedApps.shared.machines.compactMap { id, machine in
                DockedApps.running(machine.settings).map { (id, $0) }
            }) : [:]
        let dockedPIDs = Set(dockedRunning.values.map(\.processIdentifier))
        let windows = sources.contains(.windows) ? store?.workspaceStore.workspaces.flatMap { workspace in
            workspace.windows.map { (window: $0, workspace: workspace) }
        } ?? [] : []
        let running = sources.contains(.apps) ? runningApps().filter { !dockedPIDs.contains($0.processIdentifier) } : []
        let sole = soleWindows(windows.map { (id: $0.window.id, app: $0.window.app.bundleID) },
                               running: Set(running.compactMap(\.bundleIdentifier)))
        var soleByBundle: [String: (window: WorkspaceWindow, workspace: Workspace)] = [:]
        if !sole.isEmpty {
            soleByBundle.reserveCapacity(sole.count)
            for item in windows {
                let bundleID = item.window.app.bundleID
                if sole[bundleID] == item.window.id, soleByBundle[bundleID] == nil {
                    soleByBundle[bundleID] = item
                }
            }
        }
        if wantsDocked { entries += dockedApps(runningByID: dockedRunning) }
        if let store {
            entries += self.windows(windows.filter { !docked.contains($0.window.app.bundleID) && sole[$0.window.app.bundleID] == nil },
                                    store: store)
        }
        entries += apps(running, workspaces: store?.workspaceStore) { app in
            app.bundleIdentifier.flatMap { soleByBundle[$0] }
        }
        if sources.contains(.audio) {
            entries += audio(target, microphoneMuted: microphoneMuted, refreshPermission: refreshLiveState)
        }
        if sources.contains(.toggles) {
            entries += toggles(readStates: refreshLiveState, skipping: sources.contains(.audio) ? [.microphone] : [])
        }
        if sources.contains(.popups), let store { entries += popups(store) }
        if sources.contains(.apps) {
            let dockedSettings = wantsDocked ? DockedApps.shared.machines.values.map(\.settings) : []
            entries += installedApps(notRunning(installed,
                                                running: running.map { (bundleID: $0.bundleIdentifier, url: $0.bundleURL) },
                                                docked: docked.union(dockedSettings.filter { !$0.isPath }.map(\.app)),
                                                dockedURLs: Set(dockedSettings.filter(\.isPath).compactMap(DockedApps.applicationURL))))
        }
        return entries
    }

    /// The installed apps that aren't running or docked, known by bundle ID or by where they are, so each app is
    /// listed once.
    nonisolated static func notRunning(_ installed: [InstalledApp], running: [(bundleID: String?, url: URL?)],
                                       docked: Set<String>, dockedURLs: Set<URL>) -> [InstalledApp] {
        let bundleIDs = docked.union(running.compactMap(\.bundleID))
        let urls = Set((running.compactMap(\.url) + dockedURLs).map(\.standardizedFileURL.path))
        return installed.filter { app in
            !(app.bundleID.map(bundleIDs.contains) ?? false) && !urls.contains(app.standardizedPath)
        }
    }

    /// The commands that open apps that aren't running; they're listed once something is typed, or when run lately.
    static func installedApps(_ apps: [InstalledApp], open: @escaping @MainActor (InstalledApp) -> Void = { openApp($0) }) -> [PaletteEntry] {
        apps.map { app in
            var command = PaletteCommand(id: app.commandID, title: app.name, kind: .app, subtitle: "Open app",
                                         keywords: app.otherNames, appIcon: app.url.path)
            command.verb = "Open"
            command.listedBeforeTyping = .whenRecent
            command.actions = Array(appActions.prefix(2))
            return PaletteEntry(command: command, perform: { perform($0, app: nil, url: app.url) }) { open(app) }
        }
    }

    /// What ⌘K offers for an app: the first two for one that isn't running.
    private static let appActions = [
        PaletteCommand.Action(id: "reveal", title: "Show in Finder", symbol: "folder", shortcut: "⌘↩"),
        PaletteCommand.Action(id: "copyPath", title: "Copy Path", symbol: "doc.on.doc", shortcut: "⇧⌘C"),
        PaletteCommand.Action(id: "hide", title: "Hide", symbol: "eye.slash", shortcut: "⌘H"),
        PaletteCommand.Action(id: "quit", title: "Quit", symbol: "xmark.circle", shortcut: "⌘Q"),
        PaletteCommand.Action(id: "forceQuit", title: "Force Quit", symbol: "exclamationmark.octagon"),
    ]

    /// Only an app with a `url` offers to show it in Finder or copy its path.
    private static func perform(_ action: String, app: NSRunningApplication?, url: URL?) {
        switch action {
        case "reveal": NSWorkspace.shared.activateFileViewerSelecting([url!])
        case "copyPath": ClipboardHistory.shared.put(url!.path, pasting: false)
        case "hide": app?.hide()
        case "quit": app?.terminate()
        default: app?.forceTerminate()
        }
    }

    /// Opens `app`, and says on screen why when it can't, as the palette is gone by then.
    static func openApp(_ app: InstalledApp, report: @escaping @MainActor (String, String) -> Void = { title, detail in
        FeedbackToast.shared.show(title, detail: detail, symbol: "exclamationmark.triangle.fill", tone: .warning)
    }) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let name = app.name
        NSWorkspace.shared.openApplication(at: app.url, configuration: configuration) { _, error in
            guard let error else { return }
            let detail = error.localizedDescription
            Task { @MainActor in report("Couldn’t open \(name)", detail) }
        }
    }

    /// The menu items of `app`, read through Accessibility. An item chosen while the app is behind, such as from
    /// Settings, brings the app forward first, so what it opens is in front.
    static func menus(of app: NSRunningApplication) async -> [PaletteEntry] {
        let name = app.localizedName ?? "App"
        let bundle = app.bundleIdentifier ?? String(app.processIdentifier)
        let items = await MenuCommands.read(pid: app.processIdentifier)
        let ids = numbered(items.map { "menu:\(bundle):\(($0.path + [$0.title]).joined(separator: "›"))" })
        return zip(items, ids).map { item, id in
            let element = item.element
            return PaletteEntry(command: PaletteCommand(id: id, title: item.title,
                                                        kind: .menu, path: item.path, subtitle: name, shortcut: item.shortcut,
                                                        isEnabled: item.isEnabled)) {
                if !app.isActive {
                    app.unhide()
                    app.activate()
                }
                MenuCommands.press(element)
            }
        }
    }

    /// Numbers each repeat of an id, since two items of a menu can share a title. The first keeps its id, so recents find it,
    /// and a number skips ids already taken, such as a title that ends in `#2`.
    nonisolated static func numbered(_ ids: [String]) -> [String] {
        var taken = Set(ids)
        var seen: [String: Int] = [:]
        return ids.map { id in
            let count = seen[id, default: 0] + 1
            seen[id] = count
            guard count > 1 else { return id }
            var number = count
            while taken.contains("\(id)#\(number)") { number += 1 }
            taken.insert("\(id)#\(number)")
            return "\(id)#\(number)"
        }
    }

    /// The menu bar's items, as the Menu bar items widget lists them.
    static func menuBarItems(store: BarStore) async -> [PaletteEntry] {
        guard await store.appMenu.readMenuBarItems(requestingAccess: false) else { return [] }
        let appMenu = store.appMenu
        return appMenu.menuBarItems.map { item in
            let entry = item.entry
            let title = entry.title.isEmpty || entry.title == item.appName ? item.appName : "\(item.appName): \(entry.title)"
            return PaletteEntry(command: PaletteCommand(id: "menubar:\(item.key)", title: title, kind: .menuBarItem, subtitle: "Menu bar item",
                                                        appIcon: item.bundleID)) {
                appMenu.press(entry)
            }
        }
    }

    private static func stableBar(_ store: BarStore) -> [PaletteEntry] {
        [
            PaletteEntry(command: PaletteCommand(id: "stablebar:settings", title: "StableBar Settings", kind: .stableBar,
                                                 keywords: ["customize", "preferences"])) { [weak store] in
                store?.onWindowRequest?(.customize)
            },
            PaletteEntry(command: PaletteCommand(id: "stablebar:reload", title: "Reload StableBar Configuration", kind: .stableBar,
                                                 symbol: "arrow.clockwise")) { [weak store] in
                store?.configurationStore.reloadConfiguration()
            },
            PaletteEntry(command: PaletteCommand(id: "stablebar:edit", title: store.barEditing.menuTitle, kind: .stableBar,
                                                 symbol: "rectangle.and.pencil.and.ellipsis", keywords: ["edit bar", "arrange widgets"])) { [weak store] in
                store?.barEditing.toggle()
            },
        ] + bar(store) + shelf() + clipboardCommands() + notes() + [quit()]
    }

    /// Showing the floating notes, making one, and each note with text, which opens it.
    private static func notes() -> [PaletteEntry] {
        let notes = FloatingNotes.shared
        return [
            PaletteEntry(command: PaletteCommand(id: "stablebar:notes", title: "Floating Notes", kind: .stableBar, symbol: "note.text",
                                                 keywords: ["scratchpad", "notepad"])) { notes.toggle() },
            PaletteEntry(command: PaletteCommand(id: "stablebar:newNote", title: "New Note", kind: .stableBar, symbol: "square.and.pencil",
                                                 keywords: ["floating notes"])) { notes.newNote() },
        ] + notes.machine.saved.map { note in
            var command = PaletteCommand(id: "note:\(note.id)", title: note.title, kind: .stableBar, subtitle: note.preview,
                                         symbol: "note.text", verb: "Open")
            command.listedBeforeTyping = .whenRecent
            command.actions = [
                .init(id: "copy", title: "Copy", symbol: "doc.on.doc", shortcut: "⇧⌘C"),
                .init(id: "delete", title: "Delete Note", symbol: "trash", shortcut: "⌃X"),
            ]
            return PaletteEntry(command: command, perform: { action in
                switch action {
                case "copy":
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(note.text, forType: .string)
                    FeedbackToast.shared.show("Copied \(note.title)", symbol: "doc.on.clipboard", tone: .neutral)
                default: notes.delete(note.id)
                }
            }) { notes.show(note.id) }
        }
    }

    private static func quit() -> PaletteEntry {
        var command = PaletteCommand(id: "stablebar:quit", title: "Quit StableBar", kind: .stableBar, symbol: "power", keywords: ["exit"])
        command.listedBeforeTyping = .never
        return PaletteEntry(command: command) { QuitLog.quit(.menu) }
    }

    /// Hides the bar, as the menu-bar icon's menu does, or shows it again; a bar hidden in the configuration stays so.
    private static func bar(_ store: BarStore) -> [PaletteEntry] {
        let shown = NSScreen.screens.contains { store.barPanel(BarDisplay(screen: $0).id) != nil }
        guard shown || store.configuration?.bar.hidden != true else { return [] }
        return [
            PaletteEntry(command: PaletteCommand(id: "stablebar:toggleBar", title: shown ? "Hide Bar" : "Show Bar", kind: .stableBar,
                                                 symbol: shown ? "eye.slash" : "eye")) { [weak store] in
                store?.onWindowRequest?(.setBarHidden(shown))
            },
        ]
    }

    /// The ids of the commands `clipboardCommands` lists.
    static let clipboardCommandIDs: Set = ["stablebar:clipboard", "stablebar:clearClipboard"]

    /// `entries` with the clipboard history's commands swapped for `current`, since they change while the palette is
    /// open: where they're listed, or after the rest when they aren't, such as after the history was turned off and on.
    static func replacingClipboardCommands(in entries: [PaletteEntry], with current: [PaletteEntry]) -> [PaletteEntry] {
        let index = entries.firstIndex { clipboardCommandIDs.contains($0.command.id) }
        var kept = entries.filter { !clipboardCommandIDs.contains($0.command.id) }
        kept.insert(contentsOf: current, at: min(index ?? kept.count, kept.count))
        return kept
    }

    /// The commands that open and clear the clipboard history; while the screen is shared, only the first, without a count.
    static func clipboardCommands(_ history: ClipboardHistory = .shared, sharing: Bool = Autopilot.shared.screenSharing) -> [PaletteEntry] {
        guard history.machine.mode != .off else { return [] }
        let shown = !sharing && !history.entries.isEmpty
        var command = PaletteCommand(id: "stablebar:clipboard", title: "Clipboard History", kind: .stableBar,
                                     subtitle: shown ? "\(history.entries.count) \(history.entries.count == 1 ? "copy" : "copies")" : nil,
                                     symbol: "doc.on.clipboard", keywords: ["paste", "copied"])
        command.opens = .clipboard
        var entries = [PaletteEntry(command: command) { CommandPalette.shared.open(.clipboard) }]
        if shown { entries.append(clearClipboard(history)) }
        return entries
    }

    private static func clearClipboard(_ history: ClipboardHistory) -> PaletteEntry {
        PaletteEntry(command: PaletteCommand(id: "stablebar:clearClipboard", title: "Clear Clipboard History", kind: .stableBar,
                                             symbol: "clear", keywords: ["forget", "copied"])) {
            history.clear()
            FeedbackToast.shared.show("Clipboard history cleared", symbol: "doc.on.clipboard", tone: .neutral)
        }
    }

    /// The clipboard history, the pinned entries first, then the rest newest first, for the palette's clipboard scope;
    /// nothing while the screen is shared.
    static func clipboard(_ history: ClipboardHistory = .shared, sharing: Bool = Autopilot.shared.screenSharing) -> [PaletteEntry] {
        history.expire()
        guard history.machine.mode != .off, !sharing else { return [] }
        var entries: [PaletteEntry] = []
        if history.machine.mode == .needsAccess {
            entries.append(PaletteEntry(command: PaletteCommand(id: "clipboard:access", title: "Allow StableBar to Read What You Copy", kind: .stableBar,
                                                                subtitle: "Privacy & Security › Paste from Other Apps", symbol: "hand.raised")) {
                NSWorkspace.shared.open(ClipboardHistory.privacyPane)
            })
        }
        entries += history.entries.map { entry in
            let when = entry.date.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
            let (title, details, keywords): (String, [String?], [String]) = switch entry.content {
            case let .text(text, _):
                (ClipboardPreview.title(text), [entry.appName, when, ClipboardPreview.lines(text)], [text])
            case let .image(image):
                ("Image, \(image.width) × \(image.height)",
                 [entry.appName, when, (UTType(image.type)?.preferredFilenameExtension?.uppercased() ?? "Image") + ", "
                    + ByteCountFormatter.string(fromByteCount: Int64(image.data.count), countStyle: .file)],
                 ["image", "picture", "screenshot"] + [entry.appName].compactMap { $0 })
            case let .files(urls):
                (ClipboardPreview.title(urls.map(\.lastPathComponent).joined(separator: ", ")),
                 [entry.appName, when, urls.count > 1 ? "\(urls.count) files" : nil], urls.map(\.path))
            }
            var command = PaletteCommand(id: "clipboard:\(entry.id)", title: title, kind: .clipboard,
                                         subtitle: ([entry.pinned == nil ? nil : "Pinned"] + details).compactMap { $0 }.joined(separator: " · "),
                                         keywords: keywords, appIcon: entry.app)
            command.clipboardImage = entry.image == nil ? nil : entry.id
            command.clipboardKind = entry.kind
            if entry.text != nil {
                command.actions.append(.init(id: "plainText", title: "Paste as Plain Text", symbol: "textformat", shortcut: "⌥↩"))
            }
            command.actions += [
                .init(id: "copy", title: "Copy", symbol: "doc.on.doc", shortcut: "⇧⌘C"),
                entry.pinned == nil ? .init(id: "pin", title: "Pin", symbol: "pin", shortcut: "⇧⌘P", keepsOpen: true)
                    : .init(id: "unpin", title: "Unpin", symbol: "pin.slash", shortcut: "⇧⌘P", keepsOpen: true),
                .init(id: "delete", title: "Delete", symbol: "trash", shortcut: "⌃X", keepsOpen: true),
            ]
            return PaletteEntry(command: command, perform: { action in
                switch action {
                case "plainText": history.paste(entry.id, plain: true)
                case "copy": history.copy(entry.id)
                case "pin": history.pin(entry.id)
                case "unpin": history.unpin(entry.id)
                default: history.delete(entry.id)
                }
                CommandPalette.shared.reloadClipboard()
            }) { history.paste(entry.id) }
        }
        if !history.entries.isEmpty { entries.append(clearClipboard(history)) }
        return entries
    }

    private static func shelf() -> [PaletteEntry] {
        let shelf = DropShelfStore.shared
        guard !shelf.isMasked, !shelf.items.isEmpty else { return [] }
        return [
            PaletteEntry(command: PaletteCommand(id: "stablebar:shelf", title: "Open Shelf", kind: .stableBar, subtitle: "\(shelf.items.count) items",
                                                 symbol: "tray.full", keywords: ["drop zone", "files"])) {
                if !DropZone.shared.isShelfOpen { DropZone.shared.toggleShelf(anchor: nil) }
            },
            PaletteEntry(command: PaletteCommand(id: "stablebar:clearShelf", title: "Clear Shelf", kind: .stableBar, symbol: "tray")) {
                DropZone.shared.clearShelf()
                FeedbackToast.shared.show("Shelf cleared", symbol: "tray", tone: .neutral)
            },
        ]
    }

    /// For each app with exactly one of `windows` that's also `running`, by bundle ID, that window: the app's row
    /// focuses it, so the window isn't listed again apart. A window on every Space is listed once per Space.
    nonisolated static func soleWindows(_ windows: [(id: Int, app: String)], running: Set<String>) -> [String: Int] {
        Dictionary(grouping: windows.filter { running.contains($0.app) }, by: \.app)
            .compactMapValues { Set($0.map(\.id)).count == 1 ? $0[0].id : nil }
    }

    /// What choosing a docked app does: a docked app that's out and active tucks away, one out behind another app,
    /// or behind StableBar's own windows, comes to the front, and one tucked away, closed or still sliding out slides
    /// out, launching it if need be.
    enum DockedAppChoice: Equatable { case tuck, bringForward, reveal }

    nonisolated static func dockedAppChoice(isOut: Bool, isActive: Bool) -> DockedAppChoice {
        guard isOut else { return .reveal }
        return isActive ? .tuck : .bringForward
    }

    /// The choice for the docked app `id` now, and its app if it's running.
    private static func dockedAppState(_ id: String, settings: DockedAppSettings?,
                                       preloadedRunning: NSRunningApplication?? = nil) -> (choice: DockedAppChoice, running: NSRunningApplication?) {
        let docked = DockedApps.shared
        let running = preloadedRunning ?? settings.flatMap(DockedApps.running)
        let isOut = running != nil && docked.isRevealed(id) && !docked.isRevealing(id)
        return (dockedAppChoice(isOut: isOut, isActive: running?.isActive == true), running)
    }

    private static func dockedApps(runningByID: [String: NSRunningApplication]) -> [PaletteEntry] {
        let docked = DockedApps.shared
        return docked.listDockedApps().sorted { $0.name < $1.name }.map { app in
            let settings = docked.machines[app.id]?.settings
            let bundleID: String? = if let settings {
                if !settings.isPath {
                    settings.app
                } else {
                    DockedApps.applicationURL(settings).flatMap { Bundle(url: $0)?.bundleIdentifier }
                }
            } else {
                nil
            }
            let (choice, running) = dockedAppState(app.id, settings: settings, preloadedRunning: .some(runningByID[app.id]))
            let (subtitle, keyword, verb) = switch choice {
            case .tuck: ("Tuck docked app", "tuck", "Tuck")
            case .bringForward: ("Switch to docked app", "switch", "Switch")
            case .reveal: running == nil ? ("Open docked app", "open", "Open") : ("Reveal docked app", "reveal", "Reveal")
            }
            var command = PaletteCommand(id: "dock:\(app.id)", title: app.name, kind: .dockedApp, subtitle: subtitle,
                                         keywords: ["dock", keyword], appIcon: bundleID)
            command.verb = verb
            return PaletteEntry(command: command) {
                // The palette closes before this runs, and the app may have moved, quit or been tucked meanwhile.
                let (choice, running) = dockedAppState(app.id, settings: settings)
                switch choice {
                case .tuck: docked.tuck(app.id)
                case .bringForward: running.map(bringForward) ?? docked.reveal(app.id)
                case .reveal: docked.reveal(app.id)
                }
            }
        }
    }

    private static func windows(_ windows: [(window: WorkspaceWindow, workspace: Workspace)], store: BarStore) -> [PaletteEntry] {
        let workspaces = store.workspaceStore
        return windows.map { window, workspace in
            var command = PaletteCommand(id: "window:\(window.id)", title: window.title.isEmpty ? window.app.name : window.title,
                                         kind: .window, subtitle: "\(window.app.name) · \(workspace.label)",
                                         keywords: [window.app.name], appIcon: window.app.bundleID)
            command.actions = [PaletteCommand.Action(id: "close", title: "Close Window", symbol: "xmark", shortcut: "⌘W"),
                               PaletteCommand.Action(id: "minimize", title: "Minimize", symbol: "minus", shortcut: "⌘M")]
            return PaletteEntry(command: command, perform: { press($0, window: window) }) {
                workspaces.focus(window)
            }
        }
    }

    /// Closes or minimizes `window` through Accessibility, as its title bar's buttons do.
    private static func press(_ action: String, window: WorkspaceWindow) {
        guard AXIsProcessTrusted() else {
            return PaletteSystemCommands.warn(action == "minimize" ? "Minimize" : "Close Window",
                                              "Allow StableBar under Privacy & Security › Accessibility.")
        }
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: window.app.bundleID).map(\.processIdentifier)
        let id = window.id
        Task {
            try? await BlockingWork.run {
                for pid in pids {
                    var windows: CFTypeRef?
                    guard AXUIElementCopyAttributeValue(AXUIElementCreateApplication(pid), kAXWindowsAttribute as CFString, &windows) == .success
                    else { continue }
                    for element in windows as? [AXUIElement] ?? [] where DockedWindow.windowID(of: element) == id {
                        if action == "minimize" {
                            AXUIElementSetAttributeValue(element, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
                        } else {
                            var button: CFTypeRef?
                            if AXUIElementCopyAttributeValue(element, kAXCloseButtonAttribute as CFString, &button) == .success {
                                AXUIElementPerformAction(button as! AXUIElement, kAXPressAction as CFString)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func runningApps() -> [NSRunningApplication] {
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !isOwnProcess($0.processIdentifier) && $0.localizedName != nil }
    }

    /// The running apps, each focusing its one window when `window` gives it, found by its title too.
    private static func apps(_ running: [NSRunningApplication], workspaces: WorkspaceStore?,
                             window: (NSRunningApplication) -> (window: WorkspaceWindow, workspace: Workspace)?) -> [PaletteEntry] {
        running.map { app in
            let name = app.localizedName!
            let sole = window(app)
            let title = sole.map(\.window.title).flatMap { $0.isEmpty || $0 == name ? nil : $0 }
            let subtitle = sole.map { "\(title ?? "Switch to app") · \($0.workspace.label)" } ?? "Switch to app"
            let id = InstalledApp.commandID(bundleID: app.bundleIdentifier, url: app.bundleURL, pid: app.processIdentifier)
            let icon = app.bundleIdentifier ?? app.bundleURL?.standardizedFileURL.path
            var command = PaletteCommand(id: id, title: name, kind: .app, subtitle: subtitle, keywords: ["switch"] + [title].compactMap(\.self),
                                         appIcon: icon)
            command.actions = app.bundleURL == nil ? Array(appActions.suffix(3)) : appActions
            return PaletteEntry(command: command, perform: { perform($0, app: app, url: app.bundleURL) }) {
                // Spaces can't focus a window, and a window manager's list can still hold a window just closed.
                app.unhide()
                if let sole, let workspaces, workspaces.source != .spaces,
                   workspaces.focus(sole.window, otherwise: { bringForward(app) }) != nil { return }
                bringForward(app)
            }
        }
    }

    /// Brings `app` to the front as a click on its Dock icon does: unhidden, and asked to open a window when it has none.
    private static func bringForward(_ app: NSRunningApplication) {
        app.unhide()
        app.activate()
        guard let url = app.bundleURL else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }

    private static func audio(_ target: NSRunningApplication?, microphoneMuted preloadedMicMuted: Bool? = nil,
                              refreshPermission: Bool = true) -> [PaletteEntry] {
        var entries: [PaletteEntry] = []
        let microphoneMuted = preloadedMicMuted ?? (AudioMonitor.isMuted(input: true) == true)
        entries.append(PaletteEntry(command: PaletteCommand(id: "audio:mic", title: "Mute Microphone", kind: .audio, symbol: "mic.slash",
                                                            keywords: ["input", "unmute", QuickTile.microphone.title, QuickTile.microphone.help,
                                                                       "toggle \(QuickTile.microphone.title)"], isOn: microphoneMuted),
                                    flip: { muted in PaletteEntry.attempt { try AudioMonitor.setMuted(muted, input: true) } }) {
            try? AudioMonitor.setMuted(!microphoneMuted, input: true)
        })
        guard AudioMixer.isAvailable else { return entries }
        let mixer = AudioMixer.shared
        if refreshPermission { mixer.refreshPermission() }
        if let app = target?.bundleIdentifier, let name = target?.localizedName {
            let setting = mixer.state.setting(app)
            let mute = appMutePresentation(permission: mixer.state.permission, savedMuted: mixer.state.isMuted(app))
            entries.append(PaletteEntry(command: PaletteCommand(id: "audio:mute", title: "Mute \(name)", kind: .audio, subtitle: mute.subtitle,
                                                                symbol: "speaker.slash", keywords: ["sound", "silence", "unmute"],
                                                                appIcon: app, isOn: mute.isOn),
                                        flip: { muted in flipAppMute(muted, of: app, mixer: mixer) }) {
                mixer.start()
                mixer.setMuted(!mute.isOn, of: app)
            })
            if setting.boost != 1 {
                entries.append(PaletteEntry(command: PaletteCommand(id: "audio:boost", title: "Reset \(name)’s Boost", kind: .audio,
                                                                    symbol: "speaker.minus", keywords: ["volume", "loud"])) {
                    mixer.setBoost(1, of: app)
                })
            }
        }
        let ducking = mixer.ducking.override == .duck
        entries.append(PaletteEntry(command: PaletteCommand(id: "audio:duck", title: "Duck Other Sounds", kind: .audio,
                                                            symbol: "waveform.badge.minus", keywords: ["music", "quiet", "lower", "stop ducking"],
                                                            isOn: ducking),
                                    flip: { duck in
                                        mixer.setDuckingOverride(duck ? .duck : nil)
                                        return nil
                                    }) {
            mixer.setDuckingOverride(ducking ? nil : .duck)
            FeedbackToast.shared.show(ducking ? "Ducking stopped" : "Ducking other sounds", symbol: "waveform.badge.minus", tone: .neutral)
        })
        if mixer.replay.mode != .idle {
            entries.append(PaletteEntry(command: PaletteCommand(id: "audio:stopReplay", title: "Stop Replay", kind: .audio, symbol: "stop.fill")) {
                mixer.stopReplay()
                FeedbackToast.shared.show("Replay stopped", symbol: "stop.fill", tone: .neutral)
            })
        } else if let app = mixer.longestRewindApp {
            let name = NSRunningApplication.runningApplications(withBundleIdentifier: app).first?.localizedName ?? app
            for seconds in [15, 30] {
                entries.append(PaletteEntry(command: PaletteCommand(id: "audio:replay\(seconds)", title: "Replay Last \(seconds) Seconds", kind: .audio,
                                                                    subtitle: name, symbol: seconds == 15 ? "gobackward.15" : "gobackward.30",
                                                                    keywords: ["rewind", "again"], appIcon: app)) {
                    mixer.replayRecentAudio(of: app, seconds: Double(seconds))
                    FeedbackToast.shared.show("Replaying last \(seconds)s", detail: name, symbol: seconds == 15 ? "gobackward.15" : "gobackward.30", tone: .positive)
                })
            }
            entries.append(PaletteEntry(command: PaletteCommand(id: "audio:clearRewind", title: "Forget Rewind Audio", kind: .audio,
                                                                symbol: "trash", keywords: ["clear", "rewind", "buffer"])) {
                mixer.clearRewindBuffer()
                FeedbackToast.shared.show("Rewind audio cleared", symbol: "trash", tone: .neutral)
            })
        }
        return entries
    }

    /// Distinguishes a saved mute preference from an applied one: without System Audio Recording, no tap runs.
    nonisolated static func appMutePresentation(permission: MixerState.Permission, savedMuted: Bool) -> (isOn: Bool, subtitle: String?) {
        guard permission == .allowed else { return (false, savedMuted ? "Needs System Audio Recording" : nil) }
        return (savedMuted, nil)
    }

    static func flipAppMute(_ muted: Bool, of app: String, mixer: AudioMixer) -> Task<String?, Never>? {
        mixer.start()
        mixer.setMuted(muted, of: app)
        return appMuteResult(permission: mixer.state.permission) { await mixer.awaitPermission() }
    }

    static func appMuteResult(permission: MixerState.Permission,
                              awaitPermission: @escaping @MainActor () async -> Bool) -> Task<String?, Never>? {
        switch permission {
        case .allowed: return nil
        case .denied: return Task { "Allow StableBar under System Audio Recording." }
        case .asking, .unknown:
            return Task { await awaitPermission() ? nil : "Allow StableBar under System Audio Recording." }
        }
    }

    static func toggles(_ toggles: QuickToggles = .shared, readStates: Bool = true, skipping: Set<QuickTile> = []) -> [PaletteEntry] {
        if readStates { toggles.readStates(includeMicrophone: !skipping.contains(.microphone)) }
        var entries: [PaletteEntry] = []
        for tile in QuickTile.allCases where !skipping.contains(tile) {
            if let on = toggles.states[tile] {
                entries.append(PaletteEntry(command: PaletteCommand(id: "toggle:\(tile.rawValue)", title: tile.title, kind: .toggle, symbol: tile.symbol,
                                                                    keywords: [tile.help, "toggle \(tile.title)"], isOn: on),
                                            flip: { on in
                                                guard !toggles.running.contains(tile) else {
                                                    return Task { "\(tile.title) is already changing." }
                                                }
                                                return toggles.toggle(tile, from: !on)
                                            }) {
                    warnIfFails(tile, toggles.toggle(tile, from: on))
                })
            }
        }
        // Tools run at once; Empty Trash stays out, since a mistyped search shouldn't delete files.
        let tools: [QuickTile] = [.lockScreen, .sleepDisplay, .screenSaver, .screenshot, .colorPicker, .cameraMirror, .clearClipboard, .hideApps, .ejectDisks]
        for tile in tools {
            entries.append(PaletteEntry(command: PaletteCommand(id: "tool:\(tile.rawValue)", title: tile == .cameraMirror ? "Camera Mirror" : tile.title,
                                                                kind: .toggle, symbol: tile.symbol, keywords: [tile.help])) {
                warnIfFails(tile, toggles.press(tile))
            })
        }
        let keepAwake = toggles.keepAwake
        let awake = keepAwake.state.mode != .off
        entries.append(PaletteEntry(command: PaletteCommand(id: "toggle:keepAwake", title: "Keep Awake", kind: .toggle, symbol: "cup.and.saucer",
                                                            keywords: ["caffeinate", "sleep", "stop keeping awake"], isOn: awake),
                                    flip: { on in flipKeepAwake(on, keepAwake: keepAwake) }) {
            if awake { keepAwake.turnOff() } else { keepAwake.turnOn(.turnedOff) }
        })
        return entries
    }

    static func flipKeepAwake(_ on: Bool, keepAwake: KeepAwake) -> Task<String?, Never>? {
        flipKeepAwake(on, turnOn: { keepAwake.turnOn(.turnedOff) }, turnOff: { keepAwake.turnOff() }, mode: { keepAwake.state.mode })
    }

    static func flipKeepAwake(_ on: Bool, turnOn: () -> Void, turnOff: () -> Void, mode: () -> KeepAwakeState.Mode) -> Task<String?, Never>? {
        if on {
            turnOn()
            guard mode() != .off else { return Task { "macOS didn’t keep the Mac awake." } }
        } else {
            turnOff()
        }
        return nil
    }

    /// Shows why a quick toggle failed once its work is done, as the palette may be gone by then and the Quick toggles
    /// panel shows its errors only while it's open.
    private static func warnIfFails(_ tile: QuickTile, _ work: Task<String?, Never>?) {
        guard let work else { return }
        Task {
            guard let failure = await work.value else { return }
            FeedbackToast.shared.show(tile.title, detail: failure, symbol: "exclamationmark.triangle.fill", tone: .warning)
        }
    }

    private static func popups(_ store: BarStore) -> [PaletteEntry] {
        guard let configuration = store.configuration else { return [] }
        return configuration.widgets.filter { $0.enabled && widgetPopup($0, store: store) != nil }.map { widget in
            let name = WidgetDisplayName.name(for: widget, providers: configuration.providers)
            return PaletteEntry(command: PaletteCommand(id: "popup:\(widget.id)", title: "Open \(name)", kind: .popup, subtitle: "Widget popup")) {
                [weak store] in
                _ = try? store?.handle(RuntimeRequest(action: .openPopup, id: widget.id))
            }
        }
    }
}
