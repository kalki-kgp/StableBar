import AppKit
import SwiftUI

/// What Settings opens on.
struct SettingsTarget: Codable, Sendable {
    enum Page: String, Codable, Sendable { case crashes, feedback, status, store }

    var widget: String?
    var group: String?
    var section: String?
    var page: Page?
    /// `stablebar://` links, which Settings reads itself.
    var links: [URL] = []
    /// Why moving StableBar to Applications failed, shown where the move was started.
    var moveFailure: String?
}

/// An edit with the profile it's for, which `ConfigurationEdit` leaves out of its public form.
struct SharedEdit: Codable, Equatable, Sendable {
    private let edit: ConfigurationEdit
    private let profile: String?
    private let conditions: [String: ConfigurationValue]?

    init(_ edit: ConfigurationEdit) { (self.edit, profile, conditions) = (edit, edit.profile, edit.profileConditions) }

    var original: ConfigurationEdit {
        var edit = edit
        (edit.profile, edit.profileConditions) = (profile, conditions)
        return edit
    }
}

/// What the bar shows besides its saved files, which Settings and the bar keep the same: either can change it.
struct SharedDisplay: Codable, Equatable, Sendable {
    /// The bar Settings edits and the real bar shows with it.
    struct Place: Codable, Equatable, Sendable {
        var setup: String?
        var file: URL
        var previewProfile: String?
        var editingProfile: String?
    }

    struct Trial: Codable, Equatable, Sendable {
        var directory: URL
        var isBundled: Bool
        var edits: [SharedEdit]
    }

    var place: Place
    /// The change being made, such as with a slider, before it's saved.
    var pending: [SharedEdit]
    /// The configuration file as it will be saved with `pending`, so the other process needn't work that out again.
    var draft: Data?
    /// Changes from the command line that aren't saved.
    var session: [SharedEdit]
    var trial: Trial?
    /// Counts this process's saves, so the other reads the file at once.
    var saves: Int
}

/// The change to the Undo history since the other process last heard of it: what stays and what's new.
struct SharedHistory: Codable, Sendable {
    struct Step: Codable, Sendable {
        struct Bar: Codable, Sendable { var url: URL, before: Data, after: Data }
        var id: UUID
        var before: Data
        var after: Data
        var profile: String?
        var otherBars: [Bar]
    }

    var undoKept: Int
    var undo: [Step]
    var redoKept: Int
    var redo: [Step]
}

/// What Settings asks of the bar.
enum SettingsRequest: Codable, Sendable {
    case share(SharedDisplay, SharedHistory?)
    case editBar(Bool)
    case endThemeTrial
    case openSetup
    case openPalette(clipboard: Bool)
    case pauseShortcuts(Bool)
    case requestSoundPermission
    case toggleReflex(String)
    case shareScreen(Bool)
    case inspect(String?)
    case refresh(String)
    case broadcast(String)
    case run(String, widget: String, reply: UUID)
    case snapshot(String?, reply: UUID)
    case report(reply: UUID)
    case reconnectWorkspaces
    case checkAccess
    case packagesChanged
    case crashReportsChanged
    case folderMoved
    case quit(QuitRecord.Cause)
}

/// What the bar tells Settings.
enum SettingsUpdate: Codable, Sendable {
    case start(SettingsStart)
    case share(SharedDisplay, SharedHistory?)
    case state(BarState)
    /// The widgets and providers whose output changed.
    case outputs(ScriptCopies)
    case menuBarImages([String: MenuBarItemCopy])
    case show(SettingsTarget)
    case finishEditing
    case reply(UUID, ConfigurationValue?, error: String?)
}

struct SettingsStart: Codable, Sendable {
    var environment: [String: String]
    var arguments: [String]
    var target: SettingsTarget
    var display: SharedDisplay
    var history: SharedHistory
    var state: BarState
    var outputs: ScriptCopies
}

struct ScriptCopies: Codable, Equatable, Sendable {
    var scripts: [String: ScriptCopy] = [:]
    var providers: [String: ScriptCopy] = [:]
    var isEmpty: Bool { scripts.isEmpty && providers.isEmpty }
}

/// What a running widget script last returned and how it runs.
struct ScriptCopy: Codable, Equatable, Sendable {
    var output: ScriptOutput
    /// Nil before its first output.
    var number: Int
    var error: String?
    var samples: [Double]
    var diagnostics: ScriptDiagnostics
}

struct MenuBarItemCopy: Codable, Equatable, Sendable {
    var png: Data
    var width: Double
    var height: Double
    var isTemplate: Bool
}

/// What only the running bar knows and Settings shows.
struct BarState: Codable, Equatable, Sendable {
    struct Reflexes: Codable, Equatable, Sendable {
        var isOn = false
        var screenSharing = false
        var running: [String] = []
        var overrides: [String: Bool] = [:]
        var hiddenWidgets: [String] = []
        var profiles: [String] = []
    }

    struct Workspaces: Codable, Equatable, Sendable {
        var list: [WorkspaceCopy] = []
        var error: String?
        var connectionError: String?
        var mode: String?
        var isRunning = false
        var dockBadges: [String: String] = [:]
    }

    /// The strip of the app in front, and which of its buttons have something to show.
    struct HUD: Codable, Equatable, Sendable {
        var strip: ContextualHUDStrip
        var shown: [Bool]
    }

    var context: ConfigurationContext
    var isEditing: Bool
    var setupIsOpen: Bool
    var reflexes: Reflexes
    var workspaces: Workspaces
    var actionErrors: [String: String]
    var paletteConflict: String?
    var clipboardConflict: String?
    var clipboardDoublePressConflict: String?
    var agentsConflict: String?
    var clipboardNeedsAccess: Bool
    var pushesMenuBar: Bool
    var darkMenuBars: [Int: Bool]
    var agents: [AgentSession]
    var hud: HUD?
    /// Until when Keep awake keeps the Mac awake, for as long as it was turned on.
    var keepAwake: KeepAwakeState.Mode
}
