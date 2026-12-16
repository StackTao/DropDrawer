import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ImageIO
import QuartzCore
import Security
import UserNotifications

/// The `com.dropdrawer/drawer_window` method channel: every call from Dart.
extension MainFlutterWindow {
  func setupMethodChannel(controller: FlutterViewController) {
    let ch = FlutterMethodChannel(
      name: "com.dropdrawer/drawer_window",
      binaryMessenger: controller.engine.binaryMessenger
    )
    self.channel = ch

    ch.setMethodCallHandler { [weak self] call, result in
      guard let self = self else { return }
      if !self.dartListening {
        self.dartListening = true
        if !self.pendingOpenFiles.isEmpty {
          let files = self.pendingOpenFiles
          self.pendingOpenFiles = []
          self.openFiles(files)
        }
        let texts = self.pendingOpenTexts
        self.pendingOpenTexts = []
        texts.forEach { self.openText($0) }
      }
      switch call.method {
      case "setLoginVisible":
        AppDelegate.setLoginVisible((call.arguments as? [String: Any])?["visible"] as? Bool == true)
        result(true)
      case "setEdgeDrawerMode":
        let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? true
        self.applyEdgeDrawerMode(enabled: enabled)
        result(true)
      case "expandDrawer":
        self.openedByDrag = false
        self.transitionTo(.expanded, animated: true, activateFocus: true)
        result(true)
      case "drawerFrameReady":
        let modeName = (call.arguments as? [String: Any])?["mode"] as? String
        self.flutterDrewFrame(modeName: modeName)
        result(true)
      case "collapseDrawer":
        self.isPinned = false
        self.openedByDrag = false
        self.transitionTo(.collapsed, animated: true, restoreFocus: true)
        result(true)
      case "dragExpandedDrawer":
        if let phase = call.arguments as? String {
          self.dragExpandedDrawer(phase)
        }
        result(true)
      case "setPinned":
        let pinned = (call.arguments as? [String: Any])?["pinned"] as? Bool ?? false
        self.isPinned = pinned
        self.notifyDrawerState()
        result(true)
      case "setDockSide":
        let sideStr = (call.arguments as? [String: Any])?["side"] as? String ?? "right"
        self.setDockSide(sideStr == "left" ? .left : .right)
        result(true)
      case "setModalOpen":
        let open = (call.arguments as? [String: Any])?["open"] as? Bool ?? false
        self.isModalOpen = open
        result(true)
      case "setMainDrawerActive":
        let active = (call.arguments as? [String: Any])?["active"] as? Bool ?? false
        self.isMainDrawerActive = active
        result(true)
      case "setNativeStrings":
        NativeStrings.table = (call.arguments as? [String: String]) ?? [:]
        result(true)
      case "setActiveTransferCount":
        let count = (call.arguments as? [String: Any])?["count"] as? Int ?? 0
        self.activeTransferCount = max(0, count)
        result(true)
      case "revealInFinder":
        if let path = (call.arguments as? [String: Any])?["path"] as? String {
          NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        }
        result(true)
      case "pickFiles":
        self.presentNativeFilePicker(result: result)
      case "pickDirectory":
        self.presentNativeDirectoryPicker(result: result)
      case "openDirectory":
        if let path = (call.arguments as? [String: Any])?["path"] as? String {
          try? FileManager.default.createDirectory(
            atPath: path,
            withIntermediateDirectories: true
          )
          NSWorkspace.shared.open(URL(fileURLWithPath: path))
          result(true)
        } else {
          result(false)
        }
      case "generateThumbnail":
        if let path = (call.arguments as? [String: Any])?["path"] as? String {
          result(self.generateImageThumbnailBase64(path: path))
        } else {
          result(nil)
        }
      case "getSystemSettings":
        self.refreshHotkeyPermissionAndEngine()
        result([
          "hotkeyEnabled": self.isHotkeyEnabled,
          "hotkeyLabel": self.formatHotkeyDisplay(
            keyCode: self.hotkeyKeyCode,
            modifiers: self.hotkeyModifiers
          ),
          "hasGlobalHotkeyPermission": self.hasGlobalHotkeyPermission(),
          "hotkeyEngine": self.activeHotkeyEngine,
          "launchAtLogin": self.isLaunchAtLoginEnabled(),
          "showDockIcon": AppDelegate.isDockIconShown,
          "hideInFullscreen": self.hideInFullscreen,
          "dockSide": self.dockSide.rawValue,
        ])
      case "setShowDockIcon":
        let shown = (call.arguments as? [String: Any])?["shown"] as? Bool ?? false
        AppDelegate.setDockIconShown(shown)
        self.notifyDrawerState()
        result(true)
      case "setHideInFullscreen":
        let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
        self.setHideInFullscreen(enabled)
        result(true)
      case "quitApp":
        result(true)
        DispatchQueue.main.async {
          NSApp.terminate(nil)
        }
      case "showMoreMenu":
        let args = call.arguments as? [String: Any]
        let anchorX = args?["x"] as? Double ?? 350.0
        let anchorY = args?["y"] as? Double ?? 42.0
        let username = args?["username"] as? String ?? ""
        self.presentNativeMoreMenu(
          anchorRightX: CGFloat(anchorX),
          anchorBottomY: CGFloat(anchorY),
          username: username,
          result: result
        )
      case "requestAccessibilityPermission":
        self.requestAccessibilityPermission()
        result(self.hasGlobalHotkeyPermission())
      case "requestInputMonitoringPermission":
        self.requestInputMonitoringPermission()
        result(self.hasGlobalHotkeyPermission())
      case "setHotkeyEnabled":
        let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? true
        self.setHotkeyEnabled(enabled)
        result(true)
      case "setHotkeyPreset":
        let args = call.arguments as? [String: Any]
        let keyCode = UInt32(args?["keyCode"] as? Int ?? Int(kVK_ANSI_D))
        let modNames = args?["modifiers"] as? [String] ?? []
        let mods = self.carbonModifiers(fromNames: modNames)
        let ok = self.updateHotkey(keyCode: keyCode, modifiers: mods)
        result([
          "ok": ok,
          "label": self.formatHotkeyDisplay(keyCode: self.hotkeyKeyCode, modifiers: self.hotkeyModifiers),
        ])
      case "startHotkeyRecording":
        self.startHotkeyRecording(result: result)
      case "cancelHotkeyRecording":
        self.stopHotkeyRecording(cancelled: true)
        result(true)
      case "setLaunchAtLogin":
        let enabled = (call.arguments as? [String: Any])?["enabled"] as? Bool ?? false
        result(self.setLaunchAtLogin(enabled: enabled))
      case "showNotification":
        let args = call.arguments as? [String: Any]
        self.showSystemNotification(title: args?["title"] as? String ?? "", body: args?["body"] as? String ?? "", itemId: args?["itemId"] as? String)
        result(nil)
      case "readClipboardText":
        result(self.readSyncClipboardText())
      case "readClipboard":
        result(self.readNativeClipboard())
      case "copyFileToClipboard":
        if let path = (call.arguments as? [String: Any])?["path"] as? String {
          result(self.copyNativeFilesToClipboard(paths: [path]))
        } else {
          result(false)
        }
      case "copyFilesToClipboard":
        if let paths = (call.arguments as? [String: Any])?["paths"] as? [String] {
          result(self.copyNativeFilesToClipboard(paths: paths))
        } else {
          result(false)
        }
      case "openExternalUrl":
        // Web links only, as on Windows and Android: a server-supplied
        // file:, smb: or custom-scheme URL must not launch local handlers.
        if let urlStr = (call.arguments as? [String: Any])?["url"] as? String,
           let url = URL(string: urlStr),
           let scheme = url.scheme?.lowercased(),
           scheme == "https" || scheme == "http",
           url.host?.isEmpty == false {
          result(NSWorkspace.shared.open(url))
        } else {
          result(false)
        }
      case "openUpdatePackage":
        guard let path = (call.arguments as? [String: Any])?["path"] as? String,
              path.hasSuffix(".dmg"),
              FileManager.default.fileExists(atPath: path) else {
          result("unavailable")
          return
        }
        result(NSWorkspace.shared.open(URL(fileURLWithPath: path)) ? "opened" : "unavailable")
      case "installUpdate":
        guard let path = (call.arguments as? [String: Any])?["path"] as? String else {
          result("unavailable")
          return
        }
        // Mounting and copying take a few seconds; keep the UI responsive.
        DispatchQueue.global(qos: .userInitiated).async {
          let outcome = UpdateInstaller.prepare(diskImage: URL(fileURLWithPath: path))
          DispatchQueue.main.async {
            result(outcome)
            if outcome == "installing" {
              // Let Flutter show "正在安装" before the app quits; the helper
              // swaps the bundle once this process has exited.
              AppDelegate.allowImmediateTerminate = true
              DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                NSApp.terminate(nil)
              }
            }
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}
