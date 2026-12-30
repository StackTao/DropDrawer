#include "drawer_window.h"
#include "drag_geometry.h"

#include <dlfcn.h>

#include <algorithm>
#include <cmath>
#include <cstdint>

#include "desktop_files.h"
#include "linux_update.h"

// X11 headers come last: they #define names such as None, Status and Bool.
#include <gdk/gdkx.h>
#include <X11/Xatom.h>
#include <X11/Xlib.h>
#include <X11/extensions/Xfixes.h>
#include <X11/keysym.h>

namespace {

constexpr char kChannelName[] = "com.dropdrawer/drawer_window";
constexpr guint kRevealFallbackMs = 160;
// How long to wait for the window manager to apply a new size before telling
// Flutter anyway.
constexpr guint kResizeFallbackMs = 120;

// Same MOD_* bits as Windows (RegisterHotKey): the Dart presets and the
// stored preference use them on both platforms.
constexpr guint kModAlt = 0x1;
constexpr guint kModControl = 0x2;
constexpr guint kModShift = 0x4;
constexpr guint kModSuper = 0x8;

// Windows virtual-key codes for the keys a shortcut may use.
constexpr guint kVkSpace = 0x20;
constexpr guint kVkF1 = 0x70;
constexpr guint kVkF24 = 0x87;

// ---------------------------------------------------------------------------
// Arguments

FlValue* Arg(FlValue* args, const char* key) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  return fl_value_lookup_string(args, key);
}

bool ArgBool(FlValue* args, const char* key) {
  FlValue* value = Arg(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_BOOL &&
         fl_value_get_bool(value);
}

int64_t ArgInt(FlValue* args, const char* key) {
  FlValue* value = Arg(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_INT
             ? fl_value_get_int(value)
             : 0;
}

std::string ArgString(FlValue* args, const char* key) {
  FlValue* value = Arg(args, key);
  return value != nullptr && fl_value_get_type(value) == FL_VALUE_TYPE_STRING
             ? std::string(fl_value_get_string(value))
             : std::string();
}

guint PresetModifiers(FlValue* names) {
  guint modifiers = 0;
  if (names == nullptr || fl_value_get_type(names) != FL_VALUE_TYPE_LIST) {
    return modifiers;
  }
  for (size_t i = 0; i < fl_value_get_length(names); ++i) {
    FlValue* item = fl_value_get_list_value(names, i);
    if (fl_value_get_type(item) != FL_VALUE_TYPE_STRING) continue;
    const std::string name = fl_value_get_string(item);
    if (name == "control") modifiers |= kModControl;
    if (name == "option") modifiers |= kModAlt;
    if (name == "shift") modifiers |= kModShift;
    if (name == "command") modifiers |= kModSuper;
  }
  return modifiers;
}

gint64 NowMs() { return g_get_monotonic_time() / 1000; }

// ---------------------------------------------------------------------------
// Keys

// Windows virtual-key code -> X keysym; 0 when the key cannot be a shortcut.
KeySym KeysymForKey(guint key) {
  if (key >= 'A' && key <= 'Z') return XK_a + (key - 'A');
  if (key >= '0' && key <= '9') return XK_0 + (key - '0');
  if (key >= kVkF1 && key <= kVkF24) return XK_F1 + (key - kVkF1);
  if (key == kVkSpace) return XK_space;
  return 0;
}

// GDK key value -> Windows virtual-key code; 0 for anything else.
guint KeyForKeyval(guint keyval) {
  const guint upper = gdk_keyval_to_upper(keyval);
  if (upper >= GDK_KEY_A && upper <= GDK_KEY_Z) return 'A' + (upper - GDK_KEY_A);
  if (keyval >= GDK_KEY_0 && keyval <= GDK_KEY_9) return '0' + (keyval - GDK_KEY_0);
  if (keyval >= GDK_KEY_F1 && keyval <= GDK_KEY_F24) {
    return kVkF1 + (keyval - GDK_KEY_F1);
  }
  if (keyval == GDK_KEY_space) return kVkSpace;
  return 0;
}

bool IsModifierKeyval(guint keyval) {
  switch (keyval) {
    case GDK_KEY_Shift_L:
    case GDK_KEY_Shift_R:
    case GDK_KEY_Control_L:
    case GDK_KEY_Control_R:
    case GDK_KEY_Alt_L:
    case GDK_KEY_Alt_R:
    case GDK_KEY_Meta_L:
    case GDK_KEY_Meta_R:
    case GDK_KEY_Super_L:
    case GDK_KEY_Super_R:
    case GDK_KEY_ISO_Level3_Shift:
      return true;
    default:
      return false;
  }
}

guint ModifiersForState(guint state) {
  guint modifiers = 0;
  if (state & GDK_CONTROL_MASK) modifiers |= kModControl;
  if (state & GDK_MOD1_MASK) modifiers |= kModAlt;
  if (state & GDK_SHIFT_MASK) modifiers |= kModShift;
  if (state & (GDK_SUPER_MASK | GDK_MOD4_MASK)) modifiers |= kModSuper;
  return modifiers;
}

unsigned int XModifiersFor(guint modifiers) {
  unsigned int mask = 0;
  if (modifiers & kModControl) mask |= ControlMask;
  if (modifiers & kModAlt) mask |= Mod1Mask;
  if (modifiers & kModShift) mask |= ShiftMask;
  if (modifiers & kModSuper) mask |= Mod4Mask;
  return mask;
}

// A key grab must also match with Caps Lock and Num Lock on.
constexpr unsigned int kLockVariants[] = {0, LockMask, Mod2Mask,
                                          LockMask | Mod2Mask};

// ---------------------------------------------------------------------------
// Shapes

// A rounded rectangle as rows of rectangles, for the XShape of the edge
// window (the X server has no anti-aliased window corners).
cairo_region_t* RoundedRegion(int width, int height, int radius) {
  cairo_region_t* region = cairo_region_create();
  radius = std::max(0, std::min(radius, std::min(width, height) / 2));
  for (int row = 0; row < radius; ++row) {
    const double dy = radius - row - 0.5;
    const int inset =
        radius - static_cast<int>(std::lround(std::sqrt(radius * radius - dy * dy)));
    const cairo_rectangle_int_t top = {inset, row, width - 2 * inset, 1};
    const cairo_rectangle_int_t bottom = {inset, height - 1 - row,
                                          width - 2 * inset, 1};
    cairo_region_union_rectangle(region, &top);
    cairo_region_union_rectangle(region, &bottom);
  }
  const cairo_rectangle_int_t middle = {0, radius, width, height - 2 * radius};
  cairo_region_union_rectangle(region, &middle);
  return region;
}

// ---------------------------------------------------------------------------
// Tray (StatusNotifierItem through libayatana-appindicator, loaded at run
// time so the app still starts where the library is missing)

using IndicatorNewFn = void* (*)(const gchar*, const gchar*, int);
using IndicatorSetStatusFn = void (*)(void*, int);
using IndicatorSetMenuFn = void (*)(void*, GtkMenu*);
using IndicatorSetStringFn = void (*)(void*, const gchar*);
constexpr int kIndicatorCategoryApplicationStatus = 0;
constexpr int kIndicatorStatusActive = 1;

// A tray icon only shows when a StatusNotifier host runs (KDE, most panels;
// GNOME needs the AppIndicator extension).
bool HasStatusNotifierHost() {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  if (bus == nullptr) return false;
  g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
      bus, "org.freedesktop.DBus", "/org/freedesktop/DBus",
      "org.freedesktop.DBus", "NameHasOwner",
      g_variant_new("(s)", "org.kde.StatusNotifierWatcher"),
      G_VARIANT_TYPE("(b)"), G_DBUS_CALL_FLAGS_NONE, 1000, nullptr, nullptr);
  gboolean has_owner = FALSE;
  if (reply != nullptr) g_variant_get(reply, "(b)", &has_owner);
  return has_owner;
}

std::string ExecutableDir() {
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe == nullptr) return std::string();
  g_autofree gchar* dir = g_path_get_dirname(exe);
  return std::string(dir);
}

}  // namespace

