import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ImageIO
import QuartzCore
import Security
import UserNotifications

/// Native menus, open panels, thumbnails and launch at login.
extension MainFlutterWindow {
  final class MenuSelectionCollector: NSObject {
    var selected: String?
    @objc func onSelect(_ sender: NSMenuItem) {
      selected = sender.representedObject as? String
    }
  }

  /// Presents a genuine native macOS frosted NSMenu aligned cleanly beneath the `···` toolbar button.
  func presentNativeMoreMenu(
    anchorRightX: CGFloat,
    anchorBottomY: CGFloat,
    username: String,
    result: @escaping FlutterResult
  ) {
    guard let view = self.contentView else {
      result(nil)
      return
    }
    self.isModalOpen = true

    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      let collector = MenuSelectionCollector()
      let menu = NSMenu()
      menu.autoenablesItems = false
      menu.appearance = NSAppearance(named: .darkAqua)

      func addItem(_ title: String, symbol: String, id: String, keyEq: String = "") {
        let item = NSMenuItem(
          title: title,
          action: #selector(MenuSelectionCollector.onSelect(_:)),
          keyEquivalent: keyEq
        )
        item.target = collector
        item.representedObject = id
        item.isEnabled = true
        let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        if let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
          .withSymbolConfiguration(cfg) {
          img.isTemplate = true
          item.image = img
        }
        menu.addItem(item)
      }

      addItem(NativeStrings.text("menuShares", "外链管理"), symbol: "link", id: "shares")
      addItem(NativeStrings.text("menuPreferences", "偏好设置"), symbol: "gearshape", id: "preferences")
      addItem(NativeStrings.text("menuDevices", "设备与 P2P"), symbol: "laptopcomputer.and.iphone", id: "devices")
      addItem(
        self.dockSide == .left ? NativeStrings.text("dockRight", "停靠右侧") : NativeStrings.text("dockLeft", "停靠左侧"),
        symbol: self.dockSide == .left ? "sidebar.right" : "sidebar.left",
        id: "toggle_dock_side"
      )
      menu.addItem(NSMenuItem.separator())
      addItem(NativeStrings.text("menuLogout", "退出登录"), symbol: "rectangle.portrait.and.arrow.right", id: "logout")
      addItem(NativeStrings.text("quit", "退出应用"), symbol: "power", id: "quit", keyEq: "q")

      let menuWidth = max(menu.size.width, 136)
      let x = min(max(8, anchorRightX - menuWidth), max(8, view.bounds.width - menuWidth - 8))
      let y = max(8, view.bounds.height - anchorBottomY)
      menu.popUp(positioning: nil, at: NSPoint(x: x, y: y), in: view)

      self.isModalOpen = false
      result(collector.selected)
    }
  }

  func presentNativeFilePicker(result: @escaping FlutterResult) {
    self.isModalOpen = true

    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result([String]())
        return
      }
      NSApp.activate(ignoringOtherApps: true)
      let panel = NSOpenPanel()
      panel.title = NativeStrings.text("pickFilesTitle", "选择要放入抽屉的文件或文件夹")
      panel.prompt = NativeStrings.text("pickFilesPrompt", "放入抽屉")
      panel.allowsMultipleSelection = true
      panel.canChooseFiles = true
      panel.canChooseDirectories = true
      panel.resolvesAliases = true
      panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)

      panel.begin { [weak self] response in
        self?.isModalOpen = false
        if response == .OK {
          let paths = panel.urls.map { $0.standardizedFileURL.path }
          result(paths)
        } else {
          result([String]())
        }
        if let self = self, self.isEdgeMode && self.mode == .expanded {
          self.orderFrontRegardless()
        }
      }
    }
  }

  func presentNativeDirectoryPicker(result: @escaping FlutterResult) {
    self.isModalOpen = true

    DispatchQueue.main.async { [weak self] in
      guard let self = self else {
        result(nil)
        return
      }
      NSApp.activate(ignoringOtherApps: true)
      let panel = NSOpenPanel()
      panel.title = NativeStrings.text("pickFolderTitle", "选择默认下载保存目录")
      panel.prompt = NativeStrings.text("pickFolderPrompt", "选择此目录")
      panel.allowsMultipleSelection = false
      panel.canChooseFiles = false
      panel.canChooseDirectories = true
      panel.canCreateDirectories = true
      panel.resolvesAliases = true
      panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)

      panel.begin { [weak self] response in
        self?.isModalOpen = false
        if response == .OK, let url = panel.url {
          result(url.standardizedFileURL.path)
        } else {
          result(nil)
        }
        if let self = self, self.isEdgeMode && self.mode == .expanded {
          self.orderFrontRegardless()
        }
      }
    }
  }

  /// Generates a compact 160px JPEG base64 thumbnail using native ImageIO (supports PNG/JPG/HEIC/WEBP/GIF).
  func generateImageThumbnailBase64(path: String) -> String? {
    let url = URL(fileURLWithPath: path) as CFURL
    guard let src = CGImageSourceCreateWithURL(url, nil) else { return nil }
    let opts: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceThumbnailMaxPixelSize: 160,
      kCGImageSourceCreateThumbnailWithTransform: true,
    ]
    guard let cgImg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else {
      return nil
    }
    let rep = NSBitmapImageRep(cgImage: cgImg)
    guard let jpegData = rep.representation(
      using: .jpeg,
      properties: [.compressionFactor: 0.72]
    ) else {
      return nil
    }
    return jpegData.base64EncodedString()
  }

  func launchAgentPlistURL() -> URL {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return home
      .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
      .appendingPathComponent("com.dropdrawer.app.plist")
  }

  func isLaunchAtLoginEnabled() -> Bool {
    return FileManager.default.fileExists(atPath: launchAgentPlistURL().path)
  }

  func setLaunchAtLogin(enabled: Bool) -> Bool {
    let plistUrl = launchAgentPlistURL()
    do {
      if enabled {
        try FileManager.default.createDirectory(
          at: plistUrl.deletingLastPathComponent(),
          withIntermediateDirectories: true
        )
        let bundlePath = Bundle.main.bundlePath
        let plist: [String: Any] = [
          "Label": "com.dropdrawer.app",
          "ProgramArguments": ["/usr/bin/open", "-a", bundlePath],
          "RunAtLoad": true,
          "KeepAlive": false,
        ]
        let data = try PropertyListSerialization.data(
          fromPropertyList: plist,
          format: .xml,
          options: 0
        )
        try data.write(to: plistUrl, options: .atomic)
      } else if FileManager.default.fileExists(atPath: plistUrl.path) {
        try FileManager.default.removeItem(at: plistUrl)
      }
      notifyDrawerState()
      return true
    } catch {
      return false
    }
  }
}
