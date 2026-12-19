import AppKit

extension NSWindow.Level {
    /// Just above the status window level, where macOS 27 puts the menu bar's reveal strip.
    static let aboveMenuBarStrip = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.statusWindow)) + 1)
}

/// The top of each display as the window list shows it. In macOS 27, while the menu bar hides
/// automatically, MenuBarAgent covers the menu bar's area on a display with a notch with an
/// invisible strip above the bar. Clicking the strip shows the menu bar, and the click never
/// reaches the bar.
struct MenuBarStripState: Equatable {
    /// Points below the top edge where macOS starts revealing the menu bar.
    static let revealBand: CGFloat = 5

    private(set) var strips: Set<CGDirectDisplayID> = []
    private(set) var shownMenuBars: Set<CGDirectDisplayID> = []
    /// Displays whose menu bar is sliding in or out, partly above the display's top edge.
    private(set) var slidingMenuBars: Set<CGDirectDisplayID> = []
    /// The display whose top edge the pointer is at, where macOS reveals the desktop's menu bar.
    private(set) var pointerAtTop: CGDirectDisplayID?
    /// The display whose menu bar, resting at the top, the pointer is on below the top edge.
    private(set) var pointerOnMenuBar: CGDirectDisplayID?

    init() {}

    init(windows: [[String: Any]], displays: [CGDirectDisplayID: CGRect], pointer: CGPoint? = nil) {
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        for window in windows {
            guard let layer = window[kCGWindowLayer as String] as? Int,
                  layer == menuBarLevel || layer >= statusLevel,
                  let bounds = (window[kCGWindowBounds as String] as! CFDictionary?).flatMap({ CGRect(dictionaryRepresentation: $0) })
            else { continue }
            for (id, display) in displays
            where bounds.minX <= display.minX + 1 && bounds.maxX >= display.maxX - 1 && bounds.minY <= display.minY + 1 {
                // Other apps put windows at the menu bar's level too, such as screencaptureui covering the whole display.
                let barSized = bounds.height < display.height / 4
                if layer == menuBarLevel, barSized, bounds.maxY > display.minY + 1 {
                    shownMenuBars.insert(id)
                    if bounds.minY < display.minY - 1 {
                        slidingMenuBars.insert(id)
                    } else if let pointer, bounds.contains(pointer), !Self.nearsTop(pointer, of: display) {
                        pointerOnMenuBar = id
                    }
                }
                if layer >= statusLevel, window[kCGWindowOwnerName as String] as? String == "MenuBarAgent",
                   bounds.minY >= display.minY - 1, barSized { strips.insert(id) }
            }
        }
        pointerAtTop = pointer.flatMap { pointer in displays.first { Self.nearsTop(pointer, of: $1) }?.key }
    }

    /// Reads the raw `CFArray` from `CGWindowListCopyWindowInfo` directly without bridging every
    /// application window dictionary to Swift, skipping windows below menu-bar level immediately.
    init(rawWindows: CFArray?, displays: [CGDirectDisplayID: CGRect], pointer: CGPoint? = nil) {
        let statusLevel = Int(CGWindowLevelForKey(.statusWindow))
        let menuBarLevel = Int(CGWindowLevelForKey(.mainMenuWindow))
        let layerKey = Unmanaged.passUnretained(kCGWindowLayer).toOpaque()
        let boundsKey = Unmanaged.passUnretained(kCGWindowBounds).toOpaque()
        let ownerKey = Unmanaged.passUnretained(kCGWindowOwnerName).toOpaque()
        let menuBarAgent = "MenuBarAgent" as CFString
        if let rawWindows {
            let count = CFArrayGetCount(rawWindows)
            for index in 0..<count {
                guard let rawDict = CFArrayGetValueAtIndex(rawWindows, index) else { continue }
                let dict = Unmanaged<CFDictionary>.fromOpaque(rawDict).takeUnretainedValue()
                guard let rawLayer = CFDictionaryGetValue(dict, layerKey) else { continue }
                var layer32: Int32 = 0
                guard CFNumberGetValue(Unmanaged<CFNumber>.fromOpaque(rawLayer).takeUnretainedValue(), .sInt32Type, &layer32) else { continue }
                let layer = Int(layer32)
                guard layer == menuBarLevel || layer >= statusLevel,
                      let rawBounds = CFDictionaryGetValue(dict, boundsKey),
                      let bounds = CGRect(dictionaryRepresentation: Unmanaged<CFDictionary>.fromOpaque(rawBounds).takeUnretainedValue())
                else { continue }
                for (id, display) in displays
                where bounds.minX <= display.minX + 1 && bounds.maxX >= display.maxX - 1 && bounds.minY <= display.minY + 1 {
                    let barSized = bounds.height < display.height / 4
                    if layer == menuBarLevel, barSized, bounds.maxY > display.minY + 1 {
                        shownMenuBars.insert(id)
                        if bounds.minY < display.minY - 1 {
                            slidingMenuBars.insert(id)
                        } else if let pointer, bounds.contains(pointer), !Self.nearsTop(pointer, of: display) {
                            pointerOnMenuBar = id
                        }
                    }
                    if layer >= statusLevel,
                       let rawOwner = CFDictionaryGetValue(dict, ownerKey),
                       CFEqual(Unmanaged<CFTypeRef>.fromOpaque(rawOwner).takeUnretainedValue(), menuBarAgent),
                       bounds.minY >= display.minY - 1, barSized {
                        strips.insert(id)
                    }
                }
            }
        }
        pointerAtTop = pointer.flatMap { pointer in displays.first { Self.nearsTop(pointer, of: $1) }?.key }
    }

