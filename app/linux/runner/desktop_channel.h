#ifndef RUNNER_DESKTOP_CHANNEL_H_
#define RUNNER_DESKTOP_CHANNEL_H_

#include <flutter_linux/flutter_linux.h>
#include <gtk/gtk.h>

// Answers `com.dropdrawer/drawer_window` on Linux: the subset of the macOS /
// Windows desktop channel that does not need an edge drawer (reveal in the
// file manager, clipboard, opening URLs and folders, autostart, quit). The
// Dart side only sends these calls on Linux (`DrawerWindowService
// .hasDesktopChannel`); anything else gets "not implemented".
//
// Returns the channel, owned by the caller.
FlMethodChannel* desktop_channel_new(FlPluginRegistry* registry,
                                     GApplication* application);

#endif  // RUNNER_DESKTOP_CHANNEL_H_
