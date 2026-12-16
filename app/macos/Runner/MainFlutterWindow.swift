import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ImageIO
import QuartzCore
import Security
import UserNotifications

/// Custom macOS window implementing a unified 3-state floating edge drawer (left or right, draggable vertically):
/// 1. `collapsed` (10x88): Quiet minimal edge handle; click to open, drag vertically or across screen to move/flip side.
/// 2. `drag_pill` (246x46): Compact horizontal guide pill anchored at the handle's exact edge & vertical position
///    shown only during genuine file/folder/text drags.
/// 3. `expanded` (368x560): Full cross-device drawer blooming organically out from the handle/pill position.
class MainFlutterWindow: NSWindow {
  enum DrawerMode: String {
    case collapsed
    case dragPill = "drag_pill"
    case expanded
  }

  enum DockSide: String {
    case left
    case right
  }

  static let dockSideKey = "dropdrawer.dockSide"
  static let dockYRatioKey = "dropdrawer.dockYRatio"
  static let hotkeyEnabledKey = "dropdrawer.hotkeyEnabled"
  static let hotkeyKeyCodeKey = "dropdrawer.hotkeyKeyCode"
  static let hotkeyModifiersKey = "dropdrawer.hotkeyModifiers"
  static let hideInFullscreenKey = "dropdrawer.hideInFullscreen"
  static weak var sharedInstance: MainFlutterWindow?

  var channel: FlutterMethodChannel?
  /// Dart has called in, so its handler for `onOpenFiles` is in place.
  var dartListening = false
  /// Files handed over (Services) before Dart was listening.
  var pendingOpenFiles: [String] = []
  var pendingOpenTexts: [String] = []
  var dragMonitorTimer: Timer?
  var globalClickMonitor: Any?
  var eventTap: CFMachPort?
  var eventTapSource: CFRunLoopSource?
  var localHotkeyMonitor: Any?
  var globalHotkeyMonitor: Any?
  var activeHotkeyEngine: String = "local"
  var lastHotkeyFireTime: CFTimeInterval = 0
  var hotkeyRecordMonitor: Any?
  var pendingHotkeyRecordResult: FlutterResult?
  var appActiveObserver: NSObjectProtocol?
  var isHotkeyEnabled: Bool = true
  var hotkeyKeyCode: UInt32 = UInt32(kVK_ANSI_D)
  var hotkeyModifiers: UInt32 = UInt32(optionKey | shiftKey)
  var lastDragChangeCount: Int = NSPasteboard(name: .drag).changeCount
  var dragSessionActive: Bool = false
  var openedByDrag: Bool = false
  var isEdgeMode: Bool = false
  var mode: DrawerMode = .expanded
  var dockSide: DockSide = .right
  var dockYRatio: CGFloat = 0.5
  var handleTrackingDown: Bool = false
  var expandedDragOffset: NSPoint?
  var expandedMouseDown: NSPoint?
  var expandedMousePosition: NSPoint?
  var isAnimating: Bool = false
  /// Reveal animation waiting for Flutter to draw the new mode (`drawerFrameReady`).
  var pendingReveal: (mode: DrawerMode, token: Int, run: () -> Void)?
  var revealToken: Int = 0
  var isPinned: Bool = false
  var isModalOpen: Bool = false
  var isMainDrawerActive: Bool = false
  var hideInFullscreen: Bool = false
  var hiddenForFullscreen: Bool = false
  var fullscreenCheckTicks: Int = 0
  var activeTransferCount: Int = 0
  var previousApp: NSRunningApplication?
  var workspaceObserver: NSObjectProtocol?
  var spaceChangeObserver: NSObjectProtocol?
  var effectView: NSVisualEffectView?

  var currentDockSideIsLeft: Bool { dockSide == .left }
  var currentIsEdgeMode: Bool { isEdgeMode }

  let expandedSize = NSSize(width: 368, height: 560)
  let collapsedSize = NSSize(width: 10, height: 88)
  let dragPillSize = NSSize(width: 246, height: 46)

  override var canBecomeKey: Bool { true }
  override var canBecomeMain: Bool { true }

