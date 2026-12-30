#include "drawer_window.h"

#include <dwmapi.h>
#include <shellapi.h>
#include <shellscalingapi.h>
#include <flutter/standard_method_codec.h>

#include <algorithm>
#include <cstdint>
#include <cwchar>

#include "drawer_files.h"
#include "drawer_geometry.h"
#include "resource.h"
#include "toast.h"
#include "utils.h"

namespace {
using Value = flutter::EncodableValue;
using Map = flutter::EncodableMap;
using List = flutter::EncodableList;

constexpr wchar_t kPreferences[] = L"Software\\DropDrawer";
constexpr wchar_t kStartup[] =
    L"Software\\Microsoft\\Windows\\CurrentVersion\\Run";
constexpr wchar_t kStartupValue[] = L"DropDrawer";
constexpr UINT kTrayMessage = WM_APP + 1;
constexpr UINT kQuitMessage = WM_APP + 2;
constexpr UINT kOutsideClickMessage = WM_APP + 3;
constexpr UINT_PTR kDrawerTimer = 1;
// Fallback reveal if Flutter never acknowledges the new mode's first frame.
constexpr UINT_PTR kRevealTimer = 2;
constexpr UINT kRevealFallbackMs = 160;

#ifndef DWMWA_WINDOW_CORNER_PREFERENCE
#define DWMWA_WINDOW_CORNER_PREFERENCE 33
#endif
// DWM_WINDOW_CORNER_PREFERENCE values (Windows 11 SDK).
constexpr int kCornerDefault = 0;
constexpr int kCornerRound = 2;
constexpr int kCornerRoundSmall = 3;

// Windows 11 draws smooth, anti-aliased rounded corners. Returns false on
// Windows 10, where a window region is used instead.
bool SetSystemCorners(HWND window, int preference) {
  return SUCCEEDED(DwmSetWindowAttribute(window, DWMWA_WINDOW_CORNER_PREFERENCE,
                                         &preference, sizeof(preference)));
}

#ifndef DWMWA_SYSTEMBACKDROP_TYPE
#define DWMWA_SYSTEMBACKDROP_TYPE 38
#endif
// DWM_SYSTEMBACKDROP_TYPE values (Windows 11 22H2 SDK).
constexpr int kBackdropNone = 1;
constexpr int kBackdropMica = 2;
constexpr int kBackdropAcrylic = 3;

constexpr int kShortcutId = 1;

std::wstring WideFromUtf8(const std::string& text) {
  if (text.empty()) return {};
  const int length = MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, nullptr, 0);
  if (length <= 0) return {};
  std::wstring wide(length, L'\0');
  MultiByteToWideChar(CP_UTF8, 0, text.c_str(), -1, wide.data(), length);
  wide.pop_back();
  return wide;
}

template <class T>
T Arg(const Map* args, const char* key, T fallback = {}) {
  if (!args) return fallback;
  const auto it = args->find(Value(key));
  if (it == args->end()) return fallback;
  const auto* value = std::get_if<T>(&it->second);
  return value ? *value : fallback;
}

DWORD Preference(const wchar_t* name, DWORD fallback) {
  DWORD result = fallback;
  DWORD size = sizeof(result);
  return RegGetValueW(HKEY_CURRENT_USER, kPreferences, name, RRF_RT_REG_DWORD,
                      nullptr, &result, &size) == ERROR_SUCCESS
             ? result
             : fallback;
}

void SavePreference(const wchar_t* name, DWORD value) {
  RegSetKeyValueW(HKEY_CURRENT_USER, kPreferences, name, REG_DWORD, &value,
                   sizeof(value));
}

bool StartsAtLogin() {
  DWORD size = 0;
  return RegGetValueW(HKEY_CURRENT_USER, kStartup, kStartupValue, RRF_RT_REG_SZ,
                      nullptr, nullptr, &size) == ERROR_SUCCESS;
}

bool SetStartsAtLogin(bool enabled) {
  if (!enabled) {
    const auto status = RegDeleteKeyValueW(HKEY_CURRENT_USER, kStartup, kStartupValue);
    return status == ERROR_SUCCESS || status == ERROR_FILE_NOT_FOUND;
  }
  const auto exe = GetExecutablePath();
  if (exe.empty()) return false;
  const std::wstring command = L"\"" + exe + L"\" --background";
  return RegSetKeyValueW(HKEY_CURRENT_USER, kStartup, kStartupValue, REG_SZ,
                         command.c_str(),
                         static_cast<DWORD>((command.size() + 1) * sizeof(wchar_t))) ==
         ERROR_SUCCESS;
}

RECT WorkArea(HMONITOR monitor) {
  MONITORINFO info{};
  info.cbSize = sizeof(info);
  GetMonitorInfoW(monitor, &info);
  return info.rcWork;
}

UINT KeyboardModifiers() {
  UINT modifiers = 0;
  if (GetKeyState(VK_CONTROL) < 0) modifiers |= MOD_CONTROL;
  if (GetKeyState(VK_MENU) < 0) modifiers |= MOD_ALT;
  if (GetKeyState(VK_SHIFT) < 0) modifiers |= MOD_SHIFT;
  if (GetKeyState(VK_LWIN) < 0 || GetKeyState(VK_RWIN) < 0) modifiers |= MOD_WIN;
  return modifiers;
}

UINT PresetModifiers(const List& names) {
  UINT modifiers = 0;
  for (const auto& value : names) {
    const auto* name = std::get_if<std::string>(&value);
    if (!name) continue;
    if (*name == "control") modifiers |= MOD_CONTROL;
    if (*name == "option") modifiers |= MOD_ALT;
    if (*name == "shift") modifiers |= MOD_SHIFT;
    if (*name == "command") modifiers |= MOD_WIN;
  }
  return modifiers;
}

}  // namespace

const char* DrawerWindow::ModeName(Mode mode) {
  return mode == Mode::kExpanded    ? "expanded"
         : mode == Mode::kDragGuide ? "drag_pill"
                                    : "collapsed";
}

