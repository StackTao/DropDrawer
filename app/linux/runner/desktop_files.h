#ifndef RUNNER_DESKTOP_FILES_H_
#define RUNNER_DESKTOP_FILES_H_

#include <flutter_linux/flutter_linux.h>

// File, clipboard and URL calls on `com.dropdrawer/drawer_window`, shared by
// the regular window and the edge drawer: revealInFinder, openDirectory,
// openExternalUrl (http/https only), copyFileToClipboard,
// copyFilesToClipboard and readClipboard (same result shape as the macOS /
// Windows runners). Returns the response, or nullptr for any other method.
FlMethodResponse* desktop_files_handle(const gchar* method, FlValue* args);

// XDG autostart entry (~/.config/autostart/<APPLICATION_ID>.desktop), which
// starts the app with --background.
bool desktop_launch_at_login();
bool desktop_set_launch_at_login(bool enabled);

#endif  // RUNNER_DESKTOP_FILES_H_