// ===========================================================================

const char* DrawerWindow::ModeName(Mode mode) {
  return mode == Mode::kExpanded    ? "expanded"
         : mode == Mode::kDragGuide ? "drag_pill"
                                    : "collapsed";
}

DrawerWindow::DrawerWindow(GtkApplication* application, GtkWindow* window,
                           FlView* view, bool background)
    : application_(application), window_(window), background_(background) {
  GdkDisplay* display = gdk_display_get_default();
  x11_ = GDK_IS_X11_DISPLAY(display);
  wayland_session_ = g_getenv("WAYLAND_DISPLAY") != nullptr;

  dock_left_ = LoadPreference("DockLeft", 0) != 0;
  show_taskbar_ = LoadPreference("ShowTaskbar", 0) != 0;
  hide_in_fullscreen_ = LoadPreference("HideInFullscreen", 0) != 0;
  shortcut_enabled_ = LoadPreference("ShortcutEnabled", wayland_session_ ? 0 : 1) != 0;
  shortcut_key_ = static_cast<guint>(LoadPreference("ShortcutKey", 'D'));
  shortcut_modifiers_ =
      static_cast<guint>(LoadPreference("ShortcutModifiers", kModAlt | kModShift));
  anchor_ = std::clamp(LoadPreference("DrawerAnchor", 500), 0, 1000);

  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(FL_PLUGIN_REGISTRY(view),
                                                  "DropDrawerWindow");
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  channel_ = fl_method_channel_new(fl_plugin_registrar_get_messenger(registrar),
                                   kChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel_, MethodCallCb, this,
                                            nullptr);

  g_signal_connect(window_, "delete-event", G_CALLBACK(OnDeleteEvent), this);
  g_signal_connect(window_, "key-press-event", G_CALLBACK(OnKeyPressEvent), this);
  g_signal_connect(window_, "configure-event", G_CALLBACK(OnConfigureEvent), this);
  g_signal_connect(window_, "focus-out-event", G_CALLBACK(OnFocusOutEvent), this);
  g_signal_connect(window_, "draw", G_CALLBACK(OnDraw), this);

  if (x11_) {
    Display* xdisplay = GDK_DISPLAY_XDISPLAY(display);
    int error_base = 0;
    if (XFixesQueryExtension(xdisplay, &xfixes_event_base_, &error_base)) {
      // Every drag-and-drop source takes this selection when a drag starts.
      xdnd_selection_ = XInternAtom(xdisplay, "XdndSelection", False);
      XFixesSelectSelectionInput(xdisplay, DefaultRootWindow(xdisplay),
                                 xdnd_selection_,
                                 XFixesSetSelectionOwnerNotifyMask);
    } else {
      xfixes_event_base_ = -1;
    }
    gdk_window_add_filter(nullptr, XEventFilter, this);
  }
  RegisterShortcut();
  AddTray();
  UpdateTaskbarHint();
  if (tray_added_) {
    // FlView turns the window's close button into an app-exit request (and
    // stops the signal). With a tray icon, closing hides the window instead,
    // like Windows: let OnDeleteEvent handle it.
    g_signal_handlers_block_matched(window_, G_SIGNAL_MATCH_DATA, 0, 0, nullptr,
                                    nullptr, view);
  }
}

DrawerWindow::~DrawerWindow() {
  FinishRecording(false, false);
  if (x11_) gdk_window_remove_filter(nullptr, XEventFilter, this);
  UnregisterShortcut();
  for (guint* id : {&timer_id_, &reveal_timer_id_, &notify_timer_id_}) {
    if (*id != 0) g_source_remove(*id);
    *id = 0;
  }
  g_signal_handlers_disconnect_by_data(window_, this);
  g_clear_object(&channel_);
  if (indicator_ != nullptr) g_object_unref(indicator_);
  if (tray_menu_ != nullptr) g_object_unref(tray_menu_);
  if (tray_library_ != nullptr) dlclose(tray_library_);
}

// ---------------------------------------------------------------------------
// Channel

void DrawerWindow::MethodCallCb(FlMethodChannel* channel, FlMethodCall* call,
                                gpointer user_data) {
  static_cast<DrawerWindow*>(user_data)->HandleCall(call);
}

void DrawerWindow::HandleCall(FlMethodCall* call) {
  const std::string method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);
  g_autoptr(FlValue) result = nullptr;

  if (method == "setEdgeDrawerMode") {
    SetEdgeMode(ArgBool(args, "enabled"));
  } else if (method == "expandDrawer") {
    SetMode(Mode::kExpanded, true);
  } else if (method == "collapseDrawer") {
    SetMode(Mode::kCollapsed);
  } else if (method == "drawerFrameReady") {
    if (reveal_pending_ && ArgString(args, "mode") == ModeName(mode_)) Reveal();
  } else if (method == "showDragGuide") {
    if (edge_ && mode_ == Mode::kCollapsed) SetMode(Mode::kDragGuide);
  } else if (method == "dragExpandedDrawer") {
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_STRING) {
      DragExpandedDrawer(fl_value_get_string(args));
    }
  } else if (method == "moveDrawerHandle") {
    MoveHandle(ArgBool(args, "save"));
  } else if (method == "setPinned") {
    pinned_ = ArgBool(args, "pinned");
    NotifyState();
  } else if (method == "setDockSide") {
    SetDockLeft(ArgString(args, "side") == "left");
  } else if (method == "setModalOpen") {
    modal_open_ = ArgBool(args, "open");
  } else if (method == "setMainDrawerActive") {
    // Ctrl+V reaches Flutter directly on Linux; nothing to intercept.
  } else if (method == "setNativeStrings") {
    strings_.clear();
    if (args != nullptr && fl_value_get_type(args) == FL_VALUE_TYPE_MAP) {
      for (size_t i = 0; i < fl_value_get_length(args); ++i) {
        FlValue* key = fl_value_get_map_key(args, i);
        FlValue* value = fl_value_get_map_value(args, i);
        if (fl_value_get_type(key) == FL_VALUE_TYPE_STRING &&
            fl_value_get_type(value) == FL_VALUE_TYPE_STRING) {
          strings_[fl_value_get_string(key)] = fl_value_get_string(value);
        }
      }
    }
    UpdateTrayLabels();
  } else if (method == "setActiveTransferCount") {
    active_transfer_count_ = static_cast<int>(std::max<int64_t>(0, ArgInt(args, "count")));
  } else if (method == "getSystemSettings") {
    result = State();
  } else if (method == "setShowDockIcon") {
    show_taskbar_ = ArgBool(args, "shown");
    SavePreference("ShowTaskbar", show_taskbar_);
    UpdateTaskbarHint();
    NotifyState();
  } else if (method == "setHideInFullscreen") {
    hide_in_fullscreen_ = ArgBool(args, "enabled");
    SavePreference("HideInFullscreen", hide_in_fullscreen_);
    SyncFullscreenVisibility();
    NotifyState();
  } else if (method == "setBackdrop") {
    // No system backdrop on Linux; Flutter keeps an opaque surface.
  } else if (method == "quitApp") {
    Quit();
  } else if (method == "setHotkeyEnabled") {
    shortcut_enabled_ = ArgBool(args, "enabled");
    SavePreference("ShortcutEnabled", shortcut_enabled_);
    RegisterShortcut();
    NotifyState();
  } else if (method == "setHotkeyPreset") {
    const bool ok = SetShortcut(static_cast<guint>(ArgInt(args, "keyCode")),
                                PresetModifiers(Arg(args, "modifiers")));
    result = fl_value_new_map();
    fl_value_set_string_take(result, "ok", fl_value_new_bool(ok));
    fl_value_set_string_take(result, "label",
                             fl_value_new_string(ShortcutLabel().c_str()));
  } else if (method == "startHotkeyRecording") {
    FinishRecording(false, false);
    UnregisterShortcut();
    recording_ = FL_METHOD_CALL(g_object_ref(call));
    return;  // Answered by FinishRecording.
  } else if (method == "cancelHotkeyRecording") {
    FinishRecording(false, false);
  } else if (method == "installUpdate") {
    const std::string outcome = linux_update_install(
        ArgString(args, "path"), G_APPLICATION(application_));
    result = fl_value_new_string(outcome.c_str());
  } else if (method == "openUpdatePackage") {
    // No installer to open on Linux: show the downloaded file instead.
    g_object_unref(desktop_files_handle("revealInFinder", args));
    result = fl_value_new_string("opened");
  } else if (method == "setLaunchAtLogin") {
    const bool ok = desktop_set_launch_at_login(ArgBool(args, "enabled"));
    NotifyState();
    result = fl_value_new_bool(ok);
  } else {
    g_autoptr(FlMethodResponse) response =
        desktop_files_handle(method.c_str(), args);
    if (response == nullptr) {
      response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
    }
    fl_method_call_respond(call, response, nullptr);
    return;
  }

  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    g_warning("Failed to answer %s: %s", method.c_str(), error->message);
  }
}

