import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ImageIO
import QuartzCore
import Security
import UserNotifications

/// Shows the drag guide while another app drags files or text.
extension MainFlutterWindow {
  func startDragMonitor() {
    dragMonitorTimer?.invalidate()
    let timer = Timer(timeInterval: 0.08, repeats: true) { [weak self] _ in
      self?.tickDragMonitor()
    }
    RunLoop.main.add(timer, forMode: .common)
    dragMonitorTimer = timer
  }

  func hasBlockingModalPanel() -> Bool {
    if NSApp.modalWindow != nil { return true }
    for win in NSApp.windows where win != self && win.isVisible {
      if win is NSOpenPanel || win is NSSavePanel || win.level == .modalPanel {
        return true
      }
    }
    return false
  }

  func tickDragMonitor() {
    guard isEdgeMode, !isAnimating, !handleTrackingDown, expandedDragOffset == nil else { return }
    if isModalOpen || hasBlockingModalPanel() { return }

    let screen = activeScreen().visibleFrame
    let mouse = NSEvent.mouseLocation
    let leftPressed = (NSEvent.pressedMouseButtons & 1) != 0

    let dragPb = NSPasteboard(name: .drag)
    let currentChange = dragPb.changeCount
    let dragPbHasFiles = dragPb.canReadObject(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    )
    let dragPbHasText =
      !(dragPb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

    if currentChange != lastDragChangeCount {
      lastDragChangeCount = currentChange
      if leftPressed && (dragPbHasFiles || dragPbHasText) {
        dragSessionActive = true
      }
    }
    if !leftPressed {
      dragSessionActive = false
    }

    let isGenuineDrag = leftPressed && dragSessionActive

    switch mode {
    case .collapsed:
      let expected = frameFor(.collapsed, on: screen)
      if abs(self.frame.origin.x - expected.origin.x) > 40 {
        self.setFrame(expected, display: true, animate: false)
      }
      if isGenuineDrag {
        // Show our right-center compact horizontal guide pill at the drawer's own position.
        transitionTo(.dragPill, animated: true)
      }

    case .dragPill:
      if !isGenuineDrag {
        transitionTo(.collapsed, animated: true)
        return
      }
      // Once the drag gets close to our right-center guide pill, bloom directly into our full drawer!
      let triggerRect = self.frame.insetBy(dx: -48, dy: -60)
      if triggerRect.contains(mouse) {
        openedByDrag = true
        transitionTo(.expanded, animated: true, activateFocus: false)
      }

    case .expanded:
      // If opened by drag and user drags far away and releases outside the drawer, fold back cleanly.
      if openedByDrag && !isGenuineDrag && !isPinned {
        if !self.frame.insetBy(dx: -20, dy: -20).contains(mouse) {
          openedByDrag = false
          transitionTo(.collapsed, animated: true, restoreFocus: false)
        } else {
          // Dropped inside our drawer: stay open so user sees their item added (click outside to dismiss).
          openedByDrag = false
        }
      }
    }
  }
}
