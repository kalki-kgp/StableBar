import AppKit
@preconcurrency import ApplicationServices
import Observation
@preconcurrency import ScreenCaptureKit

/// Copies of menu bar items as macOS draws them, for the items a bar shows live. MenuBarAgent draws the whole
/// menu bar in one window per display from macOS 27 on, also while the menu bar is hidden, so one capture of that
/// window holds every item. Before macOS 27 there is no such window, and live items keep their icons.
@MainActor @Observable
final class MenuBarItemMirror {
    /// The copies, by `MenuBarItem.key`.
    private(set) var images: [String: MenuBarItemImage] = [:]
    @ObservationIgnored var references: [MenuBarItemReference] = [] {
        didSet { if references != oldValue { perform(refresh.handle(.itemsChanged(live: !references.isEmpty))) } }
    }
    @ObservationIgnored var items: () -> [MenuBarItem] = { [] }
    @ObservationIgnored private let readAttribute: @Sendable (String, AXUIElement) -> CFTypeRef?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var refresh = MenuBarMirrorRefresh()
    @ObservationIgnored private var windows: [CGWindowID: SCWindow] = [:]
    @ObservationIgnored private var listing = MenuBarWindowListing()

    init(readAttribute: @escaping @Sendable (String, AXUIElement) -> CFTypeRef?) {
        self.readAttribute = readAttribute
    }

    var shared: [String: MenuBarItemCopy] {
        images.compactMapValues { item in
            item.image.cgImage(forProposedRect: nil, context: nil, hints: nil)
                .flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .png, properties: [:]) }
                .map { MenuBarItemCopy(png: $0, width: item.image.size.width, height: item.image.size.height, isTemplate: item.isTemplate) }
        }
    }

    /// In Settings: shows the bar's copies, so the menu bar is copied once.
    func follow(_ copies: [String: MenuBarItemCopy]) { images = copies.compactMapValues(MenuBarItemImage.init) }

    private func perform(_ effects: [MenuBarMirrorRefresh.Effect], copied: [String: MenuBarItemImage] = [:]) {
        for effect in effects {
            switch effect {
            case .startTimer:
                timer?.invalidate()
                let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.due() }
                }
                timer.tolerance = 0.5
                self.timer = timer
                RunLoop.main.add(timer, forMode: .common)
                due()
            case .stopTimer:
                timer?.invalidate()
                timer = nil
            case .clearImages:
                images = [:]
            case .copy:
                Task {
                    let images = await copies()
                    perform(refresh.handle(.copied), copied: images)
                }
            case .publish:
                if copied != images { images = copied }
            }
        }
    }

    private func due() {
        perform(refresh.handle(.due(displayAwake: CGDisplayIsAsleep(CGMainDisplayID()) == 0)))
    }

    private func copies() async -> [String: MenuBarItemImage] {
        let targets = items().filter { item in references.contains { $0.matches(item) } }.map { Target(key: $0.key, element: $0.entry.element) }
        guard !targets.isEmpty, CGPreflightScreenCaptureAccess(),
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: menuBarAgentID).first?.processIdentifier
        else { return [:] }
        let readAttribute = readAttribute
        guard let (frames, folded) = try? await BlockingWork.run({
            var frames: [String: CGRect] = [:]
            for target in targets {
                AXUIElementSetMessagingTimeout(target.element, 0.1)
                let frame = frame(of: target.element, readAttribute)
                if !frame.isEmpty { frames[target.key] = frame }
            }
            return (frames, foldedMenuBarAreas(agent: agent, readAttribute))
        }) else { return [:] }
        // macOS doesn't draw the items it folds behind the overflow button; they keep their icons.
        let collapsed = collapsedMenuBarItems(frames, in: folded)
        let drawn = frames.filter { !collapsed.contains($0.key) }
        guard let frame = drawn.values.first else { return [:] }
        let point = CGPoint(x: frame.midX, y: frame.midY)
        let windowIDs = listing.windows.map(\.id)
        let current = (try? await BlockingWork.run { currentWindowFrames(windowIDs) }) ?? [:]
        // Live items changed meanwhile get no more captures. A listing, once asked for, still runs: asking started
        // its wait for the next one.
        guard refresh.copiesCurrentItems else { return [:] }
        var effects = listing.handle(.refresh(point: point, current: current, at: Date()))
        while !effects.isEmpty {
            switch effects.removeFirst() {
            case .list:
                effects += listing.handle(.listed(await listWindows()))
            case .capture(let ids):
                for window in ids.compactMap({ windows[$0] }) where refresh.copiesCurrentItems {
                    guard let images = await capture(drawn, in: window) else {
                        effects += listing.handle(.captureFailed)
                        break
                    }
                    if !images.isEmpty { return images }
                }
            }
        }
        return [:]
    }

    private func listWindows() async -> [MenuBarWindowListing.Window] {
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        let found = (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))?.windows.filter {
            $0.owningApplication?.bundleIdentifier == menuBarAgentID && $0.windowLayer == level
        } ?? []
        windows = Dictionary(found.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        return found.map { MenuBarWindowListing.Window(id: $0.windowID, frame: $0.frame) }
    }

    /// The items cut out of one capture of `window`, or nil when it can't be captured, as after MenuBarAgent restarts.
    private func capture(_ frames: [String: CGRect], in window: SCWindow) async -> [String: MenuBarItemImage]? {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = CGFloat(filter.pointPixelScale)
        let configuration = SCStreamConfiguration()
        configuration.width = Int(window.frame.width * scale)
        configuration.height = Int(window.frame.height * scale)
        configuration.showsCursor = false
        configuration.backgroundColor = .clear
        let windowOrigin = window.frame.origin
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else { return nil }
        guard let processed = try? await BlockingWork.run({
            frames.compactMapValues { frame -> ProcessedMenuBarItemImage? in
                let rect = frame.offsetBy(dx: -windowOrigin.x, dy: -windowOrigin.y)
                    .applying(CGAffineTransform(scaleX: scale, y: scale)).integral
                return image.cropping(to: rect).flatMap { ProcessedMenuBarItemImage(copying: $0, scale: scale) }
            }
        }) else { return nil }
        return processed.mapValues(MenuBarItemImage.init)
    }
}