namespace {

bool IsOleDragActive() {
  GUITHREADINFO info{};
  info.cbSize = sizeof(info);
  if (!GetGUIThreadInfo(0, &info) || !info.hwndCapture) return false;

  // OLE owns mouse capture through its hidden clipboard window while dragging.
  wchar_t class_name[32]{};
  return GetClassNameW(info.hwndCapture, class_name,
                       static_cast<int>(ARRAYSIZE(class_name))) &&
         std::wcscmp(class_name, L"CLIPBRDWNDCLASS") == 0;
}

// True when another application has an active OLE DoDragDrop session (files
// from Explorer/third-party apps or dragged text/links from browsers, editors
// and chat apps). Plain text selection does not start OLE drag capture.
bool IsExternalOleDragActive() {
  GUITHREADINFO info{};
  info.cbSize = sizeof(info);
  if (!GetGUIThreadInfo(0, &info) || !info.hwndCapture) return false;

  DWORD owner_pid = 0;
  GetWindowThreadProcessId(info.hwndCapture, &owner_pid);
  if (owner_pid == GetCurrentProcessId()) return false;

  wchar_t class_name[32]{};
  return GetClassNameW(info.hwndCapture, class_name,
                       static_cast<int>(ARRAYSIZE(class_name))) &&
         std::wcscmp(class_name, L"CLIPBRDWNDCLASS") == 0;
}

bool IsModifier(UINT key) {
  return key == VK_CONTROL || key == VK_SHIFT || key == VK_MENU ||
         key == VK_LWIN || key == VK_RWIN;
}
}  // namespace

DrawerWindow::DrawerWindow(HWND window, flutter::BinaryMessenger* messenger,
                           bool background)
    : window_(window),
      channel_(messenger, "com.dropdrawer/drawer_window",
               &flutter::StandardMethodCodec::GetInstance()),
      regular_style_(GetWindowLongPtrW(window, GWL_STYLE)),
      regular_ex_style_(GetWindowLongPtrW(window, GWL_EXSTYLE)),
      taskbar_created_(RegisterWindowMessageW(L"TaskbarCreated")),
      background_(background),
      dock_left_(Preference(L"DockLeft", 0) != 0),
      show_taskbar_(Preference(L"ShowTaskbar", 0) != 0),
      hide_in_fullscreen_(Preference(L"HideInFullscreen", 0) != 0),
      shortcut_enabled_(Preference(L"ShortcutEnabled", 1) != 0),
      shortcut_key_(Preference(L"ShortcutKey", 'D')),
      shortcut_modifiers_(Preference(L"ShortcutModifiers", MOD_ALT | MOD_SHIFT)),
      anchor_(std::min(Preference(L"DrawerAnchor", 500), 1000UL)) {
  channel_.SetMethodCallHandler(
      [this](const auto& call, auto result) { HandleCall(call, std::move(result)); });
  RegisterShortcut();
  tray_added_ = AddTrayIcon();
  backdrop_enabled_ = Preference(L"Backdrop", 1) != 0;
  ApplyBackdrop();
}

DrawerWindow::~DrawerWindow() {
  FinishRecording(false, false);
  channel_.SetMethodCallHandler(nullptr);
  KillTimer(window_, kDrawerTimer);
  UnregisterHotKey(window_, kShortcutId);
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = window_;
  icon.uID = 1;
  Shell_NotifyIconW(NIM_DELETE, &icon);
}

Map DrawerWindow::State() const {
  return {
      {Value("edgeMode"), Value(edge_)},
      {Value("expanded"), Value(mode_ == Mode::kExpanded)},
      {Value("mode"), Value(ModeName(mode_))},
      {Value("pinned"), Value(pinned_)},
      {Value("dockSide"), Value(dock_left_ ? "left" : "right")},
      {Value("hotkeyEnabled"), Value(shortcut_enabled_)},
      {Value("hotkeyLabel"), Value(ShortcutLabel())},
      {Value("hasGlobalHotkeyPermission"), Value(shortcut_registered_)},
      {Value("hotkeyEngine"), Value(shortcut_registered_ ? "register_hotkey" : "local_only")},
      {Value("launchAtLogin"), Value(StartsAtLogin())},
      {Value("showDockIcon"), Value(show_taskbar_)},
      {Value("hideInFullscreen"), Value(hide_in_fullscreen_)},
      {Value("backdrop"), Value(backdrop_active_)},
      {Value("backdropEnabled"), Value(backdrop_enabled_)},
  };
}

void DrawerWindow::NotifyState() {
  channel_.InvokeMethod("onDrawerStateChanged", std::make_unique<Value>(State()));
}

