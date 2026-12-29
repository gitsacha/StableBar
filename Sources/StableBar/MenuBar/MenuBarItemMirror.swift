import AppKit
@preconcurrency import ApplicationServices
import Observation
@preconcurrency import ScreenCaptureKit

/// Copies of menu bar items as macOS draws them, for the items a bar shows live. MenuBarAgent draws the whole
/// menu bar in one window per display from macOS 27 on, also while the menu bar is hidden, so one capture normally
/// holds every item. During a focus change, frames can belong to different displays in the same refresh.
@MainActor @Observable
final class MenuBarItemMirror {
    /// The latest copies, by `MenuBarItem.key`. The row's stay while it's closed, so it opens with them.
    private(set) var images: [String: MenuBarItemImage] = [:]
    @ObservationIgnored var references: [MenuBarItemReference] = [] {
        didSet { if references != oldValue { itemsChanged() } }
    }
    /// The items of the open row, by `MenuBarItem.key`.
    @ObservationIgnored var row: Set<String> = [] {
        didSet { if row != oldValue { itemsChanged() } }
    }
    /// Copies every item, not only the ones shown live, to hear of the ones that change.
    @ObservationIgnored var copiesAll = false {
        didSet { if copiesAll != oldValue { itemsChanged() } }
    }
    /// Gets the keys of the items that look different from their last copy.
    @ObservationIgnored var changed: ([String]) -> Void = { _ in }
    @ObservationIgnored var items: () -> [MenuBarItem] = { [] }
    /// Whether the menu bar's items are away from their places, so a copy would show the wrong ones.
    @ObservationIgnored var isPaused: () -> Bool = { false }
    /// Whether the menu bar is invisible, so its folded items can unfold for a copy without anyone seeing them move.
    @ObservationIgnored var mayUnfold: () -> Bool = { false }
    @ObservationIgnored private var lastUnfold = Date.distantPast
    @ObservationIgnored private let readAttribute: @Sendable (String, AXUIElement) -> CFTypeRef?
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var refresh = MenuBarMirrorRefresh()
    @ObservationIgnored private var windows: [CGWindowID: SCWindow] = [:]
    @ObservationIgnored private var listing = MenuBarWindowListing()
    @ObservationIgnored var requestRead: () -> Void = {}
    @ObservationIgnored private var retryPending = false
    @ObservationIgnored private var gap = MenuBarSnapshotGap()
    /// The latest copies as the active display draws them. `images` has the sharper ones for those of a lower resolution.
    @ObservationIgnored private var sources: [String: MenuBarItemImage] = [:]
    /// The copies from sharper displays, for the looks each item had lately.
    @ObservationIgnored private var sharp: [String: SharpMenuBarItemCopies] = [:]
    /// When a sharper copy was last looked for, so an item without one, or one that keeps changing, isn't looked up on
    /// every copy.
    @ObservationIgnored private var sharpened: [String: Date] = [:]
    /// Where the items were at the last copy, to notice the ones that moved since.
    @ObservationIgnored private var places: [String: CGRect] = [:]
    /// How wide each item was when its latest copy was made.
    @ObservationIgnored private var copiedWidths: [String: CGFloat] = [:]

    /// How long macOS takes to slide items to their new places, while Accessibility already reports those.
    private static let slide: Duration = .milliseconds(700)

    var live: Bool { copiesAll || !references.isEmpty || !row.isEmpty }

    private func requested(_ item: MenuBarItem) -> Bool {
        row.contains(item.key) || references.contains { $0.matches(item) }
    }

    /// The OS can return only unrelated slots during a display change.
    /// Don't publish an empty live selection while its owners are still running.
    func acceptsSnapshot(_ next: [MenuBarItem], isRunning: (pid_t) -> Bool) -> Bool {
        let missing = live && !next.contains(where: requested) && (next.isEmpty || items().contains { old in
            guard requested(old) else { return false }
            var pid: pid_t = 0
            return AXUIElementGetPid(old.entry.element, &pid) == .success && isRunning(pid)
        })
        let effects = gap.handle(.read(empty: missing, at: ProcessInfo.processInfo.systemUptime))
        if effects.contains(.retry) { requestRead() }
        return effects.contains(.publish)
    }

    init(readAttribute: @escaping @Sendable (String, AXUIElement) -> CFTypeRef?) {
        self.readAttribute = readAttribute
    }