/// An item to copy. Accessibility elements can be read from any thread.
private struct Target: @unchecked Sendable {
    let key: String
    let element: AXUIElement
}

/// The frames the window server gives `windows` now, by window ID, in the same coordinates as `SCWindow.frame`.
private func currentWindowFrames(_ windows: [CGWindowID]) -> [CGWindowID: CGRect] {
    // The array holds the IDs themselves rather than objects, so it can't be bridged from a Swift array.
    var values = windows.map { UnsafeRawPointer(bitPattern: UInt($0)) }
    guard !values.isEmpty, let ids = CFArrayCreate(nil, &values, values.count, nil) else { return [:] }
    let descriptions = CGWindowListCreateDescriptionFromArray(ids) as? [[String: Any]] ?? []
    var frames: [CGWindowID: CGRect] = [:]
    for description in descriptions {
        guard let id = description[kCGWindowNumber as String] as? CGWindowID,
              let bounds = description[kCGWindowBounds as String] as? NSDictionary,
              let frame = CGRect(dictionaryRepresentation: bounds) else { continue }
        frames[id] = frame
    }
    return frames
}

/// The part of each menu bar where MenuBarAgent folds the items that don't fit: from the bar's left edge to the
/// right edge of its overflow button, which it puts over them.
func foldedMenuBarAreas(agent: pid_t, _ readAttribute: (String, AXUIElement) -> CFTypeRef?) -> [CGRect] {
    let app = AXUIElementCreateApplication(agent)
    AXUIElementSetMessagingTimeout(app, 0.1)
    return (readAttribute(kAXWindowsAttribute, app) as? [AXUIElement] ?? []).flatMap { window in
        let bar = frame(of: window, readAttribute)
        return (readAttribute(kAXChildrenAttribute, window) as? [AXUIElement] ?? [])
            .filter { readAttribute(kAXIdentifierAttribute, $0) as? String == "menu-bar-overflow-indicator" }
            .map { frame(of: $0, readAttribute) }
            .filter { !$0.isEmpty }
            .map { CGRect(x: bar.minX, y: $0.minY, width: $0.maxX - bar.minX, height: $0.height) }
    }
}

/// The items macOS folds behind an overflow button: those whose middle is in a folded area.
func collapsedMenuBarItems(_ frames: [String: CGRect], in folded: [CGRect]) -> Set<String> {
    Set(frames.filter { _, frame in folded.contains { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) } }.keys)
}

/// A menu bar item's pixels, without the empty columns at its sides.
struct MenuBarItemImage: Equatable {
    let image: NSImage
    private let pixels: Data

    /// Whether the item is drawn in one color, as most are: the bar then draws it in its own color.
    var isTemplate: Bool { image.isTemplate }

    static func == (first: MenuBarItemImage, second: MenuBarItemImage) -> Bool {
        first.pixels == second.pixels && first.image.size == second.image.size && first.isTemplate == second.isTemplate
    }

    /// Nil when `source` holds nothing, as for an item macOS isn't drawing.
    init?(copying source: CGImage, scale: CGFloat) {
        guard let processed = ProcessedMenuBarItemImage(copying: source, scale: scale) else { return nil }
        self.init(processed)
    }

    init?(_ copy: MenuBarItemCopy) {
        guard let image = NSBitmapImageRep(data: copy.png)?.cgImage else { return nil }
        self.image = NSImage(cgImage: image, size: NSSize(width: copy.width, height: copy.height))
        self.image.isTemplate = copy.isTemplate
        pixels = copy.png
    }

