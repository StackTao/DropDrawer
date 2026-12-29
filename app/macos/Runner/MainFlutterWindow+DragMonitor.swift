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

  func edgeCollectionBehavior() -> NSWindow.CollectionBehavior {
    // Fullscreen hiding applies to the idle handle, not an active drop target.
    if hideInFullscreen && mode == .collapsed {
      return [.canJoinAllSpaces]
    }
    return [.canJoinAllSpaces, .fullScreenAuxiliary]
  }

  func setHideInFullscreen(_ enabled: Bool) {
    hideInFullscreen = enabled
    UserDefaults.standard.set(enabled, forKey: Self.hideInFullscreenKey)
    syncFullscreenVisibility()
    notifyDrawerState()
  }

  /// True when another application is running fullscreen (exclusive captured
  /// display or borderless window covering the full screen) on the drawer's screen.
  /// Native macOS Fullscreen Spaces are additionally handled by omitting
  /// `.fullScreenAuxiliary` from `collectionBehavior`.
  func isFullscreenAppOnDrawerScreen() -> Bool {
    guard isEdgeMode, hideInFullscreen else { return false }
    let targetScreen = self.screen ?? activeScreen()
    guard let frontApp = NSWorkspace.shared.frontmostApplication else { return false }
    let myPid = ProcessInfo.processInfo.processIdentifier
    if frontApp.processIdentifier == myPid { return false }
    let ignoredBundles: Set<String> = [
      "com.apple.dock",
      "com.apple.WindowManager",
      "com.apple.Spotlight",
      "com.apple.notificationcenterui",
    ]
    if let bundleId = frontApp.bundleIdentifier, ignoredBundles.contains(bundleId) {
      return false
    }
    guard let windowList = CGWindowListCopyWindowInfo(
      [.optionOnScreenOnly, .excludeDesktopElements],
      kCGNullWindowID
    ) as? [[String: Any]] else {
      return false
    }

    let primaryHeight = NSScreen.screens.first?.frame.height ?? targetScreen.frame.height
    let screenRect = CGRect(
      x: targetScreen.frame.minX,
      y: primaryHeight - targetScreen.frame.maxY,
      width: targetScreen.frame.width,
      height: targetScreen.frame.height
    )
    let notchHeight: CGFloat
    if #available(macOS 12.0, *) {
      notchHeight = targetScreen.safeAreaInsets.top
    } else {
      notchHeight = 0
    }
    let menuBarLayer = Int(CGWindowLevelForKey(.mainMenuWindow))
    var hasMenuBarOnScreen = false
    var frontCoversBelowNotch = false

    for info in windowList {
      let alpha = info[kCGWindowAlpha as String] as? Double ?? 0
      if alpha <= 0 { continue }
      let layer = info[kCGWindowLayer as String] as? Int ?? 0
      guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
            let rect = CGRect(dictionaryRepresentation: boundsDict) else {
        continue
      }
      if layer == menuBarLayer,
         rect.width > 100,
         rect.minX >= screenRect.minX - 2,
         rect.maxX <= screenRect.maxX + 2,
         abs(rect.minY - screenRect.minY) <= 4 {
        hasMenuBarOnScreen = true
      }
      let ownerPid = info[kCGWindowOwnerPID as String] as? pid_t ?? 0
      if ownerPid != frontApp.processIdentifier || layer < 0 { continue }
      if rect.width >= screenRect.width - 2 &&
          rect.height >= screenRect.height - 2 &&
          abs(rect.minX - screenRect.minX) <= 2 &&
          abs(rect.minY - screenRect.minY) <= 2 {
        return true
      }
      if notchHeight > 0 &&
          rect.width >= screenRect.width - 2 &&
          rect.height >= screenRect.height - notchHeight - 2 &&
          abs(rect.minX - screenRect.minX) <= 2 &&
          rect.minY <= screenRect.minY + notchHeight + 2 &&
          rect.maxY >= screenRect.maxY - 2 {
        frontCoversBelowNotch = true
      }
    }
    return frontCoversBelowNotch && !hasMenuBarOnScreen
  }

  func syncFullscreenVisibility() {
    guard isEdgeMode else {
      hiddenForFullscreen = false
      return
    }
    let desiredBehavior = edgeCollectionBehavior()
    if self.collectionBehavior != desiredBehavior {
      self.collectionBehavior = desiredBehavior
    }
    let shouldHide = hideInFullscreen &&
      mode == .collapsed &&
      !isAnimating &&
      !handleTrackingDown &&
      isFullscreenAppOnDrawerScreen()
    if shouldHide {
      if !hiddenForFullscreen {
        hiddenForFullscreen = true
        self.orderOut(nil)
      }
    } else if hiddenForFullscreen {
      hiddenForFullscreen = false
      if mode == .collapsed && !isAnimating {
        self.orderFrontRegardless()
      }
    }
  }

  func tickDragMonitor() {
    guard isEdgeMode, !isAnimating, !handleTrackingDown, expandedDragOffset == nil else { return }
    if isModalOpen || hasBlockingModalPanel() { return }

    let mouse = NSEvent.mouseLocation
    let leftPressed = (NSEvent.pressedMouseButtons & 1) != 0

    let dragPb = NSPasteboard(name: .drag)
    let currentChange = dragPb.changeCount
    if currentChange != lastDragChangeCount {
      lastDragChangeCount = currentChange
      if leftPressed {
        let hasFiles = dragPb.canReadObject(
          forClasses: [NSURL.self],
          options: [.urlReadingFileURLsOnly: true]
        )
        if hasFiles || dragPb.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false {
          dragSessionActive = true
        }
      }
    }
    if !leftPressed {
      dragSessionActive = false
    }

    let screen = activeScreen(at: mouse).visibleFrame
    updateDragPresentation(at: mouse, on: screen, dragging: dragSessionActive)
  }

  func updateDragPresentation(at mouse: NSPoint, on screen: NSRect, dragging: Bool) {
    // Test both axes. Vertically stacked screens can share the same dock edge.
    let crossedScreen = !screen.contains(NSPoint(x: frame.midX, y: frame.midY))
    switch mode {
    case .collapsed:
      if dragging {
        transitionTo(.dragPill, on: screen, animated: true)
        return
      }
      let expected = frameFor(.collapsed, on: screen)
      if crossedScreen || abs(frame.minX - expected.minX) > 40 {
        setFrame(expected, display: true, animate: false)
      }
      fullscreenCheckTicks += 1
      if crossedScreen || fullscreenCheckTicks >= 5 {
        fullscreenCheckTicks = 0
        syncFullscreenVisibility()
      }

    case .dragPill:
      if !dragging {
        transitionTo(.collapsed, on: screen, animated: true)
        return
      }
      if crossedScreen {
        setFrame(frameFor(.dragPill, on: screen), display: true, animate: false)
      }
      let triggerRect = self.frame.insetBy(dx: -48, dy: -60)
      if triggerRect.contains(mouse) {
        openedByDrag = true
        transitionTo(.expanded, on: screen, animated: true, activateFocus: false)
      }

    case .expanded:
      guard openedByDrag else { return }
      if !dragging {
        openedByDrag = false
        if !isPinned && !frame.insetBy(dx: -20, dy: -20).contains(mouse) {
          transitionTo(.collapsed, on: screen, animated: true, restoreFocus: false)
        }
      } else if crossedScreen && !isPinned {
        openedByDrag = false
        transitionTo(.dragPill, on: screen, animated: true)
      }
    }
  }
}