FlValue* DrawerWindow::State() const {
  FlValue* state = fl_value_new_map();
  auto put = [state](const char* key, FlValue* value) {
    fl_value_set_string_take(state, key, value);
  };
  put("edgeMode", fl_value_new_bool(edge_));
  put("expanded", fl_value_new_bool(mode_ == Mode::kExpanded));
  put("mode", fl_value_new_string(ModeName(mode_)));
  put("pinned", fl_value_new_bool(pinned_));
  put("dockSide", fl_value_new_string(dock_left_ ? "left" : "right"));
  put("hotkeyEnabled", fl_value_new_bool(shortcut_enabled_));
  put("hotkeyLabel", fl_value_new_string(ShortcutLabel().c_str()));
  put("hasGlobalHotkeyPermission", fl_value_new_bool(shortcut_registered_));
  put("hotkeyEngine", fl_value_new_string(shortcut_registered_ ? (wayland_session_ ? "portal" : "xgrabkey")
                                          : wayland_session_ ? "wayland"
                                                             : "local_only"));
  put("launchAtLogin", fl_value_new_bool(desktop_launch_at_login()));
  put("showDockIcon", fl_value_new_bool(show_taskbar_));
  put("hideInFullscreen", fl_value_new_bool(hide_in_fullscreen_));
  put("backdrop", fl_value_new_bool(false));
  put("backdropEnabled", fl_value_new_bool(false));
  put("edgeDrawerSupported", fl_value_new_bool(x11_));
  return state;
}

void DrawerWindow::NotifyState() {
  g_autoptr(FlValue) state = State();
  fl_method_channel_invoke_method(channel_, "onDrawerStateChanged", state,
                                  nullptr, nullptr, nullptr);
}

// ---------------------------------------------------------------------------
// Window lifecycle

void DrawerWindow::OnFirstFrame() {
  if (first_frame_) return;
  first_frame_ = true;
  // A --background start stays out of sight until the edge drawer turns on
  // after sign-in, unless nothing else (no tray) could bring it back.
  if (background_ && tray_added_) return;
  background_ = false;
  gtk_widget_show(GTK_WIDGET(window_));
}

void DrawerWindow::ShowFromLauncher() {
  if (edge_) {
    SetMode(Mode::kExpanded, true);
  } else {
    Present();
  }
}

void DrawerWindow::ShowItem(const gchar* id) {
  ShowFromLauncher();
  g_autoptr(FlValue) item = fl_value_new_string(id);
  fl_method_channel_invoke_method(channel_, "onNotificationClicked", item,
                                  nullptr, nullptr, nullptr);
}

void DrawerWindow::OpenFiles(const std::vector<std::string>& paths) {
  if (!paths.empty()) {
    g_autoptr(FlValue) files = fl_value_new_list();
    for (const auto& path : paths) {
      fl_value_append_take(files, fl_value_new_string(path.c_str()));
    }
    // Before Dart listens, the engine keeps the message until it does.
    fl_method_channel_invoke_method(channel_, "onOpenFiles", files, nullptr,
                                    nullptr, nullptr);
  }
  ShowFromLauncher();
}

void DrawerWindow::Present() {
  background_ = false;
  gtk_widget_show(GTK_WIDGET(window_));
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window_));
  if (x11_ && gdk_window != nullptr) {
    // A fresh X server timestamp keeps focus-stealing prevention from
    // ignoring the request (the hotkey and tray come from outside a click).
    const guint32 now = gdk_x11_get_server_time(gdk_window);
    gdk_x11_window_set_user_time(gdk_window, now);
    gtk_window_present_with_time(window_, now);
  } else {
    gtk_window_present(window_);
  }
}

void DrawerWindow::Hide() {
  if (edge_) {
    SetMode(Mode::kCollapsed);
  } else if (tray_added_) {
    gtk_widget_hide(GTK_WIDGET(window_));
  } else {
    gtk_window_iconify(window_);
  }
}

void DrawerWindow::Toggle() {
  if (edge_) {
    if (mode_ == Mode::kExpanded) {
      SetMode(Mode::kCollapsed);
    } else {
      SetMode(Mode::kExpanded, true);
    }
  } else if (gtk_widget_get_visible(GTK_WIDGET(window_)) &&
             gtk_window_is_active(window_)) {
    Hide();
  } else {
    Present();
  }
}

void DrawerWindow::Quit() {
  g_application_quit(G_APPLICATION(application_));
}

// ---------------------------------------------------------------------------
// Edge drawer

void DrawerWindow::SetEdgeMode(bool enabled) {
  if (!x11_) enabled = false;
  if (edge_ == enabled) {
    NotifyState();
    return;
  }
  if (enabled) {
    if (gtk_window_is_maximized(window_)) gtk_window_unmaximize(window_);
    gtk_window_get_position(window_, &regular_bounds_.x, &regular_bounds_.y);
    gtk_window_get_size(window_, &regular_bounds_.width, &regular_bounds_.height);
    have_regular_bounds_ = true;
  }
  has_drag_offset_ = false;
  const bool start_collapsed = background_ && enabled;
  if (enabled) background_ = false;
  edge_ = enabled;
  pinned_ = false;
  guide_from_drag_ = false;
  opened_by_drag_ = false;
  fullscreen_hidden_ = false;
  mode_ = start_collapsed ? Mode::kCollapsed : Mode::kExpanded;

  if (edge_) {
    ApplyEdgeChrome(true);
    BeginLayoutChange();
    if (timer_id_ == 0) {
      timer_id_ = g_timeout_add(80, [](gpointer data) -> gboolean {
        static_cast<DrawerWindow*>(data)->OnTimer();
        return G_SOURCE_CONTINUE;
      }, this);
    }
    if (start_collapsed) {
      gtk_window_set_focus_on_map(window_, FALSE);
      gtk_widget_show(GTK_WIDGET(window_));
      gtk_window_set_focus_on_map(window_, TRUE);
      SyncFullscreenVisibility();
    }
  } else {
    for (guint* id : {&timer_id_, &reveal_timer_id_, &notify_timer_id_}) {
      if (*id != 0) g_source_remove(*id);
      *id = 0;
    }
    reveal_pending_ = false;
    notify_pending_ = false;
    ApplyShape();
    ApplyEdgeChrome(false);
    if (have_regular_bounds_) {
      gtk_window_resize(window_, regular_bounds_.width, regular_bounds_.height);
      gtk_window_move(window_, regular_bounds_.x, regular_bounds_.y);
    } else {
      gtk_window_resize(window_, 440, 760);
    }
    NotifyState();
  }
  UpdateTrayLabels();
}