void DrawerWindow::HandleCall(const flutter::MethodCall<Value>& call,
                              std::unique_ptr<Result> result) {
  const auto& method = call.method_name();
  const auto* args = call.arguments() ? std::get_if<Map>(call.arguments()) : nullptr;
  if (method == "setLoginVisible") {
    login_visible_ = Arg<bool>(args, "visible");
    if (login_visible_ && background_ && !IsWindowVisible(window_)) {
      ShowWindow(window_, SW_SHOWMINNOACTIVE);
    }
  } else if (method == "setEdgeDrawerMode") {
    SetEdgeMode(Arg<bool>(args, "enabled"));
  } else if (method == "expandDrawer") {
    SetMode(Mode::kExpanded, true);
  } else if (method == "collapseDrawer") {
    SetMode(Mode::kCollapsed);
  } else if (method == "drawerFrameReady") {
    if (reveal_pending_ && Arg<std::string>(args, "mode") == ModeName(mode_)) Reveal();
  } else if (method == "showDragGuide") {
    if (edge_ && mode_ == Mode::kCollapsed) SetMode(Mode::kDragGuide);
  } else if (method == "dragExpandedDrawer") {
    if (call.arguments()) {
      const auto* phase = std::get_if<std::string>(call.arguments());
      if (phase) DragExpandedDrawer(*phase);
    }
  } else if (method == "moveDrawerHandle") {
    MoveHandle(Arg<bool>(args, "save"));
  } else if (method == "setPinned") {
    pinned_ = Arg<bool>(args, "pinned");
    NotifyState();
  } else if (method == "setDockSide") {
    SetDockLeft(Arg<std::string>(args, "side") == "left");
  } else if (method == "setModalOpen") {
    modal_open_ = Arg<bool>(args, "open");
  } else if (method == "setMainDrawerActive") {
    main_drawer_active_ = Arg<bool>(args, "active");
  } else if (method == "setNativeStrings") {
    strings_.clear();
    if (args) {
      for (const auto& [key, value] : *args) {
        const auto* k = std::get_if<std::string>(&key);
        const auto* v = std::get_if<std::string>(&value);
        if (k && v) strings_[*k] = WideFromUtf8(*v);
      }
    }
  } else if (method == "setActiveTransferCount") {
    active_transfer_count_ = std::max(0, Arg<int32_t>(args, "count"));
  } else if (method == "getSystemSettings") {
    return result->Success(Value(State()));
  } else if (method == "setShowDockIcon") {
    show_taskbar_ = Arg<bool>(args, "shown");
    SavePreference(L"ShowTaskbar", show_taskbar_);
    if (edge_) UpdateTaskbar();
    NotifyState();
  } else if (method == "setHideInFullscreen") {
    hide_in_fullscreen_ = Arg<bool>(args, "enabled");
    SavePreference(L"HideInFullscreen", hide_in_fullscreen_);
    SyncFullscreenVisibility();
    NotifyState();
  } else if (method == "setBackdrop") {
    backdrop_enabled_ = Arg<bool>(args, "enabled");
    SavePreference(L"Backdrop", backdrop_enabled_);
    ApplyBackdrop();
    NotifyState();
  } else if (method == "quitApp") {
    PostMessageW(window_, kQuitMessage, 0, 0);
  } else if (method == "setHotkeyEnabled") {
    shortcut_enabled_ = Arg<bool>(args, "enabled");
    SavePreference(L"ShortcutEnabled", shortcut_enabled_);
    RegisterShortcut();
    NotifyState();
  } else if (method == "setHotkeyPreset") {
    const auto key = Arg<int32_t>(args, "keyCode");
    const bool ok = SetShortcut(static_cast<UINT>(key),
                                PresetModifiers(Arg<List>(args, "modifiers")));
    return result->Success(Value(Map{{Value("ok"), Value(ok)},
                                     {Value("label"), Value(ShortcutLabel())}}));
  } else if (method == "startHotkeyRecording") {
    FinishRecording(false, false);
    UnregisterHotKey(window_, kShortcutId);
    shortcut_registered_ = false;
    recording_ = std::move(result);
    return;
  } else if (method == "cancelHotkeyRecording") {
    FinishRecording(false, false);
  } else if (method == "setLaunchAtLogin") {
    const bool ok = SetStartsAtLogin(Arg<bool>(args, "enabled"));
    NotifyState();
    return result->Success(Value(ok));
  } else if (method == "readClipboardText") {
    return result->Success(drawer_files::ReadSyncText(window_));
  } else if (method == "showNotification") {
    ShowNotification(WideFromUtf8(Arg<std::string>(args, "title")),
                     WideFromUtf8(Arg<std::string>(args, "body")), Arg<std::string>(args, "itemId"));
    return result->Success();
  } else if (method == "readClipboard") {
    return result->Success(Value(drawer_files::ReadClipboard(
        window_, Arg<std::string>(args, "imagePath"))));
  } else if (method == "copyFileToClipboard") {
    return result->Success(Value(drawer_files::CopyFiles(
        window_, {Value(Arg<std::string>(args, "path"))})));
  } else if (method == "copyFilesToClipboard") {
    return result->Success(Value(drawer_files::CopyFiles(window_, Arg<List>(args, "paths"))));
  } else if (method == "revealInFinder") {
    return result->Success(Value(drawer_files::RevealFile(Arg<std::string>(args, "path"))));
  } else if (method == "openDirectory") {
    return result->Success(Value(drawer_files::OpenDirectory(window_, Arg<std::string>(args, "path"))));
  } else if (method == "openExternalUrl") {
    return result->Success(Value(drawer_files::OpenWebUrl(window_, Arg<std::string>(args, "url"))));
  } else if (method == "installUpdate") {
    const bool started = drawer_files::InstallUpdate(
        window_, Arg<std::string>(args, "path"));
    return result->Success(Value(std::string(started ? "installing" : "unavailable")));
  } else {
    return result->NotImplemented();
  }
  result->Success();
}

void DrawerWindow::SetEdgeMode(bool enabled) {
  if (edge_ == enabled) {
    NotifyState();
    return;
  }
  if (enabled) {
    if (IsZoomed(window_) || IsIconic(window_)) ShowWindow(window_, SW_RESTORE);
    GetWindowRect(window_, &regular_bounds_);
  }
  expanded_drag_offset_.reset();
  const bool start_collapsed = background_ && enabled;
  if (enabled) background_ = false;
  // Explorer samples the taskbar style when a window becomes visible.
  const bool was_visible = IsWindowVisible(window_) != FALSE;
  const bool was_foreground = GetForegroundWindow() == window_;
  if (was_visible) ShowWindow(window_, SW_HIDE);
  edge_ = enabled;
  pinned_ = false;
  guide_from_ole_drag_ = false;
  opened_by_drag_ = false;
  fullscreen_hidden_ = false;
  mode_ = start_collapsed ? Mode::kCollapsed : Mode::kExpanded;
  if (edge_) {
    const LONG_PTR visible = GetWindowLongPtrW(window_, GWL_STYLE) & WS_VISIBLE;
    SetWindowLongPtrW(window_, GWL_STYLE, WS_POPUP | WS_CLIPCHILDREN | visible);
    PlaceDrawer();
    SetTimer(window_, kDrawerTimer, 80, nullptr);
  } else {
    KillTimer(window_, kDrawerTimer);
    KillTimer(window_, kRevealTimer);
    reveal_pending_ = false;
    SetSystemCorners(window_, kCornerDefault);
    SetWindowRgn(window_, nullptr, TRUE);
    const LONG_PTR visible = GetWindowLongPtrW(window_, GWL_STYLE) & WS_VISIBLE;
    SetWindowLongPtrW(window_, GWL_STYLE, (regular_style_ & ~WS_VISIBLE) | visible);
    LONG_PTR ex_style =
        regular_ex_style_ & ~(WS_EX_APPWINDOW | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE);
    ex_style |= WS_EX_APPWINDOW;
    SetWindowLongPtrW(window_, GWL_EXSTYLE, ex_style);
    SetWindowPos(window_, HWND_NOTOPMOST, regular_bounds_.left, regular_bounds_.top,
                 regular_bounds_.right - regular_bounds_.left,
                 regular_bounds_.bottom - regular_bounds_.top,
                 SWP_NOACTIVATE | SWP_FRAMECHANGED);
  }
  ApplyBackdrop();
  if (was_visible || start_collapsed) ShowWindow(window_, SW_SHOWNOACTIVATE);
  if (was_foreground && !start_collapsed) Activate();
  if (edge_) SyncFullscreenVisibility();
  NotifyState();
}

