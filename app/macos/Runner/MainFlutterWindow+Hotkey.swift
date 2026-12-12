import Carbon.HIToolbox
import Cocoa
import FlutterMacOS
import ImageIO
import QuartzCore
import Security
import UserNotifications

/// The global hotkey: permissions, recording and the event-tap engine.
extension MainFlutterWindow {
  /// Called by AppDelegate after applicationDidFinishLaunching.
  func ensureGlobalHotkeyRegistered() {
    Self.sharedInstance = self
    refreshHotkeyPermissionAndEngine()
  }

  func hasGlobalHotkeyPermission() -> Bool {
    return AXIsProcessTrusted() || CGPreflightListenEventAccess()
  }

  func refreshHotkeyPermissionAndEngine() {
    let hadEngine = activeHotkeyEngine
    installGlobalHotkeyEngine()
    if hadEngine != activeHotkeyEngine {
      notifyDrawerState()
    }
  }

  func requestAccessibilityPermission() {
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(opts)
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
      NSWorkspace.shared.open(url)
    }
    refreshHotkeyPermissionAndEngine()
  }

  func requestInputMonitoringPermission() {
    _ = CGRequestListenEventAccess()
    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
      NSWorkspace.shared.open(url)
    }
    refreshHotkeyPermissionAndEngine()
  }

  func triggerToggleFromHotkey(source: String) {
    let now = CACurrentMediaTime()
    if now - lastHotkeyFireTime < 0.25 {
      return
    }
    lastHotkeyFireTime = now
    NSLog("[DropDrawer] Hotkey triggered via %@", source)
    toggleEdgeDrawer()
  }

  func startLocalHotkeyFallbackMonitor() {
    if let existing = localHotkeyMonitor {
      NSEvent.removeMonitor(existing)
    }
    localHotkeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self = self else { return event }
      guard self.isHotkeyEnabled, self.hotkeyRecordMonitor == nil else { return event }
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
      if UInt32(event.keyCode) == self.hotkeyKeyCode &&
         self.carbonModifiers(from: flags) == self.hotkeyModifiers {
        self.triggerToggleFromHotkey(source: "localMonitor")
        return nil
      }
      return event
    }
  }

  func carbonModifiers(from cgFlags: CGEventFlags) -> UInt32 {
    var mask: UInt32 = 0
    if cgFlags.contains(.maskControl) { mask |= UInt32(controlKey) }
    if cgFlags.contains(.maskAlternate) { mask |= UInt32(optionKey) }
    if cgFlags.contains(.maskShift) { mask |= UInt32(shiftKey) }
    if cgFlags.contains(.maskCommand) { mask |= UInt32(cmdKey) }
    return mask
  }

  func setHotkeyEnabled(_ enabled: Bool) {
    isHotkeyEnabled = enabled
    UserDefaults.standard.set(enabled, forKey: Self.hotkeyEnabledKey)
    installGlobalHotkeyEngine()
    notifyDrawerState()
  }

  func carbonModifiers(fromNames names: [String]) -> UInt32 {
    var mask: UInt32 = 0
    for n in names {
      switch n.lowercased() {
      case "control", "ctrl": mask |= UInt32(controlKey)
      case "option", "alt": mask |= UInt32(optionKey)
      case "shift": mask |= UInt32(shiftKey)
      case "command", "cmd", "meta": mask |= UInt32(cmdKey)
      default: break
      }
    }
    return mask
  }

  func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
    var mask: UInt32 = 0
    if flags.contains(.control) { mask |= UInt32(controlKey) }
    if flags.contains(.option) { mask |= UInt32(optionKey) }
    if flags.contains(.shift) { mask |= UInt32(shiftKey) }
    if flags.contains(.command) { mask |= UInt32(cmdKey) }
    return mask
  }

  func updateHotkey(keyCode: UInt32, modifiers: UInt32) -> Bool {
    hotkeyKeyCode = keyCode
    hotkeyModifiers = modifiers
    UserDefaults.standard.set(Int(keyCode), forKey: Self.hotkeyKeyCodeKey)
    UserDefaults.standard.set(Int(modifiers), forKey: Self.hotkeyModifiersKey)
    installGlobalHotkeyEngine()
    notifyDrawerState()
    return true
  }

  /// Captures the next valid key combination locally (bypassing menus & active global hotkey).
  func startHotkeyRecording(result: @escaping FlutterResult) {
    stopHotkeyRecording(cancelled: true)
    teardownGlobalHotkeyEngine()
    pendingHotkeyRecordResult = result

    NSApp.activate(ignoringOtherApps: true)
    self.makeKeyAndOrderFront(nil)

    hotkeyRecordMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
      guard let self = self else { return event }
      let keyCode = UInt32(event.keyCode)
      let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

      // Escape cancels recording without changing hotkey.
      if keyCode == UInt32(kVK_Escape) && flags.isEmpty {
        self.stopHotkeyRecording(cancelled: true)
        return nil
      }

      // Ignore pure modifier keys.
      let pureModifierCodes: Set<UInt32> = [54, 55, 56, 57, 58, 59, 60, 61, 62, 63]
      if pureModifierCodes.contains(keyCode) {
        return nil
      }

      let hasPrimaryModifier = flags.contains(.command) || flags.contains(.option) || flags.contains(.control)
      let isFunctionKey = Self.functionKeyCodes.contains(keyCode)
      guard hasPrimaryModifier || isFunctionKey else {
        NSSound.beep()
        return nil
      }

      let carbonMods = self.carbonModifiers(from: flags)
      let ok = self.updateHotkey(keyCode: keyCode, modifiers: carbonMods)
      let label = self.formatHotkeyDisplay(keyCode: keyCode, modifiers: carbonMods)

      let cb = self.pendingHotkeyRecordResult
      self.pendingHotkeyRecordResult = nil
      if let mon = self.hotkeyRecordMonitor {
        NSEvent.removeMonitor(mon)
        self.hotkeyRecordMonitor = nil
      }
      cb?([
        "recorded": true,
        "ok": ok,
        "label": label,
      ])
      return nil
    }
  }

  func stopHotkeyRecording(cancelled: Bool) {
    if let mon = hotkeyRecordMonitor {
      NSEvent.removeMonitor(mon)
      hotkeyRecordMonitor = nil
    }
    if let cb = pendingHotkeyRecordResult {
      pendingHotkeyRecordResult = nil
      cb([
        "recorded": false,
        "cancelled": cancelled,
        "label": formatHotkeyDisplay(keyCode: hotkeyKeyCode, modifiers: hotkeyModifiers),
      ])
    }
    if cancelled && isHotkeyEnabled {
      installGlobalHotkeyEngine()
    }
  }

  static let functionKeyCodes: Set<UInt32> = [
    UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
    UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
    UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
  ]

  func formatHotkeyDisplay(keyCode: UInt32, modifiers: UInt32) -> String {
    var out = ""
    if (modifiers & UInt32(controlKey)) != 0 { out += "⌃" }
    if (modifiers & UInt32(optionKey)) != 0 { out += "⌥" }
    if (modifiers & UInt32(shiftKey)) != 0 { out += "⇧" }
    if (modifiers & UInt32(cmdKey)) != 0 { out += "⌘" }
    out += keyCodeToDisplayName(keyCode)
    return out
  }

  func keyCodeToDisplayName(_ code: UInt32) -> String {
    switch Int(code) {
    case kVK_ANSI_A: return "A"
    case kVK_ANSI_B: return "B"
    case kVK_ANSI_C: return "C"
    case kVK_ANSI_D: return "D"
    case kVK_ANSI_E: return "E"
    case kVK_ANSI_F: return "F"
    case kVK_ANSI_G: return "G"
    case kVK_ANSI_H: return "H"
    case kVK_ANSI_I: return "I"
    case kVK_ANSI_J: return "J"
    case kVK_ANSI_K: return "K"
    case kVK_ANSI_L: return "L"
    case kVK_ANSI_M: return "M"
    case kVK_ANSI_N: return "N"
    case kVK_ANSI_O: return "O"
    case kVK_ANSI_P: return "P"
    case kVK_ANSI_Q: return "Q"
    case kVK_ANSI_R: return "R"
    case kVK_ANSI_S: return "S"
    case kVK_ANSI_T: return "T"
    case kVK_ANSI_U: return "U"
    case kVK_ANSI_V: return "V"
    case kVK_ANSI_W: return "W"
    case kVK_ANSI_X: return "X"
    case kVK_ANSI_Y: return "Y"
    case kVK_ANSI_Z: return "Z"
    case kVK_ANSI_0: return "0"
    case kVK_ANSI_1: return "1"
    case kVK_ANSI_2: return "2"
    case kVK_ANSI_3: return "3"
    case kVK_ANSI_4: return "4"
    case kVK_ANSI_5: return "5"
    case kVK_ANSI_6: return "6"
    case kVK_ANSI_7: return "7"
    case kVK_ANSI_8: return "8"
    case kVK_ANSI_9: return "9"
    case kVK_Space: return "Space"
    case kVK_Return: return "↩"
    case kVK_Tab: return "⇥"
    case kVK_Delete: return "⌫"
    case kVK_ANSI_Minus: return "-"
    case kVK_ANSI_Equal: return "="
    case kVK_ANSI_LeftBracket: return "["
    case kVK_ANSI_RightBracket: return "]"
    case kVK_ANSI_Backslash: return "\\"
    case kVK_ANSI_Semicolon: return ";"
    case kVK_ANSI_Quote: return "'"
    case kVK_ANSI_Comma: return ","
    case kVK_ANSI_Period: return "."
    case kVK_ANSI_Slash: return "/"
    case kVK_ANSI_Grave: return "`"
    case kVK_LeftArrow: return "←"
    case kVK_RightArrow: return "→"
    case kVK_UpArrow: return "↑"
    case kVK_DownArrow: return "↓"
    case kVK_F1: return "F1"
    case kVK_F2: return "F2"
    case kVK_F3: return "F3"
    case kVK_F4: return "F4"
    case kVK_F5: return "F5"
    case kVK_F6: return "F6"
    case kVK_F7: return "F7"
    case kVK_F8: return "F8"
    case kVK_F9: return "F9"
    case kVK_F10: return "F10"
    case kVK_F11: return "F11"
    case kVK_F12: return "F12"
    default: return "Key\(code)"
    }
  }

  /// Installs the most reliable native global hotkey engine available on modern macOS:
  /// 1. CGEventTap (when Accessibility is granted) — intercepts and consumes shortcut globally across all apps & Spaces.
  /// 2. NSEvent Global Monitor (when Input Monitoring is granted) — listens globally across all apps.
  /// 3. Local Monitor — always active when DropDrawer is focused.
  func installGlobalHotkeyEngine() {
    teardownGlobalHotkeyEngine()
    guard isHotkeyEnabled else {
      activeHotkeyEngine = "disabled"
      return
    }

    let label = formatHotkeyDisplay(keyCode: hotkeyKeyCode, modifiers: hotkeyModifiers)

    // 1. Prefer CGEventTap (works reliably on macOS 15–27 and consumes the keystroke cleanly).
    if AXIsProcessTrusted() {
      let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
      let callback: CGEventTapCallBack = { _, type, event, _ -> Unmanaged<CGEvent>? in
        guard let win = MainFlutterWindow.sharedInstance else {
          return Unmanaged.passUnretained(event)
        }
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
          if let tap = win.eventTap {
            CGEvent.tapEnable(tap: tap, enable: true)
          }
          return Unmanaged.passUnretained(event)
        }
        guard type == .keyDown, win.isHotkeyEnabled, win.hotkeyRecordMonitor == nil else {
          return Unmanaged.passUnretained(event)
        }
        let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        let mods = win.carbonModifiers(from: event.flags)
        if keyCode == win.hotkeyKeyCode && mods == win.hotkeyModifiers {
          DispatchQueue.main.async {
            win.triggerToggleFromHotkey(source: "cgEventTap")
          }
          return nil
        }
        return Unmanaged.passUnretained(event)
      }

      if let tap = CGEvent.tapCreate(
        tap: .cgSessionEventTap,
        place: .headInsertEventTap,
        options: .defaultTap,
        eventsOfInterest: mask,
        callback: callback,
        userInfo: nil
      ) {
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.eventTap = tap
        self.eventTapSource = source
        self.activeHotkeyEngine = "cg_event_tap"
        NSLog("[DropDrawer] Global hotkey active via CGEventTap (%@)", label)
        return
      }
    }

    // 2. Fallback to NSEvent Global Monitor when Input Monitoring is granted.
    if CGPreflightListenEventAccess() {
      globalHotkeyMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
        guard let self = self else { return }
        guard self.isHotkeyEnabled, self.hotkeyRecordMonitor == nil else { return }
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if UInt32(event.keyCode) == self.hotkeyKeyCode &&
           self.carbonModifiers(from: flags) == self.hotkeyModifiers {
          DispatchQueue.main.async {
            self.triggerToggleFromHotkey(source: "globalMonitor")
          }
        }
      }
      self.activeHotkeyEngine = "input_monitoring"
      NSLog("[DropDrawer] Global hotkey active via InputMonitoring (%@)", label)
      return
    }

    // 3. No global permission yet — local monitor still works while DropDrawer is focused.
    self.activeHotkeyEngine = "local_only"
    NSLog("[DropDrawer] Hotkey (%@) in local_only mode (grant Accessibility/InputMonitoring for global)", label)
  }

  func teardownGlobalHotkeyEngine() {
    if let source = eventTapSource {
      CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
      eventTapSource = nil
    }
    if let tap = eventTap {
      CGEvent.tapEnable(tap: tap, enable: false)
      CFMachPortInvalidate(tap)
      eventTap = nil
    }
    if let mon = globalHotkeyMonitor {
      NSEvent.removeMonitor(mon)
      globalHotkeyMonitor = nil
    }
  }
}