void DrawerWindow::ApplyEdgeChrome(bool edge) {
  GtkWidget* titlebar = gtk_window_get_titlebar(window_);
  if (titlebar != nullptr) gtk_widget_set_visible(titlebar, !edge);
  gtk_window_set_decorated(window_, !edge);
  gtk_widget_set_size_request(GTK_WIDGET(window_), edge ? -1 : 360,
                              edge ? -1 : 520);
  gtk_window_set_keep_above(window_, edge);
  gtk_window_set_skip_pager_hint(window_, edge);
  if (edge) {
    gtk_window_stick(window_);
  } else {
    gtk_window_unstick(window_);
    gtk_window_set_accept_focus(window_, TRUE);
  }
}

void DrawerWindow::UpdateTaskbarHint() {
  // Like Windows: without a tray icon the taskbar entry is the only way back.
  gtk_window_set_skip_taskbar_hint(window_, !show_taskbar_ && tray_added_);
}

void DrawerWindow::SetMode(Mode mode, bool activate) {
  if (!edge_) {
    if (activate) Present();
    return;
  }
  if (mode_ != mode) {
    has_drag_offset_ = false;
    mode_ = mode;
    drag_guide_timeout_ = 0;
    if (mode != Mode::kDragGuide) guide_from_drag_ = false;
    if (mode != Mode::kExpanded) {
      pinned_ = false;
      opened_by_drag_ = false;
    }
    if (mode == Mode::kExpanded) fullscreen_hidden_ = false;
    if (mode == Mode::kDragGuide) drag_guide_open_at_ = NowMs() + 180;
    BeginLayoutChange();
  }
  if (activate) {
    if (fullscreen_hidden_) {
      fullscreen_hidden_ = false;
      ApplyShape();
      gtk_widget_queue_draw(GTK_WIDGET(window_));
    }
    Present();
  }
  if (mode == Mode::kCollapsed) SyncFullscreenVisibility();
}

// Hide (empty shape), resize, then tell Flutter once the new size is in
// place; the window reappears when Flutter reports a frame for the new mode
// (drawerFrameReady), or after a short fallback.
void DrawerWindow::BeginLayoutChange() {
  reveal_pending_ = true;
  if (reveal_timer_id_ != 0) {
    g_source_remove(reveal_timer_id_);
    reveal_timer_id_ = 0;
  }
  ApplyShape();
  PlaceDrawer();
  notify_pending_ = true;
  if (notify_timer_id_ != 0) g_source_remove(notify_timer_id_);
  notify_timer_id_ = g_timeout_add(kResizeFallbackMs, [](gpointer data) -> gboolean {
    auto* self = static_cast<DrawerWindow*>(data);
    self->notify_timer_id_ = 0;
    self->SendPendingNotify();
    return G_SOURCE_REMOVE;
  }, this);
  // The window manager may already have the size (no configure event).
  int width = 0, height = 0;
  gtk_window_get_size(window_, &width, &height);
  if (width == target_width_ && height == target_height_) SendPendingNotify();
}

void DrawerWindow::SendPendingNotify() {
  if (!notify_pending_) return;
  notify_pending_ = false;
  if (notify_timer_id_ != 0) {
    g_source_remove(notify_timer_id_);
    notify_timer_id_ = 0;
  }
  NotifyState();
  if (reveal_pending_ && reveal_timer_id_ == 0) {
    reveal_timer_id_ = g_timeout_add(kRevealFallbackMs, [](gpointer data) -> gboolean {
      auto* self = static_cast<DrawerWindow*>(data);
      self->reveal_timer_id_ = 0;
      self->Reveal();
      return G_SOURCE_REMOVE;
    }, this);
  }
}

void DrawerWindow::Reveal() {
  if (reveal_timer_id_ != 0) {
    g_source_remove(reveal_timer_id_);
    reveal_timer_id_ = 0;
  }
  if (!reveal_pending_) return;
  reveal_pending_ = false;
  ApplyShape();
  gtk_widget_queue_draw(GTK_WIDGET(window_));
}

void DrawerWindow::PlaceDrawer(GdkMonitor* monitor) {
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window_));
  if (gdk_window == nullptr) return;
  GdkDisplay* display = gdk_window_get_display(gdk_window);
  if (monitor == nullptr) monitor = gdk_display_get_monitor_at_window(display, gdk_window);
  if (monitor == nullptr) return;
  GdkRectangle area{};
  gdk_monitor_get_workarea(monitor, &area);

  const int logical_width =
      mode_ == Mode::kExpanded ? 410 : mode_ == Mode::kDragGuide ? 252 : 14;
  const int logical_height =
      mode_ == Mode::kExpanded ? 645 : mode_ == Mode::kDragGuide ? 48 : 64;
  const int width = std::min(logical_width, area.width);
  const int height = std::min(logical_height, area.height);
  const int center = area.y + area.height * anchor_ / 1000;
  const int top = std::clamp(center - height / 2, area.y,
                             std::max(area.y, area.y + area.height - height));
  const int left = dock_left_ ? area.x : area.x + area.width - width;

  target_width_ = width;
  target_height_ = height;
  target_x_ = left;
  target_y_ = top;
  recheck_position_ = true;
  // Only the open drawer takes keyboard focus, like WS_EX_NOACTIVATE on
  // Windows: the handle and guide pill never pull focus from other apps.
  gtk_window_set_accept_focus(window_, mode_ == Mode::kExpanded);
  gtk_window_resize(window_, width, height);
  gtk_window_move(window_, left, top);
}

void DrawerWindow::ApplyShape() {
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window_));
  if (gdk_window == nullptr) return;
  if (!edge_) {
    gdk_window_shape_combine_region(gdk_window, nullptr, 0, 0);
    gdk_window_input_shape_combine_region(gdk_window, nullptr, 0, 0);
    return;
  }
  cairo_region_t* region;
  if (reveal_pending_ || fullscreen_hidden_) {
    // Empty: invisible and click-through, but still mapped so Flutter keeps
    // drawing into it.
    region = cairo_region_create();
  } else {
    region = RoundedRegion(gdk_window_get_width(gdk_window),
                           gdk_window_get_height(gdk_window),
                           mode_ == Mode::kCollapsed ? 4 : 8);
  }
  gdk_window_shape_combine_region(gdk_window, region, 0, 0);
  gdk_window_input_shape_combine_region(gdk_window, region, 0, 0);
  cairo_region_destroy(region);
}

void DrawerWindow::SetDockLeft(bool left) {
  dock_left_ = left;
  SavePreference("DockLeft", dock_left_);
  if (edge_) PlaceDrawer();
  NotifyState();
  UpdateTrayLabels();
}