    func itemsChanged() {
        perform(refresh.handle(.itemsChanged(live: live)))
    }

    private func perform(_ effects: [MenuBarMirrorRefresh.Effect], copied: [String: MenuBarItemImage?] = [:]) {
        for effect in effects {
            switch effect {
            case .startTimer:
                timer?.invalidate()
                let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let self else { return }
                        if self.gap.waiting && CGDisplayIsAsleep(CGMainDisplayID()) == 0 { self.requestRead() }
                        self.due()
                    }
                }
                timer.tolerance = 0.5
                self.timer = timer
                RunLoop.main.add(timer, forMode: .common)
                due()
            case .stopTimer:
                retryPending = false
                gap = MenuBarSnapshotGap()
                timer?.invalidate()
                timer = nil
            case .copy:
                Task {
                    let targets = items().filter { copiesAll || requested($0) }
                        .map { Target(key: $0.key, element: $0.entry.element) }
                    let images = gap.waiting ? [:] : await copies(of: targets)
                    if !gap.waiting { await sharpen(targets, sources: sources.merging(images) { $1 }) }
                    perform(refresh.handle(.copied), copied: Dictionary(targets.map { ($0.key, images[$0.key]) }) { first, _ in first })
                }
            case .retry:
                due()
            case .publish:
                let fresh: [String: MenuBarItemImage] = gap.waiting ? [:] : copied.compactMapValues { $0 }
                let missed = gap.waiting || fresh.count < copied.count
                let allowed = CGPreflightScreenCaptureAccess()
                for key in fresh.keys { copiedWidths[key] = places[key]?.width }
                let outdated = outdatedMenuBarItemCopies(copiedWidths, now: places.mapValues(\.width))
                let next = allowed ? sources.filter { !outdated.contains($0.key) }.merging(fresh) { $1 } : [:]
                // Every display draws the same item a little differently, which isn't a change.
                let differing = next.filter { key, copy in sources[key].map { $0.scale == copy.scale && !copy.showsSame(as: $0) } ?? false }.map(\.key)
                sources = next
                sharp = allowed ? sharp.filter { !outdated.contains($0.key) } : [:]
                let shown = next.merging(sharp.compactMap { key, copies in copies.image(for: next[key]).map { (key, $0) } }) { $1 }
                if shown != images { images = shown }
                if !differing.isEmpty { changed(differing) }
                // One extra AX read per miss. A permanently folded item must not
                // start an additional polling loop.
                if !gap.waiting {
                    if missed && !retryPending && allowed { requestRead() }
                    retryPending = missed
                }
            }
        }
    }

    func due() {
        guard !isPaused() else { return }
        perform(refresh.handle(.due(displayAwake: CGDisplayIsAsleep(CGMainDisplayID()) == 0)))
    }

    private func copies(of targets: [Target]) async -> [String: MenuBarItemImage] {
        guard !targets.isEmpty, CGPreflightScreenCaptureAccess(),
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: menuBarAgentID).first?.processIdentifier
        else { return [:] }
        let readAttribute = readAttribute
        let read = {
            try? await BlockingWork.run {
                (StableBar.places(of: targets, readAttribute).filter { !$0.value.isEmpty }, menuBarOverflows(agent: agent, readAttribute))
            }
        }
        guard var (frames, folded) = await read() else { return [:] }
        // The items that kept their places for as long as a slide takes. The others keep their last copies.
        var still = frames
        if frames != places {
            try? await Task.sleep(for: Self.slide)
            guard !isPaused(), let settled = await read() else { return [:] }
            (frames, folded) = settled
            still = unmovedMenuBarItems(still, now: frames)
        }
        // Unfolded items stay so until macOS folds them again. Where it can't unfold them, there's no use in asking often.
        if mayUnfold(), Date().timeIntervalSince(lastUnfold) > 10,
           let overflow = folded.first(where: { !collapsedMenuBarItems(frames, in: [$0.area]).isEmpty }) {
            lastUnfold = Date()
            _ = try? await BlockingWork.run { AXUIElementPerformAction(overflow.button, kAXPressAction as CFString) }
            guard let unfolding = await read() else { return [:] }
            try? await Task.sleep(for: Self.slide)
            guard !isPaused(), let unfolded = await read() else { return [:] }
            (frames, folded) = unfolded
            still = unmovedMenuBarItems(unfolding.0, now: frames)
        }
        places = frames
        // macOS doesn't draw the items it folds behind the overflow button; they keep their last copies.
        let collapsed = collapsedMenuBarItems(frames, in: folded.map(\.area))
        let drawn = still.filter { !collapsed.contains($0.key) }
        guard !drawn.isEmpty else { return [:] }
        let points = drawn.values.map { CGPoint(x: $0.midX, y: $0.midY) }
        var result: [String: MenuBarItemImage] = [:]
        let windowIDs = listing.windows.map(\.id)
        let current = (try? await BlockingWork.run { currentWindowFrames(windowIDs) }) ?? [:]
        // Live items changed meanwhile get no more captures. A listing, once asked for, still runs: asking started
        // its wait for the next one.
        guard refresh.copiesCurrentItems else { return [:] }
        var effects = listing.handle(.refresh(points: points, current: current, at: Date()))
        while !effects.isEmpty {
            switch effects.removeFirst() {
            case .list:
                effects += listing.handle(.listed(await listWindows()))
            case .capture(let ids):
                var failed = false
                for window in ids.compactMap({ windows[$0] }) where refresh.copiesCurrentItems {
                    let pending = drawn.filter { key, rect in
                        result[key] == nil && window.frame.contains(CGPoint(x: rect.midX, y: rect.midY))
                    }
                    guard !pending.isEmpty else { continue }
                    guard let images = await steadyCapture(pending, in: window, known: sources) else {
                        failed = true
                        continue
                    }
                    result.merge(images) { original, _ in original }
                }
                if failed && result.count < drawn.count { effects += listing.handle(.captureFailed) }
            }
        }
        guard !result.isEmpty else { return [:] }
        // Items that moved meanwhile were cut out of the wrong place, so they keep their last copies.
        let now = (try? await BlockingWork.run { StableBar.places(of: targets.filter { drawn[$0.key] != nil }, readAttribute) }) ?? [:]
        let unmoved = unmovedMenuBarItems(drawn, now: now)
        return result.filter { unmoved[$0.key] != nil }
    }

    /// Finds sharper copies of the items whose latest one, in `sources`, comes from a display with a lower resolution than
    /// another's, or that have none, as those macOS folds. Every display's menu bar holds the items, but only the active
    /// one's in full brightness, so a sharper copy takes its brightness from the one it stands for.
    private func sharpen(_ targets: [Target], sources: [String: MenuBarItemImage]) async {
        // The active display was a sharper one until now, so its copies show what these do.
        for (key, source) in sources {
            if let last = self.sources[key], last.scale > source.scale, last.looksLike(source) { sharp[key, default: .init()].add(last, for: source) }
        }
        let now = Date(), best = NSScreen.screens.map(\.backingScaleFactor).max() ?? 1
        let wanted = targets.filter { target in
            let source = sources[target.key]
            if let source, !source.isTemplate || source.scale >= best { return false }
            if sharp[target.key]?.image(for: source) != nil { return false }
            if let last = sharpened[target.key], now.timeIntervalSince(last) < 10 { return false }
            return places[target.key] != nil
        }
        guard !wanted.isEmpty, !isPaused(), CGPreflightScreenCaptureAccess(),
              let agent = NSRunningApplication.runningApplications(withBundleIdentifier: menuBarAgentID).first?.processIdentifier
        else { return }
        for target in wanted { sharpened[target.key] = now }
        let sharpest = windows.values.filter { CGFloat(SCContentFilter(desktopIndependentWindow: $0).pointPixelScale) >= best }
        let readAttribute = readAttribute, heights = places.mapValues(\.height)
        guard !sharpest.isEmpty else { return }
        let read = {
            try? await BlockingWork.run { menuBarItemPlaces(of: wanted, heights: heights, agent: agent, readAttribute) }
        }
        // Other displays' items slide too, and nothing says when they last did.
        guard let first = await read() else { return }
        try? await Task.sleep(for: Self.slide)
        guard !isPaused(), let second = await read() else { return }
        let bars = second.map { bar, items in (bar, unmovedMenuBarItems(first.first { $0.bar == bar }?.items ?? [:], now: items)) }
        let found = sharpest.compactMap { window in bars.first { $0.0 == window.frame && !$0.1.isEmpty }.map { (window, $0.1) } }
        for (window, items) in found.sorted(by: { $0.1.count > $1.1.count }) {
            guard let copies = await steadyCapture(items, in: window), !copies.isEmpty else { continue }
            let now = unmovedMenuBarItems(items, now: await read()?.first { $0.bar == window.frame }?.items ?? [:])
            for (key, copy) in copies where now[key] != nil {
                if let image = copy.brightened(like: sources[key]) { sharp[key, default: .init()].add(image, for: sources[key]) }
            }
            return
        }
    }

    private func listWindows() async -> [MenuBarWindowListing.Window] {
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        let found = (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false))?.windows.filter {
            $0.owningApplication?.bundleIdentifier == menuBarAgentID && $0.windowLayer == level
        } ?? []
        windows = Dictionary(found.map { ($0.windowID, $0) }, uniquingKeysWith: { first, _ in first })
        return found.map { MenuBarWindowListing.Window(id: $0.windowID, frame: $0.frame) }
    }

    /// The items cut out of a capture of `window`, without those that look different from their copy in `known` and
    /// different again a moment later, as while they slide past their places. Nil when it can't be captured.
    private func steadyCapture(_ frames: [String: CGRect], in window: SCWindow,
                               known: [String: MenuBarItemImage] = [:]) async -> [String: MenuBarItemImage]? {
        guard let images = await capture(frames, in: window) else { return nil }
        let new = images.filter { known[$0.key] != $0.value }
        guard !new.isEmpty else { return images }
        try? await Task.sleep(for: .milliseconds(200))
        guard let again = await capture(frames.filter { new[$0.key] != nil }, in: window) else { return nil }
        return images.filter { key, image in new[key] == nil || again[key] == image }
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
                let copy = image.cropping(to: rect).flatMap { ProcessedMenuBarItemImage(copying: $0, scale: scale) }
                return copy.flatMap { $0.isPressed ? nil : $0 }
            }
        }) else { return nil }
        return processed.mapValues(MenuBarItemImage.init)
    }
}

