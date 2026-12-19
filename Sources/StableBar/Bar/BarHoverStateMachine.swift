import Foundation

struct BarHoverStateMachine: StateMachine {
    struct Target {
        let screen: CGRect
        let bar: CGRect
        let bottom: Bool
        /// Points below a display's top edge where the pointer reveals a bar there.
        var edge = Self.edge
        static let edge = MenuBarHover.holdDepth + 4

        func reaches(_ pointer: CGPoint, revealed: Bool) -> Bool {
            guard pointer.x >= screen.minX, pointer.x < screen.maxX,
                  pointer.y > screen.minY, pointer.y <= screen.maxY else { return false }
            let slip = bar.height / 2
            if bottom { return pointer.y <= (revealed ? bar.maxY + slip : screen.minY + 3) }
            return pointer.y >= (revealed ? bar.minY - slip : screen.maxY - edge)
        }
    }

    enum Mode { case hidden, waiting, shown, leaving }
    enum Hold { case keyboard, popup, menu, themeTrial, preview }
    enum Event {
        case moved(CGPoint)
        case hold(Hold, Bool, at: CGPoint)
        case elapsed(CGPoint)
    }
    enum Effect: Equatable { case wait(TimeInterval), cancelWait, reveal, hide }

    var target: Target
    private(set) var mode = Mode.hidden
    private var holds: Set<Hold> = []

    init(target: Target) { self.target = target }

    mutating func handle(_ event: Event) -> [Effect] {
        let point: CGPoint
        switch event {
        case let .hold(reason, active, pointer):
            if active { holds.insert(reason) } else { holds.remove(reason) }
            point = pointer
        case let .moved(pointer), let .elapsed(pointer): point = pointer
        }
        let reached = target.reaches(point, revealed: mode == .shown || mode == .leaving)
        let wanted = reached || !holds.isEmpty
        switch mode {
        case .hidden:
            guard wanted else { return [] }
            if !holds.isEmpty { mode = .shown; return [.reveal] }
            mode = .waiting
            return [.wait(0.07)]
        case .waiting:
            if !wanted { mode = .hidden; return [.cancelWait] }
            if !holds.isEmpty { mode = .shown; return [.cancelWait, .reveal] }
            guard case .elapsed = event else { return [] }
            mode = .shown
            return [.reveal]
        case .shown:
            guard !wanted else { return [] }
            mode = .leaving
            return [.wait(0.15)]
        case .leaving:
            if wanted { mode = .shown; return [.cancelWait] }
            guard case .elapsed = event else { return [] }
            mode = .hidden
            return [.hide]
        }
    }
}
