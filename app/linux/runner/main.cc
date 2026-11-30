#include "my_application.h"

int main(int argc, char** argv) {
  // The edge drawer places its own window at the screen edge, which only X11
  // allows; in a Wayland session that means XWayland. Set
  // DROPDRAWER_PREFER_WAYLAND=1 to run natively on Wayland as a regular
  // window instead.
  if (g_getenv("DROPDRAWER_PREFER_WAYLAND") == nullptr) {
    gdk_set_allowed_backends("x11,wayland");
  }
  g_autoptr(MyApplication) app = my_application_new();
  return g_application_run(G_APPLICATION(app), argc, argv);
}