    func showsMenuBar(on display: CGDirectDisplayID) -> Bool {
        shownMenuBars.contains(display)
    }

    static func nearsTop(_ pointer: CGPoint, of display: CGRect) -> Bool {
        display.minX <= pointer.x && pointer.x < display.maxX && display.minY <= pointer.y && pointer.y <= display.minY + revealBand
    }

    /// Checks often while the pointer is on a bar above a strip or the bar's place may soon change, and every
    /// two seconds while a bar sits on a display with a strip or a notch. The strip goes while the lock
    /// screen shows and comes back after it, when the bar lies below it and gets no mouse events.
    static func checkInterval(strips: Set<CGDirectDisplayID>, notched: Set<CGDirectDisplayID>,
                              readsClosely: Bool, hovering: Bool) -> TimeInterval? {
        if hovering || readsClosely { return 1.0 / 30 }
        return strips.isEmpty && notched.isEmpty ? nil : 2
    }
}

/// Keeps each bar above the reveal strip while the menu bar is hidden, and below the menu bar
/// while macOS shows it, so clicks reach the bar and a revealed menu bar still covers it.
@MainActor
final class MenuBarStrip: NSResponder {
    private var panels: [CGDirectDisplayID: BarPanel] = [:]
    /// Displays with a notch, where macOS 27 puts the strip.
    private var notched: Set<CGDirectDisplayID> = []
    /// Displays whose bar covers the invisible menu bar over a full-screen app, which would take its clicks.
    private var overFullScreen: Set<CGDirectDisplayID> = []
    private var levels = MenuBarStripLevels()
    private var timer: Timer?
    private var interval: TimeInterval?
    private var lastRead: TimeInterval = 0
    private var refreshTask: Task<Void, Never>?
    private var refreshPending = false
    private var displayGeneration = 0

    func update(panels: [CGDirectDisplayID: BarPanel], overFullScreen: Set<CGDirectDisplayID> = []) {
        displayGeneration += 1
        self.overFullScreen = overFullScreen
        for (id, panel) in panels where self.panels[id] !== panel {
            panel.contentView?.addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                                              owner: self))
        }
        self.panels = panels
        notched = Set(NSScreen.screens.compactMap { screen in
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
            return panels[id] != nil && screen.auxiliaryTopLeftArea != nil ? id : nil
        })
        refresh()
    }

    func stop() {
        stopTimer()
        refreshTask?.cancel()
        refreshTask = nil
        refreshPending = false
    }

    private func stopTimer() {
        timer?.invalidate()
        timer = nil
        interval = nil
    }

    override func mouseEntered(with event: NSEvent) {
        refresh()
    }

    private func refresh() {
        if refreshTask != nil {
            refreshPending = true
            return
        }
        let displays = panels.keys.reduce(into: [CGDirectDisplayID: CGRect]()) { $0[$1] = CGDisplayBounds($1) }
        let pointer = CGEvent(source: nil)?.location
        let generation = displayGeneration
        refreshTask = Task { [weak self] in
            let state = (try? await BlockingWork.run {
                let raw = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID)
                return MenuBarStripState(rawWindows: raw, displays: displays, pointer: pointer)
            }) ?? MenuBarStripState()
            guard !Task.isCancelled, let self else { return }
            self.refreshTask = nil
            if self.displayGeneration == generation {
                self.lastRead = ProcessInfo.processInfo.systemUptime
                for effect in self.levels.handle(.read(state, displays: Set(self.panels.keys), at: self.lastRead)) {
                    switch effect {
                    case .place(let id, let aboveStrip):
                        let level: NSWindow.Level = aboveStrip || self.overFullScreen.contains(id) ? .aboveMenuBarStrip : .floating
                        if let panel = self.panels[id], panel.level != level { panel.level = level }
                    }
                }
                self.schedule()
            }
            if self.refreshPending {
                self.refreshPending = false
                self.refresh()
            }
        }
    }

    /// Checks every two seconds also for a menu bar shown from the keyboard or auto-hide turned off.
    private func schedule() {
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let primaryTop = NSScreen.screens.first?.frame.maxY ?? 0
        let hovering = levels.strips.contains { id in
            guard let panel = panels[id], !panel.ignoresMouseEvents else { return false }
            return CGRect(x: panel.frame.minX, y: primaryTop - panel.frame.maxY, width: panel.frame.width, height: panel.frame.height)
                .contains(pointer)
        }
        let interval = MenuBarStripState.checkInterval(strips: levels.strips, notched: notched, readsClosely: levels.readsClosely,
                                                       hovering: hovering)
        guard interval != self.interval else { return }
        stopTimer()
        guard let interval else { return }
        self.interval = interval
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = interval / 10
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    /// Reads the window list when the bar's place may change, and at least every two seconds while the pointer rests on a bar.
    private func tick() {
        guard panels.keys.contains(where: { CGDisplayIsAsleep($0) == 0 }) else { return }
        let pointer = CGEvent(source: nil)?.location ?? .zero
        let atTop = levels.strips.first { MenuBarStripState.nearsTop(pointer, of: CGDisplayBounds($0)) }
        if interval == 2 || ProcessInfo.processInfo.systemUptime - lastRead >= 2 || levels.reads(withPointerAtTopOf: atTop) {
            refresh()
        } else {
            schedule()
        }
    }
}
