import AppKit
import ApplicationServices
import Testing
@testable import StableBar

private let start = Date(timeIntervalSince1970: 1_000_000)
private func look(_ title: String = "App", _ width: Int = 30) -> RecentMenuBarItems.Look { .init(title: title, width: width) }

@Test func recentItemsComeFromClicksAndLeaveAfterAMinute() {
    var items = RecentMenuBarItems()
    items.clicked("a", at: start)
    items.clicked("b", at: start + 30)
    #expect(items.keys(at: start + 30) == ["b", "a"])
    items.clicked("a", at: start + 45)
    #expect(items.keys(at: start + 45) == ["a", "b"])
    #expect(items.keys(at: start + 95) == ["a"])
    #expect(items.keys(at: start + 110).isEmpty)
}

@Test func recentItemsNoticeChangesButNotTheFirstReading() {
    var items = RecentMenuBarItems()
    items.read(["a": look(), "b": look()], at: start)
    #expect(items.keys(at: start).isEmpty)
    items.read(["a": look("App, 2 new"), "b": look()], at: start + 5)
    #expect(items.keys(at: start + 5) == ["a"])
    items.read(["a": look("App, 2 new"), "b": look("App", 48), "c": look()], at: start + 10)
    #expect(Set(items.keys(at: start + 10)) == ["a", "b", "c"])
}

@Test func recentItemsIgnoreFoldsTimeoutsAndLayoutChanges() {
    var items = RecentMenuBarItems()
    items.read(["a": look(), "b": look(), "c": look(), "d": look()], at: start)
    items.read(["a": look("App", 0), "b": look(), "c": look(), "d": look()], at: start + 5)
    items.read(["a": look(), "c": look(), "d": look()], at: start + 10)
    items.read([:], at: start + 12)
    items.read(["a": look(), "b": look(), "c": look(), "d": look()], at: start + 15)
    items.read(["a": look("App", 40), "b": look("App", 40), "c": look("App", 40), "d": look("App", 40)], at: start + 20)
    #expect(items.keys(at: start + 20).isEmpty)
}

@Test func recentItemsNoticeAFewChangedPictures() {
    var items = RecentMenuBarItems()
    items.changed(["a"], at: start)
    items.changed(["b", "c", "d", "e"], at: start + 2)
    #expect(items.keys(at: start + 2) == ["a"])
}

@Test func anItemBackAfterAnAbsenceIsRecent() {
    var items = RecentMenuBarItems()
    items.read(["a": look(), "camera": look()], at: start)
    items.read(["a": look()], at: start + 5)
    items.read(["a": look(), "camera": look()], at: start + 60)
    #expect(items.keys(at: start + 60) == ["camera"])
    items.read(["a": look(), "camera": look()], at: start + 4000)
    #expect(items.keys(at: start + 4000).isEmpty)
}

@Test func anAppThatJustStartedIsNotRecentUntilItsItemChangesLater() {
    var items = RecentMenuBarItems()
    let new = { RecentMenuBarItems.Look(title: $0, width: 30, launched: start + 1) }
    items.read(["a": look()], at: start)
    items.read(["a": look(), "new": new("New")], at: start + 5)
    items.changed(["new"], at: start + 8)
    #expect(items.keys(at: start + 8).isEmpty)
    items.clicked("new", at: start + 10)
    #expect(items.keys(at: start + 10) == ["new"], "A click always counts")
    items.read(["a": look(), "new": new("New, recording")], at: start + 1000)
    #expect(items.keys(at: start + 1000) == ["new"])
}

@Test @MainActor func theBarShowsTheLatestItemsInMenuBarOrder() throws {
    let icon = NSImage(systemSymbolName: "circle", accessibilityDescription: nil)!
    let items = ["one", "two", "three", "four"].map {
        MenuBarItem(entry: AppMenuEntry(title: $0, element: AXUIElementCreateSystemWide(), isEnabled: true, isChecked: false, hasSubmenu: false, icon: icon),
                    bundleID: $0, appName: $0, identifier: nil)
    }
    let json = #"{"widgets":[{"id":"items","type":"menuBarItems","position":"right","recent":2,"shown":[{"app":"four"}],"hidden":[{"app":"three"}]}]}"#
    let url = FileManager.default.temporaryDirectory.appending(path: "recent-items-\(UUID().uuidString).json")
    var loader = ConfigurationLoader()
    let configuration = try loader.load(url, data: Data(json.utf8))
    let widget = try #require(configuration.widgets.first)
    #expect(configuration.showsRecentMenuBarItems)
    #expect(widget.recentMenuBarItems(["four four", "three three", "two two", "one one"], among: items).map(\.appName) == ["one", "two"])
    #expect(throws: (any Error).self) {
        var loader = ConfigurationLoader()
        _ = try loader.load(url, data: Data(json.replacing("\"recent\":2", with: "\"recent\":-1").utf8))
    }
}

@Test func whatDiffersRightAfterAnotherDisplayTakesOverIsNotAChange() {
    var items = RecentMenuBarItems()
    items.uses(1, at: start)
    items.read(["a": look(), "b": look()], at: start)
    items.changed(["a"], at: start + 1)
    #expect(items.keys(at: start + 1) == ["a"], "The first display isn't a switch")
    items.uses(2, at: start + 700)
    items.changed(["a"], at: start + 700)
    items.read(["a": look(), "b": look("App", 40)], at: start + 703)
    #expect(items.keys(at: start + 703).isEmpty)
    items.uses(2, at: start + 706)
    items.changed(["b"], at: start + 706)
    #expect(items.keys(at: start + 706) == ["b"])
    items.uses(nil, at: start + 720)
    items.uses(1, at: start + 721)
    items.clicked("a", at: start + 721)
    #expect(items.keys(at: start + 721) == ["a", "b"], "A click always counts")
}