bool DrawerWindow::PointerState(int* x, int* y) const {
  GdkDisplay* display = gdk_display_get_default();
  GdkDevice* pointer = gdk_seat_get_pointer(gdk_display_get_default_seat(display));
  if (pointer == nullptr) return false;
  GdkModifierType mask = static_cast<GdkModifierType>(0);
  // On X11 the root window reports the global position and button state.
  gdk_window_get_device_position(gdk_get_default_root_window(), pointer, x, y,
                                 &mask);
  return (mask & (GDK_BUTTON1_MASK | GDK_BUTTON3_MASK)) != 0;
}

bool DrawerWindow::WindowBounds(GdkRectangle* bounds) const {
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window_));
  if (gdk_window == nullptr) return false;
  gdk_window_get_frame_extents(gdk_window, bounds);
  return true;
}

void DrawerWindow::DragExpandedDrawer(const std::string& phase) {
  if (!edge_ || mode_ != Mode::kExpanded || modal_open_) {
    has_drag_offset_ = false;
    return;
  }
  int x = 0, y = 0;
  GdkRectangle bounds{};
  PointerState(&x, &y);
  if (!WindowBounds(&bounds)) {
    has_drag_offset_ = false;
    return;
  }
  if (phase == "start") {
    has_drag_offset_ = true;
    drag_offset_x_ = x - bounds.x;
    drag_offset_y_ = y - bounds.y;
    opened_by_drag_ = false;
    return;
  }
  if (!has_drag_offset_) return;
  GdkDisplay* display = gdk_display_get_default();
  if (phase == "update" || phase == "end") {
    GdkRectangle area{};
    gdk_monitor_get_workarea(gdk_display_get_monitor_at_point(display, x, y), &area);
    const int left = std::clamp(x - drag_offset_x_, area.x,
                                std::max(area.x, area.x + area.width - bounds.width));
    const int top = std::clamp(y - drag_offset_y_, area.y,
                               std::max(area.y, area.y + area.height - bounds.height));
    gtk_window_move(window_, left, top);
    bounds.x = left;
    bounds.y = top;
  }
  if (phase == "end") {
    has_drag_offset_ = false;
    const int center_x = bounds.x + bounds.width / 2;
    const int center_y = bounds.y + bounds.height / 2;
    GdkRectangle area{};
    gdk_monitor_get_workarea(
        gdk_display_get_monitor_at_point(display, center_x, center_y), &area);
    if (area.height <= 0) return;
    dock_left_ = center_x < area.x + area.width / 2;
    anchor_ = std::clamp((center_y - area.y) * 1000 / area.height, 0, 1000);
    SavePreference("DrawerAnchor", anchor_);
    SavePreference("DockLeft", dock_left_);
    NotifyState();
    UpdateTrayLabels();
  }
}

void DrawerWindow::MoveHandle(bool save) {
  if (!edge_ || mode_ != Mode::kCollapsed) return;
  int x = 0, y = 0;
  PointerState(&x, &y);
  GdkMonitor* monitor =
      gdk_display_get_monitor_at_point(gdk_display_get_default(), x, y);
  if (monitor == nullptr) return;
  GdkRectangle area{};
  gdk_monitor_get_workarea(monitor, &area);
  if (area.height <= 0 || area.width <= 0) return;
  anchor_ = std::clamp((y - area.y) * 1000 / area.height, 0, 1000);

  bool dock_changed = false;
  if (!dock_left_ && x < area.x + area.width / 4) {
    dock_left_ = true;
    dock_changed = true;
  } else if (dock_left_ && x > area.x + area.width - area.width / 4) {
    dock_left_ = false;
    dock_changed = true;
  }
  PlaceDrawer(monitor);
  if (dock_changed) {
    SavePreference("DockLeft", dock_left_);
    NotifyState();
    UpdateTrayLabels();
  }
  if (save) {
    SavePreference("DrawerAnchor", anchor_);
    SavePreference("DockLeft", dock_left_);
  }
}

bool DrawerWindow::IsFullscreenAppActive() const {
  if (!x11_ || !edge_ || !hide_in_fullscreen_) return false;
  GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window_));
  if (gdk_window == nullptr) return false;
  GdkDisplay* display = gdk_window_get_display(gdk_window);
  Display* xdisplay = GDK_DISPLAY_XDISPLAY(display);
  const Atom active_atom = XInternAtom(xdisplay, "_NET_ACTIVE_WINDOW", False);
  const Atom state_atom = XInternAtom(xdisplay, "_NET_WM_STATE", False);
  const Atom fullscreen_atom =
      XInternAtom(xdisplay, "_NET_WM_STATE_FULLSCREEN", False);

  gdk_x11_display_error_trap_push(display);
  Atom actual_type = 0;
  int actual_format = 0;
  unsigned long count = 0;
  unsigned long bytes_after = 0;
  unsigned char* prop = nullptr;
  Window active = 0;
  if (XGetWindowProperty(xdisplay, DefaultRootWindow(xdisplay), active_atom, 0,
                         1, False, XA_WINDOW, &actual_type, &actual_format,
                         &count, &bytes_after, &prop) == Success &&
      prop != nullptr) {
    if (count >= 1 && actual_format == 32) {
      active = *reinterpret_cast<Window*>(prop);
    }
    XFree(prop);
  }
  if (active == 0 || active == GDK_WINDOW_XID(gdk_window)) {
    gdk_x11_display_error_trap_pop_ignored(display);
    return false;
  }

  bool is_fullscreen = false;
  prop = nullptr;
  if (XGetWindowProperty(xdisplay, active, state_atom, 0, 32, False, XA_ATOM,
                         &actual_type, &actual_format, &count, &bytes_after,
                         &prop) == Success &&
      prop != nullptr) {
    if (actual_format == 32) {
      const auto* atoms = reinterpret_cast<const Atom*>(prop);
      for (unsigned long i = 0; i < count; ++i) {
        if (atoms[i] == fullscreen_atom) {
          is_fullscreen = true;
          break;
        }
      }
    }
    XFree(prop);
  }
  if (is_fullscreen) {
    Window root = 0;
    int rx = 0, ry = 0;
    unsigned int rw = 0, rh = 0, border = 0, depth = 0;
    if (XGetGeometry(xdisplay, active, &root, &rx, &ry, &rw, &rh, &border,
                     &depth)) {
      int tx = 0, ty = 0;
      Window child = 0;
      if (XTranslateCoordinates(xdisplay, active, root, static_cast<int>(rw / 2),
                                static_cast<int>(rh / 2), &tx, &ty, &child)) {
        GdkMonitor* active_mon = gdk_display_get_monitor_at_point(display, tx, ty);
        GdkMonitor* drawer_mon =
            gdk_display_get_monitor_at_window(display, gdk_window);
        if (active_mon != nullptr && drawer_mon != nullptr &&
            active_mon != drawer_mon) {
          is_fullscreen = false;
        }
      }
    }
  }
  gdk_x11_display_error_trap_pop_ignored(display);
  return is_fullscreen;
}

void DrawerWindow::SyncFullscreenVisibility() {
  if (!edge_) {
    if (fullscreen_hidden_) {
      fullscreen_hidden_ = false;
      ApplyShape();
      gtk_widget_queue_draw(GTK_WIDGET(window_));
    }
    return;
  }
  const bool should_hide = hide_in_fullscreen_ && mode_ != Mode::kExpanded &&
                           !external_drag_ && IsFullscreenAppActive();
  if (should_hide) {
    if (mode_ == Mode::kDragGuide) SetMode(Mode::kCollapsed);
    if (!fullscreen_hidden_) {
      fullscreen_hidden_ = true;
      ApplyShape();
    }
  } else if (fullscreen_hidden_) {
    fullscreen_hidden_ = false;
    ApplyShape();
    gtk_widget_queue_draw(GTK_WIDGET(window_));
  }
}

