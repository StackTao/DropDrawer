import Cocoa
import FlutterMacOS
import UserNotifications

@main
class AppDelegate: FlutterAppDelegate, NSMenuDelegate {
  private static let showDockIconKey = "dropdrawer.showDockIcon"
  static var allowImmediateTerminate = false
  private var statusItem: NSStatusItem?
  private var statusMenu: NSMenu?

  private(set) static var loginVisible = false
  // During startup the window is pre-positioned before Flutter reports its mode.
  private static var regularWindow = false

  static func setRegularWindow(_ regular: Bool) {
    regularWindow = regular
    updateActivationPolicy()
  }

  static func setLoginVisible(_ visible: Bool) {
    loginVisible = visible
    updateActivationPolicy()
  }

  private static func updateActivationPolicy() {
    let policy: NSApplication.ActivationPolicy =
      loginVisible || regularWindow || isDockIconShown ? .regular : .accessory
    if NSApp.activationPolicy() != policy {
      NSApp.setActivationPolicy(policy)
    }
  }

  static var isDockIconShown: Bool {
    UserDefaults.standard.bool(forKey: showDockIconKey)
  }

  static func setDockIconShown(_ shown: Bool) {
    UserDefaults.standard.set(shown, forKey: showDockIconKey)
    updateActivationPolicy()
    if shown {
      NSApp.activate(ignoringOtherApps: true)
    }
  }

  override func applicationDidFinishLaunching(_ notification: Notification) {
    Self.updateActivationPolicy()
    super.applicationDidFinishLaunching(notification)
    setupStatusBarItem()
    NSApp.servicesProvider = self
    NSUpdateDynamicServices()
    UNUserNotificationCenter.current().delegate = self
    DispatchQueue.main.async {
      MainFlutterWindow.sharedInstance?.ensureGlobalHotkeyRegistered()
    }
  }

  /// The "Add to DropDrawer" service (NSServices in Info.plist): Finder and
  /// other apps send the selected files here.
  @objc func addToDrawer(
    _ pboard: NSPasteboard,
    userData: String?,
    error: AutoreleasingUnsafeMutablePointer<NSString?>
  ) {
    let urls = pboard.readObjects(
      forClasses: [NSURL.self],
      options: [.urlReadingFileURLsOnly: true]
    ) as? [URL] ?? []
    let paths = urls.map(\.path).filter { !$0.isEmpty }
    guard !paths.isEmpty else {
      error.pointee = "No files" as NSString
      return
    }
    let window = MainFlutterWindow.sharedInstance
      ?? NSApp.windows.compactMap { $0 as? MainFlutterWindow }.first
    window?.openFiles(paths)
  }

  private func setupStatusBarItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.autosaveName = "DropDrawerStatusItem"
    item.isVisible = true
    if let button = item.button {
      let icon = NSImage(named: "StatusIcon")
      icon?.isTemplate = true
      icon?.accessibilityDescription = "DropDrawer"
      button.image = icon
      button.toolTip = "DropDrawer"
    }

    let menu = NSMenu()
    menu.delegate = self
    item.menu = menu
    self.statusMenu = menu
    self.statusItem = item
  }

  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.removeAllItems()
    let win = MainFlutterWindow.sharedInstance
    let isEdge = win?.currentIsEdgeMode ?? true
    let isLeft = win?.currentDockSideIsLeft ?? false

    let toggleItem = NSMenuItem(
      title: Self.loginVisible
        ? NativeStrings.text("showLoginWindow", "打开登录窗口")
        : NativeStrings.text("trayToggle", "展开 / 收起"),
      action: #selector(toggleDrawer),
      keyEquivalent: ""
    )
    toggleItem.target = self
    menu.addItem(toggleItem)

    let modeItem = NSMenuItem(
      title: isEdge ? NativeStrings.text("trayRegularWindow", "常规窗口") : NativeStrings.text("trayEdgeDrawer", "边缘抽屉"),
      action: #selector(toggleWindowMode),
      keyEquivalent: ""
    )
    modeItem.target = self
    if !Self.loginVisible { menu.addItem(modeItem) }

    let sideItem = NSMenuItem(
      title: isLeft ? NativeStrings.text("dockRight", "停靠右侧") : NativeStrings.text("dockLeft", "停靠左侧"),
      action: #selector(toggleDockSide),
      keyEquivalent: ""
    )
    sideItem.target = self
    if !Self.loginVisible { menu.addItem(sideItem) }

    menu.addItem(NSMenuItem.separator())

    let quitItem = NSMenuItem(
      title: NativeStrings.text("quit", "退出应用"),
      action: #selector(quitApp),
      keyEquivalent: "q"
    )
    quitItem.target = self
    menu.addItem(quitItem)
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    guard let window = MainFlutterWindow.sharedInstance, !window.currentIsEdgeMode else { return true }
    window.showRegularWindow()
    return false
  }

  @objc private func toggleDrawer() {
    MainFlutterWindow.sharedInstance?.toggleEdgeDrawer()
  }

  @objc private func toggleWindowMode() {
    if let win = MainFlutterWindow.sharedInstance {
      win.applyEdgeDrawerMode(enabled: !win.currentIsEdgeMode)
    }
  }

  @objc private func toggleDockSide() {
    MainFlutterWindow.sharedInstance?.toggleDockSide()
  }

  @objc private func quitApp() {
    NSApp.terminate(nil)
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    if Self.allowImmediateTerminate {
      return .terminateNow
    }
    let activeCount = MainFlutterWindow.sharedInstance?.activeTransferCount ?? 0
    if activeCount <= 0 {
      return .terminateNow
    }
    let alert = NSAlert()
    alert.alertStyle = .warning
    alert.messageText = NativeStrings.text("quitActiveTitle", "还有 {count} 项传输正在进行")
      .replacingOccurrences(of: "{count}", with: String(activeCount))
    alert.informativeText = NativeStrings.text(
      "quitActiveMessage",
      "退出软件会中断当前传输，下次打开软件时未完成的云盘上传会自动续传。是否仍要退出？"
    )
    alert.addButton(withTitle: NativeStrings.text("quitKeepRunning", "后台继续"))
    alert.addButton(withTitle: NativeStrings.text("quitAnyway", "仍要退出"))
    let response = alert.runModal()
    if response == .alertSecondButtonReturn {
      return .terminateNow
    }
    return .terminateCancel
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}

/// Clicking one of DropDrawer's notifications (new item, delivery, clipboard)
/// opens the drawer, as on Windows.
extension AppDelegate: UNUserNotificationCenterDelegate {
  func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    DispatchQueue.main.async {
      MainFlutterWindow.sharedInstance?.revealDrawer()
      if let id = response.notification.request.content.userInfo["itemId"] as? String {
        MainFlutterWindow.sharedInstance?.channel?.invokeMethod("onNotificationClicked", arguments: id)
      }
      completionHandler()
    }
  }
}
