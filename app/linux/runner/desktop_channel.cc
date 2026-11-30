#include "desktop_channel.h"

#include <gio/gio.h>
#include <glib/gstdio.h>

#include <string>
#include <vector>

namespace {

constexpr char kChannelName[] = "com.dropdrawer/drawer_window";

// ---------------------------------------------------------------------------
// Argument helpers

const gchar* ArgString(FlValue* args, const char* key) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return nullptr;
  }
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_STRING) {
    return nullptr;
  }
  return fl_value_get_string(value);
}

bool ArgBool(FlValue* args, const char* key, bool fallback) {
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return fallback;
  }
  FlValue* value = fl_value_lookup_string(args, key);
  if (value == nullptr || fl_value_get_type(value) != FL_VALUE_TYPE_BOOL) {
    return fallback;
  }
  return fl_value_get_bool(value);
}

std::vector<std::string> ArgStringList(FlValue* args, const char* key) {
  std::vector<std::string> out;
  if (args == nullptr || fl_value_get_type(args) != FL_VALUE_TYPE_MAP) {
    return out;
  }
  FlValue* list = fl_value_lookup_string(args, key);
  if (list == nullptr || fl_value_get_type(list) != FL_VALUE_TYPE_LIST) {
    return out;
  }
  for (size_t i = 0; i < fl_value_get_length(list); ++i) {
    FlValue* item = fl_value_get_list_value(list, i);
    if (fl_value_get_type(item) == FL_VALUE_TYPE_STRING) {
      out.emplace_back(fl_value_get_string(item));
    }
  }
  return out;
}

// file:///… for a local absolute path; empty when the path is not one.
std::string FileUri(const std::string& path) {
  if (path.empty() || !g_path_is_absolute(path.c_str())) return std::string();
  g_autofree gchar* uri = g_filename_to_uri(path.c_str(), nullptr, nullptr);
  return uri != nullptr ? std::string(uri) : std::string();
}