  override func performKeyEquivalent(with event: NSEvent) -> Bool {
    let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
    if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "q" {
      NSApp.terminate(nil)
      return true
    }
    if isMainDrawerActive && !isModalOpen {
      if flags == .command && event.charactersIgnoringModifiers?.lowercased() == "v" {
        channel?.invokeMethod("onPasteShortcut", arguments: nil)
        return true
      }
      if flags.isEmpty && event.keyCode == 53 && isEdgeMode && mode == .expanded {
        isPinned = false
        transitionTo(.collapsed, animated: true, restoreFocus: true)
        return true
      }
    }
    return super.performKeyEquivalent(with: event)
  }

  @objc func paste(_ sender: Any?) {
    if isMainDrawerActive && !isModalOpen {
      channel?.invokeMethod("onPasteShortcut", arguments: nil)
    }
  }

  override func sendEvent(_ event: NSEvent) {
    if event.type == .leftMouseDown && isEdgeMode && mode == .collapsed && !isAnimating {
      handleCollapsedHandleMouseDown()
      return
    }
    if isEdgeMode && mode == .expanded {
      switch event.type {
      case .leftMouseDown:
        let point = convertPoint(toScreen: event.locationInWindow)
        expandedMouseDown = point
        expandedMousePosition = point
      case .leftMouseDragged, .leftMouseUp:
        expandedMousePosition = convertPoint(toScreen: event.locationInWindow)
      default:
        break
      }
    }
    if event.type == .leftMouseDown && isEdgeMode && mode == .expanded {
      if !NSApp.isActive {
        NSApp.activate(ignoringOtherApps: true)
      }
      if !self.isKeyWindow {
        self.makeKey()
      }
    }
    super.sendEvent(event)
  }