void DrawerWindow::OnTimer() {
  if (modal_open_ || has_drag_offset_) return;
  if (++fullscreen_check_ticks_ >= 5) {
    fullscreen_check_ticks_ = 0;
    SyncFullscreenVisibility();
  }
  // An external drag is itself a request to show the receiving target. Allow
  // it to clear a previously hidden handle before processing the pointer.
  if (fullscreen_hidden_ && external_drag_) SyncFullscreenVisibility();
  if (fullscreen_hidden_) return;
  int x = 0, y = 0;
  GdkRectangle bounds{};
  const bool mouse_down = PointerState(&x, &y);
  if (!mouse_down) {
    external_drag_ = false;
    own_drag_ = false;
  }
  if (!WindowBounds(&bounds)) return;
  auto contains = [&](const GdkRectangle& r) {
    return x >= r.x && x < r.x + r.width && y >= r.y && y < r.y + r.height;
  };
  GdkDisplay* display = gdk_display_get_default();
  GdkMonitor* pointer_monitor =
      gdk_display_get_monitor_at_point(display, x, y);

  // The XDND owner can start on a different monitor from the edge handle.
  // SetMode() initially lays the guide out on the old window monitor, so
  // immediately correct that pending layout with the pointer's monitor.
  auto move_drag_guide_to_pointer = [&]() {
    if (pointer_monitor == nullptr) return;
    GdkWindow* gdk_window = gtk_widget_get_window(GTK_WIDGET(window_));
    if (gdk_window == nullptr) return;
    if (dropdrawer::linux_ui::ShouldMoveDragGuide(
            guide_from_drag_,
            gdk_display_get_monitor_at_window(display, gdk_window) ==
                pointer_monitor)) {
      PlaceDrawer(pointer_monitor);
      WindowBounds(&bounds);
    }
  };

  if (mode_ == Mode::kCollapsed) {
    // Any drag another app starts (files, or text and links) shows the
    // guide pill at once, as on macOS and Windows.
    if (mouse_down && external_drag_) {
      guide_from_drag_ = true;
      SetMode(Mode::kDragGuide);
      // SetMode() used the old monitor. Move the hidden pending guide before
      // it is revealed after Flutter draws the new mode.
      if (pointer_monitor != nullptr) {
        PlaceDrawer(pointer_monitor);
        WindowBounds(&bounds);
      }
    }
    return;
  }
  if (mode_ == Mode::kDragGuide) {
    // Continue following the pointer while an external drag crosses displays.
    // This also handles vertically stacked monitors whose X ranges overlap.
    if (guide_from_drag_) move_drag_guide_to_pointer();
    GdkRectangle near_area = {bounds.x - 32, bounds.y - 32, bounds.width + 64,
                              bounds.height + 64};
    const bool near_guide = contains(near_area);
    const bool dragging = mouse_down && (guide_from_drag_ ? external_drag_ : near_guide);
    const gint64 now = NowMs();
    if (dragging) {
      drag_guide_timeout_ = 0;
      if (near_guide && now >= drag_guide_open_at_) {
        opened_by_drag_ = true;
        SetMode(Mode::kExpanded);
      }
    } else if (guide_from_drag_ && !mouse_down) {
      SetMode(Mode::kCollapsed);
    } else if (drag_guide_timeout_ == 0) {
      drag_guide_timeout_ = now + 450;
    } else if (now >= drag_guide_timeout_) {
      SetMode(Mode::kCollapsed);
    }
  } else if (opened_by_drag_) {
    if (mouse_down) return;
    opened_by_drag_ = false;
    if (!pinned_ && !contains(bounds)) SetMode(Mode::kCollapsed);
  } else if (mode_ == Mode::kExpanded && !pinned_ && mouse_down &&
             !external_drag_ && !own_drag_ && !contains(bounds) &&
             !gtk_window_is_active(window_)) {
    SetMode(Mode::kCollapsed);
  }
}

// ---------------------------------------------------------------------------
// Signals

gboolean DrawerWindow::OnDeleteEvent(GtkWidget* widget, GdkEvent* event,
                                     gpointer user_data) {
  auto* self = static_cast<DrawerWindow*>(user_data);
  if (!self->tray_added_) return FALSE;  // Closing quits, as without a tray.
  self->Hide();
  return TRUE;
}

gboolean DrawerWindow::OnKeyPressEvent(GtkWidget* widget, GdkEventKey* event,
                                       gpointer user_data) {
  return static_cast<DrawerWindow*>(user_data)->OnKeyPress(event);
}

gboolean DrawerWindow::OnConfigureEvent(GtkWidget* widget,
                                        GdkEventConfigure* event,
                                        gpointer user_data) {
  auto* self = static_cast<DrawerWindow*>(user_data);
  const bool sized = event->width == self->target_width_ &&
                     event->height == self->target_height_;
  if (self->edge_ && sized && self->recheck_position_) {
    self->recheck_position_ = false;
    int x = 0, y = 0;
    gtk_window_get_position(self->window_, &x, &y);
    if (x != self->target_x_ || y != self->target_y_) {
      gtk_window_move(self->window_, self->target_x_, self->target_y_);
    }
  }
  if (self->notify_pending_ && sized) self->SendPendingNotify();
  if (self->edge_ && !self->reveal_pending_) self->ApplyShape();
  return FALSE;
}

// While a mode change is pending the window is shaped invisible, and Flutter
// may not have a frame at the new size yet. Drawing then would make the
// embedder wait (100 ms) and, past that, paint its old, smaller frame buffer
// as if it had the new size: a buffer over-read that crashes with software
// OpenGL. Skip drawing until Reveal, which redraws.
gboolean DrawerWindow::OnDraw(GtkWidget* widget, cairo_t* cr,
                              gpointer user_data) {
  auto* self = static_cast<DrawerWindow*>(user_data);
  return self->edge_ && (self->reveal_pending_ || self->fullscreen_hidden_);
}

gboolean DrawerWindow::OnFocusOutEvent(GtkWidget* widget, GdkEventFocus* event,
                                       gpointer user_data) {
  auto* self = static_cast<DrawerWindow*>(user_data);
  if (self->recording_ != nullptr) self->FinishRecording(false, false);
  if (!self->edge_ || self->mode_ != Mode::kExpanded || self->pinned_ ||
      self->opened_by_drag_ || self->modal_open_ || self->has_drag_offset_ ||
      self->external_drag_ || self->own_drag_) {
    return FALSE;
  }
  // Focus went to another app: close unless the pointer is still over the
  // drawer (a menu or dialog of our own took focus).
  int x = 0, y = 0;
  GdkRectangle bounds{};
  self->PointerState(&x, &y);
  if (self->WindowBounds(&bounds) &&
      !(x >= bounds.x && x < bounds.x + bounds.width && y >= bounds.y &&
        y < bounds.y + bounds.height)) {
    self->SetMode(Mode::kCollapsed);
  }
  return FALSE;
}

GdkFilterReturn DrawerWindow::XEventFilter(GdkXEvent* xevent, GdkEvent* event,
                                           gpointer user_data) {
  return static_cast<DrawerWindow*>(user_data)->OnXEvent(xevent);
}

