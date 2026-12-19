#include "shortcut_portal.h"

#include <algorithm>
#include <utility>

namespace {
constexpr char kBus[] = "org.freedesktop.portal.Desktop";
constexpr char kPath[] = "/org/freedesktop/portal/desktop";
constexpr char kInterface[] = "org.freedesktop.portal.GlobalShortcuts";
constexpr char kRequest[] = "org.freedesktop.portal.Request";
constexpr char kSession[] = "org.freedesktop.portal.Session";
using Weak = std::weak_ptr<ShortcutPortal>;

std::string Token() {
  static guint serial = 0;
  return "dropdrawer_" + std::to_string(++serial);
}
}  // namespace

class ShortcutPortal : public std::enable_shared_from_this<ShortcutPortal> {
 public:
  GDBusConnection* bus;
  std::string description, trigger;
  std::function<void()> activate;
  std::function<void(const std::string&)> changed;

  ~ShortcutPortal() {
    Close(request_, kRequest);
    Close(session_, kSession);
    for (guint id : {response_, events_, closed_}) {
      if (id) g_dbus_connection_signal_unsubscribe(bus, id);
    }
    g_object_unref(bus);
  }

  void Start() {
    events_ = Subscribe(kInterface, kPath);
    Request(false);
  }

 private:
  std::string session_, request_;
  guint response_ = 0, events_ = 0, closed_ = 0;

  void Close(const std::string& path, const char* iface) {
    if (!path.empty()) {
      g_dbus_connection_call(bus, kBus, path.c_str(), iface, "Close", nullptr,
                             nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr, nullptr);
    }
  }

  guint Subscribe(const char* iface, const char* path) {
    return g_dbus_connection_signal_subscribe(
        bus, kBus, iface, nullptr, path, nullptr, G_DBUS_SIGNAL_FLAGS_NONE,
        [](GDBusConnection*, const gchar*, const gchar* path, const gchar*,
           const gchar* name, GVariant* args, gpointer data) {
          if (auto self = static_cast<Weak*>(data)->lock()) {
            self->Signal(path, name, args);
          }
        }, new Weak(weak_from_this()), [](gpointer data) { delete static_cast<Weak*>(data); });
  }

  void Request(bool bind) {
    // Subscribe before calling. The portal can emit Response before the reply.
    const std::string token = Token();
    std::string sender = g_dbus_connection_get_unique_name(bus) + 1;
    std::replace(sender.begin(), sender.end(), '.', '_');
    request_ = std::string(kPath) + "/request/" + sender + "/" + token;
    response_ = Subscribe(kRequest, request_.c_str());
    GVariantBuilder options;
    g_variant_builder_init(&options, G_VARIANT_TYPE_VARDICT);
    g_variant_builder_add(&options, "{sv}", "handle_token", g_variant_new_string(token.c_str()));
    GVariant* params;
    if (!bind) {
      g_variant_builder_add(&options, "{sv}", "session_handle_token", g_variant_new_string(Token().c_str()));
      params = g_variant_new("(a{sv})", &options);
    } else {
      GVariantBuilder props, keys;
      g_variant_builder_init(&props, G_VARIANT_TYPE_VARDICT);
      g_variant_builder_add(&props, "{sv}", "description", g_variant_new_string(description.c_str()));
      g_variant_builder_add(&props, "{sv}", "preferred_trigger", g_variant_new_string(trigger.c_str()));
      g_variant_builder_init(&keys, G_VARIANT_TYPE("a(sa{sv})"));
      g_variant_builder_add(&keys, "(sa{sv})", "toggle", &props);
      params = g_variant_new("(oa(sa{sv})sa{sv})", session_.c_str(), &keys, "", &options);
    }
    g_dbus_connection_call(
        bus, kBus, kPath, kInterface, bind ? "BindShortcuts" : "CreateSession",
        params, G_VARIANT_TYPE("(o)"), G_DBUS_CALL_FLAGS_NONE, -1, nullptr,
        [](GObject* obj, GAsyncResult* result, gpointer data) {
          std::unique_ptr<Weak> weak(static_cast<Weak*>(data));
          g_autoptr(GVariant) reply = g_dbus_connection_call_finish(G_DBUS_CONNECTION(obj), result, nullptr);
          if (!reply) {
            if (auto self = weak->lock()) self->changed("");
          }
        }, new Weak(weak_from_this()));
  }

  void Signal(const std::string& path, const std::string& name, GVariant* args) {
    if (name == "Closed" && path == session_) {
      session_.clear();
      changed("");
    } else if (name == "Response" && path == request_) {
      g_dbus_connection_signal_unsubscribe(bus, response_);
      response_ = 0;
      request_.clear();
      guint status;
      g_autoptr(GVariant) results = nullptr;
      g_variant_get(args, "(u@a{sv})", &status, &results);
      if (status != 0) return changed("");
      if (session_.empty()) {
        const char* handle = nullptr;
        if (!g_variant_lookup(results, "session_handle", "&s", &handle) ||
            !g_variant_is_object_path(handle)) return changed("");
        session_ = handle;
        closed_ = Subscribe(kSession, handle);
        Request(true);
      } else {
        g_autoptr(GVariant) keys = g_variant_lookup_value(results, "shortcuts", G_VARIANT_TYPE("a(sa{sv})"));
        Update(keys);
      }
    } else if (!session_.empty() && (name == "Activated" || name == "ShortcutsChanged")) {
      const char* handle;
      g_variant_get_child(args, 0, "&o", &handle);
      if (session_ != handle) return;
      if (name == "Activated") {
        const char* id;
        g_variant_get_child(args, 1, "&s", &id);
        if (g_str_equal(id, "toggle")) activate();
      } else {
        g_autoptr(GVariant) keys = g_variant_get_child_value(args, 1);
        Update(keys);
      }
    }
  }

  void Update(GVariant* keys) {
    if (keys) {
      for (gsize i = 0; i < g_variant_n_children(keys); ++i) {
        const char *id, *label;
        g_autoptr(GVariant) props = nullptr;
        g_variant_get_child(keys, i, "(&s@a{sv})", &id, &props);
        if (g_str_equal(id, "toggle") && g_variant_lookup(props, "trigger_description", "&s", &label)) {
          return changed(label);
        }
      }
    }
    changed("");
  }
};

std::shared_ptr<ShortcutPortal> BindPortalShortcut(
    GDBusConnection* bus, std::string description, std::string trigger,
    std::function<void()> activate, std::function<void(const std::string&)> changed) {
  if (!bus || !g_dbus_connection_get_unique_name(bus)) return nullptr;
  auto portal = std::make_shared<ShortcutPortal>();
  portal->bus = G_DBUS_CONNECTION(g_object_ref(bus));
  portal->description = std::move(description);
  portal->trigger = std::move(trigger);
  portal->activate = std::move(activate);
  portal->changed = std::move(changed);
  portal->Start();
  return portal;
}
