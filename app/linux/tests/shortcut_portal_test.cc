// A fake XDG portal on a disposable session bus. No compositor or GUI needed.
#include "shortcut_portal.h"

#include <algorithm>

namespace {
constexpr char kBus[] = "org.freedesktop.portal.Desktop";
constexpr char kPath[] = "/org/freedesktop/portal/desktop";
constexpr char kInterface[] = "org.freedesktop.portal.GlobalShortcuts";
constexpr char kSession[] = "/org/freedesktop/portal/desktop/session/test/dropdrawer";
constexpr char kXml[] = R"xml(
<node><interface name="org.freedesktop.portal.GlobalShortcuts">
  <method name="CreateSession"><arg type="a{sv}"/><arg type="o" direction="out"/></method>
  <method name="BindShortcuts"><arg type="o"/><arg type="a(sa{sv})"/><arg type="s"/>
    <arg type="a{sv}"/><arg type="o" direction="out"/></method>
</interface></node>)xml";

void Handle(GDBusConnection* bus, const gchar* sender, const gchar*, const gchar*,
            const gchar* method, GVariant* args, GDBusMethodInvocation* call, gpointer) {
  const bool bind = g_str_equal(method, "BindShortcuts");
  g_autoptr(GVariant) options = g_variant_get_child_value(args, bind ? 3 : 0);
  const char* token;
  g_assert_true(g_variant_lookup(options, "handle_token", "&s", &token));
  std::string id = sender + 1;
  std::replace(id.begin(), id.end(), '.', '_');
  const auto path = std::string(kPath) + "/request/" + id + "/" + token;
  GVariantBuilder results;
  g_variant_builder_init(&results, G_VARIANT_TYPE_VARDICT);
  if (bind) {
    const char *session, *key, *preferred;
    g_variant_get_child(args, 0, "&o", &session);
    g_assert_cmpstr(session, ==, kSession);
    g_autoptr(GVariant) keys = g_variant_get_child_value(args, 1);
    g_autoptr(GVariant) props = nullptr;
    g_variant_get_child(keys, 0, "(&s@a{sv})", &key, &props);
    g_assert_cmpstr(key, ==, "toggle");
    g_assert_true(g_variant_lookup(props, "preferred_trigger", "&s", &preferred));
    g_assert_cmpstr(preferred, ==, "ALT+SHIFT+d");
    GVariantBuilder bindings;
    g_variant_builder_init(&bindings, G_VARIANT_TYPE("a(sa{sv})"));
    g_variant_builder_add(&bindings, "(s@a{sv})", "toggle",
        g_variant_new_parsed("{'trigger_description': <'Ctrl+F2'>}"));
    g_variant_builder_add(&results, "{sv}", "shortcuts", g_variant_builder_end(&bindings));
  } else {
    g_variant_builder_add(&results, "{sv}", "session_handle", g_variant_new_string(kSession));
  }
  // Test the race where the response arrives before the method reply.
  g_dbus_connection_emit_signal(bus, sender, path.c_str(), "org.freedesktop.portal.Request",
                                "Response", g_variant_new("(ua{sv})", 0u, &results), nullptr);
  g_dbus_method_invocation_return_value(call, g_variant_new("(o)", path.c_str()));
  if (bind) {
    for (const auto* target : {"/unrelated", kSession}) {
      g_dbus_connection_emit_signal(bus, sender, kPath, kInterface, "Activated",
          g_variant_new("(osta{sv})", target, "toggle", guint64{1}, nullptr), nullptr);
    }
    g_dbus_connection_emit_signal(bus, sender, kSession, "org.freedesktop.portal.Session",
                                  "Closed", g_variant_new("(a{sv})", nullptr), nullptr);
  }
}
}  // namespace

int main() {
  g_autoptr(GDBusConnection) bus = g_bus_get_sync(G_BUS_TYPE_SESSION, nullptr, nullptr);
  g_assert_nonnull(bus);
  g_autoptr(GVariant) result = g_dbus_connection_call_sync(
      bus, "org.freedesktop.DBus", "/org/freedesktop/DBus", "org.freedesktop.DBus",
      "RequestName", g_variant_new("(su)", kBus, 0u), nullptr, G_DBUS_CALL_FLAGS_NONE, -1, nullptr, nullptr);
  g_assert_nonnull(result);
  g_autoptr(GDBusNodeInfo) node = g_dbus_node_info_new_for_xml(kXml, nullptr);
  GDBusInterfaceVTable table = {};
  table.method_call = Handle;
  guint object = g_dbus_connection_register_object(bus, kPath, node->interfaces[0], &table, nullptr, nullptr, nullptr);
  g_assert_cmpuint(object, >, 0);
  g_autoptr(GMainLoop) loop = g_main_loop_new(nullptr, FALSE);
  int activations = 0;
  std::string label;
  auto portal = BindPortalShortcut(bus, "Toggle", "ALT+SHIFT+d", [&] {
    g_assert_cmpstr(label.c_str(), ==, "Ctrl+F2");
    ++activations;
  }, [&](const std::string& next) {
    label = next;
    if (label.empty()) g_main_loop_quit(loop);
  });
  g_main_loop_run(loop);
  g_assert_cmpint(activations, ==, 1);
  portal.reset();
  g_dbus_connection_unregister_object(bus, object);
}