GdkFilterReturn DrawerWindow::OnXEvent(void* raw) {
  auto* xevent = static_cast<XEvent*>(raw);
  if (xfixes_event_base_ >= 0 &&
      xevent->type == xfixes_event_base_ + XFixesSelectionNotify) {
    auto* notify = reinterpret_cast<XFixesSelectionNotifyEvent*>(xevent);
    if (notify->selection == xdnd_selection_ && notify->owner != 0) {
      // A drag started. Ours (dragging a card out of the drawer) must not
      // open or close the drawer; another app's shows the guide pill.
      GdkDisplay* display = gdk_display_get_default();
      const bool ours =
          gdk_x11_window_lookup_for_display(display, notify->owner) != nullptr;
      int x = 0, y = 0;
      if (PointerState(&x, &y)) {
        if (ours) {
          own_drag_ = true;
        } else {
          external_drag_ = true;
        }
      }
    }
    return GDK_FILTER_CONTINUE;
  }
  if (xevent->type == KeyPress && !wayland_session_ && shortcut_registered_ &&
      xevent->xkey.keycode == grabbed_keycode_) {
    const unsigned int relevant = ShiftMask | ControlMask | Mod1Mask | Mod4Mask;
    if ((xevent->xkey.state & relevant) == grabbed_x_modifiers_) {
      if (!modal_open_) Toggle();
      return GDK_FILTER_REMOVE;
    }
  }
  return GDK_FILTER_CONTINUE;
}

// ---------------------------------------------------------------------------
// Shortcut

bool DrawerWindow::RegisterShortcut() {
  UnregisterShortcut();
  if (!shortcut_enabled_) return false;
  if (wayland_session_) {
    std::string trigger;
    if (shortcut_modifiers_ & kModControl) trigger += "CTRL+";
    if (shortcut_modifiers_ & kModAlt) trigger += "ALT+";
    if (shortcut_modifiers_ & kModShift) trigger += "SHIFT+";
    if (shortcut_modifiers_ & kModSuper) trigger += "LOGO+";
    const char* key = gdk_keyval_name(gdk_keyval_to_lower(KeysymForKey(shortcut_key_)));
    if (!key) return false;
    portal_ = BindPortalShortcut(
        g_application_get_dbus_connection(G_APPLICATION(application_)),
        Text("trayToggle", "Toggle DropDrawer"), trigger + key,
        [this] { if (shortcut_registered_ && !modal_open_) Toggle(); },
        [this](const std::string& label) {
          portal_label_ = label;
          shortcut_registered_ = !label.empty();
          NotifyState();
          UpdateTrayLabels();
        });
    return true;  // The local binding remains usable if the portal declines.
  }
  if (!x11_) return false;
  const KeySym keysym = KeysymForKey(shortcut_key_);
  if (keysym == 0) return false;
  GdkDisplay* display = gdk_display_get_default();
  Display* xdisplay = GDK_DISPLAY_XDISPLAY(display);
  const KeyCode keycode = XKeysymToKeycode(xdisplay, keysym);
  if (keycode == 0) return false;
  const unsigned int modifiers = XModifiersFor(shortcut_modifiers_);
  const Window root = DefaultRootWindow(xdisplay);

  gdk_x11_display_error_trap_push(display);
  for (unsigned int lock : kLockVariants) {
    XGrabKey(xdisplay, keycode, modifiers | lock, root, False, GrabModeAsync,
             GrabModeAsync);
  }
  XSync(xdisplay, False);
  if (gdk_x11_display_error_trap_pop(display) != 0) {
    // Another app holds this combination.
    gdk_x11_display_error_trap_push(display);
    for (unsigned int lock : kLockVariants) {
      XUngrabKey(xdisplay, keycode, modifiers | lock, root);
    }
    gdk_x11_display_error_trap_pop_ignored(display);
    return false;
  }
  grabbed_keycode_ = keycode;
  grabbed_x_modifiers_ = modifiers;
  shortcut_registered_ = true;
  return true;
}

void DrawerWindow::UnregisterShortcut() {
  if (wayland_session_) {
    portal_.reset();
    portal_label_.clear();
    shortcut_registered_ = false;
    return;
  }
  if (!shortcut_registered_) return;
  shortcut_registered_ = false;
  GdkDisplay* display = gdk_display_get_default();
  Display* xdisplay = GDK_DISPLAY_XDISPLAY(display);
  const Window root = DefaultRootWindow(xdisplay);
  gdk_x11_display_error_trap_push(display);
  for (unsigned int lock : kLockVariants) {
    XUngrabKey(xdisplay, grabbed_keycode_, grabbed_x_modifiers_ | lock, root);
  }
  gdk_x11_display_error_trap_pop_ignored(display);
  grabbed_keycode_ = 0;
  grabbed_x_modifiers_ = 0;
}

bool DrawerWindow::SetShortcut(guint key, guint modifiers) {
  if (KeysymForKey(key) == 0) return false;
  const guint old_key = shortcut_key_;
  const guint old_modifiers = shortcut_modifiers_;
  shortcut_key_ = key;
  shortcut_modifiers_ = modifiers;
  if (shortcut_enabled_ && (x11_ || wayland_session_) && !RegisterShortcut()) {
    shortcut_key_ = old_key;
    shortcut_modifiers_ = old_modifiers;
    RegisterShortcut();
    NotifyState();
    return false;
  }
  SavePreference("ShortcutKey", static_cast<int>(shortcut_key_));
  SavePreference("ShortcutModifiers", static_cast<int>(shortcut_modifiers_));
  NotifyState();
  return true;
}

std::string DrawerWindow::ShortcutLabel() const {
  if (!portal_label_.empty()) return portal_label_;
  std::string label;
  if (shortcut_modifiers_ & kModControl) label += "Ctrl+";
  if (shortcut_modifiers_ & kModAlt) label += "Alt+";
  if (shortcut_modifiers_ & kModShift) label += "Shift+";
  if (shortcut_modifiers_ & kModSuper) label += "Super+";
  const guint key = shortcut_key_;
  if (key >= kVkF1 && key <= kVkF24) return label + "F" + std::to_string(key - kVkF1 + 1);
  if ((key >= 'A' && key <= 'Z') || (key >= '0' && key <= '9')) {
    return label + static_cast<char>(key);
  }
  if (key == kVkSpace) return label + "Space";
  return label + std::to_string(key);
}

void DrawerWindow::FinishRecording(bool recorded, bool ok) {
  if (recording_ == nullptr) return;
  if (!recorded) RegisterShortcut();
  g_autoptr(FlValue) result = fl_value_new_map();
  fl_value_set_string_take(result, "recorded", fl_value_new_bool(recorded));
  fl_value_set_string_take(result, "ok", fl_value_new_bool(ok));
  fl_value_set_string_take(result, "label",
                           fl_value_new_string(ShortcutLabel().c_str()));
  g_autoptr(FlMethodResponse) response =
      FL_METHOD_RESPONSE(fl_method_success_response_new(result));
  FlMethodCall* call = recording_;
  recording_ = nullptr;
  fl_method_call_respond(call, response, nullptr);
  g_object_unref(call);
  NotifyState();
}

