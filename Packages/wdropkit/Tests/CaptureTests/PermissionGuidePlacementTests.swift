import CoreGraphics
import Testing

@testable import Capture

struct PermissionGuidePlacementTests {
    private let visibleFrame = CGRect(x: 0, y: 80, width: 1_440, height: 780)
    private let size = CGSize(width: 400, height: 90)

    @Test func convertsWindowServerCoordinates() {
        let frame = PermissionGuidePlacement.appKitFrame(
            fromWindowServer: CGRect(x: 100, y: 50, width: 700, height: 600), primaryScreenHeight: 900)
        #expect(frame == CGRect(x: 100, y: 250, width: 700, height: 600))
    }

    @Test func sitsCenteredBelowWindow() {
        let window = CGRect(x: 300, y: 300, width: 700, height: 500)
        let card = PermissionGuidePlacement.cardFrame(size: size, below: window, in: visibleFrame)
        #expect(card == CGRect(x: 450, y: 202, width: 400, height: 90))
    }

    /// 下方放不下时压在窗口底部，不能掉到 Dock 下面。
    @Test func staysAboveDockWhenWindowIsLow() {
        let window = CGRect(x: 300, y: 100, width: 700, height: 700)
        let card = PermissionGuidePlacement.cardFrame(size: size, below: window, in: visibleFrame)
        #expect(card.minY == visibleFrame.minY + 8)
    }

    /// 窗口被拖到屏幕边缘时，卡片仍然完整显示，图标能拖到。
    @Test(arguments: [-500.0, 1_300.0])
    func staysOnScreenWhenWindowIsAtEdge(windowX: Double) {
        let window = CGRect(x: windowX, y: 300, width: 700, height: 500)
        let card = PermissionGuidePlacement.cardFrame(size: size, below: window, in: visibleFrame)
        #expect(visibleFrame.contains(card))
    }

    /// 副屏在主屏幕左边时坐标是负数。
    @Test func supportsScreenWithNegativeOrigin() {
        let screen = CGRect(x: -1_920, y: 0, width: 1_920, height: 1_080)
        let window = CGRect(x: -1_500, y: 400, width: 700, height: 500)
        let card = PermissionGuidePlacement.cardFrame(size: size, below: window, in: screen)
        #expect(card == CGRect(x: -1_350, y: 302, width: 400, height: 90))
    }
}