void DrawerWindow::SetMode(Mode mode, bool activate, HMONITOR placement_monitor) {
  if (!edge_) {
    if (activate) Activate();
    return;
  }
  if (mode_ != mode) {
    expanded_drag_offset_.reset();
    mode_ = mode;
    drag_guide_timeout_ = 0;
    if (mode != Mode::kDragGuide) guide_from_ole_drag_ = false;
    if (mode != Mode::kExpanded) {
      pinned_ = false;
      opened_by_drag_ = false;
    }
    if (mode == Mode::kExpanded && fullscreen_hidden_) {
      fullscreen_hidden_ = false;
      if (!IsWindowVisible(window_)) ShowWindow(window_, SW_SHOWNOACTIVATE);
    }
    if (mode == Mode::kDragGuide) drag_guide_open_at_ = GetTickCount64() + 180;
    // Resize while invisible, then tell Flutter. The window reappears once
    // Flutter reports a frame laid out for the new mode (drawerFrameReady).
    reveal_pending_ = true;
    PlaceDrawer(placement_monitor);
    NotifyState();
    SetTimer(window_, kRevealTimer, kRevealFallbackMs, nullptr);
  }
  if (activate) {
    fullscreen_hidden_ = false;
    Activate();
  } else if (mode == Mode::kCollapsed && GetForegroundWindow() == window_ &&
             IsWindow(previous_window_)) {
    SetForegroundWindow(previous_window_);
  }
  if (mode == Mode::kCollapsed) {
    SyncFullscreenVisibility();
  }
}

void DrawerWindow::SetDockLeft(bool left) {
  dock_left_ = left;
  SavePreference(L"DockLeft", dock_left_);
  if (edge_) PlaceDrawer();
  NotifyState();
}

void DrawerWindow::PlaceDrawer(HMONITOR monitor) {
  const HMONITOR target = monitor ? monitor : MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST);
  const RECT area = WorkArea(target);
  UINT dpi_x = 0;
  UINT dpi_y = 0;
  const auto dpi = SUCCEEDED(GetDpiForMonitor(target, MDT_EFFECTIVE_DPI, &dpi_x,
                                              &dpi_y))
                       ? static_cast<int>(dpi_x)
                       : static_cast<int>(GetDpiForWindow(window_));
  const int logical_width = mode_ == Mode::kExpanded ? 410 : mode_ == Mode::kDragGuide ? 252 : 14;
  const int logical_height = mode_ == Mode::kExpanded ? 645 : mode_ == Mode::kDragGuide ? 48 : 64;
  const RECT frame = drawer_geometry::FrameForWorkArea(
      area, dpi, dock_left_, anchor_, logical_width, logical_height);

  LONG_PTR style = regular_ex_style_ & ~(WS_EX_APPWINDOW | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE);
  style |= show_taskbar_ || !tray_added_ ? WS_EX_APPWINDOW : WS_EX_TOOLWINDOW;
  if (mode_ != Mode::kExpanded) style |= WS_EX_NOACTIVATE;
  SetWindowLongPtrW(window_, GWL_EXSTYLE, style);
  SetWindowPos(window_, HWND_TOPMOST, frame.left, frame.top,
               frame.right - frame.left, frame.bottom - frame.top,
               SWP_NOACTIVATE | SWP_FRAMECHANGED);
  UpdateDrawerRegion(frame.right - frame.left, frame.bottom - frame.top, dpi);
}

void DrawerWindow::UpdateDrawerRegion(LONG width, LONG height, int dpi) {
  if (reveal_pending_) {
    // An empty region hides the window without deactivating or unmapping it.
    HRGN empty = CreateRectRgn(0, 0, 0, 0);
    if (empty && !SetWindowRgn(window_, empty, TRUE)) DeleteObject(empty);
    return;
  }
  if (SetSystemCorners(window_, mode_ == Mode::kCollapsed ? kCornerRoundSmall
                                                           : kCornerRound)) {
    SetWindowRgn(window_, nullptr, TRUE);
    return;
  }
  // Windows 10: CreateRoundRectRgn takes ellipse width/height (2 * corner radius).
  const int diameter = MulDiv(mode_ == Mode::kCollapsed ? 8 : 16, dpi, 96);
  HRGN region = CreateRoundRectRgn(0, 0, width + 1, height + 1, diameter, diameter);
  if (region && !SetWindowRgn(window_, region, TRUE)) DeleteObject(region);
}

void DrawerWindow::ApplyBackdrop() {
  // Mica for the regular window, Acrylic for the transient edge drawer. It
  // only shows through where the frame extends into the client area and
  // Flutter leaves the background translucent.
  const int type = !backdrop_enabled_ ? kBackdropNone
                   : edge_            ? kBackdropAcrylic
                                      : kBackdropMica;
  const bool applied = SUCCEEDED(DwmSetWindowAttribute(
      window_, DWMWA_SYSTEMBACKDROP_TYPE, &type, sizeof(type)));
  backdrop_active_ = backdrop_enabled_ && applied;
  const MARGINS margins =
      backdrop_active_ ? MARGINS{-1, -1, -1, -1} : MARGINS{0, 0, 0, 0};
  DwmExtendFrameIntoClientArea(window_, &margins);
}

void DrawerWindow::Reveal() {
  KillTimer(window_, kRevealTimer);
  if (!reveal_pending_) return;
  reveal_pending_ = false;
  RECT bounds{};
  if (!GetWindowRect(window_, &bounds)) return;
  UpdateDrawerRegion(bounds.right - bounds.left, bounds.bottom - bounds.top,
                     static_cast<int>(GetDpiForWindow(window_)));
}

