#ifndef RUNNER_DRAWER_WINDOW_H_
#define RUNNER_DRAWER_WINDOW_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

#include "../../desktop/drag_placement.h"
#include "shortcut_portal.h"

#include <map>
#include <string>
#include <vector>

// The Linux side of `com.dropdrawer/drawer_window`: the edge drawer, global
// shortcut, tray icon and window preferences, modelled on the Windows runner
// (app/windows/runner/drawer_window.cpp) so the Dart side treats both alike.
//
// The edge drawer needs X11 (XWayland included): Wayland does not let an app
// place its own window at the screen edge. main.cc therefore prefers the X11
// backend; on a Wayland-only display the app stays a regular window and
// reports `edgeDrawerSupported: false`.
class DrawerWindow {
 public:
  DrawerWindow(GtkApplication* application, GtkWindow* window, FlView* view,
               bool background);
  ~DrawerWindow();

  DrawerWindow(const DrawerWindow&) = delete;
  DrawerWindow& operator=(const DrawerWindow&) = delete;

  // Flutter drew its first frame.
  void OnFirstFrame();
  // Another launch of the app asked to show the drawer.
  void ShowFromLauncher();
  // Files another launch handed over ("Open with", `--add`): into the drawer.
  void ShowItem(const gchar* id);
  void OpenFiles(const std::vector<std::string>& paths);

 private:
  using Mode = dropdrawer::DrawerMode;
  static const char* ModeName(Mode mode);

  // Channel
  static void MethodCallCb(FlMethodChannel* channel, FlMethodCall* call,
                           gpointer user_data);
  void HandleCall(FlMethodCall* call);
  FlValue* State() const;
  void NotifyState();

  // Edge drawer
  void SetEdgeMode(bool enabled);
  void SetMode(Mode mode, bool activate = false, GdkMonitor* monitor = nullptr);
  void SetDockLeft(bool left);
  void BeginLayoutChange(GdkMonitor* monitor = nullptr);
  void PlaceDrawer(GdkMonitor* monitor = nullptr);
  void ApplyShape();
  void ApplyEdgeChrome(bool edge);
  void UpdateTaskbarHint();
  void SendPendingNotify();
  void Reveal();
  void DragExpandedDrawer(const std::string& phase);
  void MoveHandle(bool save);
  void Present();
  void Hide();
  void Toggle();
  void OnTimer();
  bool IsFullscreenAppActive() const;
  void SyncFullscreenVisibility();
  bool PointerState(int* x, int* y) const;
  bool WindowBounds(GdkRectangle* bounds) const;

  // Shortcut
  bool RegisterShortcut();
  void UnregisterShortcut();
  bool SetShortcut(guint key, guint modifiers);
  std::string ShortcutLabel() const;
  void FinishRecording(bool recorded, bool ok);
  bool OnKeyPress(GdkEventKey* event);
  GdkFilterReturn OnXEvent(void* xevent);

  // Tray
  void AddTray();
  void UpdateTrayLabels();
  void QuitFromTray();
  std::string Text(const char* key, const char* fallback) const;

  void Quit();
  int LoadPreference(const char* key, int fallback) const;
  void SavePreference(const char* key, int value) const;

  static gboolean OnDeleteEvent(GtkWidget* widget, GdkEvent* event,
                                gpointer user_data);
  static gboolean OnKeyPressEvent(GtkWidget* widget, GdkEventKey* event,
                                  gpointer user_data);
  static gboolean OnConfigureEvent(GtkWidget* widget, GdkEventConfigure* event,
                                   gpointer user_data);
  static gboolean OnFocusOutEvent(GtkWidget* widget, GdkEventFocus* event,
                                  gpointer user_data);
  static gboolean OnDraw(GtkWidget* widget, cairo_t* cr, gpointer user_data);
  static GdkFilterReturn XEventFilter(GdkXEvent* xevent, GdkEvent* event,
                                      gpointer user_data);

  GtkApplication* application_;
  GtkWindow* window_;
  FlMethodChannel* channel_ = nullptr;
  FlMethodCall* recording_ = nullptr;

  // X11 (XWayland included): edge drawer and XGrabKey shortcut available.
  bool x11_ = false;
  // Running inside a Wayland session (through XWayland when x11_ is set):
  // X11 key grabs only see keys sent to X11 windows there, so none.
  bool wayland_session_ = false;
  int xfixes_event_base_ = -1;
  unsigned long xdnd_selection_ = 0;
  // Another app / this app started a drag (XDND) and the button is still down.
  bool external_drag_ = false;
  bool own_drag_ = false;

  Mode mode_ = Mode::kExpanded;
  bool background_;
  bool first_frame_ = false;
  bool edge_ = false;
  bool pinned_ = false;
  bool guide_from_drag_ = false;
  bool opened_by_drag_ = false;
  bool modal_open_ = false;
  // Set while the window has changed mode but Flutter has not drawn it yet;
  // the window is shaped empty so the old layout is never shown stretched.
  bool reveal_pending_ = false;
  bool notify_pending_ = false;
  int target_width_ = 0;
  int target_height_ = 0;
  int target_x_ = 0;
  int target_y_ = 0;
  // The window manager may place the window before it has shrunk; move it
  // again once the new size is in (at most once per placement).
  bool recheck_position_ = false;
  guint timer_id_ = 0;
  guint reveal_timer_id_ = 0;
  guint notify_timer_id_ = 0;
  gint64 drag_guide_timeout_ = 0;
  gint64 drag_guide_open_at_ = 0;
  bool has_drag_offset_ = false;
  int drag_offset_x_ = 0;
  int drag_offset_y_ = 0;
  bool have_regular_bounds_ = false;
  GdkRectangle regular_bounds_{};
  int active_transfer_count_ = 0;
  std::map<std::string, std::string> strings_;

  bool dock_left_ = false;
  bool show_taskbar_ = false;
  bool hide_in_fullscreen_ = false;
  bool fullscreen_hidden_ = false;
  int fullscreen_check_ticks_ = 0;
  int anchor_ = 500;

  bool shortcut_enabled_ = true;
  bool shortcut_registered_ = false;
  std::shared_ptr<ShortcutPortal> portal_;
  std::string portal_label_;
  // Windows virtual-key code and MOD_* bits, as the Dart presets send them.
  guint shortcut_key_ = 'D';
  guint shortcut_modifiers_ = 0;
  guint grabbed_keycode_ = 0;
  unsigned int grabbed_x_modifiers_ = 0;

  void* tray_library_ = nullptr;
  void* indicator_ = nullptr;
  bool tray_added_ = false;
  GtkWidget* tray_menu_ = nullptr;
  GtkWidget* tray_toggle_ = nullptr;
  GtkWidget* tray_mode_ = nullptr;
  GtkWidget* tray_dock_ = nullptr;
  GtkWidget* tray_quit_ = nullptr;
};

#endif  // RUNNER_DRAWER_WINDOW_H_