  /// Native click-or-drag tracking for the collapsed edge handle:
  /// - Click (<= 4pt movement) expands the drawer.
  /// - Vertical drag moves the handle along the edge; horizontal drag across screen switches left/right side.
  func handleCollapsedHandleMouseDown() {
    handleTrackingDown = true
    let startMouse = NSEvent.mouseLocation
    let startOriginY = self.frame.origin.y
    var didDrag = false
    var cursorPushed = false

    self.trackEvents(
      matching: [.leftMouseDragged, .leftMouseUp],
      timeout: NSEvent.foreverDuration,
      mode: .eventTracking
    ) { [weak self] trackedEvent, stop in
      guard let self = self, let ev = trackedEvent else {
        stop.pointee = true
        return
      }
      let mouse = NSEvent.mouseLocation
      let dx = mouse.x - startMouse.x
      let dy = mouse.y - startMouse.y

      switch ev.type {
      case .leftMouseDragged:
        if !didDrag && hypot(dx, dy) > 4.0 {
          didDrag = true
          NSCursor.closedHand.push()
          cursorPushed = true
        }
        if didDrag {
          let screen = self.activeScreen().visibleFrame
          let newY = min(
            max(startOriginY + dy, screen.minY + 16),
            screen.maxY - self.collapsedSize.height - 16
          )
          // Keep glued to current edge for pure vertical slides; detach if pulled >= 32pt horizontally.
          let newX: CGFloat
          if abs(dx) >= 32.0 {
            newX = min(
              max(mouse.x - self.collapsedSize.width / 2.0, screen.minX),
              screen.maxX - self.collapsedSize.width
            )
          } else {
            newX = (self.dockSide == .left)
              ? screen.minX
              : (screen.maxX - self.collapsedSize.width)
          }
          self.setFrameOrigin(NSPoint(x: newX, y: newY))
        }

      case .leftMouseUp:
        stop.pointee = true
        if cursorPushed {
          NSCursor.pop()
        }
        self.handleTrackingDown = false

        if didDrag {
          let screen = self.activeScreen().visibleFrame
          let newSide: DockSide = (mouse.x < screen.midX) ? .left : .right
          let centerY = min(
            max(self.frame.midY, screen.minY + self.collapsedSize.height / 2.0 + 16),
            screen.maxY - self.collapsedSize.height / 2.0 - 16
          )
          let newRatio = min(
            max((centerY - screen.minY) / max(screen.height, 1.0), 0.06),
            0.94
          )
          self.dockSide = newSide
          self.dockYRatio = newRatio
          self.saveDockPreferences()
          self.notifyDrawerState()

          let snapped = self.frameFor(.collapsed, on: screen)
          NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.16
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            self.animator().setFrame(snapped, display: true)
          }
        } else {
          self.openedByDrag = false
          self.transitionTo(.expanded, animated: true, activateFocus: true)
        }

      default:
        break
      }
    }
    self.handleTrackingDown = false
  }

  func saveDockPreferences() {
    UserDefaults.standard.set(dockSide.rawValue, forKey: Self.dockSideKey)
    UserDefaults.standard.set(Double(dockYRatio), forKey: Self.dockYRatioKey)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    flutterViewController.backgroundColor = .clear

    self.contentViewController = flutterViewController
    flutterViewController.view.wantsLayer = true

    let container = NSVisualEffectView(frame: flutterViewController.view.bounds)
    container.autoresizingMask = [.width, .height]
    container.appearance = NSAppearance(named: .darkAqua)
    container.material = .hudWindow
    container.blendingMode = .behindWindow
    container.state = .active
    container.wantsLayer = true
    container.layer?.cornerRadius = 14
    container.layer?.masksToBounds = true
    flutterViewController.view.addSubview(container, positioned: .below, relativeTo: nil)
    self.effectView = container

    if let savedSide = UserDefaults.standard.string(forKey: Self.dockSideKey),
       let parsed = DockSide(rawValue: savedSide) {
      self.dockSide = parsed
    }
    if let savedRatio = UserDefaults.standard.object(forKey: Self.dockYRatioKey) as? Double {
      self.dockYRatio = CGFloat(min(max(savedRatio, 0.06), 0.94))
    }
    if UserDefaults.standard.object(forKey: Self.hotkeyEnabledKey) != nil {
      self.isHotkeyEnabled = UserDefaults.standard.bool(forKey: Self.hotkeyEnabledKey)
    }
    if UserDefaults.standard.object(forKey: Self.hotkeyKeyCodeKey) != nil {
      self.hotkeyKeyCode = UInt32(UserDefaults.standard.integer(forKey: Self.hotkeyKeyCodeKey))
    }
    if UserDefaults.standard.object(forKey: Self.hotkeyModifiersKey) != nil {
      self.hotkeyModifiers = UInt32(UserDefaults.standard.integer(forKey: Self.hotkeyModifiersKey))
    }
    self.hideInFullscreen = UserDefaults.standard.bool(forKey: Self.hideInFullscreenKey)

    self.appearance = NSAppearance(named: .darkAqua)
    self.title = "DropDrawer"
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    self.styleMask.insert(.fullSizeContentView)
    self.backgroundColor = .clear
    self.isOpaque = false
    self.hasShadow = true
    self.minSize = NSSize(width: 360, height: 460)

    let screen = activeScreen().visibleFrame
    let defaults = UserDefaults.standard
    let hasSavedSession = defaults.string(forKey: "flutter.secure_session_key")?.hasPrefix("session-") == true
      || !(defaults.string(forKey: "flutter.auth_token")?.isEmpty ?? true)
    AppDelegate.setRegularWindow(!hasSavedSession)
    if hasSavedSession {
      // Pre-place silently (alpha=0) at the docked edge and orderFrontRegardless so FlutterViewController
      // immediately boots the Dart engine without ever flashing an off-position window.
      self.styleMask = [.borderless, .fullSizeContentView]
      self.isMovableByWindowBackground = false
      self.level = .floating
      self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      self.effectView?.layer?.cornerRadius = cornerRadiusFor(.expanded)
      self.alphaValue = 0.0
      self.setFrame(frameFor(.expanded, on: screen), display: true, animate: false)
      self.orderFrontRegardless()

      // Safety net: if Flutter takes unexpectedly long, ensure the window becomes visible.
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) { [weak self] in
        guard let self = self else { return }
        if self.alphaValue < 0.5 && !self.isAnimating && !self.hiddenForFullscreen {
          self.alphaValue = 1.0
          self.makeKeyAndOrderFront(nil)
        }
      }
    } else {
      self.isMovableByWindowBackground = true
      let initialFrame = NSRect(
        x: screen.midX - 190,
        y: screen.midY - 260,
        width: 380,
        height: 520
      )
      self.setFrame(initialFrame, display: true, animate: false)
      self.makeKeyAndOrderFront(nil)
    }

    Self.sharedInstance = self
    startLocalHotkeyFallbackMonitor()
    installGlobalHotkeyEngine()
    appActiveObserver = NotificationCenter.default.addObserver(
      forName: NSApplication.didBecomeActiveNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.refreshHotkeyPermissionAndEngine()
    }

    RegisterGeneratedPlugins(registry: flutterViewController)
    setupMethodChannel(controller: flutterViewController)
    startPreviousAppTracker()
    startGlobalOutsideClickMonitor()
    startDragMonitor()

    super.awakeFromNib()
  }

  func startPreviousAppTracker() {
    let myPid = ProcessInfo.processInfo.processIdentifier
    if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPid {
      self.previousApp = front
    }
    workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification,
      object: nil,
      queue: .main
    ) { [weak self] note in
      guard let self = self else { return }
      if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
         app.processIdentifier != myPid {
        self.previousApp = app
      }
      self.syncFullscreenVisibility()
    }
    spaceChangeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.activeSpaceDidChangeNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      self?.syncFullscreenVisibility()
    }
  }

  func startGlobalOutsideClickMonitor() {
    globalClickMonitor = NSEvent.addGlobalMonitorForEvents(
      matching: [.leftMouseDown, .rightMouseDown]
    ) { [weak self] _ in
      guard let self = self else { return }
      guard self.isEdgeMode, self.mode == .expanded, !self.isPinned, !self.isAnimating,
            self.expandedDragOffset == nil else { return }
      if self.isModalOpen || self.hasBlockingModalPanel() { return }

      let mouse = NSEvent.mouseLocation
      if !self.frame.contains(mouse) {
        self.transitionTo(.collapsed, animated: true, restoreFocus: false)
      }
    }
  }

  func capturePreviousAppIfNeeded() {
    let myPid = ProcessInfo.processInfo.processIdentifier
    if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != myPid {
      self.previousApp = front
    }
  }

  func restorePreviousAppFocus() {
    if self.isKeyWindow {
      self.resignKey()
    }
    if NSApp.isActive, let prev = previousApp, !prev.isTerminated {
      prev.activate(options: [])
    }
  }

  func activeScreen(at point: NSPoint? = nil) -> NSScreen {
    let mouse = point ?? NSEvent.mouseLocation
    if let hit = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
      return hit
    }
    return NSScreen.screens.first ?? NSScreen.main!
  }

  func dragExpandedDrawer(_ phase: String) {
    guard isEdgeMode, mode == .expanded, !isAnimating, !isModalOpen else {
      expandedDragOffset = nil
      return
    }
    let mouse = expandedMousePosition ?? NSEvent.mouseLocation
    if phase == "start" {
      let start = expandedMouseDown ?? mouse
      expandedDragOffset = NSPoint(x: start.x - frame.minX, y: start.y - frame.minY)
      openedByDrag = false
      return
    }
    guard let offset = expandedDragOffset else { return }
    if phase == "update" || phase == "end" {
      let area = activeScreen(at: mouse).visibleFrame
      let x = min(max(mouse.x - offset.x, area.minX), max(area.minX, area.maxX - frame.width))
      let y = min(max(mouse.y - offset.y, area.minY), area.maxY - frame.height)
      setFrameOrigin(NSPoint(x: x, y: y))
    }
    if phase == "end" {
      expandedDragOffset = nil
      let area = (screen ?? activeScreen(at: mouse)).visibleFrame
      dockSide = frame.midX < area.midX ? .left : .right
      dockYRatio = min(max((frame.midY - area.minY) / area.height, 0.06), 0.94)
      saveDockPreferences()
      notifyDrawerState()
    }
  }

  func clampedOriginY(height: CGFloat, margin: CGFloat, in screen: NSRect) -> CGFloat {
    let desired = screen.minY + (screen.height * dockYRatio) - (height / 2.0)
    let minY = screen.minY + margin
    let maxY = max(minY, screen.maxY - height - margin)
    return min(max(desired, minY), maxY)
  }

  /// All three states are anchored to the user's chosen dockSide (left/right) and dockYRatio.
  func frameFor(_ targetMode: DrawerMode, on screen: NSRect) -> NSRect {
    switch targetMode {
    case .collapsed:
      let x = (dockSide == .left) ? screen.minX : (screen.maxX - collapsedSize.width)
      return NSRect(
        x: x,
        y: clampedOriginY(height: collapsedSize.height, margin: 16, in: screen),
        width: collapsedSize.width,
        height: collapsedSize.height
      )
    case .dragPill:
      let x = (dockSide == .left)
        ? (screen.minX + 14)
        : (screen.maxX - dragPillSize.width - 14)
      return NSRect(
        x: x,
        y: clampedOriginY(height: dragPillSize.height, margin: 16, in: screen),
        width: dragPillSize.width,
        height: dragPillSize.height
      )
    case .expanded:
      let x = (dockSide == .left)
        ? (screen.minX + 12)
        : (screen.maxX - expandedSize.width - 12)
      return NSRect(
        x: x,
        y: clampedOriginY(height: expandedSize.height, margin: 12, in: screen),
        width: expandedSize.width,
        height: expandedSize.height
      )
    }
  }

  func setDockSide(_ side: DockSide) {
    dockSide = side
    saveDockPreferences()
    notifyDrawerState()
    if isEdgeMode && !isAnimating {
      let screen = activeScreen().visibleFrame
      let target = frameFor(mode, on: screen)
      NSAnimationContext.runAnimationGroup { ctx in
        ctx.duration = 0.18
        ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
        self.animator().setFrame(target, display: true)
      }
    }
  }

  func toggleDockSide() {
    setDockSide(dockSide == .right ? .left : .right)
  }

  func cornerRadiusFor(_ targetMode: DrawerMode) -> CGFloat {
    switch targetMode {
    case .collapsed: return 5
    case .dragPill: return 13
    case .expanded: return 16
    }
  }

  func applyEdgeDrawerMode(enabled: Bool) {
    let leavingEdge = isEdgeMode && !enabled
    expandedDragOffset = nil
    isEdgeMode = enabled
    AppDelegate.setRegularWindow(!enabled)
    isAnimating = false
    openedByDrag = false
    hiddenForFullscreen = false
    self.contentView?.layer?.removeAllAnimations()
    self.contentView?.layer?.transform = CATransform3DIdentity
    self.alphaValue = 1.0

    if enabled {
      self.styleMask = [.borderless, .fullSizeContentView]
      self.isMovableByWindowBackground = false
      self.level = .floating
      self.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
      self.hasShadow = true
      self.isPinned = false
      self.mode = .expanded
      self.effectView?.layer?.cornerRadius = cornerRadiusFor(.expanded)

      let screen = activeScreen().visibleFrame
      self.setFrame(frameFor(.expanded, on: screen), display: true, animate: false)
      self.makeKeyAndOrderFront(nil)
      notifyDrawerState()
    } else {
      self.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
      self.titlebarAppearsTransparent = true
      self.titleVisibility = .hidden
      self.isMovableByWindowBackground = true
      self.level = .normal
      self.collectionBehavior = [.managed]
      self.hasShadow = true
      self.mode = .expanded
      self.minSize = NSSize(width: 360, height: 460)
      self.effectView?.layer?.cornerRadius = 14
      let screen = activeScreen().visibleFrame
      let frame = NSRect(
        x: screen.midX - 190,
        y: screen.midY - 260,
        width: 380,
        height: 520
      )
      self.setFrame(frame, display: true, animate: false)
      if leavingEdge {
        showRegularWindow()
      } else {
        self.makeKeyAndOrderFront(nil)
      }
      notifyDrawerState()
    }
  }

  override func close() {
    // Keep the Flutter engine and the pending browser authorization alive.
    if !isEdgeMode {
      orderOut(nil)
    } else {
      super.close()
    }
  }

  func showRegularWindow() {
    NSApp.unhide(nil)
    NSApp.activate(ignoringOtherApps: true)
    if isMiniaturized { deminiaturize(nil) }
    makeKeyAndOrderFront(nil)
  }

  func toggleEdgeDrawer() {
    if AppDelegate.loginVisible {
      showRegularWindow()
      return
    }
    NSLog("[DropDrawer] toggleEdgeDrawer isEdgeMode=%d mode=%@ isVisible=%d", isEdgeMode ? 1 : 0, mode.rawValue, self.isVisible ? 1 : 0)
    if !isEdgeMode {
      if self.isVisible && NSApp.isActive {
        self.orderOut(nil)
        restorePreviousAppFocus()
      } else {
        capturePreviousAppIfNeeded()
        showRegularWindow()
      }
      return
    }
    if mode == .expanded {
      isPinned = false
      openedByDrag = false
      transitionTo(.collapsed, animated: true, restoreFocus: true)
    } else {
      openedByDrag = false
      transitionTo(.expanded, animated: true, activateFocus: true)
    }
  }

  /// Opens the drawer (or the window) without closing it when it's open:
  /// a notification click and the Shortcuts action.
  func revealDrawer() {
    if AppDelegate.loginVisible || !isEdgeMode {
      showRegularWindow()
    } else if mode != .expanded {
      openedByDrag = false
      transitionTo(.expanded, animated: true, activateFocus: true)
    } else {
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  /// Files from the Services menu ("Add to DropDrawer") go into the drawer.
  func openFiles(_ paths: [String]) {
    guard !paths.isEmpty else { return }
    guard dartListening, let channel else {
      pendingOpenFiles.append(contentsOf: paths)
      return
    }
    channel.invokeMethod("onOpenFiles", arguments: paths)
    revealDrawer()
  }

  /// Text from the Shortcuts action goes into the drawer as a text item.
  func openText(_ text: String) {
    guard !text.isEmpty else { return }
    guard dartListening, let channel else {
      pendingOpenTexts.append(text)
      return
    }
    channel.invokeMethod("onOpenText", arguments: text)
    revealDrawer()
  }

  func notifyDrawerState() {
    channel?.invokeMethod("onDrawerStateChanged", arguments: [
      "edgeMode": isEdgeMode,
      "expanded": mode == .expanded,
      "pinned": isPinned,
      "mode": mode.rawValue,
      "dockSide": dockSide.rawValue,
      "hotkeyEnabled": isHotkeyEnabled,
      "hotkeyLabel": formatHotkeyDisplay(
        keyCode: hotkeyKeyCode,
        modifiers: hotkeyModifiers
      ),
      "hasGlobalHotkeyPermission": hasGlobalHotkeyPermission(),
      "hotkeyEngine": activeHotkeyEngine,
      "launchAtLogin": isLaunchAtLoginEnabled(),
      "showDockIcon": AppDelegate.isDockIconShown,
      "hideInFullscreen": hideInFullscreen,
    ])
  }


  deinit {
    stopHotkeyRecording(cancelled: true)
    teardownGlobalHotkeyEngine()
    if let obs = appActiveObserver {
      NotificationCenter.default.removeObserver(obs)
    }
    if let mon = localHotkeyMonitor {
      NSEvent.removeMonitor(mon)
      localHotkeyMonitor = nil
    }
    dragMonitorTimer?.invalidate()
    if let obs = workspaceObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
    }
    if let obs = spaceChangeObserver {
      NSWorkspace.shared.notificationCenter.removeObserver(obs)
    }
    if let mon = globalClickMonitor {
      NSEvent.removeMonitor(mon)
    }
  }
}

/// Menu, panel and alert titles in the app's UI language, sent by Flutter
/// (`DrawerWindowService.setNativeStrings`). The Chinese fallbacks cover the
/// moment before the first Flutter frame.
enum NativeStrings {
  static var table: [String: String] = [:]

  static func text(_ key: String, _ fallback: String) -> String {
    table[key] ?? fallback
  }
}