void DrawerWindow::DragExpandedDrawer(const std::string& phase) {
  if (!edge_ || mode_ != Mode::kExpanded || modal_open_) {
    expanded_drag_offset_.reset();
    return;
  }
  POINT cursor{};
  RECT bounds{};
  if (!GetCursorPos(&cursor) || !GetWindowRect(window_, &bounds)) {
    expanded_drag_offset_.reset();
    return;
  }
  if (phase == "start") {
    expanded_drag_offset_ = POINT{cursor.x - bounds.left, cursor.y - bounds.top};
    opened_by_drag_ = false;
    return;
  }
  if (!expanded_drag_offset_) return;
  if (phase == "update" || phase == "end") {
    const RECT area = WorkArea(MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST));
    const LONG width = bounds.right - bounds.left;
    const LONG height = bounds.bottom - bounds.top;
    const LONG x = std::clamp(cursor.x - expanded_drag_offset_->x, area.left,
                              std::max(area.left, area.right - width));
    const LONG y = std::clamp(cursor.y - expanded_drag_offset_->y, area.top,
                              std::max(area.top, area.bottom - height));
    SetWindowPos(window_, nullptr, x, y, 0, 0,
                 SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE);
  }
  if (phase == "end") {
    expanded_drag_offset_.reset();
    const RECT area = WorkArea(MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST));
    if (!GetWindowRect(window_, &bounds) || area.bottom <= area.top) return;
    const LONG center_x = bounds.left + (bounds.right - bounds.left) / 2;
    const LONG center_y = bounds.top + (bounds.bottom - bounds.top) / 2;
    dock_left_ = center_x < area.left + (area.right - area.left) / 2;
    const int ratio = MulDiv(center_y - area.top, 1000, area.bottom - area.top);
    anchor_ = static_cast<DWORD>(std::clamp(ratio, 0, 1000));
    SavePreference(L"DrawerAnchor", anchor_);
    SavePreference(L"DockLeft", dock_left_);
    NotifyState();
  }
}

void DrawerWindow::MoveHandle(bool save) {
  if (!edge_ || mode_ != Mode::kCollapsed) return;
  POINT cursor{};
  if (!GetCursorPos(&cursor)) return;
  const HMONITOR monitor = MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
  const RECT area = WorkArea(monitor);
  if (area.bottom <= area.top || area.right <= area.left) return;
  const int ratio = MulDiv(cursor.y - area.top, 1000, area.bottom - area.top);
  anchor_ = static_cast<DWORD>(std::clamp(ratio, 0, 1000));

  const LONG span = area.right - area.left;
  bool dock_changed = false;
  if (!dock_left_ && cursor.x < area.left + span / 4) {
    dock_left_ = true;
    dock_changed = true;
  } else if (dock_left_ && cursor.x > area.right - span / 4) {
    dock_left_ = false;
    dock_changed = true;
  }

  // Move to the cursor's monitor if dragged across displays.
  if (MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST) != monitor) {
    SetWindowPos(window_, HWND_TOPMOST,
                 dock_left_ ? area.left : area.right - 14, area.top, 0, 0,
                 SWP_NOSIZE | SWP_NOACTIVATE);
  }
  PlaceDrawer();
  if (dock_changed) {
    SavePreference(L"DockLeft", dock_left_);
    NotifyState();
  }
  if (save) {
    SavePreference(L"DrawerAnchor", anchor_);
    SavePreference(L"DockLeft", dock_left_);
  }
}

void DrawerWindow::Activate() {
  background_ = false;
  HWND foreground = GetForegroundWindow();
  if (foreground && foreground != window_) previous_window_ = foreground;
  if (IsIconic(window_)) ShowWindow(window_, SW_RESTORE);
  if (!IsWindowVisible(window_)) ShowWindow(window_, SW_SHOW);
  SetForegroundWindow(window_);
}

void DrawerWindow::Hide() {
  if (edge_) SetMode(Mode::kCollapsed);
  else ShowWindow(window_, SW_MINIMIZE);
}

void DrawerWindow::Toggle() {
  if (login_visible_) {
    Activate();
  } else if (edge_) {
    if (mode_ == Mode::kExpanded) SetMode(Mode::kCollapsed);
    else SetMode(Mode::kExpanded, true);
  } else if (GetForegroundWindow() == window_ && !IsIconic(window_)) {
    Hide();
  } else {
    Activate();
  }
}

bool DrawerWindow::IsFullscreenAppActive() const {
  if (!edge_ || !hide_in_fullscreen_) return false;
  QUERY_USER_NOTIFICATION_STATE state = QUNS_ACCEPTS_NOTIFICATIONS;
  const bool have_state = SUCCEEDED(SHQueryUserNotificationState(&state));
  if (have_state &&
      (state == QUNS_RUNNING_D3D_FULL_SCREEN || state == QUNS_PRESENTATION_MODE)) {
    return true;
  }
  HWND fg = GetForegroundWindow();
  if (!fg || fg == window_ || fg == GetDesktopWindow() ||
      fg == GetShellWindow() || !IsWindowVisible(fg)) {
    return false;
  }
  wchar_t class_name[64]{};
  if (GetClassNameW(fg, class_name, static_cast<int>(ARRAYSIZE(class_name)))) {
    if (std::wcscmp(class_name, L"Progman") == 0 ||
        std::wcscmp(class_name, L"WorkerW") == 0 ||
        std::wcscmp(class_name, L"Shell_TrayWnd") == 0 ||
        std::wcscmp(class_name, L"Shell_SecondaryTrayWnd") == 0) {
      return false;
    }
  }
  HMONITOR fg_mon = MonitorFromWindow(fg, MONITOR_DEFAULTTONEAREST);
  HMONITOR drawer_mon = MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST);
  if (fg_mon != drawer_mon) return false;
  MONITORINFO mi{};
  mi.cbSize = sizeof(mi);
  if (!GetMonitorInfoW(drawer_mon, &mi)) return false;
  RECT rect{};
  if (FAILED(DwmGetWindowAttribute(fg, DWMWA_EXTENDED_FRAME_BOUNDS, &rect, sizeof(rect))) &&
      !GetWindowRect(fg, &rect)) {
    return false;
  }
  const bool covers_monitor =
      rect.left <= mi.rcMonitor.left && rect.top <= mi.rcMonitor.top &&
      rect.right >= mi.rcMonitor.right && rect.bottom >= mi.rcMonitor.bottom;
  if (!covers_monitor) return false;
  if (have_state && state == QUNS_BUSY) return true;
  const LONG_PTR style = GetWindowLongPtrW(fg, GWL_STYLE);
  const bool titled_maximized =
      IsZoomed(fg) != FALSE && (style & WS_CAPTION) == WS_CAPTION;
  return !titled_maximized;
}

