import AppKit

/// The displays showing a native full-screen Space, where a bar that replaces the macOS menu bar hides until the pointer
/// reaches the top edge. It reads the Spaces only while a bar needs them, when the Space or the displays change.
@MainActor
final class FullScreenSpaces {
    private(set) var displays: Set<CGDirectDisplayID> = []
    private let read: @Sendable () -> Set<UUID>
    private let changed: @MainActor () -> Void
    private var observer: NSObjectProtocol?
    private var reading: Task<Void, Never>?

    init(read: @escaping @Sendable () -> Set<UUID> = { fullScreenDisplayUUIDs() }, changed: @escaping @MainActor () -> Void) {
        self.read = read
        self.changed = changed
    }

    func watch(_ needed: Bool) {
        guard needed else {
            stop()
            displays = []
            return
        }
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.update() }
            }
        update()
    }

    /// Stops watching, such as while the Mac sleeps. The bars stay where they are until `watch` reads again.
    func stop() {
        if let observer { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observer = nil
        reading?.cancel()
        reading = nil
    }

    /// Reads the Spaces again, such as after the displays changed.
    func update() {
        guard observer != nil else { return }
        reading?.cancel()
        reading = Task { [weak self, read] in
            let uuids = (try? await BlockingWork.run { read() }) ?? []
            guard !Task.isCancelled, let self else { return }
            let shown = Set(NSScreen.screens.filter { $0.displayUUID.map(uuids.contains) ?? false }.compactMap { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
            })
            guard shown != displays else { return }
            displays = shown
            changed()
        }
    }
}

private func fullScreenDisplayUUIDs() -> Set<UUID> {
    guard let connection = PrivateAPI.mainConnectionID?(),
          let spaces = PrivateAPI.copyManagedDisplaySpaces?(connection)?.takeRetainedValue() as? [[String: Any]] else { return [] }
    return fullScreenDisplayUUIDs(spaces)
}

/// The displays whose current Space is a full-screen one, which macOS gives type 4, from its list of Spaces by display.
/// Without separate Spaces for each display, macOS lists them all under "Main", which names no display.
func fullScreenDisplayUUIDs(_ spaces: [[String: Any]]) -> Set<UUID> {
    Set(spaces.compactMap { display in
        guard let space = display["Current Space"] as? [String: Any], (space["type"] as? NSNumber)?.intValue == 4 else { return nil }
        return (display["Display Identifier"] as? String).flatMap(UUID.init(uuidString:))
    })
}
