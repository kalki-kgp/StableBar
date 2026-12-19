import AppKit
import SwiftUI
import Testing
@testable import StableBar

private func bar(_ json: String) throws -> BarSettings { try JSONDecoder().decode(BarSettings.self, from: Data(json.utf8)) }

@Test func aBarThatReplacesTheMenuBarJoinsFullScreenSpacesAndWaitsForThePointer() throws {
    let replacing = try bar(#"{"hideMenuBar": true}"#)
    #expect(replacing.revealsOnFullScreen && replacing.joinsFullScreen)
    let always = try bar(#"{"hideMenuBar": true, "showOnFullScreen": true}"#)
    #expect(!always.revealsOnFullScreen && always.joinsFullScreen)
    for json in ["{}", #"{"hideMenuBar": true, "position": "bottom"}"#, #"{"hideMenuBar": true, "belowMenuBar": true}"#] {
        #expect(try !bar(json).joinsFullScreen, "\(json)")
    }
}

@Test func onlyDisplaysWhoseCurrentSpaceIsFullScreenCount() {
    let full = UUID(), desktop = UUID()
    func display(_ id: String, current type: Int) -> [String: Any] {
        ["Display Identifier": id, "Current Space": ["ManagedSpaceID": 1, "type": type], "Spaces": [["ManagedSpaceID": 2, "type": 4]]]
    }
    #expect(fullScreenDisplayUUIDs([display(full.uuidString, current: 4), display(desktop.uuidString, current: 0),
                                    display("Main", current: 4), [:]]) == [full])
}

@Test func overAFullScreenAppThePointerRevealsTheBarOnlyWhereMacOSWouldShowTheMenuBar() {
    let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    let frame = CGRect(x: 0, y: 1043, width: 1920, height: 37)
    let target = BarHoverStateMachine.Target(screen: screen, bar: frame, bottom: false, edge: MenuBarStripState.revealBand)
    #expect(target.reaches(CGPoint(x: 600, y: 1080), revealed: false))
    #expect(!target.reaches(CGPoint(x: 600, y: 1072), revealed: false))
    // Shown, it stays while the pointer is on it.
    #expect(target.reaches(CGPoint(x: 600, y: 1050), revealed: true))
}

/// A source's diagnostics change on every run. Settings shows only its problems, so a run without one redraws nothing.
@Test @MainActor func aWidgetsProblemIgnoresItsDiagnostics() throws {
    let store = BarStore(configurationURL: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
    store.configuration = try JSONDecoder().decode(Configuration.self, from: Data(#"""
    {"widgets":[{"id":"a","type":"script","command":"true","position":"left"}]}
    """#.utf8))
    defer { store.stop() }
    let script = ScriptWidget()
    store.widgetScripts.scripts = ["a": script]
    let widget = try #require(store.configuration?.widgets.first)
    nonisolated(unsafe) var notified = false
    withObservationTracking { _ = store.widgetScripts.widgetProblem(for: widget) } onChange: { notified = true }

    script.diagnostics.executionCount += 1
    script.diagnostics.running = true
    #expect(!notified)
    #expect(store.widgetScripts.widgetProblem(for: widget) == nil)

    script.error = "It broke."
    #expect(notified)
    #expect(store.widgetScripts.widgetProblem(for: widget) == .failed("It broke."))
    #expect(store.widgetScripts.widgetStatus(for: widget) == .failed("It broke."))
}

@Test @MainActor func theStageRedrawsOnlyWhenAWidgetMoves() throws {
    let look = try JSONDecoder().decode(Configuration.self, from: Data(#"""
    {"widgets":[{"id":"a","type":"text","text":"A","position":"left"}]}
    """#.utf8))
    func layout(x: CGFloat, width: CGFloat = 600) -> BarStageLayout {
        BarStageLayout(look: look, hasNotch: false, frames: ["a": CGRect(x: x, y: 0, width: 40, height: 30)], size: CGSize(width: width, height: 104))
    }
    #expect(layout(x: 10).draws(like: layout(x: 10)))
    #expect(!layout(x: 10).draws(like: layout(x: 11)))
    #expect(!layout(x: 10).draws(like: layout(x: 10, width: 700)))
}