void DrawerWindow::SyncFullscreenVisibility() {
  if (!edge_) {
    if (fullscreen_hidden_) {
      fullscreen_hidden_ = false;
      ShowWindow(window_, SW_SHOWNOACTIVATE);
    }
    return;
  }
  const bool should_hide =
      hide_in_fullscreen_ && mode_ != Mode::kExpanded &&
      !IsExternalOleDragActive() && IsFullscreenAppActive();
  if (should_hide) {
    if (mode_ == Mode::kDragGuide) SetMode(Mode::kCollapsed);
    if (!fullscreen_hidden_) {
      fullscreen_hidden_ = true;
      ShowWindow(window_, SW_HIDE);
    }
  } else if (fullscreen_hidden_) {
    fullscreen_hidden_ = false;
    if (!IsWindowVisible(window_)) ShowWindow(window_, SW_SHOWNOACTIVATE);
  }
}

void DrawerWindow::OnTimer() {
  if (modal_open_ || expanded_drag_offset_) return;
  if (++fullscreen_check_ticks_ >= 5) {
    fullscreen_check_ticks_ = 0;
    SyncFullscreenVisibility();
  }
  // An external drag is a request to show the receiving target. Clear an
  // earlier fullscreen hide before looking for the OLE capture window.
  if (fullscreen_hidden_ && IsExternalOleDragActive()) {
    fullscreen_hidden_ = false;
    ShowWindow(window_, SW_SHOWNOACTIVATE);
  }
  if (fullscreen_hidden_) return;
  POINT cursor{};
  RECT bounds{};
  if (!GetCursorPos(&cursor) || !GetWindowRect(window_, &bounds)) return;

  const bool mouse_down =
      GetAsyncKeyState(VK_LBUTTON) < 0 || GetAsyncKeyState(VK_RBUTTON) < 0;
  const HMONITOR pointer_monitor =
      MonitorFromPoint(cursor, MONITOR_DEFAULTTONEAREST);
  if (mode_ == Mode::kCollapsed) {
    if (!mouse_down || !IsExternalOleDragActive()) return;
    // Any external OLE DoDragDrop session (files or dragged text) shows the
    // edge guide pill immediately, matching macOS.
    guide_from_ole_drag_ = true;
    SetMode(Mode::kDragGuide, false,
            drawer_geometry::MonitorForPointerDrag(
                MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST),
                pointer_monitor, true));
    return;
  }
  if (mode_ == Mode::kDragGuide) {
    if (guide_from_ole_drag_ &&
        MonitorFromWindow(window_, MONITOR_DEFAULTTONEAREST) != pointer_monitor) {
      // Keep the receiving target under the pointer while an OLE drag crosses
      // displays. Re-layout also applies the destination monitor's DPI.
      PlaceDrawer(pointer_monitor);
      if (!GetWindowRect(window_, &bounds)) return;
    }
    const int margin =
        MulDiv(32, static_cast<int>(GetDpiForWindow(window_)), 96);
    InflateRect(&bounds, margin, margin);
    const bool near_guide = PtInRect(&bounds, cursor) != FALSE;
    const bool ole_active = IsOleDragActive();
    const bool dragging =
        mouse_down && (guide_from_ole_drag_ ? ole_active : near_guide);
    const ULONGLONG now = GetTickCount64();
    if (dragging) {
      drag_guide_timeout_ = 0;
      if (near_guide && now >= drag_guide_open_at_) {
        opened_by_drag_ = true;
        SetMode(Mode::kExpanded, false, pointer_monitor);
      }
    } else if (guide_from_ole_drag_ && !mouse_down && !ole_active) {
      SetMode(Mode::kCollapsed);
    } else if (!drag_guide_timeout_) {
      drag_guide_timeout_ = now + 450;
    } else if (now >= drag_guide_timeout_) {
      SetMode(Mode::kCollapsed);
    }
  } else if (opened_by_drag_) {
    if (mouse_down) return;
    opened_by_drag_ = false;
    if (!pinned_ && !PtInRect(&bounds, cursor)) SetMode(Mode::kCollapsed);
  } else if (mode_ == Mode::kExpanded && !pinned_ && mouse_down &&
             !IsOleDragActive() && !PtInRect(&bounds, cursor) &&
             GetForegroundWindow() != window_) {
    SetMode(Mode::kCollapsed);
  }
}

void DrawerWindow::UpdateTaskbar() {
  if (!edge_) return;  // Regular windows always use the taskbar.
  const bool visible = IsWindowVisible(window_) != FALSE;
  const bool foreground = GetForegroundWindow() == window_;
  if (visible) ShowWindow(window_, SW_HIDE);
  PlaceDrawer();
  if (visible) ShowWindow(window_, SW_SHOWNOACTIVATE);
  if (foreground && mode_ == Mode::kExpanded) Activate();
}

bool DrawerWindow::AddTrayIcon() {
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = window_;
  icon.uID = 1;
  icon.uFlags = NIF_ICON | NIF_MESSAGE | NIF_TIP;
  icon.uCallbackMessage = kTrayMessage;
  icon.hIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcscpy_s(icon.szTip, L"DropDrawer");
  return Shell_NotifyIconW(NIM_ADD, &icon) != FALSE;
}

// A toast under the installer's app ID; clicking it opens the drawer. Where
// Windows can't show one (a build run without installing, or Windows before
// 10), a tray balloon instead, which opens the drawer on click too.
void DrawerWindow::ShowNotification(const std::wstring& title, const std::wstring& body, const std::string& item) {
  const HWND window = window_;
  const WPARAM key = ++next_notification_;
  notifications_[key] = item;
  if (notifications_.size() > 128) notifications_.erase(notifications_.begin());
  const bool shown = toast::Show(title, body, [window, key] {
    // Called on a background thread: hand it to the window's thread.
    PostMessageW(window, kActivateDrawerMessage, key, 0);
  });
  if (!shown) {
    balloon_notification_ = key;
    ShowBalloon(title, body);
  }
}