private func places(of targets: [Target], _ readAttribute: (String, AXUIElement) -> CFTypeRef?) -> [String: CGRect] {
    targets.reduce(into: [:]) {
        AXUIElementSetMessagingTimeout($1.element, 0.1)
        $0[$1.key] = frame(of: $1.element, readAttribute)
    }
}

/// An item's copies from sharper displays, each for the copy it stands in for, or for none.
struct SharpMenuBarItemCopies {
    /// Enough for an item that goes back and forth, such as between idle and recording.
    private static let limit = 4
    private var copies: [(source: MenuBarItemImage?, image: MenuBarItemImage)] = []

    func image(for source: MenuBarItemImage?) -> MenuBarItemImage? { copies.last { $0.source == source }?.image }

    mutating func add(_ image: MenuBarItemImage, for source: MenuBarItemImage?) {
        copies = (copies.filter { $0.source != source } + [(source, image)]).suffix(Self.limit)
    }
}

/// Where each display's menu bar draws `targets`, leaving out the items it folds. Bars other than the active display's
/// hold an item's app instead of the item, so an app with several items is left out: nothing tells those apart.
private func menuBarItemPlaces(of targets: [Target], heights: [String: CGFloat], agent: pid_t,
                               _ readAttribute: (String, AXUIElement) -> CFTypeRef?) -> [(bar: CGRect, items: [String: CGRect])] {
    func name(_ element: AXUIElement) -> String {
        AXUIElementSetMessagingTimeout(element, 0.1)
        var pid: pid_t = 0
        AXUIElementGetPid(element, &pid)
        return pid == agent ? "\(pid) \(readAttribute(kAXIdentifierAttribute, element) as? String ?? "")" : "\(pid)"
    }
    let names = targets.map { ($0.key, name($0.element)) }
    let folded = menuBarOverflows(agent: agent, readAttribute).map(\.area)
    let app = AXUIElementCreateApplication(agent)
    AXUIElementSetMessagingTimeout(app, 0.1)
    return (readAttribute(kAXWindowsAttribute, app) as? [AXUIElement] ?? []).map { window in
        var slots: [String: [CGRect]] = [:]
        for slot in readAttribute(kAXChildrenAttribute, window) as? [AXUIElement] ?? [] {
            guard var element = (readAttribute(kAXChildrenAttribute, slot) as? [AXUIElement])?.first else { continue }
            if readAttribute(kAXRoleAttribute, element) as? String == kAXGroupRole,
               let hosted = (readAttribute(kAXChildrenAttribute, element) as? [AXUIElement])?.first { element = hosted }
            slots[name(element), default: []].append(frame(of: slot, readAttribute))
        }
        var items: [String: CGRect] = [:]
        for (key, name) in names {
            guard let places = slots[name], places.count == 1, let height = heights[key] else { continue }
            // As tall as the item itself, in the middle of its slot, which is as tall as the menu bar.
            items[key] = places[0].insetBy(dx: 0, dy: (places[0].height - height) / 2)
        }
        let collapsed = collapsedMenuBarItems(items, in: folded)
        return (frame(of: window, readAttribute), items.filter { !collapsed.contains($0.key) })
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

/// The « of a menu bar whose items don't all fit, and the part of the bar where MenuBarAgent folds those: from the
/// bar's left edge to the right edge of the button, which it puts over them. Pressing the button unfolds them, left of
/// the notch, and turns it into a » that folds them again.
struct MenuBarOverflow: @unchecked Sendable {
    let button: AXUIElement
    let area: CGRect
}

func menuBarOverflows(agent: pid_t, unfolded: Bool = false, _ readAttribute: (String, AXUIElement) -> CFTypeRef?) -> [MenuBarOverflow] {
    let identifier = unfolded ? "menu-bar-overflow-indicator-expanded" : "menu-bar-overflow-indicator"
    let app = AXUIElementCreateApplication(agent)
    AXUIElementSetMessagingTimeout(app, 0.1)
    return (readAttribute(kAXWindowsAttribute, app) as? [AXUIElement] ?? []).flatMap { window in
        let bar = frame(of: window, readAttribute)
        return (readAttribute(kAXChildrenAttribute, window) as? [AXUIElement] ?? [])
            .filter { readAttribute(kAXIdentifierAttribute, $0) as? String == identifier }
            .map { ($0, frame(of: $0, readAttribute)) }
            .filter { !$1.isEmpty }
            .map { MenuBarOverflow(button: $0, area: CGRect(x: bar.minX, y: $1.minY, width: $1.maxX - bar.minX, height: $1.height)) }
    }
}

/// The items macOS folds behind an overflow button: those whose middle is in a folded area.
func collapsedMenuBarItems(_ frames: [String: CGRect], in folded: [CGRect]) -> Set<String> {
    Set(frames.filter { _, frame in folded.contains { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) } }.keys)
}

/// The items of `frames` that are in the same place `now`. Accessibility has an item's new place as soon as it starts to
/// slide there, so one that keeps its place for a slide's length is drawn in it.
func unmovedMenuBarItems(_ frames: [String: CGRect], now: [String: CGRect]) -> [String: CGRect] {
    frames.filter { now[$0.key] == $0.value }
}

/// The items whose copies no longer show them: macOS isn't drawing them, and their width isn't what it was when copied,
/// as for a timer that ended meanwhile. Displays differ by a few points in the room they give an item.
func outdatedMenuBarItemCopies(_ copied: [String: CGFloat], now: [String: CGFloat]) -> Set<String> {
    Set(copied.filter { key, width in now[key].map { abs($0 - width) > 6 } ?? false }.keys)
}

/// A menu bar item's pixels, without the empty columns at its sides.
struct MenuBarItemImage: Equatable {
    let image: NSImage
    private let pixels: Data
    /// Whether the copy holds the background macOS draws behind an item whose menu is open.
    let isPressed: Bool
    /// The pixels in a point of the display it was copied from.
    let scale: CGFloat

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

    fileprivate init(_ processed: ProcessedMenuBarItemImage) {
        image = NSImage(cgImage: processed.cgImage, size: processed.size)
        image.isTemplate = processed.isTemplate
        pixels = processed.pixels
        isPressed = processed.isPressed
        scale = CGFloat(processed.cgImage.height) / processed.size.height
    }

    private init(_ copy: MenuBarItemImage, cgImage: CGImage, pixels: Data) {
        image = NSImage(cgImage: cgImage, size: copy.image.size)
        image.isTemplate = copy.isTemplate
        self.pixels = pixels
        isPressed = copy.isPressed
        scale = copy.scale
    }

    /// The opacity of all its pixels together, in square points.
    private var ink: Double {
        stride(from: 3, to: pixels.count, by: 4).reduce(0) { $0 + Double(pixels[$1]) } / 255 / Double(scale * scale)
    }

    private func hasWidth(of copy: MenuBarItemImage) -> Bool { abs(copy.image.size.width - image.size.width) < 3 }

    /// Whether this can be `copy` in another resolution.
    func looksLike(_ copy: MenuBarItemImage) -> Bool {
        isTemplate == copy.isTemplate && hasWidth(of: copy) && (0.75...1.33).contains(ink / copy.ink)
    }

    /// Whether this shows what `copy` of the same resolution does. Displays round colors differently, and macOS dims the
    /// items of the inactive ones, which can cost an item a faint column at a side.
    func showsSame(as copy: MenuBarItemImage) -> Bool {
        if self == copy { return true }
        guard isTemplate == copy.isTemplate, image.size.height == copy.image.size.height, ink > 0, copy.ink > 0 else { return false }
        let (bright, dim) = ink > copy.ink ? (self, copy) : (copy, self)
        let factor = bright.ink / dim.ink
        let height = Int((image.size.height * scale).rounded())
        let width = bright.pixels.count / height / 4, dimWidth = dim.pixels.count / height / 4
        guard abs(width - dimWidth) <= 2 else { return false }
        func value(_ copy: MenuBarItemImage, _ width: Int, _ x: Int, _ y: Int, _ channel: Int) -> Double {
            (0..<width).contains(x) ? Double(copy.pixels[(y * width + x) * 4 + channel]) : 0
        }
        return (min(0, width - dimWidth)...max(0, width - dimWidth)).contains { shift in
            (0..<height).allSatisfy { y in
                (min(0, shift)..<max(width, dimWidth + shift)).allSatisfy { x in
                    (0..<4).allSatisfy { abs(value(bright, width, x, y, $0) - value(dim, dimWidth, x - shift, y, $0) * factor) < 40 }
                }
            }
        }
    }

    /// The most opaque macOS draws an item that isn't dimmed.
    private static let fullOpacity = 230.0

    /// This copy from an inactive display, whose items macOS dims, as bright as `copy` of the same item, or in full
    /// brightness without one. Nil when it shows something else, or an item in color, whose dimming can't be undone.
    func brightened(like copy: MenuBarItemImage?) -> MenuBarItemImage? {
        guard isTemplate, copy?.isTemplate != false else { return nil }
        if let copy, !hasWidth(of: copy) { return nil }
        let brightest = stride(from: 3, to: pixels.count, by: 4).reduce(0) { max($0, pixels[$1]) }
        guard brightest > 0 else { return nil }
        let factor = copy.map { $0.ink / ink } ?? max(1, Self.fullOpacity / Double(brightest))
        guard (0.8...4).contains(factor) else { return nil }
        var bright = pixels
        for alpha in stride(from: 3, to: bright.count, by: 4) { bright[alpha] = UInt8(min(255, (Double(bright[alpha]) * factor).rounded())) }
        let width = Int((image.size.width * scale).rounded()), height = Int((image.size.height * scale).rounded())
        guard let provider = CGDataProvider(data: bright as CFData),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                                    decode: nil, shouldInterpolate: true, intent: .defaultIntent) else { return nil }
        return MenuBarItemImage(self, cgImage: cgImage, pixels: bright)
    }
}

private struct ProcessedMenuBarItemImage: @unchecked Sendable {
    let cgImage: CGImage
    let pixels: Data
    let size: NSSize
    let isTemplate: Bool
    let isPressed: Bool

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
        // Items keep some room at their sides, or touch them at a point; only the background of a pressed one goes from
        // edge to edge at most of its height.
        let solidRows = { (x: Int) in (0..<height).count { bytes[($0 * width + x) * 4 + 3] > 64 } }
        let drawnRows = (0..<height).count { y in (0..<width).contains { bytes[(y * width + $0) * 4 + 3] > 64 } }
        isPressed = isTemplate && min(solidRows(0), solidRows(width - 1)) * 2 > drawnRows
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