bool DrawerWindow::OnKeyPress(GdkEventKey* event) {
  const guint modifiers = ModifiersForState(event->state);
  if (recording_ != nullptr) {
    if (IsModifierKeyval(event->keyval)) return true;
    if (event->keyval == GDK_KEY_Escape) {
      FinishRecording(false, false);
      return true;
    }
    const guint key = KeyForKeyval(event->keyval);
    const bool function_key = key >= kVkF1 && key <= kVkF24;
    if (key != 0 &&
        ((modifiers & (kModControl | kModAlt | kModSuper)) || function_key)) {
      FinishRecording(true, SetShortcut(key, modifiers));
    }
    return true;
  }
  if (modal_open_) return false;
  // Without a global grab (Wayland, or the keys are taken) the shortcut still
  // closes the drawer while it has focus.
  if (shortcut_enabled_ && !shortcut_registered_ &&
      KeyForKeyval(event->keyval) == shortcut_key_ &&
      modifiers == shortcut_modifiers_) {
    Toggle();
    return true;
  }
  if (edge_ && mode_ == Mode::kExpanded && event->keyval == GDK_KEY_Escape &&
      modifiers == 0) {
    SetMode(Mode::kCollapsed);
    return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
// Tray

std::string DrawerWindow::Text(const char* key, const char* fallback) const {
  const auto it = strings_.find(key);
  return it == strings_.end() ? std::string(fallback) : it->second;
}

void DrawerWindow::AddTray() {
  if (!HasStatusNotifierHost()) return;
  tray_library_ = dlopen("libayatana-appindicator3.so.1", RTLD_LAZY | RTLD_LOCAL);
  if (tray_library_ == nullptr) {
    tray_library_ = dlopen("libappindicator3.so.1", RTLD_LAZY | RTLD_LOCAL);
  }
  if (tray_library_ == nullptr) return;
  auto indicator_new = reinterpret_cast<IndicatorNewFn>(
      dlsym(tray_library_, "app_indicator_new"));
  auto set_status = reinterpret_cast<IndicatorSetStatusFn>(
      dlsym(tray_library_, "app_indicator_set_status"));
  auto set_menu = reinterpret_cast<IndicatorSetMenuFn>(
      dlsym(tray_library_, "app_indicator_set_menu"));
  auto set_theme_path = reinterpret_cast<IndicatorSetStringFn>(
      dlsym(tray_library_, "app_indicator_set_icon_theme_path"));
  auto set_title = reinterpret_cast<IndicatorSetStringFn>(
      dlsym(tray_library_, "app_indicator_set_title"));
  if (indicator_new == nullptr || set_status == nullptr || set_menu == nullptr) {
    dlclose(tray_library_);
    tray_library_ = nullptr;
    return;
  }

  // The icon ships as a Flutter asset: data/flutter_assets/assets/.
  const std::string icon_dir =
      ExecutableDir() + "/data/flutter_assets/assets";
  indicator_ = indicator_new(APPLICATION_ID, "dropdrawer-icon",
                             kIndicatorCategoryApplicationStatus);
  if (indicator_ == nullptr) return;
  if (set_theme_path != nullptr) set_theme_path(indicator_, icon_dir.c_str());
  if (set_title != nullptr) set_title(indicator_, "DropDrawer");

  tray_menu_ = gtk_menu_new();
  g_object_ref_sink(tray_menu_);
  auto add_item = [this](void (*cb)(GtkMenuItem*, gpointer)) {
    GtkWidget* item = gtk_menu_item_new_with_label("");
    g_signal_connect(item, "activate", G_CALLBACK(cb), this);
    gtk_menu_shell_append(GTK_MENU_SHELL(tray_menu_), item);
    return item;
  };
  tray_toggle_ = add_item([](GtkMenuItem*, gpointer data) {
    auto* self = static_cast<DrawerWindow*>(data);
    if (self->edge_) {
      self->Toggle();
    } else if (gtk_widget_get_visible(GTK_WIDGET(self->window_))) {
      self->Hide();
    } else {
      self->Present();
    }
  });
  tray_mode_ = add_item([](GtkMenuItem*, gpointer data) {
    auto* self = static_cast<DrawerWindow*>(data);
    self->SetEdgeMode(!self->edge_);
    self->Present();
  });
  tray_dock_ = add_item([](GtkMenuItem*, gpointer data) {
    auto* self = static_cast<DrawerWindow*>(data);
    self->SetDockLeft(!self->dock_left_);
  });
  gtk_menu_shell_append(GTK_MENU_SHELL(tray_menu_), gtk_separator_menu_item_new());
  tray_quit_ = add_item([](GtkMenuItem*, gpointer data) {
    static_cast<DrawerWindow*>(data)->QuitFromTray();
  });
  gtk_widget_show_all(tray_menu_);
  set_menu(indicator_, GTK_MENU(tray_menu_));
  set_status(indicator_, kIndicatorStatusActive);
  tray_added_ = true;
  UpdateTrayLabels();
}

void DrawerWindow::UpdateTrayLabels() {
  if (!tray_added_) return;
  gtk_menu_item_set_label(GTK_MENU_ITEM(tray_toggle_),
                          Text("trayToggle", "展开 / 收起").c_str());
  gtk_menu_item_set_label(
      GTK_MENU_ITEM(tray_mode_),
      (edge_ ? Text("trayRegularWindow", "常规窗口")
             : Text("trayEdgeDrawer", "边缘抽屉")).c_str());
  gtk_menu_item_set_label(
      GTK_MENU_ITEM(tray_dock_),
      (dock_left_ ? Text("dockRight", "停靠右侧") : Text("dockLeft", "停靠左侧")).c_str());
  gtk_menu_item_set_label(GTK_MENU_ITEM(tray_quit_), Text("quit", "退出应用").c_str());
  // Without X11 there is no edge drawer to switch to or dock.
  gtk_widget_set_visible(tray_mode_, x11_);
  gtk_widget_set_visible(tray_dock_, x11_);
}

void DrawerWindow::QuitFromTray() {
  if (active_transfer_count_ > 0) {
    std::string title = Text("quitActiveTitle", "还有 {count} 项传输正在进行");
    const auto at = title.find("{count}");
    if (at != std::string::npos) {
      title.replace(at, 7, std::to_string(active_transfer_count_));
    }
    const std::string message = Text(
        "quitActiveMessage",
        "退出软件会中断当前传输，下次打开时未完成的云盘上传会自动续传。是否仍要退出？");
    const bool was_modal = modal_open_;
    modal_open_ = true;
    GtkWidget* dialog = gtk_message_dialog_new(
        window_, GTK_DIALOG_MODAL, GTK_MESSAGE_WARNING, GTK_BUTTONS_YES_NO,
        "%s", title.c_str());
    gtk_message_dialog_format_secondary_text(GTK_MESSAGE_DIALOG(dialog), "%s",
                                             message.c_str());
    gtk_window_set_title(GTK_WINDOW(dialog), "DropDrawer");
    gtk_dialog_set_default_response(GTK_DIALOG(dialog), GTK_RESPONSE_NO);
    const gint response = gtk_dialog_run(GTK_DIALOG(dialog));
    gtk_widget_destroy(dialog);
    modal_open_ = was_modal;
    if (response != GTK_RESPONSE_YES) return;
  }
  Quit();
}

// ---------------------------------------------------------------------------
// Preferences (~/.config/dropdrawer/native.ini)

namespace {

std::string PreferencesPath() {
  g_autofree gchar* path = g_build_filename(g_get_user_config_dir(), "dropdrawer",
                                            "native.ini", nullptr);
  return std::string(path);
}

constexpr char kPreferencesGroup[] = "drawer";

}  // namespace

int DrawerWindow::LoadPreference(const char* key, int fallback) const {
  g_autoptr(GKeyFile) file = g_key_file_new();
  if (!g_key_file_load_from_file(file, PreferencesPath().c_str(), G_KEY_FILE_NONE,
                                 nullptr)) {
    return fallback;
  }
  g_autoptr(GError) error = nullptr;
  const int value = g_key_file_get_integer(file, kPreferencesGroup, key, &error);
  return error != nullptr ? fallback : value;
}

void DrawerWindow::SavePreference(const char* key, int value) const {
  const std::string path = PreferencesPath();
  g_autoptr(GKeyFile) file = g_key_file_new();
  g_key_file_load_from_file(file, path.c_str(), G_KEY_FILE_KEEP_COMMENTS, nullptr);
  g_key_file_set_integer(file, kPreferencesGroup, key, value);
  g_autofree gchar* dir = g_path_get_dirname(path.c_str());
  g_mkdir_with_parents(dir, 0700);
  g_key_file_save_to_file(file, path.c_str(), nullptr);
}