// A tray balloon. Without a tray icon there is nowhere to attach it, so
// nothing is shown.
void DrawerWindow::ShowBalloon(const std::wstring& title, const std::wstring& body) {
  NOTIFYICONDATAW icon{};
  icon.cbSize = sizeof(icon);
  icon.hWnd = window_;
  icon.uID = 1;
  icon.uFlags = NIF_INFO;
  icon.dwInfoFlags = NIIF_USER | NIIF_LARGE_ICON;
  icon.hBalloonIcon = LoadIconW(GetModuleHandleW(nullptr), MAKEINTRESOURCEW(IDI_APP_ICON));
  wcsncpy_s(icon.szInfoTitle, title.c_str(), _TRUNCATE);
  wcsncpy_s(icon.szInfo, body.c_str(), _TRUNCATE);
  Shell_NotifyIconW(NIM_MODIFY, &icon);
}

std::wstring DrawerWindow::Text(const char* key, const wchar_t* fallback) const {
  const auto it = strings_.find(key);
  return it == strings_.end() ? std::wstring(fallback) : it->second;
}

void DrawerWindow::ShowTrayMenu() {
  POINT cursor{};
  if (!GetCursorPos(&cursor)) return;
  HMENU menu = CreatePopupMenu();
  if (!menu) return;
  if (login_visible_) {
    AppendMenuW(menu, MF_STRING, 1, Text("showLoginWindow", L"打开登录窗口").c_str());
  } else {
    AppendMenuW(menu, MF_STRING, 1, Text("trayToggle", L"展开 / 收起").c_str());
    AppendMenuW(menu, MF_STRING, 2,
                (edge_ ? Text("trayRegularWindow", L"常规窗口")
                       : Text("trayEdgeDrawer", L"边缘抽屉")).c_str());
    AppendMenuW(menu, MF_STRING, 3,
                (dock_left_ ? Text("dockRight", L"停靠右侧")
                            : Text("dockLeft", L"停靠左侧")).c_str());
  }
  AppendMenuW(menu, MF_SEPARATOR, 0, nullptr);
  AppendMenuW(menu, MF_STRING, 4, Text("quit", L"退出应用").c_str());
  const bool was_modal = modal_open_;
  modal_open_ = true;
  SetForegroundWindow(window_);
  const BOOL selected = TrackPopupMenu(menu, TPM_RETURNCMD | TPM_RIGHTBUTTON,
                                       cursor.x, cursor.y, 0, window_, nullptr);
  PostMessageW(window_, WM_NULL, 0, 0);
  DestroyMenu(menu);
  switch (selected) {
    case 1:
      if (login_visible_) Activate();
      else if (edge_) Toggle();
      else if (IsWindowVisible(window_) && !IsIconic(window_)) Hide();
      else Activate();
      break;
    case 2: SetEdgeMode(!edge_); Activate(); break;
    case 3: SetDockLeft(!dock_left_); break;
    case 4:
      if (active_transfer_count_ > 0) {
        std::wstring title =
            Text("quitActiveTitle", L"还有 {count} 项传输正在进行");
        const auto at = title.find(L"{count}");
        if (at != std::wstring::npos) {
          title.replace(at, 7, std::to_wstring(active_transfer_count_));
        }
        const std::wstring msg =
            title + L"\n\n" +
            Text("quitActiveMessage",
                 L"退出软件会中断当前传输，下次打开时未完成的云盘上传会自动续传。是否仍要退出？");
        if (MessageBoxW(window_, msg.c_str(), L"DropDrawer",
                        MB_YESNO | MB_ICONWARNING | MB_DEFBUTTON2) != IDYES) {
          break;
        }
      }
      PostMessageW(window_, kQuitMessage, 0, 0);
      break;
  }
  modal_open_ = was_modal;
}

bool DrawerWindow::RegisterShortcut() {
  if (shortcut_registered_) UnregisterHotKey(window_, kShortcutId);
  shortcut_registered_ = shortcut_enabled_ &&
      RegisterHotKey(window_, kShortcutId, shortcut_modifiers_ | MOD_NOREPEAT,
                     shortcut_key_) != FALSE;
  return shortcut_registered_;
}

bool DrawerWindow::SetShortcut(UINT key, UINT modifiers) {
  if (!key || key > 0xFE || IsModifier(key)) return false;
  const UINT old_key = shortcut_key_;
  const UINT old_modifiers = shortcut_modifiers_;
  shortcut_key_ = key;
  shortcut_modifiers_ = modifiers;
  if (shortcut_enabled_ && !RegisterShortcut()) {
    shortcut_key_ = old_key;
    shortcut_modifiers_ = old_modifiers;
    RegisterShortcut();
    NotifyState();
    return false;
  }
  SavePreference(L"ShortcutKey", shortcut_key_);
  SavePreference(L"ShortcutModifiers", shortcut_modifiers_);
  NotifyState();
  return true;
}

std::string DrawerWindow::ShortcutLabel() const {
  std::string label;
  if (shortcut_modifiers_ & MOD_CONTROL) label += "Ctrl+";
  if (shortcut_modifiers_ & MOD_ALT) label += "Alt+";
  if (shortcut_modifiers_ & MOD_SHIFT) label += "Shift+";
  if (shortcut_modifiers_ & MOD_WIN) label += "Win+";
  if (shortcut_key_ >= VK_F1 && shortcut_key_ <= VK_F24) {
    return label + "F" + std::to_string(shortcut_key_ - VK_F1 + 1);
  }
  if (shortcut_key_ >= 'A' && shortcut_key_ <= 'Z') {
    return label + static_cast<char>(shortcut_key_);
  }
  if (shortcut_key_ >= '0' && shortcut_key_ <= '9') {
    return label + static_cast<char>(shortcut_key_);
  }
  const UINT scan = MapVirtualKeyW(shortcut_key_, MAPVK_VK_TO_VSC_EX);
  wchar_t name[64]{};
  const LONG key_info = static_cast<LONG>(((scan & 0xFF) << 16) |
                                         ((scan & 0xFF00) ? (1 << 24) : 0));
  if (GetKeyNameTextW(key_info, name, static_cast<int>(ARRAYSIZE(name)))) {
    return label + Utf8FromUtf16(name);
  }
  return label + std::to_string(shortcut_key_);
}

