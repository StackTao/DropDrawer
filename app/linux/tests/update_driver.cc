// Run in place of the old executable so the production updater sees its normal
// bundle layout. Its relaunch must start the actual app from the new tarball.
#include "linux_update.h"

#include <cstdio>

int main(int argc, char** argv) {
  if (argc != 2) return 2;
  g_autoptr(GApplication) app = g_application_new(nullptr, G_APPLICATION_NON_UNIQUE);
  const std::string result = linux_update_install(argv[1], app);
  if (result == "installing") return 0;
  fprintf(stderr, "installUpdate: %s\n", result.c_str());
  return 1;
}
