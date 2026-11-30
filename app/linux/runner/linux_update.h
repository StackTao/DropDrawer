#ifndef RUNNER_LINUX_UPDATE_H_
#define RUNNER_LINUX_UPDATE_H_

#include <gio/gio.h>

#include <string>

// In-app updates on Linux. The Dart side has already checked the package's
// size and SHA-256 against the GitHub release (app_update_service.dart).
//
// - AppImage (APPIMAGE is set): the new .AppImage replaces the running one
//   (atomic rename in its folder).
// - Folder install (install.sh, ~/.local/lib/dropdrawer): the .tar.gz is
//   unpacked next to the app folder and atomically exchanged with the program folder.
//
// Either way DropDrawer then quits and starts again from the new files once
// this process is gone (it runs as a single instance).
//
// Returns "installing", "not_writable" (the manual fallback applies) or
// "unavailable".
std::string linux_update_install(const std::string& package,
                                 GApplication* application);

#endif  // RUNNER_LINUX_UPDATE_H_
