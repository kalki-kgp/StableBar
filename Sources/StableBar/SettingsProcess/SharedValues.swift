import AppKit

// How the values the bar and Settings exchange are written. Both run the same build, so this is no public format.

extension ScriptOutput: Encodable {
    enum CodingKeys: String, CodingKey {
        case text, icon, color, tooltip, hidden, menu, value, fields, lists, values, targets, style, styles, barStyle, animation, display, series
        case onClick, widgetStyles, interval, state, temporary
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(text, forKey: .text)
        try values.encodeIfPresent(icon, forKey: .icon)
        try values.encodeIfPresent(color?.configurationValue, forKey: .color)
        try values.encodeIfPresent(tooltip, forKey: .tooltip)
        try values.encodeIfPresent(hidden, forKey: .hidden)
        try values.encodeIfPresent(menu, forKey: .menu)
        try values.encodeIfPresent(value, forKey: .value)
        try values.encodeIfPresent(fields, forKey: .fields)
        try values.encodeIfPresent(lists, forKey: .lists)
        try values.encodeIfPresent(self.values, forKey: .values)
        try values.encodeIfPresent(targets, forKey: .targets)
        try values.encodeIfPresent(style?.configurationValue, forKey: .style)
        try values.encodeIfPresent(styles?.mapValues(\.configurationValue), forKey: .styles)
        try values.encodeIfPresent(barStyle?.configurationValue, forKey: .barStyle)
        try values.encodeIfPresent(animation, forKey: .animation)
        try values.encodeIfPresent(display, forKey: .display)
        try values.encodeIfPresent(series, forKey: .series)
        try values.encodeIfPresent(onClick, forKey: .onClick)
        try values.encodeIfPresent(widgetStyles?.mapValues(\.configurationValue), forKey: .widgetStyles)
        try values.encodeIfPresent(interval, forKey: .interval)
        try values.encodeIfPresent(state, forKey: .state)
        try values.encodeIfPresent(temporary, forKey: .temporary)
    }
}

extension DisplaySelection: Encodable {
    func encode(to encoder: any Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case let .ids(ids): try value.encode(ids)
        case let .any(kinds): try value.encode(kinds)
        case .all: try value.encode("all")
        case .active: try value.encode("active")
        case .main: try value.encode("main")
        case .builtIn: try value.encode("builtIn")
        case .external: try value.encode("external")
        case .monitor: try value.encode("monitor")
        case .vertical: try value.encode("vertical")
        case .notched: try value.encode("notched")
        case .unnotched: try value.encode("unnotched")
        }
    }
}

extension ContextualHUDItem: Encodable {
    func encode(to encoder: any Encoder) throws {
        switch self {
        case let .builtIn(item):
            var value = encoder.singleValueContainer()
            try value.encode(item.rawValue)
        case let .custom(title, symbol, command, menu):
            var values = encoder.container(keyedBy: CodingKeys.self)
            try values.encode(title, forKey: .title)
            try values.encodeIfPresent(symbol, forKey: .symbol)
            try values.encodeIfPresent(command, forKey: .command)
            try values.encodeIfPresent(menu, forKey: .menu)
        }
    }
}

/// A workspace with its windows, which the window managers' own form leaves out.
struct WorkspaceCopy: Codable, Equatable, Sendable {
    struct Window: Codable, Equatable, Sendable {
        var id: Int, title: String, app: WorkspaceApp, reference: String?, isFocused: Bool, stackIndex: Int
    }

    var name: String, isFocused: Bool, isVisible: Bool, monitor: Int
    var apps: [WorkspaceApp], windows: [Window]
    var layout: String?, displayName: String?, riftDisplay: String?, riftIndex: Int?

    init(_ workspace: Workspace) {
        (name, isFocused, isVisible, monitor) = (workspace.name, workspace.isFocused, workspace.isVisible, workspace.monitor)
        apps = workspace.apps
        windows = workspace.windows.map {
            Window(id: $0.id, title: $0.title, app: $0.app, reference: $0.reference, isFocused: $0.isFocused, stackIndex: $0.stackIndex)
        }
        (layout, displayName, riftDisplay, riftIndex) = (workspace.layout, workspace.displayName, workspace.riftDisplay, workspace.riftIndex)
    }

    var original: Workspace {
        Workspace(name: name, isFocused: isFocused, isVisible: isVisible, monitor: monitor, apps: apps, windows: windows.map {
            WorkspaceWindow(id: $0.id, title: $0.title, app: $0.app, reference: $0.reference, isFocused: $0.isFocused, stackIndex: $0.stackIndex)
        }, layout: layout, displayName: displayName, riftDisplay: riftDisplay, riftIndex: riftIndex)
    }
}

extension SharedHistory.Step {
    init(_ step: ConfigurationHistory.Step) {
        self.init(id: step.id, before: step.before, after: step.after, profile: step.profile,
                  otherBars: step.otherBars.map { Bar(url: $0.url, before: $0.before, after: $0.after) })
    }

    var original: ConfigurationHistory.Step {
        ConfigurationHistory.Step(id: id, before: before, after: after, profile: profile, otherBars: otherBars.map { ($0.url, $0.before, $0.after) })
    }
}

extension SharedHistory {
    /// What to send to a process that has `known` so that it has `undo` and `redo`.
    init(undo: [ConfigurationHistory.Step], redo: [ConfigurationHistory.Step], known: (undo: [UUID], redo: [UUID])) {
        undoKept = zip(undo.map(\.id), known.undo).prefix { $0 == $1 }.count
        redoKept = zip(redo.map(\.id), known.redo).prefix { $0 == $1 }.count
        self.undo = undo.dropFirst(undoKept).map(Step.init)
        self.redo = redo.dropFirst(redoKept).map(Step.init)
    }
}