void DrawerWindow::FinishRecording(bool recorded, bool ok) {
  if (!recording_) return;
  if (!recorded) RegisterShortcut();
  recording_->Success(Value(Map{{Value("recorded"), Value(recorded)},
                                {Value("ok"), Value(ok)},
                                {Value("label"), Value(ShortcutLabel())}}));
  recording_.reset();
  NotifyState();
}

bool DrawerWindow::HandleKeyboard(const MSG& message) {
  if ((message.message != WM_KEYDOWN && message.message != WM_SYSKEYDOWN) ||
      (message.hwnd != window_ && !IsChild(window_, message.hwnd))) {
    return false;
  }
  const auto key = static_cast<UINT>(message.wParam);
  const UINT modifiers = KeyboardModifiers();
  const bool repeat = (message.lParam & (static_cast<LPARAM>(1) << 30)) != 0;
  if (recording_) {
    if (repeat || IsModifier(key)) return true;
    if (key == VK_ESCAPE) {
      FinishRecording(false, false);
    } else if ((modifiers & (MOD_CONTROL | MOD_ALT | MOD_WIN)) ||
               (key >= VK_F1 && key <= VK_F24)) {
      FinishRecording(true, SetShortcut(key, modifiers));
    }
    return true;
  }
  if (modal_open_) return false;
  if (shortcut_enabled_ && !shortcut_registered_ && key == shortcut_key_ &&
      modifiers == shortcut_modifiers_) {
    if (!repeat) Toggle();
    return true;
  }
  if (edge_ && mode_ == Mode::kExpanded && key == VK_ESCAPE && !modifiers) {
    if (!repeat) SetMode(Mode::kCollapsed);
    return true;
  }
  if (main_drawer_active_ && key == 'V' && modifiers == MOD_CONTROL) {
    if (!repeat) channel_.InvokeMethod("onPasteShortcut", nullptr);
    return true;
  }
  return false;
}

std::optional<LRESULT> DrawerWindow::HandleMessage(UINT message, WPARAM wparam,
                                                   LPARAM lparam) {
  if (message == taskbar_created_ && taskbar_created_) {
    tray_added_ = AddTrayIcon();
    UpdateTaskbar();
    return 0;
  }
  switch (message) {
    case WM_TIMER:
      if (wparam == kDrawerTimer) {
        OnTimer();
        return 0;
      }
      if (wparam == kRevealTimer) {
        Reveal();
        return 0;
      }
      break;
    case WM_HOTKEY:
      if (wparam == kShortcutId && shortcut_registered_ && !modal_open_) {
        Toggle();
        return 0;
      }
      break;
    case WM_CLOSE:
      if (tray_added_) {
        Hide();
        return 0;
      }
      break;
    case WM_QUERYENDSESSION:
      // Allow OS shutdown and installer Restart Manager to close cleanly.
      return TRUE;
    case WM_ENDSESSION:
      if (wparam != FALSE) {
        DestroyWindow(window_);
      }
      return 0;
    case WM_ACTIVATE:
      if (LOWORD(wparam) == WA_INACTIVE && recording_) {
        FinishRecording(false, false);
      }
      if (LOWORD(wparam) == WA_INACTIVE && edge_ &&
          mode_ == Mode::kExpanded && !pinned_ && !opened_by_drag_ && !modal_open_ &&
          !expanded_drag_offset_ && !IsOleDragActive()) {
        POINT cursor{};
        RECT bounds{};
        if (GetCursorPos(&cursor) && GetWindowRect(window_, &bounds) &&
            !PtInRect(&bounds, cursor) &&
            (GetAsyncKeyState(VK_LBUTTON) < 0 || GetAsyncKeyState(VK_RBUTTON) < 0)) {
          PostMessageW(window_, kOutsideClickMessage, 0, 0);
        }
      }
      break;
    case kOutsideClickMessage:
      if (!pinned_ && !modal_open_ && !expanded_drag_offset_ &&
          !IsOleDragActive() && GetForegroundWindow() != window_) {
        SetMode(Mode::kCollapsed);
      }
      return 0;
    case WM_DPICHANGED:
      if (expanded_drag_offset_) {
        const auto* suggested = reinterpret_cast<const RECT*>(lparam);
        const LONG width = suggested->right - suggested->left;
        const LONG height = suggested->bottom - suggested->top;
        SetWindowPos(window_, nullptr, suggested->left, suggested->top, width,
                     height, SWP_NOZORDER | SWP_NOACTIVATE);
        UpdateDrawerRegion(width, height, static_cast<int>(LOWORD(wparam)));
        return 0;
      }
      if (edge_) {
        PlaceDrawer();
        return 0;
      }
      break;
    case WM_DISPLAYCHANGE:
      if (edge_) PlaceDrawer();
      break;
    case kActivateDrawerMessage:
      SetMode(Mode::kExpanded, true);
      if (auto it = notifications_.find(wparam); it != notifications_.end()) {
        if (!it->second.empty()) {
          channel_.InvokeMethod("onNotificationClicked", std::make_unique<Value>(it->second));
        }
        notifications_.erase(it);
      }
      return 0;
    case WM_COPYDATA: {
      const auto* data = reinterpret_cast<const COPYDATASTRUCT*>(lparam);
      if (!data || data->dwData != kOpenFilesCopyData || !data->lpData) break;
      const auto* text = static_cast<const wchar_t*>(data->lpData);
      const size_t count = data->cbData / sizeof(wchar_t);
      List files;
      size_t start = 0;
      for (size_t i = 0; i < count; ++i) {
        if (text[i] != L'\0') continue;
        if (i > start) {
          files.emplace_back(Utf8FromUtf16(std::wstring(text + start, i - start).c_str()));
        }
        start = i + 1;
      }
      if (!files.empty()) {
        channel_.InvokeMethod("onOpenFiles", std::make_unique<Value>(std::move(files)));
      }
      SetMode(Mode::kExpanded, true);
      return TRUE;
    }
    case kQuitMessage:
      DestroyWindow(window_);
      return 0;
    case kTrayMessage:
      if (lparam == WM_RBUTTONUP) ShowTrayMenu();
      if (lparam == NIN_BALLOONUSERCLICK) PostMessageW(window_, kActivateDrawerMessage, balloon_notification_, 0);
      if (lparam == WM_LBUTTONUP) {
        if (edge_) Toggle();
        else Activate();
      }
      return 0;
  }
  return std::nullopt;
}