    fileprivate init(_ processed: ProcessedMenuBarItemImage) {
        image = NSImage(cgImage: processed.cgImage, size: processed.size)
        image.isTemplate = processed.isTemplate
        pixels = processed.pixels
    }
}

private struct ProcessedMenuBarItemImage: @unchecked Sendable {
    let cgImage: CGImage
    let pixels: Data
    let size: NSSize
    let isTemplate: Bool

    init?(copying source: CGImage, scale: CGFloat) {
        let width = source.width, height = source.height
        let space = CGColorSpace(name: CGColorSpace.sRGB)!
        let format = CGImageAlphaInfo.premultipliedLast.rawValue
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: space, bitmapInfo: format),
              let data = context.data else { return nil }
        context.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        let bytes = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        // With Reduce transparency the copy holds the menu bar's opaque background. When the corners are one opaque
        // color, take it out: each pixel keeps the least opacity that draws it over that color.
        let b0 = bytes[0], b1 = bytes[1], b2 = bytes[2], b3 = bytes[3]
        let c1 = (width - 1) * 4, c2 = (height - 1) * width * 4, c3 = (height * width - 1) * 4
        if b3 == 255,
           bytes[c1] == b0 && bytes[c1 + 1] == b1 && bytes[c1 + 2] == b2 && bytes[c1 + 3] == b3,
           bytes[c2] == b0 && bytes[c2 + 1] == b1 && bytes[c2 + 2] == b2 && bytes[c2 + 3] == b3,
           bytes[c3] == b0 && bytes[c3 + 1] == b1 && bytes[c3 + 2] == b2 && bytes[c3 + 3] == b3 {
            let d0 = Double(b0), d1 = Double(b1), d2 = Double(b2)
            let channelAlpha = { (value: Double, base: Double) -> Double in
                value > base ? (value - base) / (255 - base) : value < base ? (base - value) / base : 0
            }
            for pixel in stride(from: 0, to: width * height * 4, by: 4) {
                let v0 = Double(bytes[pixel]), v1 = Double(bytes[pixel + 1]), v2 = Double(bytes[pixel + 2])
                let alpha = max(channelAlpha(v0, d0), max(channelAlpha(v1, d1), channelAlpha(v2, d2)))
                let inv = 1 - alpha
                bytes[pixel] = UInt8((v0 - inv * d0).rounded())
                bytes[pixel + 1] = UInt8((v1 - inv * d1).rounded())
                bytes[pixel + 2] = UInt8((v2 - inv * d2).rounded())
                bytes[pixel + 3] = UInt8((alpha * 255).rounded())
            }
        }
        func brightness(_ pixel: Int) -> Double {
            0.299 * Double(bytes[pixel]) + 0.587 * Double(bytes[pixel + 1]) + 0.114 * Double(bytes[pixel + 2])
        }
        var left = width, right = -1, solid = 0, colored = 0, light = 0.0, opacity = 0.0
        for y in 0..<height {
            let row = y * width
            for x in 0..<width {
                let pixel = (row + x) * 4
                let alpha = Int(bytes[pixel + 3])
                guard alpha > 12 else { continue }
                if x < left { left = x }
                if x > right { right = x }
                light += brightness(pixel)
                opacity += Double(alpha)
                guard alpha > 64 else { continue }
                let r = Int(bytes[pixel]), g = Int(bytes[pixel + 1]), b = Int(bytes[pixel + 2])
                solid += 1
                if max(r, max(g, b)) - min(r, min(g, b)) > alpha / 5 { colored += 1 }
            }
        }
        guard right >= left else { return nil }
        let isTemplate = colored * 50 <= solid
        if isTemplate {
            // Dimmer parts of a white item are gray rather than transparent, so brightness becomes opacity; a black item's, the reverse.
            let isLight = light > opacity / 2
            for pixel in stride(from: 0, to: width * height * 4, by: 4) {
                let brightness = brightness(pixel)
                let alpha = isLight ? brightness : Double(bytes[pixel + 3]) - brightness
                (bytes[pixel], bytes[pixel + 1], bytes[pixel + 2]) = (0, 0, 0)
                bytes[pixel + 3] = UInt8(max(0, min(255, alpha.rounded())))
            }
        }
        let trimmedWidth = right - left + 1
        var pixels = Data(capacity: trimmedWidth * height * 4)
        for y in 0..<height {
            pixels.append(bytes + (y * width + left) * 4, count: trimmedWidth * 4)
        }
        guard let provider = CGDataProvider(data: pixels as CFData),
              let trimmed = CGImage(width: trimmedWidth, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: trimmedWidth * 4,
                                    space: space, bitmapInfo: CGBitmapInfo(rawValue: format), provider: provider, decode: nil,
                                    shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        cgImage = trimmed
        size = NSSize(width: CGFloat(trimmedWidth) / scale, height: CGFloat(height) / scale)
        self.isTemplate = isTemplate
        self.pixels = pixels
    }
}
