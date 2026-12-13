#include "my_application.h"

#include <flutter_linux/flutter_linux.h>
#ifdef GDK_WINDOWING_X11
#include <gdk/gdkx.h>
#endif

#include "drawer_window.h"
#include "flutter/generated_plugin_registrant.h"

struct _MyApplication {
  GtkApplication parent_instance;
  char** dart_entrypoint_arguments;
  // The one main window; a second launch brings it forward instead.
  GtkWindow* window;
  DrawerWindow* drawer;
  // Started with --background (autostart): stay hidden until needed.
  gboolean background;
};

G_DEFINE_TYPE(MyApplication, my_application, GTK_TYPE_APPLICATION)

// Called when first Flutter frame received.
static void first_frame_cb(MyApplication* self, FlView* view) {
  if (self->drawer != nullptr) {
    self->drawer->OnFirstFrame();
  } else {
    gtk_widget_show(gtk_widget_get_toplevel(GTK_WIDGET(view)));
  }
}

// The app icon ships as a Flutter asset inside the bundle.
static void set_window_icon(GtkWindow* window) {
  g_autofree gchar* exe = g_file_read_link("/proc/self/exe", nullptr);
  if (exe == nullptr) return;
  g_autofree gchar* dir = g_path_get_dirname(exe);
  g_autofree gchar* icon = g_build_filename(
      dir, "data", "flutter_assets", "assets", "dropdrawer-icon.png", nullptr);
  if (g_file_test(icon, G_FILE_TEST_EXISTS)) {
    gtk_window_set_icon_from_file(window, icon, nullptr);
  }
}

// Implements GApplication::activate.
static void my_application_activate(GApplication* application) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->window != nullptr) {
    if (self->drawer != nullptr) {
      self->drawer->ShowFromLauncher();
    } else {
      gtk_window_present(self->window);
    }
    return;
  }

  GtkWindow* window =
      GTK_WINDOW(gtk_application_window_new(GTK_APPLICATION(application)));
  self->window = window;
  g_object_add_weak_pointer(G_OBJECT(window),
                            reinterpret_cast<gpointer*>(&self->window));

  // Use a header bar when running in GNOME as this is the common style used
  // by applications and is the setup most users will be using (e.g. Ubuntu
  // desktop).
  // If running on X and not using GNOME then just use a traditional title bar
  // in case the window manager does more exotic layout, e.g. tiling.
  // If running on Wayland assume the header bar will work (may need changing
  // if future cases occur).
  gboolean use_header_bar = TRUE;
#ifdef GDK_WINDOWING_X11
  GdkScreen* screen = gtk_window_get_screen(window);
  if (GDK_IS_X11_SCREEN(screen)) {
    const gchar* wm_name = gdk_x11_screen_get_window_manager_name(screen);
    if (g_strcmp0(wm_name, "GNOME Shell") != 0) {
      use_header_bar = FALSE;
    }
  }
#endif
  if (use_header_bar) {
    GtkHeaderBar* header_bar = GTK_HEADER_BAR(gtk_header_bar_new());
    gtk_widget_show(GTK_WIDGET(header_bar));
    gtk_header_bar_set_title(header_bar, "DropDrawer");
    gtk_header_bar_set_show_close_button(header_bar, TRUE);
    gtk_window_set_titlebar(window, GTK_WIDGET(header_bar));
  } else {
    gtk_window_set_title(window, "DropDrawer");
  }
  set_window_icon(window);

  // A drawer-shaped window, like the macOS / Windows regular window.
  gtk_window_set_default_size(window, 440, 760);
  gtk_widget_set_size_request(GTK_WIDGET(window), 360, 520);

  g_autoptr(FlDartProject) project = fl_dart_project_new();
  fl_dart_project_set_dart_entrypoint_arguments(
      project, self->dart_entrypoint_arguments);

  FlView* view = fl_view_new(project);
  GdkRGBA background_color;
  // The same opaque surface Flutter draws on Linux (no system backdrop).
  gdk_rgba_parse(&background_color, "#202020");
  fl_view_set_background_color(view, &background_color);
  gtk_widget_show(GTK_WIDGET(view));
  gtk_container_add(GTK_CONTAINER(window), GTK_WIDGET(view));

  // Show the window when Flutter renders.
  // Requires the view to be realized so we can start rendering.
  g_signal_connect_swapped(view, "first-frame", G_CALLBACK(first_frame_cb),
                           self);
  gtk_widget_realize(GTK_WIDGET(view));

  fl_register_plugins(FL_PLUGIN_REGISTRY(view));
  delete self->drawer;
  self->drawer = new DrawerWindow(GTK_APPLICATION(application), window, view,
                                  self->background);

  gtk_widget_grab_focus(GTK_WIDGET(view));
}

