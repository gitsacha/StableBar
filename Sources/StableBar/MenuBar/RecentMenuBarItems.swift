import AppKit
import Observation

/// Which menu bar items were used or changed lately, from clicks and from what each reading of the menu bar shows.
struct RecentMenuBarItems {
    /// What a change shows in: an app that updates its item changes its description or its width.
    struct Look: Equatable {
        let title: String
        let width: Int
        /// When the item's app started, if macOS knows.
        var launched: Date?
    }

    /// How long an item stays after its last click or change.
    static let stay: TimeInterval = 600
    /// An item missing this long counts as new when it's back; a shorter gap is a reading that timed out.
    static let absence: TimeInterval = 20
    /// How long an app that just started may add and draw its item without making it recent.
    static let settling: TimeInterval = 60
    /// More items than this changing at once is the menu bar laid out again, as after a display change.
    static let mostChanges = 3

    private var looks: [String: (look: Look, seen: Date)] = [:]
    private var used: [String: Date] = [:]
    private var lastRead = Date.distantPast

    mutating func clicked(_ key: String, at now: Date) {
        used[key] = now
    }

    mutating func read(_ items: [String: Look], at now: Date) {
        guard !items.isEmpty else { return }
        let isFirst = looks.isEmpty
        var changed: [String] = []
        for (key, look) in items {
            if let last = looks[key] {
                let resized = last.look.width != look.width && last.look.width > 0 && look.width > 0
                // Missing from the last reading too: a pause between readings, as in sleep, isn't an absence.
                let isBack = last.seen < lastRead && now.timeIntervalSince(last.seen) > Self.absence
                if last.look.title != look.title || resized || isBack { changed.append(key) }
            } else if !isFirst {
                changed.append(key)
            }
            looks[key] = (look, now)
        }
        lastRead = now
        self.changed(changed, at: now)
    }

    mutating func changed(_ keys: [String], at now: Date) {
        guard keys.count <= Self.mostChanges else { return }
        for key in keys where !isSettling(key, at: now) { used[key] = now }
    }

    private func isSettling(_ key: String, at now: Date) -> Bool {
        looks[key]?.look.launched.map { now.timeIntervalSince($0) < Self.settling } ?? false
    }

    /// The keys still recent at `now`, the latest first.
    mutating func keys(at now: Date) -> [String] {
        used = used.filter { now.timeIntervalSince($0.value) < Self.stay }
        return used.sorted { ($0.value, $1.key) > ($1.value, $0.key) }.map(\.key)
    }
}

/// Follows the menu bar's items while a bar shows the recent ones.
@MainActor @Observable
final class MenuBarItemActivity {
    /// The items used or changed lately, by `MenuBarItem.key`, the latest first.
    private(set) var recent: [String] = []
    @ObservationIgnored var read: () async -> Void = {}
    @ObservationIgnored private var items = RecentMenuBarItems()
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var isReading = false

    var isOn: Bool { timer != nil }

    func setOn(_ on: Bool) {
        guard on != isOn else { return }
        timer?.invalidate()
        timer = nil
        guard on else {
            items = RecentMenuBarItems()
            publish()
            return
        }
        let timer = Timer(timeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.due() }
        }
        timer.tolerance = 0.5
        self.timer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func clicked(_ item: MenuBarItem) {
        guard isOn else { return }
        items.clicked(item.key, at: Date())
        publish()
    }

    func found(_ looks: [String: RecentMenuBarItems.Look]) {
        guard isOn else { return }
        items.read(looks, at: Date())
        publish()
    }

    func changed(_ keys: [String]) {
        guard isOn else { return }
        items.changed(keys, at: Date())
        publish()
    }

    private func due() {
        publish()
        guard !isReading, CGDisplayIsAsleep(CGMainDisplayID()) == 0 else { return }
        isReading = true
        Task {
            await read()
            isReading = false
        }
    }

    private func publish() {
        let keys = items.keys(at: Date())
        if keys != recent { recent = keys }
    }
}
