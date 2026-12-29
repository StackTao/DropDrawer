import Cocoa
import XCTest
@testable import dropdrawer_app

private final class TestDrawer: MainFlutterWindow {
  override func orderFrontRegardless() {}
}

@MainActor
class RunnerTests: XCTestCase {
  private let primary = NSRect(x: 0, y: 0, width: 1512, height: 948)
  private let left = NSRect(x: -1920, y: -51, width: 1920, height: 1080)

  private func drawer() -> MainFlutterWindow {
    let window = TestDrawer(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: false)
    window.isHotkeyEnabled = false
    window.isEdgeMode = true
    window.mode = .collapsed
    window.setFrame(window.frameFor(.collapsed, on: primary), display: false)
    return window
  }

  func testDragGuideFollowsPointerAndExpandsOnDestination() {
    let window = drawer()
    window.updateDragPresentation(at: .zero, on: primary, dragging: true)
    XCTAssertEqual(window.mode, .dragPill)
    window.updateDragPresentation(at: NSPoint(x: -900, y: 500), on: left, dragging: true)
    let guide = window.frameFor(.dragPill, on: left)
    XCTAssertEqual(window.frame, guide)
    window.updateDragPresentation(at: NSPoint(x: guide.midX, y: guide.midY), on: left, dragging: true)
    XCTAssertEqual(window.mode, .expanded)
    XCTAssertEqual(window.frame, window.frameFor(.expanded, on: left))
    window.updateDragPresentation(at: .zero, on: primary, dragging: true)
    XCTAssertEqual(window.frame, window.frameFor(.dragPill, on: primary))
    window.updateDragPresentation(at: .zero, on: primary, dragging: false)
    XCTAssertEqual(window.mode, .collapsed)
  }

  func testVerticallyStackedScreensAndHiddenHandle() {
    let window = drawer()
    let above = primary.offsetBy(dx: 0, dy: primary.height)
    let point = NSPoint(x: above.midX, y: above.midY)
    window.updateDragPresentation(at: point, on: above, dragging: false)
    XCTAssertEqual(window.frame, window.frameFor(.collapsed, on: above))
    window.hideInFullscreen = true
    window.hiddenForFullscreen = true
    window.updateDragPresentation(at: .zero, on: primary, dragging: true)
    XCTAssertFalse(window.hiddenForFullscreen)
    XCTAssertTrue(window.collectionBehavior.contains(.fullScreenAuxiliary))
    XCTAssertEqual(window.frame, window.frameFor(.dragPill, on: primary))
    window.updateDragPresentation(at: point, on: above, dragging: true)
    XCTAssertEqual(window.frame, window.frameFor(.dragPill, on: above))
  }

  func testManuallyOpenedAndPinnedDrawersStayPut() {
    let window = drawer()
    window.transitionTo(.expanded, on: left, animated: false)
    let initial = window.frame
    window.updateDragPresentation(at: .zero, on: primary, dragging: true)
    XCTAssertEqual(window.frame, initial)
    window.openedByDrag = true
    window.isPinned = true
    window.updateDragPresentation(at: .zero, on: primary, dragging: true)
    window.updateDragPresentation(at: .zero, on: primary, dragging: false)
    XCTAssertFalse(window.openedByDrag)
    XCTAssertEqual(window.frame, initial)
  }
}
