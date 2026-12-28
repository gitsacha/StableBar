import Foundation
import Testing
@testable import StableBar

@MainActor @Suite struct MenuBarSpacerTests {
    private let folded = CGRect(x: 0, y: 4, width: 1028, height: 24)

    @Test func anItemMovesUnderItsIcon() {
        #expect(MenuBarSpacer.shift(of: CGRect(x: 1254, y: 4, width: 24, height: 24), to: 1066, folded: [folded]) == 200)
    }

    @Test func anItemLeftOfTheNotchOpensFoldedWhenItsIconIsCloserToThat() {
        let place = CGRect(x: 511, y: 4, width: 32, height: 24)
        #expect(MenuBarSpacer.isCloserFolded(place, to: 984, edge: 952))
        // The icon is left of the notch too, beside the item or left of it.
        #expect(!MenuBarSpacer.isCloserFolded(place, to: 560, edge: 952))
        #expect(!MenuBarSpacer.isCloserFolded(place, to: 300, edge: 952))
        // Right of the notch already.
        #expect(!MenuBarSpacer.isCloserFolded(CGRect(x: 889, y: 4, width: 38, height: 24), to: 940, edge: 952))
        #expect(MenuBarSpacer.isCloserFolded(nil, to: 1200, edge: 952))
        #expect(!MenuBarSpacer.isCloserFolded(nil, to: 300, edge: 952))
    }

    @Test func anItemStopsBeforeMacOSFoldsIt() {
        #expect(MenuBarSpacer.shift(of: CGRect(x: 1114, y: 4, width: 24, height: 24), to: 980, folded: [folded]) == 86)
    }

    @Test func aFoldedItemAndOneNearItsIconStay() {
        #expect(MenuBarSpacer.shift(of: CGRect(x: 916, y: 4, width: 36, height: 24), to: 700, folded: [folded]) == 0)
        #expect(MenuBarSpacer.shift(of: CGRect(x: 1254, y: 4, width: 24, height: 24), to: 1250, folded: [folded]) == 0)
        #expect(MenuBarSpacer.shift(of: CGRect(x: 1054, y: 4, width: 24, height: 24), to: 1200, folded: []) == 0)
    }
}