bool LaunchUri(const std::string& uri) {
  if (uri.empty()) return false;
  g_autoptr(GError) error = nullptr;
  if (!g_app_info_launch_default_for_uri(uri.c_str(), nullptr, &error)) {
    g_warning("Could not open %s: %s", uri.c_str(), error->message);
    return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Reveal in the file manager

// Selects the file in the user's file manager through the freedesktop
// FileManager1 D-Bus interface (Nautilus, Dolphin, Nemo, Caja, Thunar…); when
// none answers, opens the folder that contains it.
void RevealInFileManager(const std::string& path) {
  const std::string uri = FileUri(path);
  if (uri.empty()) return;

  g_autoptr(GError) error = nullptr;
  g_autoptr(GDBusConnection) bus =
      g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, &error);
  if (bus != nullptr) {
    GVariantBuilder items;
    g_variant_builder_init(&items, G_VARIANT_TYPE("as"));
    g_variant_builder_add(&items, "s", uri.c_str());
    g_autoptr(GVariant) reply = g_dbus_connection_call_sync(
        bus, "org.freedesktop.FileManager1", "/org/freedesktop/FileManager1",
        "org.freedesktop.FileManager1", "ShowItems",
        g_variant_new("(ass)", &items, ""), nullptr, G_DBUS_CALL_FLAGS_NONE,
        3000, nullptr, &error);
    if (reply != nullptr) return;
  }

  g_autofree gchar* parent = g_path_get_dirname(path.c_str());
  LaunchUri(FileUri(parent));
}

// ---------------------------------------------------------------------------
// Clipboard: copying files

enum ClipboardTarget : guint {
  kGnomeCopiedFiles = 0,
  kUriList = 1,
  kPlainText = 2,
};

struct ClipboardFiles {
  std::vector<std::string> uris;
  std::vector<std::string> paths;
};

void ClipboardGet(GtkClipboard* clipboard, GtkSelectionData* selection,
                  guint info, gpointer data) {
  auto* files = static_cast<ClipboardFiles*>(data);
  std::string out;
  switch (info) {
    case kGnomeCopiedFiles:
      // GNOME-family file managers paste a copy from this target.
      out = "copy";
      for (const auto& uri : files->uris) out += "\n" + uri;
      break;
    case kUriList:
      for (const auto& uri : files->uris) out += uri + "\r\n";
      break;
    default:
      for (size_t i = 0; i < files->paths.size(); ++i) {
        if (i > 0) out += "\n";
        out += files->paths[i];
      }
      gtk_selection_data_set_text(selection, out.c_str(), -1);
      return;
  }
  gtk_selection_data_set(selection, gtk_selection_data_get_target(selection),
                         8, reinterpret_cast<const guchar*>(out.data()),
                         static_cast<gint>(out.size()));
}

void ClipboardClear(GtkClipboard* clipboard, gpointer data) {
  delete static_cast<ClipboardFiles*>(data);
}

bool CopyFilesToClipboard(const std::vector<std::string>& paths) {
  auto* files = new ClipboardFiles();
  for (const auto& path : paths) {
    if (!g_file_test(path.c_str(), G_FILE_TEST_EXISTS)) continue;
    const std::string uri = FileUri(path);
    if (uri.empty()) continue;
    files->uris.push_back(uri);
    files->paths.push_back(path);
  }
  if (files->uris.empty()) {
    delete files;
    return false;
  }

  static GtkTargetEntry targets[] = {
      {const_cast<gchar*>("x-special/gnome-copied-files"), 0,
       kGnomeCopiedFiles},
      {const_cast<gchar*>("text/uri-list"), 0, kUriList},
      {const_cast<gchar*>("UTF8_STRING"), 0, kPlainText},
      {const_cast<gchar*>("text/plain;charset=utf-8"), 0, kPlainText},
      {const_cast<gchar*>("text/plain"), 0, kPlainText},
  };
  GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  if (!gtk_clipboard_set_with_data(clipboard, targets, G_N_ELEMENTS(targets),
                                   ClipboardGet, ClipboardClear, files)) {
    delete files;
    return false;
  }
  // Lets a clipboard manager keep the files after DropDrawer quits.
  gtk_clipboard_set_can_store(clipboard, nullptr, 0);
  return true;
}

// ---------------------------------------------------------------------------
// Clipboard: reading (Ctrl+V into the drawer)

std::vector<std::string> ClipboardUris(GtkClipboard* clipboard) {
  std::vector<std::string> uris;
  gchar** list = gtk_clipboard_wait_for_uris(clipboard);
  if (list != nullptr) {
    for (gchar** it = list; *it != nullptr; ++it) uris.emplace_back(*it);
    g_strfreev(list);
    return uris;
  }
  // Some file managers only offer the GNOME target: "copy\nuri\nuri…".
  GtkSelectionData* data = gtk_clipboard_wait_for_contents(
      clipboard, gdk_atom_intern_static_string("x-special/gnome-copied-files"));
  if (data == nullptr) return uris;
  gint length = 0;
  const guchar* raw = gtk_selection_data_get_data_with_length(data, &length);
  if (raw != nullptr && length > 0) {
    std::string text(reinterpret_cast<const char*>(raw),
                     static_cast<size_t>(length));
    g_auto(GStrv) lines = g_strsplit(text.c_str(), "\n", -1);
    for (gchar** it = lines; *it != nullptr; ++it) {
      if (it == lines) continue;  // "copy" or "cut"
      g_autofree gchar* line = g_strstrip(g_strdup(*it));
      if (g_str_has_prefix(line, "file://")) uris.emplace_back(line);
    }
  }
  gtk_selection_data_free(data);
  return uris;
}

// Same result shape as the macOS / Windows runners:
// {kind: files|image|text|unsupported_dir|empty, paths?: [...], text?: "..."}.
FlValue* ReadClipboard(const gchar* image_path) {
  GtkClipboard* clipboard = gtk_clipboard_get(GDK_SELECTION_CLIPBOARD);
  FlValue* result = fl_value_new_map();

  std::vector<std::string> paths;
  bool has_directory = false;
  for (const auto& uri : ClipboardUris(clipboard)) {
    g_autofree gchar* path = g_filename_from_uri(uri.c_str(), nullptr, nullptr);
    if (path == nullptr) continue;
    if (g_file_test(path, G_FILE_TEST_IS_DIR)) {
      has_directory = true;
    } else if (g_file_test(path, G_FILE_TEST_IS_REGULAR)) {
      paths.emplace_back(path);
    }
  }
  if (has_directory && paths.empty()) {
    fl_value_set_string_take(result, "kind",
                             fl_value_new_string("unsupported_dir"));
    return result;
  }
  if (!paths.empty()) {
    FlValue* list = fl_value_new_list();
    for (const auto& path : paths) {
      fl_value_append_take(list, fl_value_new_string(path.c_str()));
    }
    fl_value_set_string_take(result, "kind", fl_value_new_string("files"));
    fl_value_set_string_take(result, "paths", list);
    return result;
  }

  if (image_path != nullptr && gtk_clipboard_wait_is_image_available(clipboard)) {
    g_autoptr(GdkPixbuf) image = gtk_clipboard_wait_for_image(clipboard);
    g_autofree gchar* dir = g_path_get_dirname(image_path);
    g_autoptr(GError) error = nullptr;
    if (image != nullptr && g_mkdir_with_parents(dir, 0700) == 0 &&
        gdk_pixbuf_save(image, image_path, "png", &error, nullptr)) {
      FlValue* list = fl_value_new_list();
      fl_value_append_take(list, fl_value_new_string(image_path));
      fl_value_set_string_take(result, "kind", fl_value_new_string("image"));
      fl_value_set_string_take(result, "paths", list);
      return result;
    }
  }

  g_autofree gchar* text = gtk_clipboard_wait_for_text(clipboard);
  if (text != nullptr && text[0] != '\0') {
    fl_value_set_string_take(result, "kind", fl_value_new_string("text"));
    fl_value_set_string_take(result, "text", fl_value_new_string(text));
    return result;
  }

  fl_value_set_string_take(result, "kind", fl_value_new_string("empty"));
  return result;
}

// ---------------------------------------------------------------------------
// Launch at login (XDG autostart)

std::string AutostartPath() {
  g_autofree gchar* path = g_build_filename(
      g_get_user_config_dir(), "autostart", APPLICATION_ID ".desktop", nullptr);
  return std::string(path);
}

// Quotes one Exec argument as the Desktop Entry spec asks.
std::string QuoteExecArg(const std::string& arg) {
  std::string out = "\"";
  for (char c : arg) {
    if (c == '"' || c == '`' || c == '$' || c == '\\') out += '\\';
    if (c == '%') {
      out += "%%";
      continue;
    }
    out += c;
  }
  return out + "\"";
}

// The program to start at login: the AppImage itself when running from one
// (its mount point changes every launch), otherwise this executable.
std::string LaunchTarget() {
  const gchar* appimage = g_getenv("APPIMAGE");
  if (appimage != nullptr && g_path_is_absolute(appimage)) {
    return std::string(appimage);
  }
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  return exe != nullptr ? std::string(exe) : std::string();
}

bool SetLaunchAtLogin(bool enabled) {
  const std::string path = AutostartPath();
  if (!enabled) {
    return g_unlink(path.c_str()) == 0 ||
           !g_file_test(path.c_str(), G_FILE_TEST_EXISTS);
  }
  const std::string target = LaunchTarget();
  if (target.empty()) return false;
  g_autofree gchar* dir = g_path_get_dirname(path.c_str());
  if (g_mkdir_with_parents(dir, 0700) != 0) return false;
  const std::string entry =
      "[Desktop Entry]\n"
      "Type=Application\n"
      "Name=DropDrawer\n"
      "Exec=" + QuoteExecArg(target) + "\n"
      "Icon=" APPLICATION_ID "\n"
      "Terminal=false\n"
      "X-GNOME-Autostart-enabled=true\n";
  g_autoptr(GError) error = nullptr;
  if (!g_file_set_contents(path.c_str(), entry.c_str(), -1, &error)) {
    g_warning("Could not write %s: %s", path.c_str(), error->message);
    return false;
  }
  return true;
}

FlValue* SystemSettings() {
  FlValue* result = fl_value_new_map();
  fl_value_set_string_take(
      result, "launchAtLogin",
      fl_value_new_bool(g_file_test(AutostartPath().c_str(), G_FILE_TEST_EXISTS)));
  return result;
}

// ---------------------------------------------------------------------------
// Dispatch

bool IsWebUrl(const gchar* url) {
  return url != nullptr && (g_str_has_prefix(url, "https://") ||
                            g_str_has_prefix(url, "http://"));
}

void MethodCallCb(FlMethodChannel* channel, FlMethodCall* call,
                  gpointer user_data) {
  auto* application = static_cast<GApplication*>(user_data);
  const gchar* method = fl_method_call_get_name(call);
  FlValue* args = fl_method_call_get_args(call);

  g_autoptr(FlMethodResponse) response = nullptr;
  auto success = [&](FlValue* value) {
    response = FL_METHOD_RESPONSE(fl_method_success_response_new(value));
  };

  if (g_strcmp0(method, "revealInFinder") == 0) {
    const gchar* path = ArgString(args, "path");
    if (path != nullptr) RevealInFileManager(path);
    success(nullptr);
  } else if (g_strcmp0(method, "openDirectory") == 0) {
    const gchar* path = ArgString(args, "path");
    g_autoptr(FlValue) ok = fl_value_new_bool(
        path != nullptr && g_file_test(path, G_FILE_TEST_IS_DIR) &&
        LaunchUri(FileUri(path)));
    success(ok);
  } else if (g_strcmp0(method, "openExternalUrl") == 0) {
    // Only web pages (OAuth, release notes); never file:// or custom schemes.
    const gchar* url = ArgString(args, "url");
    g_autoptr(FlValue) ok = fl_value_new_bool(IsWebUrl(url) && LaunchUri(url));
    success(ok);
  } else if (g_strcmp0(method, "copyFileToClipboard") == 0) {
    const gchar* path = ArgString(args, "path");
    std::vector<std::string> paths;
    if (path != nullptr) paths.emplace_back(path);
    g_autoptr(FlValue) ok = fl_value_new_bool(CopyFilesToClipboard(paths));
    success(ok);
  } else if (g_strcmp0(method, "copyFilesToClipboard") == 0) {
    g_autoptr(FlValue) ok =
        fl_value_new_bool(CopyFilesToClipboard(ArgStringList(args, "paths")));
    success(ok);
  } else if (g_strcmp0(method, "readClipboard") == 0) {
    g_autoptr(FlValue) result = ReadClipboard(ArgString(args, "imagePath"));
    success(result);
  } else if (g_strcmp0(method, "getSystemSettings") == 0) {
    g_autoptr(FlValue) result = SystemSettings();
    success(result);
  } else if (g_strcmp0(method, "setLaunchAtLogin") == 0) {
    g_autoptr(FlValue) ok =
        fl_value_new_bool(SetLaunchAtLogin(ArgBool(args, "enabled", false)));
    success(ok);
  } else if (g_strcmp0(method, "quitApp") == 0) {
    success(nullptr);
    g_application_quit(application);
  } else {
    response = FL_METHOD_RESPONSE(fl_method_not_implemented_response_new());
  }

  g_autoptr(GError) error = nullptr;
  if (!fl_method_call_respond(call, response, &error)) {
    g_warning("Failed to answer %s: %s", method, error->message);
  }
}

}  // namespace

FlMethodChannel* desktop_channel_new(FlPluginRegistry* registry,
                                     GApplication* application) {
  g_autoptr(FlPluginRegistrar) registrar =
      fl_plugin_registry_get_registrar_for_plugin(registry, "DropDrawerDesktop");
  g_autoptr(FlStandardMethodCodec) codec = fl_standard_method_codec_new();
  FlMethodChannel* channel =
      fl_method_channel_new(fl_plugin_registrar_get_messenger(registrar),
                            kChannelName, FL_METHOD_CODEC(codec));
  fl_method_channel_set_method_call_handler(channel, MethodCallCb, application,
                                            nullptr);
  return channel;
}
