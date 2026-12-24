import AppKit
import SwiftUI

struct WidgetActions: Decodable, Sendable {
    var rightClick: String?
    var middleClick: String?
    var scrollUp: String?
    var scrollDown: String?
    var mouseEntered: String?
    var mouseExited: String?

    enum CodingKeys: String, CodingKey, CaseIterable { case rightClick, middleClick, scrollUp, scrollDown, mouseEntered, mouseExited }

    init() {}

    init(from decoder: Decoder) throws {
        try decoder.rejectUnknownKeys(CodingKeys.self)
        let values = try decoder.container(keyedBy: CodingKeys.self)
        rightClick = try values.decodeIfPresent(String.self, forKey: .rightClick)
        middleClick = try values.decodeIfPresent(String.self, forKey: .middleClick)
        scrollUp = try values.decodeIfPresent(String.self, forKey: .scrollUp)
        scrollDown = try values.decodeIfPresent(String.self, forKey: .scrollDown)
        mouseEntered = try values.decodeIfPresent(String.self, forKey: .mouseEntered)
        mouseExited = try values.decodeIfPresent(String.self, forKey: .mouseExited)
    }
}

enum OpenTarget {
    case url(URL)
    case application(String)

    init?(_ value: String) {
        if let url = URL(string: value), let scheme = url.scheme {
            guard ["http", "https", "mailto", "x-apple.systempreferences"].contains(scheme.lowercased()) else { return nil }
            self = .url(url)
        } else if value.contains("."),
                  value.unicodeScalars.allSatisfy({ CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-").contains($0) }) {
            self = .application(value)
        } else {
            return nil
        }
    }

    func open() {
        switch self {
        case let .url(url): NSWorkspace.shared.open(url)
        case let .application(identifier):
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) { NSWorkspace.shared.open(url) }
        }
    }
}

/// Locks the screen at once, like the Apple menu's Lock Screen. macOS has no public call for it, so this calls the
/// login framework's private one, which returns the session agent's status: 0 once the screen is locked. Nil when it
/// locked; otherwise why it didn't.
func lockScreen() -> String? {
    guard let lock = PrivateAPI.lockScreenImmediate else {
        return "This version of macOS has no Lock Screen call StableBar can use."
    }
    let status = lock()
    return status == 0 ? nil : "macOS didn't lock the screen (status \(status))."
}

/// Asks whether to quit process `pid`, naming it or the app it is, then quits it or, with Force Quit, ends it at once.
@MainActor func confirmQuit(_ pid: pid_t) {
    let app = NSRunningApplication(processIdentifier: pid)
    var name = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN) + 1)
    proc_name(pid, &name, UInt32(name.count))
    let alert = NSAlert()
    alert.messageText = "Quit “\(app?.localizedName ?? name.withUnsafeBufferPointer { String(cString: $0.baseAddress!) })”?"
    alert.informativeText = "Force Quit ends it at once, losing any unsaved changes."
    alert.addButton(withTitle: "Quit")
    alert.addButton(withTitle: "Force Quit")
    alert.addButton(withTitle: "Cancel")
    NSApp.activate(ignoringOtherApps: true)
    let response = alert.runModal()
    guard response != .alertThirdButtonReturn else { return }
    let force = response == .alertSecondButtonReturn
    if let app {
        _ = force ? app.forceTerminate() : app.terminate()
    } else if kill(pid, force ? SIGKILL : SIGTERM) != 0 {
        NSAlert(error: POSIXError(POSIXErrorCode(rawValue: errno)!)).runModal()
    }
}

struct WidgetActionContext: Sendable {
    let sender: String
    var button: String?
    var modifiers: NSEvent.ModifierFlags = []
    var scrollDelta: Double?
    let display: Int

    var environment: [String: String] {
        let modifierNames: [(NSEvent.ModifierFlags, String)] = [
            (.shift, "shift"), (.control, "ctrl"), (.option, "alt"), (.command, "cmd"), (.function, "fn")
        ]
        var values = [
            "MODIFIER": modifierNames.filter { modifiers.contains($0.0) }.map { $0.1 }.joined(separator: " "),
            "SID": String(display)
        ]
        if let button { values["BUTTON"] = button }
        if let scrollDelta { values["SCROLL_DELTA"] = String(scrollDelta) }
        return values
    }
}