// Paths after `--add` (the .desktop entry's `--add %F`), read the same way
// as launch_args.dart reads them at first launch.
static GPtrArray* added_files(gchar** arguments) {
  GPtrArray* files = g_ptr_array_new_with_free_func(g_object_unref);
  gboolean adding = FALSE;
  for (gchar** arg = arguments + 1; *arg != nullptr; ++arg) {
    if (g_strcmp0(*arg, "--add") == 0) {
      adding = TRUE;
    } else if (g_str_has_prefix(*arg, "--")) {
      adding = FALSE;
    } else if (adding && **arg != '\0') {
      g_ptr_array_add(files, g_file_new_for_commandline_arg(*arg));
    }
  }
  return files;
}

// Implements GApplication::open: files a later launch handed over (AGENTS 4o).
static void my_application_open(GApplication* application, GFile** files,
                                gint n_files, const gchar* hint) {
  MyApplication* self = MY_APPLICATION(application);
  if (self->drawer == nullptr) g_application_activate(application);
  if (self->drawer == nullptr) return;
  std::vector<std::string> paths;
  for (gint i = 0; i < n_files; ++i) {
    g_autofree gchar* path = g_file_get_path(files[i]);
    if (path != nullptr) paths.emplace_back(path);
  }
  self->drawer->OpenFiles(paths);
}

// Implements GApplication::local_command_line.
static gboolean my_application_local_command_line(GApplication* application,
                                                  gchar*** arguments,
                                                  int* exit_status) {
  MyApplication* self = MY_APPLICATION(application);
  // Strip out the first argument as it is the binary name.
  self->dart_entrypoint_arguments = g_strdupv(*arguments + 1);
  self->background =
      g_strv_contains(const_cast<const gchar* const*>(*arguments), "--background");

  g_autoptr(GError) error = nullptr;
  if (!g_application_register(application, nullptr, &error)) {
    g_warning("Failed to register: %s", error->message);
    *exit_status = 1;
    return TRUE;
  }

  // When DropDrawer already runs, this asks that instance to show its window
  // and this process exits. An autostart launch never pops it open.
  if (g_application_get_is_remote(application) && self->background) {
    *exit_status = 0;
    return TRUE;
  }
  // Files for the running instance go over D-Bus to its `open`; at first
  // launch they reach Dart in the entrypoint arguments instead.
  g_autoptr(GPtrArray) files = added_files(*arguments);
  if (g_application_get_is_remote(application) && files->len > 0) {
    g_application_open(application, reinterpret_cast<GFile**>(files->pdata),
                       static_cast<gint>(files->len), "");
    *exit_status = 0;
    return TRUE;
  }
  g_application_activate(application);
  *exit_status = 0;

  return TRUE;
}

static void show_item(GSimpleAction*, GVariant* parameter, gpointer data) {
  MyApplication* self = MY_APPLICATION(data);
  if (!self->drawer) g_application_activate(G_APPLICATION(self));
  if (self->drawer) self->drawer->ShowItem(g_variant_get_string(parameter, nullptr));
}

// Implements GApplication::startup.
static void my_application_startup(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->startup(application);
  g_autoptr(GSimpleAction) action = g_simple_action_new("show-item", G_VARIANT_TYPE_STRING);
  g_signal_connect(action, "activate", G_CALLBACK(show_item), application);
  g_action_map_add_action(G_ACTION_MAP(application), G_ACTION(action));
}

// Implements GApplication::shutdown.
static void my_application_shutdown(GApplication* application) {
  G_APPLICATION_CLASS(my_application_parent_class)->shutdown(application);
}

// Implements GObject::dispose.
static void my_application_dispose(GObject* object) {
  MyApplication* self = MY_APPLICATION(object);
  g_clear_pointer(&self->dart_entrypoint_arguments, g_strfreev);
  delete self->drawer;
  self->drawer = nullptr;
  G_OBJECT_CLASS(my_application_parent_class)->dispose(object);
}

static void my_application_class_init(MyApplicationClass* klass) {
  G_APPLICATION_CLASS(klass)->activate = my_application_activate;
  G_APPLICATION_CLASS(klass)->open = my_application_open;
  G_APPLICATION_CLASS(klass)->local_command_line =
      my_application_local_command_line;
  G_APPLICATION_CLASS(klass)->startup = my_application_startup;
  G_APPLICATION_CLASS(klass)->shutdown = my_application_shutdown;
  G_OBJECT_CLASS(klass)->dispose = my_application_dispose;
}

static void my_application_init(MyApplication* self) {}

MyApplication* my_application_new() {
  // Set the program name to the application ID, which helps various systems
  // like GTK and desktop environments map this running application to its
  // corresponding .desktop file. This ensures better integration by allowing
  // the application to be recognized beyond its binary name.
  g_set_prgname(APPLICATION_ID);

  // No G_APPLICATION_NON_UNIQUE: one instance per user session, like the
  // macOS and Windows apps. HANDLES_OPEN lets a later launch pass its files
  // to this one (g_application_open).
  return MY_APPLICATION(g_object_new(my_application_get_type(),
                                     "application-id", APPLICATION_ID, "flags",
                                     G_APPLICATION_HANDLES_OPEN, nullptr));
}
