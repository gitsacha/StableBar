import AppKit

/// An empty item at the right of the hidden macOS menu bar. An app opens its item's menu under the item itself, and no
/// other app can move an open menu, so StableBar moves the item instead: the wider this one, the further left the others.
@MainActor
final class MenuBarSpacer {
    private static let name = "StableBarSpacer"
    /// What macOS adds around an item's length.
    private static let padding: CGFloat = 16
    /// A smaller shift isn't worth moving the menu bar's items for.
    static let least: CGFloat = 24

    /// How far left of the overflow button's right edge the notch still begins: an icon that near can't have an item under it.
    nonisolated static let notchReach: CGFloat = 200

    private var item: NSStatusItem?
    /// How far the other items move left.
    var shift: CGFloat = 0 {
        didSet {
            guard shift != oldValue else { return }
            guard shift > 0 else {
                item.map(NSStatusBar.system.removeStatusItem)
                item = nil
                return
            }
            let length = max(1, shift - Self.padding)
            guard item == nil else { return item!.length = length }
            // macOS counts it from the right edge: beside Control Center, right of every app's item. It forgets it with the item.
            UserDefaults.standard.set(100, forKey: "NSStatusItem Preferred Position \(Self.name)")
            item = NSStatusBar.system.statusItem(withLength: length)
            item!.autosaveName = Self.name
            // macOS gives an item no width until it has its button.
            _ = item!.button
        }
    }

    /// Whether an item's menu opens closer to `x` from where macOS folds it, left of the overflow button's right `edge`,
    /// than from `place`, where it is unfolded, or from about where it would unfold when it's folded, with no `place`.
    /// An unfolded item can still move left, so only one left of `x` is off.
    static func isCloserFolded(_ place: CGRect?, to x: CGFloat, edge: CGFloat) -> Bool {
        let folded = abs(edge - 20 - x)
        guard let place else { return folded < notchReach || x > edge }
        return x - place.midX > folded + least
    }

    /// How far left to move the item at `frame` so its middle is at `x`, without folding it into one of the `folded` areas.
    /// 0 when it can't get closer: it's already as far left, or macOS folds it.
    static func shift(of frame: CGRect, to x: CGFloat, folded: [CGRect]) -> CGFloat {
        guard !folded.contains(where: { $0.contains(CGPoint(x: frame.midX, y: frame.midY)) }) else { return 0 }
        let room = folded.filter { $0.minX <= frame.minX && $0.maxX <= frame.minX + 1 }.map { frame.minX - $0.maxX }.min() ?? .infinity
        let shift = min(frame.midX - x, room)
        return shift < least ? 0 : shift
    }
}

extension NSView {
    /// The middle of the view in global display coordinates, or nil outside a window. Only y differs from AppKit's.
    var globalMidX: CGFloat? { window.map { $0.convertToScreen(convert(bounds, to: nil)).midX } }
}