struct WidgetActionCapture: NSViewRepresentable {
    let actions: WidgetActions
    let display: Int
    /// The volume that scrolling over the widget changes and what sets it, on a Sound widget without scroll actions.
    var volume: Double?
    var setVolume: (@MainActor (Double) async -> Void)?
    let perform: (String, WidgetActionContext) -> Void

    func makeNSView(context: Context) -> WidgetActionView {
        let view = WidgetActionView(actions: actions, display: display, perform: perform)
        (view.volume, view.setVolume) = (volume, setVolume)
        return view
    }

    func updateNSView(_ nsView: WidgetActionView, context: Context) {
        nsView.actions = actions
        nsView.display = display
        nsView.perform = perform
        (nsView.volume, nsView.setVolume) = (volume, setVolume)
    }
}

final class WidgetActionView: NSView {
    var actions: WidgetActions
    var display: Int
    var perform: (String, WidgetActionContext) -> Void
    var volume: Double?
    var setVolume: (@MainActor (Double) async -> Void)?
    private var volumeScroll = VolumeScroll()
    private var nextVolume: Double?
    private var sending: Task<Void, Never>?

    init(actions: WidgetActions, display: Int, perform: @escaping (String, WidgetActionContext) -> Void) {
        self.actions = actions
        self.display = display
        self.perform = perform
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError("WidgetActionView is created programmatically.") }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard super.hitTest(point) != nil, let event = NSApp.currentEvent else { return nil }
        return command(for: event) == nil && !scrollsVolume(event) ? nil : self
    }

    override func rightMouseDown(with event: NSEvent) {
        if let command = command(for: event) {
            perform(command, WidgetActionContext(sender: "mouse.clicked", button: "right",
                                                modifiers: event.modifierFlags, display: display))
        } else {
            super.rightMouseDown(with: event)
        }
    }

    override func otherMouseDown(with event: NSEvent) {
        if let command = command(for: event) {
            perform(command, WidgetActionContext(sender: "mouse.clicked", button: "middle",
                                                modifiers: event.modifierFlags, display: display))
        } else {
            super.otherMouseDown(with: event)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if let command = command(for: event) {
            perform(command, WidgetActionContext(sender: "mouse.scrolled", modifiers: event.modifierFlags,
                                                scrollDelta: event.scrollingDeltaY, display: display))
        } else if scrollsVolume(event), let volume {
            // What a fling still sends after the fingers lift would run past where they stopped.
            guard event.momentumPhase.isEmpty else { return }
            let up = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY
            if let next = volumeScroll.move(up, precise: event.hasPreciseScrollingDeltas, from: volume, at: event.timestamp) { send(next) }
        } else {
            super.scrollWheel(with: event)
        }
    }

    /// Sets one volume at a time, and only the newest of those that arrived meanwhile, so the sound never trails a fast scroll.
    private func send(_ volume: Double) {
        nextVolume = volume
        guard sending == nil else { return }
        sending = Task { [weak self] in
            while let next = self?.nextVolume {
                self?.nextVolume = nil
                await self?.setVolume?(next)
            }
            self?.sending = nil
        }
    }

    private func scrollsVolume(_ event: NSEvent) -> Bool {
        event.type == .scrollWheel && volume != nil && actions.scrollUp == nil && actions.scrollDown == nil
    }

    private func command(for event: NSEvent) -> String? {
        switch event.type {
        case .rightMouseDown: actions.rightClick
        case .otherMouseDown where event.buttonNumber == 2: actions.middleClick
        case .scrollWheel where event.scrollingDeltaY > 0: actions.scrollUp
        case .scrollWheel where event.scrollingDeltaY < 0: actions.scrollDown
        default: nil
        }
    }
}

/// Adds up scrolling into a volume. The volume read back trails the scrolling, so a scroll goes on from where it got to
/// and starts from the read volume again after a pause.
struct VolumeScroll {
    private var volume = 0.0
    private var last = -Double.infinity

    /// The new volume after scrolling `delta` up, in points when `precise` and else in wheel steps; nil when it stays.
    mutating func move(_ delta: Double, precise: Bool, from read: Double, at time: TimeInterval) -> Double? {
        if time - last > 0.6 { volume = read }
        last = time
        let next = min(max(volume + delta * (precise ? 0.0025 : 0.02), 0), 1)
        guard next != volume else { return nil }
        volume = next
        return next
    }
}
