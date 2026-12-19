import Foundation

/// A strip the contextual HUD shows: a rule's buttons, or an override strip.
struct ContextualHUDStrip: Codable, Equatable, Sendable {
    let id: String
    var title: String?
    let items: [ContextualHUDItem]

    init(id: String, title: String? = nil, items: [ContextualHUDItem]) {
        self.id = id
        self.title = title
        self.items = items
    }

    init(_ rule: ContextualHUDRule) {
        self.init(id: rule.id, title: rule.title, items: rule.items)
    }
}

/// The app in front, as the HUD's rules match it.
struct ContextualHUDApp: Equatable, Sendable {
    let bundleID: String
    /// The App Store category its Info.plist declares, such as `public.app-category.developer-tools`.
    var category: String?
}

/// Which strip the contextual HUD shows: the first rule's that matches the app in front once it has stayed in front a
/// moment, or an override strip placed over it, until the person dismisses it for that app. Nothing shows while no
/// contextual HUD widget is on the bar. Its owner, `ContextualHUD`, reads the app in front, runs the settle timer and
/// redraws the widget.
struct ContextualHUDStateMachine: StateMachine, Equatable {
    enum Mode: Equatable, Sendable {
        case hidden
        /// Waiting for the app to settle in front, under this timer's number.
        case pending(ContextualHUDStrip, Int)
        case showing(ContextualHUDStrip)
        /// Hidden by the person until another app comes to the front.
        case dismissed
    }

    enum Event: Equatable {
        /// `active` while a contextual HUD widget is on the bar.
        case configure(rules: [ContextualHUDRule], settle: Double, active: Bool)
        case frontAppChanged(ContextualHUDApp?)
        case settled(Int)
        /// A strip that shows whatever app is in front, or nil to go back to the rules.
        case override(ContextualHUDStrip?)
        case dismiss
    }

    enum Effect: Equatable {
        case startSettleTimer(seconds: Double, Int)
        case show(ContextualHUDStrip)
        case hide
    }

    private(set) var mode = Mode.hidden
    private(set) var rules: [ContextualHUDRule] = []
    private(set) var settle = 0.3
    private(set) var app: ContextualHUDApp?
    private(set) var override: ContextualHUDStrip?
    private(set) var active = false
    private var timers = 0

    var strip: ContextualHUDStrip? {
        if case let .showing(strip) = mode { strip } else { nil }
    }

    /// In Settings: shows the strip the bar shows.
    init(following strip: ContextualHUDStrip?) { if let strip { mode = .showing(strip) } }

    init() {}

    /// The strip of the first rule that covers `app`.
    static func strip(for app: ContextualHUDApp?, rules: [ContextualHUDRule]) -> ContextualHUDStrip? {
        guard let app else { return nil }
        return rules.first { $0.matches(bundleID: app.bundleID, category: app.category) }.map(ContextualHUDStrip.init)
    }

    mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case let .configure(rules, settle, active):
            let settle = max(settle, 0)
            // The same configuration again leaves a strip waiting for its app to settle.
            guard rules != self.rules || settle != self.settle || active != self.active else { return [] }
            self.rules = rules
            self.settle = settle
            self.active = active
            guard mode != .dismissed else { return [] }
            return show(override ?? Self.strip(for: app, rules: rules), waits: false)
        case let .frontAppChanged(app):
            let sameApp = app?.bundleID == self.app?.bundleID
            self.app = app
            if mode == .dismissed && sameApp { return [] }
            if mode == .dismissed { mode = .hidden }
            // A strip still waiting starts its delay over for another app, even the same strip. One already out stays
            // out for an app that wants it too, so switching between two browsers doesn't flash it.
            if !sameApp, case .pending = mode { mode = .hidden }
            if let override { return show(override, waits: false) }
            return show(Self.strip(for: app, rules: rules), waits: true)
        case let .settled(timer):
            guard case let .pending(strip, pending) = mode, pending == timer else { return [] }
            mode = .showing(strip)
            return [.show(strip)]
        case let .override(strip):
            override = strip
            if mode == .dismissed { mode = .hidden }
            return show(strip ?? Self.strip(for: app, rules: rules), waits: false)
        case .dismiss:
            let effects: [Effect] = strip == nil ? [] : [.hide]
            mode = .dismissed
            return effects
        }
    }

    /// Moves to `wanted`, after the settle delay when `waits`: nothing when it already shows or waits to, and the old
    /// strip hides first.
    private mutating func show(_ wanted: ContextualHUDStrip?, waits: Bool) -> [Effect] {
        let wanted = active ? wanted : nil
        switch mode {
        case let .showing(current) where current == wanted: return []
        case let .pending(pending, _) where pending == wanted && waits: return []
        default: break
        }
        var effects: [Effect] = strip == nil ? [] : [.hide]
        guard let wanted else {
            mode = .hidden
            return effects
        }
        if !waits || settle == 0 {
            mode = .showing(wanted)
            effects.append(.show(wanted))
        } else {
            timers += 1
            mode = .pending(wanted, timers)
            effects.append(.startSettleTimer(seconds: settle, timers))
        }
        return effects
    }
}
