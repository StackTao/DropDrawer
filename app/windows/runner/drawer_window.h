#ifndef RUNNER_DRAWER_WINDOW_H_
#define RUNNER_DRAWER_WINDOW_H_

#include <windows.h>
#include <flutter/encodable_value.h>
#include <flutter/method_channel.h>

#include <map>
#include <memory>
#include <optional>
#include <string>

#include "../../desktop/drag_placement.h"

inline constexpr UINT kActivateDrawerMessage = WM_APP + 4;
// WM_COPYDATA tag for files a second launch (`--add`, from Send To or the
// right-click entry) hands to the running instance: NUL-separated UTF-16.
inline constexpr ULONG_PTR kOpenFilesCopyData = 0x44444146;  // 'DDAF'
inline constexpr wchar_t kDropDrawerTitle[] = L"DropDrawer";

class DrawerWindow {
 public:
  DrawerWindow(HWND window, flutter::BinaryMessenger* messenger, bool background);
  ~DrawerWindow();

  std::optional<LRESULT> HandleMessage(UINT message, WPARAM wparam,
                                       LPARAM lparam);
  bool HandleKeyboard(const MSG& message);

 private:
  using Result = flutter::MethodResult<flutter::EncodableValue>;
  using Mode = dropdrawer::DrawerMode;
  static const char* ModeName(Mode mode);

  void HandleCall(const flutter::MethodCall<flutter::EncodableValue>& call,
                  std::unique_ptr<Result> result);
  flutter::EncodableMap State() const;
  void NotifyState();
  void SetEdgeMode(bool enabled);
  void SetMode(Mode mode, bool activate = false, HMONITOR placement_monitor = nullptr);
  void SetDockLeft(bool left);
  void PlaceDrawer(HMONITOR monitor = nullptr);
  void UpdateDrawerRegion(LONG width, LONG height, int dpi);
  void Reveal();
  void ApplyBackdrop();
  void DragExpandedDrawer(const std::string& phase);
  void MoveHandle(bool save);
  void Toggle();
  void Hide();
  void Activate();
  void OnTimer();
  bool IsFullscreenAppActive() const;
  void SyncFullscreenVisibility();
  void UpdateTaskbar();
  bool AddTrayIcon();
  void ShowNotification(const std::wstring& title, const std::wstring& body, const std::string& item);
  void ShowBalloon(const std::wstring& title, const std::wstring& body);
  void ShowTrayMenu();
  bool RegisterShortcut();
  bool SetShortcut(UINT key, UINT modifiers);
  std::string ShortcutLabel() const;
  // Tray menu and dialog text in the app language (see setNativeStrings).
  std::wstring Text(const char* key, const wchar_t* fallback) const;
  void FinishRecording(bool recorded, bool ok);

  HWND window_;
  flutter::MethodChannel<flutter::EncodableValue> channel_;
  std::unique_ptr<Result> recording_;
  RECT regular_bounds_{};
  std::optional<POINT> expanded_drag_offset_;
  LONG_PTR regular_style_;
  LONG_PTR regular_ex_style_;
  HWND previous_window_ = nullptr;
  ULONGLONG drag_guide_timeout_ = 0;
  ULONGLONG drag_guide_open_at_ = 0;
  UINT taskbar_created_;
  Mode mode_ = Mode::kExpanded;
  bool background_;
  bool edge_ = false;
  bool login_visible_ = false;
  bool pinned_ = false;
  bool guide_from_ole_drag_ = false;
  bool placing_drawer_ = false;
  // Set while the window has changed mode but Flutter has not drawn it yet;
  // the window stays invisible so the old layout is never shown stretched.
  bool reveal_pending_ = false;
  // Mica/Acrylic system backdrop (Windows 11 22H2+). `backdrop_active_` is
  // whether DWM accepted it; Flutter paints a translucent surface only then.
  bool backdrop_enabled_ = true;
  bool backdrop_active_ = false;
  bool opened_by_drag_ = false;
  bool modal_open_ = false;
  bool main_drawer_active_ = false;
  int active_transfer_count_ = 0;
  WPARAM next_notification_ = 0;
  std::map<WPARAM, std::string> notifications_;
  WPARAM balloon_notification_ = 0;
  std::map<std::string, std::wstring> strings_;
  bool dock_left_ = false;
  bool show_taskbar_ = false;
  bool hide_in_fullscreen_ = false;
  bool fullscreen_hidden_ = false;
  int fullscreen_check_ticks_ = 0;
  bool tray_added_ = false;
  bool shortcut_enabled_ = true;
  bool shortcut_registered_ = false;
  UINT shortcut_key_ = 'D';
  UINT shortcut_modifiers_ = MOD_ALT | MOD_SHIFT;
  DWORD anchor_ = 500;
};

#endif  // RUNNER_DRAWER_WINDOW_H_
