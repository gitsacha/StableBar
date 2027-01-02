import SwiftUI

/// The bar between its widgets, where a click opens the row of the screen's first Menu bar items widget under the pointer,
/// and closes any popup that's open.
struct EmptyBarClick: NSViewRepresentable {
    let widget: WidgetConfiguration
    let defaults: WidgetStyle
    let screen: ScreenKind
    let store: BarStore

    func makeNSView(context: Context) -> EmptyBarClickView { EmptyBarClickView() }

    func updateNSView(_ view: EmptyBarClickView, context: Context) {
        view.click = { [weak store] event, anchor in
            guard let store, store.barEditing.allowsWidgetActions, !store.popup.closed(by: event) else { return }
            store.toggleMenuBarItemsRow(of: widget, defaults: defaults, on: screen, anchor: anchor)
        }
    }
}

final class EmptyBarClickView: NSView {
    var click: (NSEvent, NSView) -> Void = { _, _ in }
    /// Where the pointer clicked, for the row to open under.
    private let anchor = NSView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        addSubview(anchor)
    }

    required init?(coder: NSCoder) { fatalError("EmptyBarClickView is created programmatically.") }

    // Only a left mouse-down stops here; every other event goes on to the SwiftUI view beneath, such as for the bar's menu.
    override func hitTest(_ point: NSPoint) -> NSView? {
        if let event = NSApp?.currentEvent, event.type != .leftMouseDown { return nil }
        return super.hitTest(point) == nil ? nil : self
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        let x = convert(event.locationInWindow, from: nil).x
        anchor.frame = NSRect(x: x - 12, y: 0, width: 24, height: bounds.height)
        click(event, anchor)
    }
}

extension BarStore {
    /// Opens or closes the row that lists the macOS menu bar's items for `widget`, without those it draws on the bar.
    func toggleMenuBarItemsRow(of widget: WidgetConfiguration, defaults: WidgetStyle, on screen: ScreenKind, anchor: NSView) {
        guard case let .menuBarItems(_, _, _, _, hidden, columns, _) = widget.content, !popup.toggleIfOpen(widget.id, anchor: anchor) else { return }
        let leftOut = (widget.drawsMenuBarItems ? widget.shownMenuBarItems.references : []) + hidden.references
        Task {
            guard let row = await appMenu.menuBarItemsPopup(leavingOut: leftOut, order: { widgetScripts.rowOrder(of: widget.id, on: screen) ?? [] },
                                                             columns: columns, display: widget.menuBarItemDisplay) else { return }
            popup.toggle(row, widget: widget, defaults: defaults, store: self, anchor: anchor)
        }
    }
}
